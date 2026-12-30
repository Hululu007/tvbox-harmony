/*
 * catvod_node_napi.c —— App 模块自己的 Node 引导件。
 *
 * 为什么不用 @fellow99/node-bridge 的 libnode_bridge.so：
 * 那个 .so 来自 HAR，运行在 moduleNs_default 命名空间；实测在这台 HarmonyOS 7
 * 手机上 dlopen("libnode.so") 被命名空间策略拒绝，随后桥接层 exit(1) 闪退。
 * 本文件编进 entry 模块（与 libjvm_napi.so 同amespace），用裸名 dlopen
 * 即可命中应用 libs/arm64-v8a 下的 libnode.so —— JVM 已用同样方式跑通。
 */
#include "node_api.h"
#include "hilog/log.h"
#include "catvod_fetch_polyfill.inc"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>
#include <uv.h>

typedef int (*node_start_fn)(int argc, char **argv);

#define PATH_LEN 1024
#define ERR_LEN 512

static void *g_handle = NULL;
static node_start_fn g_start = NULL;
static char g_last_error[ERR_LEN] = {0};
static int g_started = 0;
static int g_log_fd = -1;
static int g_pipe_fd = -1;
static unsigned long g_page_mask = 0xFFFu;
static uv_async_t g_stop_async;
static int g_stop_async_inited = 0;
static volatile int g_node_exited = 0;
static pthread_t g_node_tid;
/* Node(V8) 启动会安装全局 SIGSEGV/SIGBUS 等 handler，破坏 JVM 的信号处理链。
   在 startNode 前保存 JVM 已装好的 handler，Node 完全就绪后恢复。 */
static const int kRestoreSigs[5] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT};
static struct sigaction g_savedSig[5];
static int g_savedSigDone = 0;
typedef int (*uv_async_init_fn)(uv_loop_t*, uv_async_t*, uv_async_cb);
typedef int (*uv_async_send_fn)(uv_async_t*);
typedef void (*uv_stop_fn)(uv_loop_t*);
typedef uv_loop_t* (*uv_default_loop_fn)(void);
static uv_async_init_fn g_uv_async_init = NULL;
static uv_async_send_fn g_uv_async_send = NULL;
static uv_stop_fn g_uv_stop = NULL;
static uv_default_loop_fn g_uv_default_loop = NULL;

static void on_stop_async(uv_async_t *h) {
  (void)h;
  if (g_uv_stop != NULL && h != NULL && h->loop != NULL) { g_uv_stop(h->loop); }
}
#define SYS_SECCOMP_CODE 1
#define SI_IDX_CODE 2
#define SI_IDX_SYSCALL 6

typedef struct {
  char script[PATH_LEN];
  char cwd[PATH_LEN];
  char log[PATH_LEN];
  int jitless;
} StartArgs;

static void set_err(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(g_last_error, sizeof(g_last_error), fmt, ap);
  va_end(ap);
}

/* 内核 seccomp 陷阱仿真：鸿蒙对部分系统调用（如 io_uring_setup=425）直接发 SIGSYS，
 * 不仿真就会终止进程。只对 si_code==SYS_SECCOMP 且 PC 指向 svc 的陷阱返回 -1。 */
static void sigsys_handler(int sig, siginfo_t *si, void *uc_) {
  ucontext_t *uc = (ucontext_t *)uc_;
  uintptr_t pc = (uintptr_t)uc->uc_mcontext.pc;
  uint32_t insn = *(const uint32_t *)pc;
  uint32_t prev = 0;
  int before_svc = 0;
  if ((pc & g_page_mask) >= 4u) {
    prev = *(const uint32_t *)(pc - 4u);
    before_svc = (prev == 0xd4000001u);
  }
  int at_svc = (insn == 0xd4000001u);
  int code = si ? ((const int *)si)[SI_IDX_CODE] : -1;
  int syscall_no = si ? ((const int *)si)[SI_IDX_SYSCALL] : -1;

  char line[256];
  int n = snprintf(line, sizeof(line),
                   "[catvod_node] SIGSYS code=%d syscall=%d pc=%p insn=%08x prev=%08x\n",
                   code, syscall_no, (void *)pc, insn, prev);
  if (n > 0) {
    if (g_log_fd >= 0) { ssize_t w = write(g_log_fd, line, (size_t)n); (void)w; }
    if (g_pipe_fd >= 0) { ssize_t w = write(g_pipe_fd, line, (size_t)n); (void)w; }
  }

  if (code == SYS_SECCOMP_CODE && (at_svc || before_svc)) {
    uc->uc_mcontext.regs[0] = (uint64_t)-1;
    if (at_svc) { uc->uc_mcontext.pc = pc + 4u; }
    return;
  }
  struct sigaction dfl;
  memset(&dfl, 0, sizeof(dfl));
  dfl.sa_handler = SIG_DFL;
  sigemptyset(&dfl.sa_mask);
  sigaction(sig, &dfl, NULL);
  kill(getpid(), sig);
}

