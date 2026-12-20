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
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

typedef int (*node_start_fn)(int argc, char **argv);
typedef void *(*uv_default_loop_fn)(void);
typedef void (*uv_stop_fn)(void *);

#define PATH_LEN 1024
#define ERR_LEN 512

static void *g_handle = NULL;
static node_start_fn g_start = NULL;
static char g_last_error[ERR_LEN] = {0};
static int g_started = 0;
static int g_log_fd = -1;
static int g_pipe_fd = -1;
static unsigned long g_page_mask = 0xFFFu;
static uv_default_loop_fn g_uv_default_loop = NULL;
static uv_stop_fn g_uv_stop = NULL;
static int g_saved_stdout = -1;
static int g_saved_stderr = -1;
static volatile int g_node_loop_done = 0;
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

/* 把 Node 的 stdout/stderr 同时写文件与 hilog，便于真机抓日志 */
static void *node_log_tee(void *arg) {
  int rfd = (int)(intptr_t)arg;
  char buf[1024];
  ssize_t n = 0;
  while ((n = read(rfd, buf, sizeof(buf) - 1)) > 0) {
    buf[n] = 0;
    if (g_log_fd >= 0) { ssize_t w = write(g_log_fd, buf, (size_t)n); (void)w; }
    OH_LOG_Print(LOG_APP, LOG_INFO, 0x0001, "CatVodNode", "%{public}s", buf);
  }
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
  // 关掉猫源内置 pino 请求日志：真机上每条 /spider 请求都会打完整 JSON，
  // 每次全源解析几百条，hilog 与文件 I/O 都很贵。
  setenv("NODE_ENV", "development", 1);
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

  char *argv[12];
  int argc = 0;
  argv[argc++] = (char *)"node";
  if (a->jitless) { argv[argc++] = (char *)"--jitless"; }
  argv[argc++] = (char *)"--expose-internals";
  argv[argc++] = (char *)"--require";
  argv[argc++] = preload;
  argv[argc++] = a->script;
  int rc = g_start(argc, argv);
  dprintf(STDERR_FILENO, "[catvod_node] node::Start returned %d\n", rc);
  g_node_loop_done = 1;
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
  if (g_saved_stdout < 0) { g_saved_stdout = dup(STDOUT_FILENO); }
  if (g_saved_stderr < 0) { g_saved_stderr = dup(STDERR_FILENO); }

  if (g_handle == NULL) {
    // RTLD_LOCAL：避免把 libnode.so 的上千符号注入全局命名空间，
  // 否则随后 JVM（libjvm.so）解析同名 C++/libc++ 符号会错乱并闪退。
  g_handle = dlopen("libnode.so", RTLD_NOW | RTLD_LOCAL);
    if (g_handle == NULL) {
      set_err("dlopen libnode.so failed: %s", dlerror());
      napi_value out; napi_create_string_utf8(env, g_last_error, NAPI_AUTO_LENGTH, &out); return out;
    }
    g_uv_default_loop = (uv_default_loop_fn)dlsym(g_handle, "uv_default_loop");
    g_uv_stop = (uv_stop_fn)dlsym(g_handle, "uv_stop");
    g_start = (node_start_fn)dlsym(g_handle, "_ZN4node5StartEiPPc");
    if (g_start == NULL) {
      set_err("dlsym node::Start failed: %s", dlerror());
      napi_value out; napi_create_string_utf8(env, g_last_error, NAPI_AUTO_LENGTH, &out); return out;
    }
  }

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
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  pthread_t tid;
  int rc = pthread_create(&tid, &attr, node_thread, a);
  pthread_attr_destroy(&attr);
  if (rc != 0) {
    set_err("pthread_create failed: %s", strerror(rc));
    free(a);
    napi_value out; napi_create_string_utf8(env, g_last_error, NAPI_AUTO_LENGTH, &out); return out;
  }
  g_started = 1;
  napi_value out; napi_create_string_utf8(env, "", NAPI_AUTO_LENGTH, &out); return out;
}


/* 关停 Node：让 preload 里的关停通道关闭所有监听，再等 node::Start 返回。 */
static napi_value js_stop(napi_env env, napi_callback_info info) {
  (void)info;
  napi_value out;
  napi_get_boolean(env, true, &out);
  if (!g_started) { return out; }

  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd >= 0) {
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)18989);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
      ssize_t w = write(fd, "stop", 4);
      (void)w;
    }
    close(fd);
  }
  for (int i = 0; i < 60 && !g_node_loop_done; i++) { usleep(50000); }
  // 兜底：若还有定时器吊住事件循环，主动 uv_stop 让 Start 返回。
  if (!g_node_loop_done && g_uv_default_loop != NULL && g_uv_stop != NULL) {
    void *loop = g_uv_default_loop();
    if (loop != NULL) { g_uv_stop(loop); }
    for (int i = 0; i < 40 && !g_node_loop_done; i++) { usleep(50000); }
  }
  // 恢复 App 自己的 stdout/stderr（node_thread 曾 dup2 到日志管道）
  if (g_saved_stdout >= 0) { dup2(g_saved_stdout, STDOUT_FILENO); close(g_saved_stdout); g_saved_stdout = -1; }
  if (g_saved_stderr >= 0) { dup2(g_saved_stderr, STDERR_FILENO); close(g_saved_stderr); g_saved_stderr = -1; }
  if (g_log_fd >= 0) { close(g_log_fd); g_log_fd = -1; }
  g_pipe_fd = -1;
  g_node_loop_done = 0;
  g_started = 0;
  g_last_error[0] = 0;
  return out;
}

static napi_value js_is_started(napi_env env, napi_callback_info info) {
  napi_value out; napi_get_boolean(env, g_started ? true : false, &out); return out;
}

static napi_value js_last_error(napi_env env, napi_callback_info info) {
  napi_value out; napi_create_string_utf8(env, g_last_error, NAPI_AUTO_LENGTH, &out); return out;
}

static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"startNode", NULL, js_start, NULL, NULL, NULL, napi_default, NULL},
    {"stopNode", NULL, js_stop, NULL, NULL, NULL, napi_default, NULL},
    {"isNodeStarted", NULL, js_is_started, NULL, NULL, NULL, napi_default, NULL},
    {"lastNodeError", NULL, js_last_error, NULL, NULL, NULL, napi_default, NULL},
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