/* 猫源 fastify 的 logger 由 `process.env.NODE_ENV !== "development"` 决定（bundle 里
 * NODE_ENV 只出现在这一处），无法从配置侧关掉请求日志；全源解析时每条 /spider 都会打
 * 「incoming request / request completed」两条 pino JSON，写盘 + hilog 都很贵。
 * 这里在 tee 线程按行丢弃这两类 info 噪音，其余内容（含错误栈）全部保留。 */
static int is_noise_line(const char *s, size_t n) {
  if (n < 12 || memcmp(s, "{\"level\":30", 11) != 0) { return 0; }
  if (n >= 24 && memmem(s, n, "\"msg\":\"incoming request\"", 24) != NULL) { return 1; }
  if (n >= 25 && memmem(s, n, "\"msg\":\"request completed\"", 25) != NULL) { return 1; }
  return 0;
}

/* 写一条完整日志：文件保留全文，hilog 侧截断，避免 20KB+ 的错误转储冲掉环形缓冲区 */
static void tee_emit(const char *line, size_t n) {
  if (g_log_fd >= 0) { ssize_t w = write(g_log_fd, line, n); (void)w; }
  const int HILOG_MAX = 480;
  if ((int)n > HILOG_MAX) {
    char head[HILOG_MAX + 1];
    memcpy(head, line, HILOG_MAX);
    head[HILOG_MAX] = 0;
    OH_LOG_Print(LOG_APP, LOG_INFO, 0x0001, "CatVodNode", "%{public}s …[+%{public}d B 见 node.log]",
                 head, (int)n - HILOG_MAX);
  } else {
    OH_LOG_Print(LOG_APP, LOG_INFO, 0x0001, "CatVodNode", "%{public}s", line);
  }
}

/* 把 Node 的 stdout/stderr 同时写文件与 hilog，便于真机抓日志（按行过滤 + hilog 截断） */
static void *node_log_tee(void *arg) {
  int rfd = (int)(intptr_t)arg;
  char buf[1024];
  char line[4096];
  size_t line_len = 0;
  int overflow = 0; /* 行超过缓冲后不再做噪音判定，直接透传 */
  ssize_t n = 0;
  while ((n = read(rfd, buf, sizeof(buf))) > 0) {
    for (ssize_t i = 0; i < n; i++) {
      char c = buf[i];
      if (c == '\n') {
        line[line_len] = '\n';
        if (!overflow && !is_noise_line(line, line_len)) { tee_emit(line, line_len + 1); }
        line_len = 0;
        overflow = 0;
      } else if (line_len + 2 < sizeof(line)) {
        line[line_len++] = c;
      } else {
        /* 超长行：先把已缓冲部分透传，后续字节继续透传到下一个换行 */
        tee_emit(line, line_len);
        line_len = 0;
        overflow = 1;
        line[line_len++] = c;
      }
    }
  }
  if (line_len > 0 && !overflow && !is_noise_line(line, line_len)) { tee_emit(line, line_len); }
  close(rfd);
  return NULL;
}

static void install_sigsys_shim(void) {
  long ps = sysconf(_SC_PAGESIZE);
  if (ps > 0) { g_page_mask = (unsigned long)ps - 1u; }
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = sigsys_handler;
  sa.sa_flags = SA_SIGINFO | SA_NODEFER;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGSYS, &sa, NULL);
}

static void *node_thread(void *p) {
  StartArgs *a = (StartArgs *)p;
  if (a->cwd[0] != 0) { chdir(a->cwd); }
  char preload[PATH_LEN];
  snprintf(preload, sizeof(preload), "%s/catvod_fetch_polyfill.js", a->cwd);
  FILE *pf = fopen(preload, "wb");
  if (pf != NULL) {
    fwrite(kCatvodFetchPolyfill, 1, strlen(kCatvodFetchPolyfill), pf);
    fclose(pf);
  }
  // 压低猫源日志量：实测 NODE_ENV=production 并不会关掉 pino 请求日志，
  // 每次全源解析几百条 /spider 都会打「incoming request / request completed」，
  // 且 axios 失败会把整个 config + 调用栈（单行 20KB+）按 info 打出来。
  // LOG_LEVEL 是猫源配置项（LOG_LEVEL 不在 RAW_ENV_KEYS 里，process.env 可生效），
  // 设为 warn 后只保留告警与错误，node.log 体积下降约 90%。
  // 注意：必须与 CatVodNodeRuntime 写入的 catvod_env.json 保持一致（polyfill 会覆盖 process.env）。
  setenv("NODE_ENV", "production", 1);
  setenv("LOG_LEVEL", "warn", 1);
  setenv("PORT", "18988", 1);
  setenv("HOST", "127.0.0.1", 1);
  setenv("UV_USE_IO_URING", "0", 1);
  setenv("NODE_DISABLE_COLORS", "1", 1);
  setenv("NODE_NO_WARNINGS", "1", 1);
  signal(SIGPIPE, SIG_IGN);

  int nulfd = open("/dev/null", O_RDWR);
  if (nulfd >= 0) { dup2(nulfd, STDIN_FILENO); if (nulfd > 2) close(nulfd); }
  g_log_fd = open(a->log, O_WRONLY | O_CREAT | O_APPEND, 0644);
  int pipefd[2];
  if (pipe(pipefd) == 0) {
    g_pipe_fd = pipefd[1];
    dup2(pipefd[1], STDOUT_FILENO);
    dup2(pipefd[1], STDERR_FILENO);
    close(pipefd[1]);
    pthread_t tee;
    pthread_create(&tee, NULL, node_log_tee, (void *)(intptr_t)pipefd[0]);
    pthread_detach(tee);
  } else if (g_log_fd >= 0) {
    dup2(g_log_fd, STDOUT_FILENO);
    dup2(g_log_fd, STDERR_FILENO);
  }
  install_sigsys_shim();
  dprintf(STDOUT_FILENO, "[catvod_node] start script=%s cwd=%s jitless=%d\n",
          a->script, a->cwd, a->jitless);

  g_uv_default_loop = (uv_default_loop_fn)dlsym(g_handle, "uv_default_loop");
  g_uv_async_init = (uv_async_init_fn)dlsym(g_handle, "uv_async_init");
  g_uv_async_send = (uv_async_send_fn)dlsym(g_handle, "uv_async_send");
  g_uv_stop = (uv_stop_fn)dlsym(g_handle, "uv_stop");
  if (g_uv_default_loop && g_uv_async_init && g_uv_stop) {
    uv_loop_t *loop = g_uv_default_loop();
    if (loop != NULL && g_uv_async_init(loop, &g_stop_async, on_stop_async) == 0) {
      g_stop_async_inited = 1;
    }
  }

  char *argv[12];
  int argc = 0;
  argv[argc++] = (char *)"node";
  if (a->jitless) { argv[argc++] = (char *)"--jitless"; }
  argv[argc++] = (char *)"--expose-internals";
  argv[argc++] = (char *)"--require";
  argv[argc++] = preload;
  argv[argc++] = a->script;
  int rc = g_start(argc, argv);
  g_node_exited = 1;
  dprintf(STDERR_FILENO, "[catvod_node] node::Start returned %d\n", rc);
  free(a);
  return NULL;
}

static napi_value js_start(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value args[4];
  napi_get_cb_info(env, info, &argc, args, NULL, NULL);
  if (argc < 4) {
    napi_throw_error(env, NULL, "startNode requires script, cwd, log, jitless");
    return NULL;
  }
  if (g_started) {
    napi_value out; napi_create_string_utf8(env, "", NAPI_AUTO_LENGTH, &out); return out;
  }
  g_last_error[0] = 0;

  if (g_handle == NULL) {
    g_handle = dlopen("libnode.so", RTLD_NOW | RTLD_GLOBAL);
    if (g_handle == NULL) {
      set_err("dlopen libnode.so failed: %s", dlerror());
      napi_value out; napi_create_string_utf8(env, g_last_error, NAPI_AUTO_LENGTH, &out); return out;
    }
    g_start = (node_start_fn)dlsym(g_handle, "_ZN4node5StartEiPPc");
    if (g_start == NULL) {
      set_err("dlsym node::Start failed: %s", dlerror());
      napi_value out; napi_create_string_utf8(env, g_last_error, NAPI_AUTO_LENGTH, &out); return out;
    }
  }

  /* 先保存 JVM 的信号处理器，V8 启动后会覆盖它们 */
  /* 【P1-1】每次启动都重新采样，禁止沿用上一次的快照（stopNode 后可能已失效） */
  g_savedSigDone = 0;
  for (int i = 0; i < 5; i++) {
    sigaction(kRestoreSigs[i], NULL, &g_savedSig[i]);
  }
  g_savedSigDone = 1;

  StartArgs *a = (StartArgs *)calloc(1, sizeof(StartArgs));
  if (a == NULL) {
    napi_value out; napi_create_string_utf8(env, "calloc failed", NAPI_AUTO_LENGTH, &out); return out;
  }
  size_t len = 0;
  napi_get_value_string_utf8(env, args[0], a->script, PATH_LEN, &len);
  napi_get_value_string_utf8(env, args[1], a->cwd, PATH_LEN, &len);
  napi_get_value_string_utf8(env, args[2], a->log, PATH_LEN, &len);
  napi_get_value_bool(env, args[3], &a->jitless);

  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setstacksize(&attr, 32 * 1024 * 1024);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_JOINABLE);
  pthread_t tid;
  int rc = pthread_create(&tid, &attr, node_thread, a);
  pthread_attr_destroy(&attr);
  if (rc != 0) {
    set_err("pthread_create failed: %s", strerror(rc));
    free(a);
    napi_value out; napi_create_string_utf8(env, g_last_error, NAPI_AUTO_LENGTH, &out); return out;
  }
  g_node_tid = tid;
  g_node_exited = 0;
  g_started = 1;
  napi_value out; napi_create_string_utf8(env, "", NAPI_AUTO_LENGTH, &out); return out;
}

static napi_value js_is_started(napi_env env, napi_callback_info info) {
  napi_value out; napi_get_boolean(env, g_started ? true : false, &out); return out;
}

/** Node 就绪后恢复 JVM 的信号处理器，避免 V8 handler 抢占 JVM 的 SIGSEGV */
static napi_value js_restore_signals(napi_env env, napi_callback_info info) {
  int n = 0;
  if (g_savedSigDone) {
    for (int i = 0; i < 5; i++) {
      if (sigaction(kRestoreSigs[i], &g_savedSig[i], NULL) == 0) n++;
    }
  }
  char buf[64];
  snprintf(buf, sizeof(buf), "restored=%d", n);
  napi_value out; napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &out); return out;
}

static napi_value js_last_error(napi_env env, napi_callback_info info) {
  napi_value out; napi_create_string_utf8(env, g_last_error, NAPI_AUTO_LENGTH, &out); return out;
}

static napi_value js_stop(napi_env env, napi_callback_info info) {
  (void)info;
  if (!g_started || g_node_exited) {
    napi_value out; napi_get_boolean(env, false, &out); return out;
  }
  if (g_stop_async_inited && g_uv_async_send != NULL) {
    g_uv_async_send(&g_stop_async);
  }
  for (int i = 0; i < 300 && !g_node_exited; i++) { usleep(10000); }
  if (!g_node_exited) {
    set_err("node stop timeout");
    napi_value out; napi_get_boolean(env, false, &out); return out;
  }
  pthread_join(g_node_tid, NULL);
  if (g_handle != NULL) { dlclose(g_handle); g_handle = NULL; g_start = NULL; }
  g_started = 0;
  g_stop_async_inited = 0;
  /* 【P1-1】停止后作废信号快照，重启时重新采样避免恢复过期 handler */
  g_savedSigDone = 0;
  napi_value out; napi_get_boolean(env, true, &out); return out;
}

static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"startNode", NULL, js_start, NULL, NULL, NULL, napi_default, NULL},
    {"isNodeStarted", NULL, js_is_started, NULL, NULL, NULL, napi_default, NULL},
    {"stopNode", NULL, js_stop, NULL, NULL, NULL, napi_default, NULL},
    {"lastNodeError", NULL, js_last_error, NULL, NULL, NULL, napi_default, NULL},
    {"restoreJvmSignals", NULL, js_restore_signals, NULL, NULL, NULL, napi_default, NULL},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

static napi_module catvodNodeModule = {
  1, 0, "libcatvod_node_napi.so", Init, "libcatvod_node_napi.so", NULL, {NULL, NULL, NULL, NULL}
};

__attribute__((constructor)) static void RegisterCatvodNodeModule(void) {
  napi_module_register(&catvodNodeModule);
}
