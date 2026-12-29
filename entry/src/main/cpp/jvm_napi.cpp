/**
 * libjvm_napi.cpp —— 在 HarmonyOS HAP 内嵌 JVM 跑 TVBox catvod spider 的 NAPI 桥。
 *
 * 范式来源：jadx 鸿蒙版（ohos_jadx）与官方《鸿蒙应用嵌入Java运行时》指南：
 *   ArkTS → NAPI(libjvm_napi.so) → JNI(JNI_CreateJavaVM) → 内嵌 JVM → SpiderRunner
 *
 * 设计要点（照抄 jadx 踩坑）：
 *  1. 只在进程内嵌 JVM（JNI_CreateJavaVM），不 fork/exec（鸿蒙 HAP 禁止 execv）
 *  2. libjvm.so 走 dlopen 动态加载，RPATH=$ORIGIN/jre/lib/server
 *  3. JNI 接口收窄为单个 call(String method, String[] args) → 返回 JSON 字符串
 *  4. 任何异常都返回 {"ok":false,"error":"..."}，绝不向 ArkTS 抛异常
 */
#include <napi/native_api.h>
#include <dlfcn.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <link.h>
#include <errno.h>
#include <cstring>
#include <stdio.h>
#include <unistd.h>
#include <fcntl.h>
#include <dirent.h>
#include <signal.h>
#include <setjmp.h>
#include <cstdarg>
#include <fstream>
#include <jni.h>
#include <string>
#include <mutex>
#include <pthread.h>
#include <sys/syscall.h>
#include <time.h>

// 纯 Go dex2jar（javajive, MIT）——用 openharmony-sig ohos_golang_go fork 编的
// c-shared 库，TLSDESC 动态 TLS，musl 可 dlopen。绕过 Zero VM 解释器。
extern "C" char *ConvertDexToJar(const char *src, const char *dst);
extern "C" void FreeString(char *p);
#include <vector>
#include <map>
#include <cstdlib>
#include <atomic>

// JVM 启动崩溃由 HotSpot 自己的信号处理器接管；此前预留的 sigsetjmp 包装从未安装，
// 且 siglongjmp 跨 JNI 不安全，已移除以免误导。
// 说明：HotSpot 使用 SIGSEGV 实现隐式空指针检查/安全点轮询，OHOS musl sigchain 会把
// 这类由 JVM 自己接管的信号先报给 DfxFaultLogger（曾见 JVM_IHashCode 栈），进程未退出
// 且随后功能正常；真正需要防的是 DestroyJavaVM 后复用旧 JNIEnv/全局引用导致的悬空访问。

namespace {

JavaVM *g_jvm = nullptr;
static std::mutex g_jvmStartMutex;  // 串行化 JreStart，避免并发重复 JNI_CreateJavaVM
// JVM 代际：Node/猫源切换会 DestroyJavaVM 后重新 JNI_CreateJavaVM。
// 常驻 libuv/FFRT worker 线程的 thread_local JNIEnv 若仍指向已销毁的旧 VM，
// 一旦复用就会在 libjvm.so 内访问已释放句柄（典型栈：JVM_IHashCode → SIGSEGV）。
static std::atomic<uint64_t> g_jvmGen{0};
// 【P0-1】在途 JNI 异步调用计数：DestroyJavaVM 前必须为 0，
// 否则销毁会与正在 CallStaticObjectMethod 的 JNI 帧竞态（use-after-free → SIGSEGV）。
static std::atomic<int> g_inFlightJniOps{0};
JNIEnv *g_bootEnv = nullptr;
jclass g_runnerClass = nullptr;  // 主线程 FindClass 的全局引用（worker 线程 FindClass 可能失败）
std::string g_jreHome;
std::string g_jreDataHome;
std::string g_classPath;
std::string g_filesDir;
// JNIEnv 是线程绑定的：不能把启动线程的 env 保存给其他线程用。
// 每个线程按需 GetEnv/AttachCurrentThread 并线程局部缓存，且必须与当前 JVM 代际一致。
struct JniEnvHolder {
    JNIEnv *env = nullptr;
    JavaVM *owner = nullptr;
    uint64_t gen = 0;
    ~JniEnvHolder() {
        // 只对仍存活且与当前代际一致的 VM 做 Detach；旧 VM 已销毁时禁止调用其 DetachCurrentThread
        if (env != nullptr && owner != nullptr && g_jvm != nullptr &&
            owner == g_jvm && gen == g_jvmGen.load(std::memory_order_acquire)) {
            g_jvm->DetachCurrentThread();
        }
        env = nullptr;
        owner = nullptr;
    }
};
static thread_local JniEnvHolder t_jniEnv;
static JNIEnv *getJniEnv() {
    if (g_jvm == nullptr) return nullptr;
    const uint64_t gen = g_jvmGen.load(std::memory_order_acquire);
    JavaVM *vm = g_jvm;
    if (t_jniEnv.env != nullptr) {
        if (t_jniEnv.owner == vm && t_jniEnv.gen == gen) return t_jniEnv.env;
        // 代际不匹配：丢弃旧 VM 的悬空 JNIEnv（不 Detach 已销毁 VM），重新附着新 VM
        t_jniEnv.env = nullptr;
        t_jniEnv.owner = nullptr;
        t_jniEnv.gen = 0;
    }
    JNIEnv *env = nullptr;
    if (vm->GetEnv(reinterpret_cast<void **>(&env), JNI_VERSION_1_6) == JNI_OK) {
        t_jniEnv.env = env;
        t_jniEnv.owner = vm;
        t_jniEnv.gen = gen;
        return env;
    }
    // 必须以 daemon 线程 attach：否则 DestroyJavaVM 会等待这些常驻 worker 永挂
    if (vm->AttachCurrentThreadAsDaemon(reinterpret_cast<void **>(&env), nullptr) == JNI_OK) {
        t_jniEnv.env = env;
        t_jniEnv.owner = vm;
        t_jniEnv.gen = gen;
        return env;
    }
    return nullptr;
}
// 保持调用点写法不变：所有 g_env-> 都走线程安全的 getJniEnv()
#define g_env getJniEnv()

// 缓存 SpiderRunner 的静态方法 ID：JNI FindClass/GetStaticMethodID 每次调用都要查类表
static std::map<std::string, jmethodID> g_methodCache;
// 搜索/详情聚合会从多个 FFRT worker 线程并发进入，std::map 必须加锁。
static std::mutex g_methodCacheMutex;
static uint64_t g_methodGen = 0;
static jmethodID cachedMethod(const char *name, const char *sig) {
    const uint64_t gen = g_jvmGen.load(std::memory_order_acquire);
    std::lock_guard<std::mutex> lk(g_methodCacheMutex);
    if (g_runnerClass == nullptr) return nullptr;
    if (g_methodGen != gen) {
        g_methodCache.clear();
        g_methodGen = gen;
    }
    const std::string key = std::string(name) + "\u0000" + sig;
    auto it = g_methodCache.find(key);
    if (it != g_methodCache.end()) return it->second;
    JNIEnv *env = getJniEnv();
    if (env == nullptr) return nullptr;
    jmethodID mid = env->GetStaticMethodID(g_runnerClass, name, sig);
    if (mid != nullptr) g_methodCache[key] = mid;
    return mid;
}



// JNI_CreateJavaVM 函数指针（从 libjvm.so 动态取）
using CreateJavaVMFn = jint (*)(JavaVM **, void **, void *);

std::string jstringToStd(JNIEnv *env, jstring s) {
    if (s == nullptr) return "";
    const jsize len = env->GetStringLength(s);
    if (len <= 0) return "";
    std::vector<jchar> buf(static_cast<size_t>(len));
    env->GetStringRegion(s, 0, len, buf.data());
    std::string out;
    out.reserve(static_cast<size_t>(len) * 3);
    for (jsize i = 0; i < len; ++i) {
        unsigned int cp = buf[static_cast<size_t>(i)];
        // UTF-16 代理对合成补充字符（emoji / 生僻字）
        if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < len) {
            unsigned int lo = buf[static_cast<size_t>(i + 1)];
            if (lo >= 0xDC00 && lo <= 0xDFFF) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                ++i;
            }
        }
        // 【P2-2】孤立代理项替换为 U+FFFD，避免产出非法 UTF-8
        if (cp >= 0xD800 && cp <= 0xDFFF) cp = 0xFFFD;
        if (cp < 0x80) {
            out.push_back(static_cast<char>(cp));
        } else if (cp < 0x800) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x10000) {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else {
            out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    }
    return out;
}

jstring stdToJstring(JNIEnv *env, const std::string &s) {
    return env->NewStringUTF(s.c_str());
}

std::string escapeJson(const std::string &msg) {
    std::string out;
    out.reserve(msg.size() + 16);
    for (char c : msg) {
        if (c == '\\') out += "\\\\";
        else if (c == '"') out += "\\\"";
        else if (c == '\n') out += "\\n";
        else if (c == '\r') out += "\\r";
        else if (c == '\t') out += "\\t";
        else if (static_cast<unsigned char>(c) < 0x20) {
            char buf[8];
            snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned char>(c));
            out += buf;
        } else out += c;
    }
    return out;
}

std::string err(const std::string &msg) {
    return "{\"ok\":false,\"error\":\"" + escapeJson(msg) + "\"}";
}

/**
 * 读取并清除当前挂起的 JNI 异常，返回 Throwable.toString() 的真实消息。
 * 原来只 ExceptionDescribe() 到 stderr 后返回泛化错误串，Java 侧真实异常
 * （类名+消息）被吞掉，只剩 "call threw exception" 无从定位。
 */
std::string takeJniException(JNIEnv *env) {
    if (env == nullptr || !env->ExceptionCheck()) return "";
    jthrowable ex = env->ExceptionOccurred();
    env->ExceptionClear();
    std::string msg;
    if (ex != nullptr) {
        jclass cls = env->GetObjectClass(ex);
        if (cls != nullptr) {
            jmethodID mid = env->GetMethodID(cls, "toString", "()Ljava/lang/String;");
            if (mid != nullptr) {
                jstring s = static_cast<jstring>(env->CallObjectMethod(ex, mid));
                if (env->ExceptionCheck()) env->ExceptionClear();
                else if (s != nullptr) { msg = jstringToStd(env, s); env->DeleteLocalRef(s); }
            } else {
                env->ExceptionClear();
            }
            env->DeleteLocalRef(cls);
        }
        env->DeleteLocalRef(ex);
    }
    return msg;
}

/** 基础错误串 + JNI 异常真实消息后缀（msg 为空时保持原样） */
std::string withJniDetail(const std::string &base, JNIEnv *env) {
    std::string detail = takeJniException(env);
    if (detail.empty()) return base;
    return base + ": " + detail;
}

napi_value napiRet(napi_env env, const std::string &s) {
    napi_value out;
    napi_create_string_utf8(env, s.c_str(), NAPI_AUTO_LENGTH, &out);
    return out;
}

// 【jadx 源码关键手段】HotSpot 的 vfprintf/exit/abort 钩子。
// JVM 启动阶段 fatal error 会打印到 stderr 后立即 exit，进程来不及被读。
// 用钩子同步写进全局 buffer，崩溃后重进 App 也能通过 readVmLog 读到真实原因。
static std::string g_vmLog;
static std::string g_vmLogPath;
static std::mutex g_vmLogMutex;
static FILE *g_vmLogFp = nullptr;
static std::string g_vmLogOpenPath;
// 同步落盘一行到 jvm_vfprintf.log（钩子在 JVM fatal 后立即 _exit，必须 fflush 立即写）
static void vmLogWrite(const char *line) {
    std::lock_guard<std::mutex> lk(g_vmLogMutex);
    g_vmLog += line; g_vmLog += "\n";
    if (!g_vmLogPath.empty()) {
        // 复用常驻 FILE*（进程内可能写入很多行），不再每行 fopen/fclose
        // 磁盘日志不能无限追加：JVM 长时间运行每轮 JIT/VerifyError 都写，
        // 文件涨到上限后 trunc 重写（内存 g_vmLog 下面已有 16000 截断）。
        static const long kMaxVmLogBytes = 256 * 1024;
        if (g_vmLogFp == nullptr || g_vmLogOpenPath != g_vmLogPath) {
            if (g_vmLogFp != nullptr) { fclose(g_vmLogFp); g_vmLogFp = nullptr; }
            g_vmLogFp = fopen(g_vmLogPath.c_str(), "a+");
            g_vmLogOpenPath = g_vmLogFp != nullptr ? g_vmLogPath : "";
        }
        if (g_vmLogFp != nullptr) {
            long sz = ftell(g_vmLogFp);
            if (sz < 0 || sz > kMaxVmLogBytes) {
                // 超过上限：截断重写，保留一句轮转标记，避免反复空文件
                freopen(g_vmLogPath.c_str(), "w", g_vmLogFp);
                fputs("[jvm] log rotated (size limit)\n", g_vmLogFp);
            }
            fseek(g_vmLogFp, 0, SEEK_END);
            fputs(line, g_vmLogFp);
            fputc('\n', g_vmLogFp);
            fflush(g_vmLogFp);
        }
    }
    if (g_vmLog.size() > 16000) g_vmLog = g_vmLog.substr(g_vmLog.size() - 16000);
}
static void vmLogResetPath(const std::string &path) {
    std::lock_guard<std::mutex> lk(g_vmLogMutex);
    if (g_vmLogFp != nullptr) { fclose(g_vmLogFp); g_vmLogFp = nullptr; }
    g_vmLogOpenPath.clear();
    g_vmLogPath = path;
    if (!path.empty()) {
        FILE *f = fopen(path.c_str(), "w");
        if (f != nullptr) fclose(f);
    }
}
static int vmLogAppend(const char *fmt, va_list args) {
    char buf[2048];
    int n = vsnprintf(buf, sizeof(buf), fmt, args);
    if (n <= 0) return n;
    size_t len = strlen(buf);
    while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) buf[--len] = '\0';
    if (len > 0) {
        std::string line = std::string("[jvm] ") + buf;
        vmLogWrite(line.c_str());
    }
    return n;
}
static jint JNICALL VmVfprintf(FILE *, const char *fmt, va_list args) {
    return vmLogAppend(fmt, args);
}
// ===== 启动期 JVM fatal 可恢复守卫 =====
// 不支持 JIT 的设备上 JNI_CreateJavaVM 会 fatal（HotSpot 调 exit/abort 钩子或直接致命信号），
// 原实现 _exit() 会整个 App 闪退。启动期用 sigsetjmp 兜住：钩子/致命信号只跳出本次启动并
// 返回错误，由上层回落解释模式，绝不杀进程。
static sigjmp_buf g_createJmp;
static volatile sig_atomic_t g_inCreate = 0;
static volatile sig_atomic_t g_createSig = 0;
static pid_t g_createTid = 0;
static char g_createFail[192] = {0};
static const int kGuardSigs[5] = {SIGSEGV, SIGILL, SIGBUS, SIGABRT, SIGFPE};
// 用实时信号把「非启动线程 fatal」/「create 超时」转发给启动线程，
// 由启动线程统一 siglongjmp 回收（跨线程 longjmp 是未定义行为）
static const int kForwardSig = SIGRTMIN + 2;
static const int kCreateTimeoutSec = 30;
static struct sigaction g_oldSigAct[5];
static struct sigaction g_oldForwardAct;
static bool g_sigGuardInstalled = false;
static unsigned char g_altStackBuf[65536];
static volatile sig_atomic_t g_watchdogActive = 0;
static pthread_t g_watchdogTid;

static pid_t currentTid() {
    return static_cast<pid_t>(syscall(SYS_gettid));
}

// 非启动线程发生 fatal / create 超时：把原因写进 g_createFail，再给启动线程发信号，
// 让启动线程在 sigsetjmp 处统一回收；当前线程挂起，绝不 _exit 杀掉整个 App。
static void forwardFatalToBootThread(const char *reason) {
    snprintf(g_createFail, sizeof(g_createFail), "%s", reason);
    g_createSig = 99;
    pthread_kill(g_createTid, kForwardSig);
    while (g_inCreate) { pause(); }
    pthread_exit(nullptr);
}

/** 启动看门狗：JNI_CreateJavaVM 卡住 30s 时唤醒启动线程返回错误，避免弹窗永久等待 */
static void *jvmCreateWatchdog(void *) {
    struct timespec ts{};
    ts.tv_sec = 0;
    ts.tv_nsec = 200 * 1000 * 1000; // 200ms
    for (int i = 0; i < kCreateTimeoutSec * 5 && g_watchdogActive; i++) {
        if (!g_inCreate) return nullptr;
        nanosleep(&ts, nullptr);
    }
    if (g_watchdogActive && g_inCreate) {
        snprintf(g_createFail, sizeof(g_createFail), "JNI_CreateJavaVM timeout after %ds", kCreateTimeoutSec);
        g_createSig = 98;
        pthread_kill(g_createTid, kForwardSig);
    }
    return nullptr;
}

static void jvmCreateSigHandler(int sig, siginfo_t *info, void *uctx) {
    (void) info; (void) uctx;
    if (sig == kForwardSig) {
        // 启动线程收到转发信号：统一 longjmp 回收；非启动线程忽略
        if (g_inCreate && currentTid() == g_createTid) siglongjmp(g_createJmp, 1);
        return;
    }
    if (g_inCreate && currentTid() == g_createTid) {
        g_createSig = sig;
        snprintf(g_createFail, sizeof(g_createFail), "fatal signal %d during JVM create", sig);
        siglongjmp(g_createJmp, 1);
    }
    if (g_inCreate) {
        // JVM 内部线程崩溃：转发给启动线程，不在这里 _exit
        forwardFatalToBootThread("fatal signal on non-boot thread during JVM create");
    }
    // 非启动期崩溃：还原默认处理并重新抛出，保持系统原生行为
    struct sigaction sa{};
    sa.sa_handler = SIG_DFL;
    sigemptyset(&sa.sa_mask);
    sigaction(sig, &sa, nullptr);
    raise(sig);
}

static void installCreateGuards() {
    if (!g_sigGuardInstalled) {
        stack_t ss{};
        ss.ss_sp = g_altStackBuf;
        ss.ss_size = sizeof(g_altStackBuf);
        ss.ss_flags = 0;
        sigaltstack(&ss, nullptr);
        struct sigaction sa{};
        sa.sa_sigaction = jvmCreateSigHandler;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
        for (int i = 0; i < 5; i++) {
            sigaction(kGuardSigs[i], &sa, &g_oldSigAct[i]);
        }
        sigaction(kForwardSig, &sa, &g_oldForwardAct);
        g_sigGuardInstalled = true;
    }
    g_createSig = 0;
    g_createFail[0] = '\0';
    g_createTid = currentTid();
    g_inCreate = 1;
    g_watchdogActive = 1;
    if (pthread_create(&g_watchdogTid, nullptr, jvmCreateWatchdog, nullptr) == 0) {
        pthread_detach(g_watchdogTid);
    }
}

static void uninstallCreateGuards(bool restoreOld) {
    g_inCreate = 0;
    g_watchdogActive = 0;
    if (restoreOld && g_sigGuardInstalled) {
        for (int i = 0; i < 5; i++) {
            sigaction(kGuardSigs[i], &g_oldSigAct[i], nullptr);
        }
        sigaction(kForwardSig, &g_oldForwardAct, nullptr);
        g_sigGuardInstalled = false;
    }
}

// jadx 源码：exit/abort 钩子必须记录；启动期改为 siglongjmp 回收，运行期仍 _exit。
static void JNICALL VmExit(jint code) {
    char b[64]; snprintf(b, sizeof(b), "[jvm] exit(%d)", code);
    vmLogWrite(b);
    if (g_inCreate) {
        if (currentTid() == g_createTid) {
            snprintf(g_createFail, sizeof(g_createFail), "JVM exit hook code=%d", static_cast<int>(code));
            siglongjmp(g_createJmp, 1);
        }
        forwardFatalToBootThread("JVM exit hook on non-boot thread");
    }
    _exit(code == 0 ? 1 : code);
}
static void JNICALL VmAbort() {
    vmLogWrite("[jvm] abort()");
    if (g_inCreate) {
        if (currentTid() == g_createTid) {
            snprintf(g_createFail, sizeof(g_createFail), "JVM abort hook");
            siglongjmp(g_createJmp, 1);
        }
        forwardFatalToBootThread("JVM abort hook on non-boot thread");
    }
    _exit(134);
}

/**
 * jreStart(jreSoHome, jreDataHome, classPath, bundleCodeDir, useInterpreter, filesDir)
 * useInterpreter: 1=加 -Xint 纯解释，0=默认 JIT
 * filesDir: 可写目录，用于 JVM hs_err 崩溃日志
 */
napi_value JreStart(napi_env env, napi_callback_info info) {
    size_t argc = 7;
    napi_value args[7];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 4) return napiRet(env, err("jreStart needs 4-5 args"));
    // 串行化整个启动流程：判空与 JNI_CreateJavaVM 之间无其他线程能插入
    std::lock_guard<std::mutex> lk(g_jvmStartMutex);

    // 取字符串参数
    auto getStr = [&](napi_value v) -> std::string {
        size_t len = 0;
        napi_get_value_string_utf8(env, v, nullptr, 0, &len);
        std::string s(len, '\0');
        napi_get_value_string_utf8(env, v, &s[0], len + 1, &len);
        return s;
    };
    g_jreHome = getStr(args[0]);
    g_jreDataHome = getStr(args[1]);
    g_classPath = getStr(args[2]);
    std::string bundleCodeDir = getStr(args[3]);
    int useInterpreter = 0;
    if (argc >= 5) napi_get_value_int32(env, args[4], &useInterpreter);
    if (argc >= 6) g_filesDir = getStr(args[5]);

    std::string ret;
    if (g_jvm != nullptr) {
        ret = "{\"ok\":true,\"msg\":\"JVM already started\"}";
    } else {
        // libjvm_napi.so 已直接链接 libjvm.so（见 CMakeLists），JVM 及依赖随本 so 加载，
        // DT_NEEDED:libjvm.so 按 SONAME 解析（修 musl shortname 坑）。
        // 这里只需 dlsym 从全局符号表取 JNI_CreateJavaVM。
        // 【jadx 方式】libjvm.so 在 <javaHome>/lib/server/（libjvm_napi.so 同级的 jre/ 子目录）。
        // libjvm_napi.so 已 -L/-ljvm 链接它（SONAME=libjvm.so）+ RPATH=$ORIGIN/jre/lib/server，
        // HotSpot 从自身 .so 路径向上两级推导 java.home → 正好是 <jre>。
        std::string bc = bundleCodeDir;
        std::string parent = bc.substr(0, bc.find_last_of('/'));
        std::vector<std::string> candidates = {
            bc + "/libs/arm64-v8a/jre/lib/server", parent + "/libs/arm64-v8a/jre/lib/server",
            bc + "/libs/arm64/jre/lib/server",     parent + "/libs/arm64/jre/lib/server",  // 真机 abi 规范化为 arm64
            bc + "/libs/arm64-v8a", bc + "/libs/arm64",  // 兼容旧布局
            parent + "/libs/arm64-v8a", parent + "/libs/arm64",
        };
        std::string libDir;  // libjvm.so 所在目录
        for (const std::string &cand : candidates) {
            struct stat st;
            if (stat((cand + "/libjvm.so").c_str(), &st) == 0) { libDir = cand; break; }
        }
        std::string tried;
        for (const std::string &c : candidates) tried += c + " ";
        if (libDir.empty()) return napiRet(env, err("libjvm.so not found in: " + tried));
        // jre/lib 目录（预加载 JNI 依赖用）：libDir 的上一级就是 jre
        std::string jreLibDir = libDir;
        size_t pos = jreLibDir.rfind("/lib/server");
        if (pos != std::string::npos) jreLibDir = jreLibDir.substr(0, pos) + "/lib";

        // 【jadx 方式】预加载 jre/lib 下所有 JNI 依赖 .so（RTLD_GLOBAL）。
        // libjvm.so 内部按裸名 dlopen libjimage/libjava/libnio...，musl 下必须先把它们
        // 以绝对路径加载并注册 SONAME，否则 libjimage.so=NOT_LOADED，JVM 崩在 JNI_CreateJavaVM。
        DIR *dirp = opendir(jreLibDir.c_str());
        int preloaded = 0;
        std::string preloadFail;
        if (dirp != nullptr) {
            struct dirent *de;
            while ((de = readdir(dirp)) != nullptr) {
                std::string n = de->d_name;
                if (n.size() < 4 || n.substr(n.size() - 3) != ".so") continue;
                if (n == "libjvm.so") continue;  // libjvm 在 server/ 子目录，这里跳过
                std::string full = jreLibDir + "/" + n;
                void *h = dlopen(full.c_str(), RTLD_NOW | RTLD_GLOBAL);
                if (h != nullptr) preloaded++;
                else preloadFail += n + ":" + dlerror() + " | ";
            }
            closedir(dirp);
        }
        // libjvm_napi.so 已 NEEDED libjvm.so（链接成功），但 JNI_CreateJavaVM 是
        // SUNWprivate_1.1 私有版本符号，RTLD_DEFAULT 的 dlsym 搜不到。
        // 用 dlopen(libjvm.so) 拿句柄再 dlvsym 取私有版本符号。
        void *handle = dlopen("libjvm.so", RTLD_NOW | RTLD_GLOBAL);
        CreateJavaVMFn create = nullptr;
        if (handle != nullptr) {
            create = reinterpret_cast<CreateJavaVMFn>(
                dlvsym(handle, "JNI_CreateJavaVM", "SUNWprivate_1.1"));
            if (create == nullptr) {
                create = reinterpret_cast<CreateJavaVMFn>(dlsym(handle, "JNI_CreateJavaVM"));
            }
        }
        if (create == nullptr) {
            ret = err(std::string("dlvsym JNI_CreateJavaVM failed: ") +
                (handle == nullptr ? dlerror() : "symbol not found"));
        } else {
                // 【jadx 关键】java.home 从 libjvm.so 实际加载路径用 dladdr 反推，
                // 与 HotSpot 自身推导一致（<home>/lib/server/libjvm.so 向上两级）。
                // 真机 abi 目录会规范化为 libs/arm64，不能用字符串猜。
                std::string jreHomeActual;
                {
                    Dl_info li{};
                    if (dladdr(reinterpret_cast<void *>(create), &li) != 0 && li.dli_fname != nullptr) {
                        std::string p = li.dli_fname;   // .../jre/lib/server/libjvm.so
                        size_t s = p.rfind("/lib/server/");
                        if (s != std::string::npos) jreHomeActual = p.substr(0, s);
                    }
                    if (jreHomeActual.empty()) jreHomeActual = libDir;  // 兜底
                }
                // java.home 指向裁剪 JRE（有 modules/conf），libjvm.so 从 jre/lib/server dlopen
                std::string homeOpt = "-Djava.home=" + jreHomeActual;
                std::string cpOpt = "-Djava.class.path=" + g_classPath;
                // 【jadx 经验·平台约定】/tmp 只读，user.home 默认 "?"；显式指定可写目录
                std::string tmpDir = g_filesDir.empty() ? "/data/storage/el1/base/cache" : g_filesDir;
                std::string tmpOpt = "-Djava.io.tmpdir=" + tmpDir;
                std::string userHomeOpt = "-Duser.home=" + tmpDir;
                // 【jadx 对齐】java.library.path 让 JNI 库（libjimage/libjava…）按路径解析；
                // headless 避免 AWT 在无显示服务的鸿蒙上初始化失败。
                std::string libPathOpt = "-Djava.library.path=" + jreHomeActual + "/lib";
                std::string headlessOpt = "-Djava.awt.headless=true";
                // Amns 系 native so 必须放在 HAP 的 libs/arm64-v8a（default namespace 可 dlopen），
                // 把目录传给 Java，System.load 遇到 .aowu* 时改从这里的 libawdm-v8.so 加载。
                // 直接复用已成功 dlopen libjvm.so 的目录反推 nativeLibraryDir：
                // libDir = <hap>/libs/arm64-v8a/jre/lib/server
                std::string nativeLibDir = libDir;
                size_t pj = nativeLibDir.rfind("/jre/lib/server");
                if (pj != std::string::npos) nativeLibDir = nativeLibDir.substr(0, pj);
                else {
                    pj = nativeLibDir.rfind("/lib/server");
                    if (pj != std::string::npos) nativeLibDir = nativeLibDir.substr(0, pj);
                }
                struct stat stNative;
                if (stat((nativeLibDir + "/libawdm-v8.so").c_str(), &stNative) != 0) {
                    std::string bcParent = bc.substr(0, bc.find_last_of('/'));
                    std::vector<std::string> nlCandidates = {
                        bc + "/libs/arm64-v8a", bcParent + "/libs/arm64-v8a",
                        bc + "/libs/arm64", bcParent + "/libs/arm64"
                    };
                    for (const std::string &c : nlCandidates) {
                        if (stat((c + "/libawdm-v8.so").c_str(), &stNative) == 0) { nativeLibDir = c; break; }
                    }
                }
                std::string nativeLibOpt = "-Dtvbox.nativeLibDir=" + nativeLibDir;
                // JVM option 精简：只留必要项，减少 JNI_ERR 诱因
                std::string xint = useInterpreter ? "-Xint" : "-Xshare:off";
                // 【关键】lmw-classes.jar 里大量 spider 是 DEX 转 class（加固/脱壳），
                // 字节码不规范，标准 JVM 验证器报 VerifyError/ClassFormatError。
                // -Xverify:none 关闭验证，实测 Douban/App99/Bili 从崩变成正常出数据。
                std::string noVerify = "-Xverify:none";
                // JVM options + jadx 的 vfprintf/exit/abort 钩子（拿 fatal error 真实原因）
                std::vector<JavaVMOption> vmOpts;
                auto addOpt = [&](std::string &s) {
                    JavaVMOption o{}; o.optionString = const_cast<char *>(s.c_str());
                    o.extraInfo = nullptr; vmOpts.push_back(o);
                };
                addOpt(homeOpt); addOpt(cpOpt); addOpt(tmpOpt); addOpt(userHomeOpt);
                addOpt(libPathOpt); addOpt(headlessOpt); addOpt(nativeLibOpt);
                addOpt(xint); addOpt(noVerify);
                // 【jadx 对齐】resfile/jvm-options.txt：每行一个 JVM option，
                // 空行/# 注释跳过。免重编译即可在真机试 -Xint、-XX:+PrintFlagsFinal 等。
                std::vector<std::string> extraOpts;
                {
                    // 【修复】HarmonyOS 沙箱不支持 ".." 路径穿越（实测
                    // <resfile>/jre/../jvm-options.txt 的 accessSync/ifstream 均失败），
                    // 必须直接用 <resfile>/jvm-options.txt。g_jreDataHome 是 <resfile>/jre，
                    // 这里显式去掉尾部 "/jre"，避免依赖 ".."。
                    std::string optDir = g_jreDataHome;
                    if (optDir.size() >= 4 && optDir.substr(optDir.size() - 4) == "/jre") {
                        optDir = optDir.substr(0, optDir.size() - 4);
                    }
                    std::string optFile = optDir + "/jvm-options.txt";
                    std::ifstream in(optFile.c_str());
                    std::string line;
                    while (std::getline(in, line)) {
                        while (!line.empty() && (line.back() == '\r' || line.back() == ' ' || line.back() == '\t'))
                            line.pop_back();
                        size_t p = line.find_first_not_of(" \t");
                        if (p == std::string::npos || line[p] == '#') continue;
                        extraOpts.push_back(line.substr(p));
                    }
                    for (auto &o : extraOpts) addOpt(o);
                }
                JavaVMOption hook1{}; hook1.optionString = const_cast<char *>("vfprintf");
                hook1.extraInfo = reinterpret_cast<void *>(&VmVfprintf); vmOpts.push_back(hook1);
                JavaVMOption hook2{}; hook2.optionString = const_cast<char *>("exit");
                hook2.extraInfo = reinterpret_cast<void *>(&VmExit); vmOpts.push_back(hook2);
                JavaVMOption hook3{}; hook3.optionString = const_cast<char *>("abort");
                hook3.extraInfo = reinterpret_cast<void *>(&VmAbort); vmOpts.push_back(hook3);
                JavaVMInitArgs vmArgs{};
                vmArgs.version = JNI_VERSION_1_8;
                vmArgs.nOptions = static_cast<jint>(vmOpts.size());
                vmArgs.options = vmOpts.data();
                vmArgs.ignoreUnrecognized = JNI_FALSE;  // jadx 用 FALSE，不吞错误
                g_vmLog.clear();
                if (!extraOpts.empty()) vmLogWrite(("[jvm] jvm-options.txt: " + std::to_string(extraOpts.size()) + " opts").c_str());
                vmLogResetPath(tmpDir + "/jvm_vfprintf.log");  // 关闭旧 fd 并清空上次
                // jadx经验：JVM stderr 也重定向到文件（双保险）
                std::string logPath = tmpDir + "/jvm_boot.log";
                int savedOut = dup(1), savedErr = dup(2);
                int logFd = open(logPath.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0666);
                if (logFd >= 0) { dup2(logFd, 1); dup2(logFd, 2); }
                // 启动期守卫：JVM fatal(exit/abort 钩子或致命信号)只跳出本次启动，不杀进程
                installCreateGuards();
                g_jvm = nullptr;
                g_bootEnv = nullptr;
                jint rc = JNI_ERR;
                if (sigsetjmp(g_createJmp, 1) == 0) {
                    rc = create(&g_jvm, reinterpret_cast<void **>(&g_bootEnv), &vmArgs);
                } else {
                    vmLogWrite((std::string("[jvm] create aborted, recovered: ") + g_createFail).c_str());
                    rc = JNI_ERR;
                }
                bool createFatal = (g_createSig != 0) || (g_createFail[0] != '\0');
                bool createOk = (rc == JNI_OK && g_jvm != nullptr && g_bootEnv != nullptr && !createFatal);
                // 成功则由 HotSpot 自己的信号处理器接管；失败才还原旧的
                uninstallCreateGuards(!createOk);
                // 恢复 fd（崩溃时不会执行这里，但日志已写进文件）
                fflush(nullptr);
                if (logFd >= 0) { dup2(savedOut, 1); dup2(savedErr, 2); close(logFd); }
                close(savedOut); close(savedErr);
                // 【jadx 对齐诊断】HotSpot 从 libjvm.so 自身路径向上两级推导 java.home。
                // 若实际加载路径不是 <jre>/lib/server/libjvm.so，modules 就找不到 → 记进日志。
                {
                    Dl_info vi{};
                    if (dladdr(reinterpret_cast<void *>(create), &vi) != 0 && vi.dli_fname != nullptr) {
                        vmLogWrite(("[diag] libjvm loaded from: " + std::string(vi.dli_fname)).c_str());
                    } else {
                        vmLogWrite("[diag] dladdr(create) failed");
                    }
                    vmLogWrite(("[diag] -Djava.home=" + jreHomeActual).c_str());
                }
                if (rc != JNI_OK || g_env == nullptr || createFatal) {
                    std::string fatalDetail;
                    if (createFatal) {
                        fatalDetail = " fatal=" + std::string(g_createFail[0] != '\0' ? g_createFail : "unknown");
                        if (g_createSig != 0) fatalDetail += " sig=" + std::to_string(static_cast<int>(g_createSig));
                    }
                    ret = err("JNI_CreateJavaVM failed rc=" + std::to_string(rc) + fatalDetail);
                    g_jvm = nullptr;
                    g_bootEnv = nullptr;
                } else {
                    // worker 线程 FindClass() 可能找不到主 classpath 里的 SpiderRunner：
                    // 在启动线程先取一次并保存全局引用，异步调用统一复用。
                    jclass localRunner = g_env->FindClass("SpiderRunner");
                    if (localRunner != nullptr) {
                        {
                            std::lock_guard<std::mutex> lk(g_methodCacheMutex);
                            g_runnerClass = static_cast<jclass>(g_env->NewGlobalRef(localRunner));
                            g_methodCache.clear();
                        }
                        g_env->DeleteLocalRef(localRunner);
                    }
                    g_jvmGen.fetch_add(1, std::memory_order_release);
                    ret = "{\"ok\":true,\"msg\":\"JVM started\",\"preloadedSo\":" +
                          std::to_string(preloaded) + ",\"preloadFail\":\"" + preloadFail + "\"}";
                }
            }
        }
    napi_value out;
    napi_create_string_utf8(env, ret.c_str(), NAPI_AUTO_LENGTH, &out);
    return out;
}

/**
 * call(spiderClass, method, ext, arg1, arg2) —— 通过反射调用 SpiderRunner。
 * 返回 SpiderRunner 输出的 JSON 字符串（原始 JSON，不含 ok 包装）。
 */
napi_value Call(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    auto getStr = [&](napi_value v) -> std::string {
        size_t len = 0;
        napi_get_value_string_utf8(env, v, nullptr, 0, &len);
        std::string s(len, '\0');
        napi_get_value_string_utf8(env, v, &s[0], len + 1, &len);
        return s;
    };
    std::string spiderClass = argc > 0 ? getStr(args[0]) : "com.github.catvod.spider.HJZhenCai";
    std::string method = argc > 1 ? getStr(args[1]) : "home";
    std::string ext = argc > 2 ? getStr(args[2]) : "";
    std::string arg1 = argc > 3 ? getStr(args[3]) : "";
    std::string arg2 = argc > 4 ? getStr(args[4]) : "";

    std::string ret;
    if (g_jvm == nullptr || g_env == nullptr) {
        ret = err("JVM not started, call jreStart first");
    } else {
        // 找 SpiderRunner.call(String,String,String,String,String) —— 见 Java 侧新增的静态方法
        jclass runner = g_env->FindClass("SpiderRunner");
        if (runner == nullptr) {
            g_env->ExceptionClear();
            ret = err("FindClass SpiderRunner failed");
        } else {
            jmethodID mid = cachedMethod("call", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
            if (mid == nullptr) {
                g_env->ExceptionClear();
                ret = err("GetStaticMethodID call failed");
            } else {
                jstring jSpider = stdToJstring(g_env, spiderClass);
                jstring jMethod = stdToJstring(g_env, method);
                jstring jExt = stdToJstring(g_env, ext);
                jstring jA1 = stdToJstring(g_env, arg1);
                jstring jA2 = stdToJstring(g_env, arg2);
                jstring result = static_cast<jstring>(g_env->CallStaticObjectMethod(
                    runner, mid, jSpider, jMethod, jExt, jA1, jA2));
                if (g_env->ExceptionCheck()) {
                    ret = err(withJniDetail("SpiderRunner.call threw exception", g_env));
                } else {
                    ret = jstringToStd(g_env, result);
                }
                g_env->DeleteLocalRef(jSpider);
                g_env->DeleteLocalRef(jMethod);
                g_env->DeleteLocalRef(jExt);
                g_env->DeleteLocalRef(jA1);
                g_env->DeleteLocalRef(jA2);
                if (result != nullptr) g_env->DeleteLocalRef(result);
            }
            g_env->DeleteLocalRef(runner);
        }
    }
    napi_value out;
    napi_create_string_utf8(env, ret.c_str(), NAPI_AUTO_LENGTH, &out);
    return out;
}

/** 共用：取 napi 字符串数组 */
static std::string napiGetStr(napi_env env, napi_value v) {
    size_t len = 0;
    napi_get_value_string_utf8(env, v, nullptr, 0, &len);
    std::string s(len, '\0');
    napi_get_value_string_utf8(env, v, &s[0], len + 1, &len);
    return s;
}

/**
 * convert(dexPath, outJarPath) —— 用内置 dex2jar 把站点 jar 解出的 classes.dex 转成 class jar。
 * 返回 {"ok":true,"ms":N} 或 {"ok":false,"error":"..."}。
 */
napi_value Convert(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string dexPath = argc > 0 ? napiGetStr(env, args[0]) : "";
    std::string outJar = argc > 1 ? napiGetStr(env, args[1]) : "";
    std::string ret;
    if (g_jvm == nullptr || g_env == nullptr) {
        ret = err("JVM not started, call jreStart first");
    } else {
        jclass runner = g_env->FindClass("SpiderRunner");
        if (runner == nullptr) {
            g_env->ExceptionClear();
            ret = err("FindClass SpiderRunner failed");
        } else {
            jmethodID mid = cachedMethod("convert", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
            if (mid == nullptr) {
                g_env->ExceptionClear();
                ret = err("GetStaticMethodID convert failed");
            } else {
                jstring jDex = stdToJstring(g_env, dexPath);
                jstring jOut = stdToJstring(g_env, outJar);
                jstring result = static_cast<jstring>(g_env->CallStaticObjectMethod(runner, mid, jDex, jOut));
                if (g_env->ExceptionCheck()) {
                    ret = err(withJniDetail("SpiderRunner.convert threw exception", g_env));
                } else {
                    ret = jstringToStd(g_env, result);
                }
                g_env->DeleteLocalRef(jDex);
                g_env->DeleteLocalRef(jOut);
                if (result != nullptr) g_env->DeleteLocalRef(result);
            }
            g_env->DeleteLocalRef(runner);
        }
    }
    return napiRet(env, ret);
}

/**
 * callJar(jarPath, spiderClass, method, ext, arg1, arg2) —— 用 child-first URLClassLoader
 * 加载站点自带 jar（dex2jar 转换产物）里的 spider 类并调用（TVBox DexClassLoader 的 JVM 等价物）。
 */
napi_value CallJar(napi_env env, napi_callback_info info) {
    size_t argc = 6;
    napi_value args[6];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string jarPath = argc > 0 ? napiGetStr(env, args[0]) : "";
    std::string spiderClass = argc > 1 ? napiGetStr(env, args[1]) : "";
    std::string method = argc > 2 ? napiGetStr(env, args[2]) : "home";
    std::string ext = argc > 3 ? napiGetStr(env, args[3]) : "";
    std::string arg1 = argc > 4 ? napiGetStr(env, args[4]) : "";
    std::string arg2 = argc > 5 ? napiGetStr(env, args[5]) : "";
    std::string ret;
    if (g_jvm == nullptr || g_env == nullptr) {
        ret = err("JVM not started, call jreStart first");
    } else {
        jclass runner = g_env->FindClass("SpiderRunner");
        if (runner == nullptr) {
            g_env->ExceptionClear();
            ret = err("FindClass SpiderRunner failed");
        } else {
            jmethodID mid = cachedMethod("callJar", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
            if (mid == nullptr) {
                g_env->ExceptionClear();
                ret = err("GetStaticMethodID callJar failed");
            } else {
                jstring jJar = stdToJstring(g_env, jarPath);
                jstring jSpider = stdToJstring(g_env, spiderClass);
                jstring jMethod = stdToJstring(g_env, method);
                jstring jExt = stdToJstring(g_env, ext);
                jstring jA1 = stdToJstring(g_env, arg1);
                jstring jA2 = stdToJstring(g_env, arg2);
                jstring result = static_cast<jstring>(g_env->CallStaticObjectMethod(
                    runner, mid, jJar, jSpider, jMethod, jExt, jA1, jA2));
                if (g_env->ExceptionCheck()) {
                    ret = err(withJniDetail("SpiderRunner.callJar threw exception", g_env));
                } else {
                    ret = jstringToStd(g_env, result);
                }
                g_env->DeleteLocalRef(jJar);
                g_env->DeleteLocalRef(jSpider);
                g_env->DeleteLocalRef(jMethod);
                g_env->DeleteLocalRef(jExt);
                g_env->DeleteLocalRef(jA1);
                g_env->DeleteLocalRef(jA2);
                if (result != nullptr) g_env->DeleteLocalRef(result);
            }
            g_env->DeleteLocalRef(runner);
        }
    }
    return napiRet(env, ret);
}

/**
 * guardWarmup(jarPath, waitMs) —— guard payload 的配置中心远程配置预热。
 * 对应 SpiderRunner.guardWarmup(String, long)：后台跑 merge.c0.f.x()，最多等 waitMs 让 b0.f.y 就绪。
 */
napi_value GuardWarmup(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string jarPath = argc > 0 ? napiGetStr(env, args[0]) : "";
    int64_t waitMs = 10000;
    if (argc > 1) {
        napi_get_value_int64(env, args[1], &waitMs);
    }
    std::string ret;
    if (g_jvm == nullptr || g_env == nullptr) {
        ret = err("JVM not started, call jreStart first");
    } else {
        jclass runner = g_env->FindClass("SpiderRunner");
        if (runner == nullptr) {
            g_env->ExceptionClear();
            ret = err("FindClass SpiderRunner failed");
        } else {
            jmethodID mid = cachedMethod("guardWarmup", "(Ljava/lang/String;J)Ljava/lang/String;");
            if (mid == nullptr) {
                g_env->ExceptionClear();
                ret = err("GetStaticMethodID guardWarmup failed");
            } else {
                jstring jJar = stdToJstring(g_env, jarPath);
                jstring result = static_cast<jstring>(g_env->CallStaticObjectMethod(runner, mid, jJar, (jlong) waitMs));
                if (g_env->ExceptionCheck()) {
                    ret = err(withJniDetail("SpiderRunner.guardWarmup threw exception", g_env));
                } else {
                    ret = result != nullptr ? jstringToStd(g_env, result) : "null";
                }
                g_env->DeleteLocalRef(jJar);
                if (result != nullptr) g_env->DeleteLocalRef(result);
            }
            g_env->DeleteLocalRef(runner);
        }
    }
    return napiRet(env, ret);
}

// ===== 异步 NAPI：callAsync / callJarAsync / convertAsync =====
// 同步 NAPI 会阻塞 JS 主线程（dex2jar 转换数十秒 + 每个 spider 的网络调用），
// 鸿蒙会把长时间无响应的应用杀掉（现场只有 jvm_boot.log，无 fatal 日志）。
// 用 napi_create_async_work 把 JNI 调用放到 worker 线程，ArkTS 侧 await Promise。
struct JvmAsyncJob {
    int kind;  // 0=call 1=callJar 2=convert 3=guardWarmup 4=callProxy 5=setPanCredentials 6=getPanCredentials
    std::string args[7];
    std::string result;
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
};

static std::string jvmAsyncInvoke(JNIEnv *je, int kind, const std::string *args) {
    bool localClass = false;
    jclass runner = g_runnerClass;
    if (runner == nullptr) {
        runner = je->FindClass("SpiderRunner");
        localClass = true;
    }
    if (runner == nullptr) { je->ExceptionClear(); return err("FindClass SpiderRunner failed"); }
    std::string out;
    if (kind == 0) {
        // 第 6 个参数（extend JSON）非空时走带 arg3 的重载，否则保持旧签名
        const bool withExt = args[5].length() > 0;
        const char *sig = withExt
            ? "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;"
            : "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;";
        // 【性能】走线程安全的 methodID 缓存：搜索/详情聚合会并发进入，避免每次查方法表。
        // g_runnerClass 为空时（极少数兜底路径）才退回运行时查找。
        jmethodID mid = (g_runnerClass != nullptr && !localClass)
            ? cachedMethod("call", sig)
            : je->GetStaticMethodID(runner, "call", sig);
        if (mid == nullptr) { je->ExceptionClear(); if (localClass) je->DeleteLocalRef(runner); return err("GetStaticMethodID call failed"); }
        jstring a0 = stdToJstring(je, args[0]); jstring a1 = stdToJstring(je, args[1]);
        jstring a2 = stdToJstring(je, args[2]); jstring a3 = stdToJstring(je, args[3]);
        jstring a4 = stdToJstring(je, args[4]); jstring a5 = withExt ? stdToJstring(je, args[5]) : nullptr;
        jstring res = withExt
            ? static_cast<jstring>(je->CallStaticObjectMethod(runner, mid, a0, a1, a2, a3, a4, a5))
            : static_cast<jstring>(je->CallStaticObjectMethod(runner, mid, a0, a1, a2, a3, a4));
        if (je->ExceptionCheck()) { out = err(withJniDetail("SpiderRunner.call threw exception", je)); }
        else { out = jstringToStd(je, res); }
        je->DeleteLocalRef(a0); je->DeleteLocalRef(a1); je->DeleteLocalRef(a2);
        je->DeleteLocalRef(a3); je->DeleteLocalRef(a4);
        if (a5 != nullptr) je->DeleteLocalRef(a5);
        if (res != nullptr) je->DeleteLocalRef(res);
    } else if (kind == 1) {
        const bool withExt = args[6].length() > 0;
        const char *sig = withExt
            ? "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;"
            : "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;";
        // 【性能】同 call 分支：复用缓存的 methodID，避免并发调用重复查方法表。
        jmethodID mid = (g_runnerClass != nullptr && !localClass)
            ? cachedMethod("callJar", sig)
            : je->GetStaticMethodID(runner, "callJar", sig);
        if (mid == nullptr) { je->ExceptionClear(); if (localClass) je->DeleteLocalRef(runner); return err("GetStaticMethodID callJar failed"); }
        jstring a0 = stdToJstring(je, args[0]); jstring a1 = stdToJstring(je, args[1]);
        jstring a2 = stdToJstring(je, args[2]); jstring a3 = stdToJstring(je, args[3]);
        jstring a4 = stdToJstring(je, args[4]); jstring a5 = stdToJstring(je, args[5]);
        jstring a6 = withExt ? stdToJstring(je, args[6]) : nullptr;
        jstring res = withExt
            ? static_cast<jstring>(je->CallStaticObjectMethod(runner, mid, a0, a1, a2, a3, a4, a5, a6))
            : static_cast<jstring>(je->CallStaticObjectMethod(runner, mid, a0, a1, a2, a3, a4, a5));
        if (je->ExceptionCheck()) { out = err(withJniDetail("SpiderRunner.callJar threw exception", je)); }
        else { out = jstringToStd(je, res); }
        je->DeleteLocalRef(a0); je->DeleteLocalRef(a1); je->DeleteLocalRef(a2);
        je->DeleteLocalRef(a3); je->DeleteLocalRef(a4); je->DeleteLocalRef(a5);
        if (a6 != nullptr) je->DeleteLocalRef(a6);
        if (res != nullptr) je->DeleteLocalRef(res);
    } else if (kind == 3) {
        // guardWarmup(jarPath, waitMs)：从 native 线程执行，避免主线程最长等 15s
        jmethodID mid = cachedMethod("guardWarmup", "(Ljava/lang/String;J)Ljava/lang/String;");
        if (mid == nullptr) { je->ExceptionClear(); if (localClass) je->DeleteLocalRef(runner); return err("GetStaticMethodID guardWarmup failed"); }
        jstring jJar = stdToJstring(je, args[0]);
        jlong waitMs = (jlong)strtoll(args[1].c_str(), nullptr, 10);
        jstring res = static_cast<jstring>(je->CallStaticObjectMethod(runner, mid, jJar, waitMs));
        if (je->ExceptionCheck()) { out = err(withJniDetail("SpiderRunner.guardWarmup threw exception", je)); }
        else { out = res != nullptr ? jstringToStd(je, res) : "null"; }
        je->DeleteLocalRef(jJar);
        if (res != nullptr) je->DeleteLocalRef(res);
    } else if (kind == 5) {
        // setPanCredentials(json)：凭证同步走 worker 线程，不在主线程做 JNI 调用
        jmethodID mid = cachedMethod("setPanCredentials", "(Ljava/lang/String;)Ljava/lang/String;");
        if (mid == nullptr) { je->ExceptionClear(); if (localClass) je->DeleteLocalRef(runner); return err("GetStaticMethodID setPanCredentials failed"); }
        jstring jInput = stdToJstring(je, args[0]);
        jstring res = static_cast<jstring>(je->CallStaticObjectMethod(runner, mid, jInput));
        if (je->ExceptionCheck()) { out = err(withJniDetail("SpiderRunner.setPanCredentials threw exception", je)); }
        else { out = res != nullptr ? jstringToStd(je, res) : "null"; }
        je->DeleteLocalRef(jInput);
        if (res != nullptr) je->DeleteLocalRef(res);
    } else if (kind == 6) {
        // getPanCredentials()：只读回读 JVM 内 Wex_* 凭证，无参数、返回 JSON 字符串
        jmethodID mid = cachedMethod("getPanCredentials", "()Ljava/lang/String;");
        if (mid == nullptr) { je->ExceptionClear(); if (localClass) je->DeleteLocalRef(runner); return err("GetStaticMethodID getPanCredentials failed"); }
        jstring res = static_cast<jstring>(je->CallStaticObjectMethod(runner, mid));
        if (je->ExceptionCheck()) { out = err(withJniDetail("SpiderRunner.getPanCredentials threw exception", je)); }
        else { out = res != nullptr ? jstringToStd(je, res) : "{\"ok\":false,\"error\":\"null result\"}"; }
        if (res != nullptr) je->DeleteLocalRef(res);
    } else if (kind == 4) {
        // callProxy(jarPath, paramsJson)：代理/HLS 请求不再阻塞 ArkTS 事件循环
        jmethodID mid = cachedMethod("callProxy", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
        if (mid == nullptr) { je->ExceptionClear(); if (localClass) je->DeleteLocalRef(runner); return err("GetStaticMethodID callProxy failed"); }
        jstring jJar = stdToJstring(je, args[0]);
        jstring jParams = stdToJstring(je, args[1]);
        jstring res = static_cast<jstring>(je->CallStaticObjectMethod(runner, mid, jJar, jParams));
        if (je->ExceptionCheck()) { out = err(withJniDetail("SpiderRunner.callProxy threw exception", je)); }
        else { out = res != nullptr ? jstringToStd(je, res) : "null"; }
        je->DeleteLocalRef(jJar); je->DeleteLocalRef(jParams);
        if (res != nullptr) je->DeleteLocalRef(res);
    } else {
        jmethodID mid = cachedMethod("convert", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
        if (mid == nullptr) { je->ExceptionClear(); if (localClass) je->DeleteLocalRef(runner); return err("GetStaticMethodID convert failed"); }
        jstring a0 = stdToJstring(je, args[0]); jstring a1 = stdToJstring(je, args[1]);
        jstring res = static_cast<jstring>(je->CallStaticObjectMethod(runner, mid, a0, a1));
        if (je->ExceptionCheck()) { out = err(withJniDetail("SpiderRunner.convert threw exception", je)); }
        else { out = jstringToStd(je, res); }
        je->DeleteLocalRef(a0); je->DeleteLocalRef(a1);
        if (res != nullptr) je->DeleteLocalRef(res);
    }
    if (localClass) je->DeleteLocalRef(runner);
    return out;
}

static void jvmAsyncExecute(napi_env env, void *data) {
    (void)env;
    JvmAsyncJob *job = static_cast<JvmAsyncJob *>(data);
    // 【P0-1】RAII 计数：任何 return 路径都能正确减一，保证 DestroyJavaVM 前归零。
    g_inFlightJniOps.fetch_add(1, std::memory_order_acq_rel);
    struct InFlightGuard {
        ~InFlightGuard() { g_inFlightJniOps.fetch_sub(1, std::memory_order_acq_rel); }
    } guard;
    if (g_jvm == nullptr) { job->result = err("JVM not started, call jreStart first"); return; }
    // worker 线程按线程缓存 JNIEnv（首次 Attach，线程退出时由 JniEnvHolder 析构 Detach），
    // 避免每个 async job 都 AttachCurrentThread/DetachCurrentThread。
    JNIEnv *je = getJniEnv();
    if (je == nullptr) {
        job->result = err("AttachCurrentThread failed");
        return;
    }
    job->result = jvmAsyncInvoke(je, job->kind, job->args);
}

static void jvmAsyncComplete(napi_env env, napi_status status, void *data) {
    (void)status;
    JvmAsyncJob *job = static_cast<JvmAsyncJob *>(data);
    napi_value v;
    napi_create_string_utf8(env, job->result.c_str(), job->result.size(), &v);
    napi_resolve_deferred(env, job->deferred, v);
    napi_delete_async_work(env, job->work);
    delete job;
}

static napi_value jvmAsyncStart(napi_env env, napi_callback_info info, int kind, size_t nargs) {
    size_t argc = 7;
    napi_value args[7];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    JvmAsyncJob *job = new JvmAsyncJob();
    job->kind = kind;
    for (size_t i = 0; i < nargs; i++) {
        job->args[i] = (i < argc) ? napiGetStr(env, args[i]) : std::string();
    }
    napi_value promise;
    napi_create_promise(env, &job->deferred, &promise);
    napi_value resName;
    napi_create_string_utf8(env, "jvmAsync", NAPI_AUTO_LENGTH, &resName);
    if (napi_create_async_work(env, nullptr, resName, jvmAsyncExecute, jvmAsyncComplete,
                               job, &job->work) != napi_ok || job->work == nullptr) {
        napi_value msg;
        napi_create_string_utf8(env, "create async work failed", NAPI_AUTO_LENGTH, &msg);
        napi_reject_deferred(env, job->deferred, msg);
        delete job;
        return promise;
    }
    if (napi_queue_async_work(env, job->work) != napi_ok) {
        napi_value msg;
        napi_create_string_utf8(env, "queue async work failed", NAPI_AUTO_LENGTH, &msg);
        napi_reject_deferred(env, job->deferred, msg);
        napi_delete_async_work(env, job->work);
        delete job;
        return promise;
    }
    return promise;
}

napi_value CallAsync(napi_env env, napi_callback_info info) { return jvmAsyncStart(env, info, 0, 6); }
napi_value CallJarAsync(napi_env env, napi_callback_info info) { return jvmAsyncStart(env, info, 1, 7); }
napi_value ConvertAsync(napi_env env, napi_callback_info info) { return jvmAsyncStart(env, info, 2, 2); }
napi_value GuardWarmupAsync(napi_env env, napi_callback_info info) { return jvmAsyncStart(env, info, 3, 2); }
napi_value CallProxyAsync(napi_env env, napi_callback_info info) { return jvmAsyncStart(env, info, 4, 2); }
napi_value SetPanCredentialsAsync(napi_env env, napi_callback_info info) { return jvmAsyncStart(env, info, 5, 1); }
napi_value GetPanCredentialsAsync(napi_env env, napi_callback_info info) { return jvmAsyncStart(env, info, 6, 0); }

napi_value Version(napi_env env, napi_callback_info info) {
    napi_value out;
    napi_create_string_utf8(env, "jvm_napi/0.2.0", NAPI_AUTO_LENGTH, &out);
    return out;
}

/**
 * probeExecMem() —— 决定性诊断：能否 mmap 可写+可执行内存。
 * JVM 的 JIT 必需 RWX mmap；受限权限 ALLOW_WRITABLE_CODE_MEMORY 决定成败。
 * 返回 {"ok":true,...} = 权限真生效；{"ok":false,...} = 没授予（签名 ACL 问题）。
 */
napi_value ProbeExecMem(napi_env env, napi_callback_info info) {
    size_t sz = 4096;
    void *p = mmap(nullptr, sz, PROT_READ | PROT_WRITE | PROT_EXEC,
                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    std::string ret;
    if (p == MAP_FAILED) {
        ret = std::string("{\"ok\":false,\"error\":\"mmap RWX failed errno=") +
              std::to_string(errno) + " (" + strerror(errno) +
              ")\"}";
    } else {
        // 真写一字节，确认页可写（不在页面执行机器码，避免架构相关崩溃）
        unsigned char *b = static_cast<unsigned char *>(p);
        b[0] = 0x1a; // 任意字节，不真执行（避免架构相关机器码）
        int protOk = mprotect(p, sz, PROT_READ | PROT_WRITE | PROT_EXEC);
        ret = std::string("{\"ok\":true,\"msg\":\"mmap RWX OK, mprotect=") +
              std::to_string(protOk) + "\"}";
        munmap(p, sz);
    }
    return napiRet(env, ret);
}

/**
 * probeJre() —— 探测 JRE 关键文件能否真实读取（modules 权限问题早暴露）。
 */
napi_value ProbeJre(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1) return napiRet(env, err("probeJre needs jreHome"));
    // getStr 是 JreStart 局部 lambda，这里单独取
    size_t len = 0;
    napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
    std::string jre(len, '\0');
    napi_get_value_string_utf8(env, args[0], const_cast<char *>(jre.data()), len + 1, &len);
    std::string ret = "{";
    // modules 读取 + magic 校验（jimage 文件头应为 "jimage\x01"）
    std::string mp = jre + "/lib/modules";
    FILE *f = fopen(mp.c_str(), "rb");
    if (!f) {
        ret += "\"modules\":\"OPEN_FAILED errno=" + std::to_string(errno) + "\",";
    } else {
        char magic[8] = {0};
        size_t n = fread(magic, 1, 8, f);
        fclose(f);
        ret += "\"modules\":\"OK magic=";
        for (size_t i = 0; i < n && i < 7; i++) ret += (magic[i] >= 32 && magic[i] < 127) ? std::string(1, magic[i]) : ".";
        ret += "\",";
    }
    // libjvm.so 读取
    std::string jp = jre + "/lib/server/libjvm.so";
    FILE *jf = fopen(jp.c_str(), "rb");
    ret += std::string("\"libjvm\":\"") + (jf ? "OK" : "OPEN_FAILED") + "\"}";
    if (jf) fclose(jf);
    return napiRet(env, ret);
}

/**
 * diagSoList() —— 列出进程已加载的 .so（确认 libjvm 及依赖是否加载）。
 */
static int soCollector(struct dl_phdr_info *info, size_t, void *data) {
    std::string *out = static_cast<std::string *>(data);
    const char *n = info->dlpi_name;
    if (n && n[0] &&
        (strstr(n, "jvm") || strstr(n, "cxxabi") || strstr(n, "jimage") ||
         strstr(n, "jli") || strstr(n, "c++_shared"))) {
        *out += std::string(n) + " | ";
    }
    return 0;
}
napi_value DiagSoList(napi_env env, napi_callback_info info) {
    std::string sos;
    dl_iterate_phdr(soCollector, &sos);
    // 再用 RTLD_NOLOAD 精确探测关键 so（NULL=未加载）
    const char *keys[] = {"libjvm.so", "libcxxabi_shim.so", "libc++_shared.so",
                          "libjimage.so", "libjli.so"};
    std::string check;
    for (const char *k : keys) {
        void *h = dlopen(k, RTLD_NOLOAD | RTLD_LAZY);
        check += std::string(k) + "=" + (h ? "LOADED" : "NOT_LOADED") + " ";
        if (h) dlclose(h);
    }
    return napiRet(env, "{\"ok\":true,\"jvm_so\":\"" + sos +
        "\",\"check\":\"" + check + "\"}");
}

/**
 * readCrashLog() —— 读 JVM hs_err 崩溃日志（前 4000 字符）。
 */
napi_value ReadCrashLog(napi_env env, napi_callback_info info) {
    std::string base = (g_filesDir.empty() ? "/data/storage/el1/base/cache" : g_filesDir);
    // 优先读 vfprintf 钩子日志（JVM fatal error 真实原因，崩溃前同步落盘）
    std::string path = base + "/jvm_vfprintf.log";
    FILE *f = fopen(path.c_str(), "r");
    if (f == nullptr) { path = base + "/jvm_boot.log"; f = fopen(path.c_str(), "r"); }
    std::string ret;
    if (f == nullptr) {
        ret = "{\"ok\":false,\"error\":\"no jvm_vfprintf/jvm_boot log at " + path + "\"}";
    } else {
        char buf[4096];
        size_t n = fread(buf, 1, sizeof(buf) - 1, f);
        buf[n] = '\0';
        fclose(f);
        // 转成 JSON 字符串（转义换行/引号）
        std::string esc;
        for (size_t i = 0; i < n; i++) {
            char c = buf[i];
            if (c == '\n') esc += "\\n";
            else if (c == '"') esc += "\\\"";
            else if (c == '\\') esc += "\\\\";
            else esc += c;
        }
        ret = "{\"ok\":true,\"log\":\"" + esc + "\"}";
    }
    return napiRet(env, ret);
}

static napi_value CallProxy(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string ret;
    if (g_jvm == nullptr || g_env == nullptr) {
        ret = err("JVM not started, call jreStart first");
    } else {
        jclass runner = g_env->FindClass("SpiderRunner");
        if (runner == nullptr) {
            g_env->ExceptionClear();
            ret = err("FindClass SpiderRunner failed");
        } else {
            jmethodID mid = cachedMethod("callProxy", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
            if (mid == nullptr) {
                g_env->ExceptionClear();
                g_env->DeleteLocalRef(runner);
                ret = err("GetStaticMethodID callProxy failed");
            } else {
                std::string jarPath = argc > 0 ? napiGetStr(env, args[0]) : std::string("");
                std::string params = argc > 1 ? napiGetStr(env, args[1]) : std::string("{}");
                jstring jJar = stdToJstring(g_env, jarPath);
                jstring jParams = stdToJstring(g_env, params);
                jstring res = static_cast<jstring>(g_env->CallStaticObjectMethod(runner, mid, jJar, jParams));
                if (g_env->ExceptionCheck()) {
                    ret = err(withJniDetail("SpiderRunner.callProxy threw exception", g_env));
                } else {
                    ret = jstringToStd(g_env, res);
                }
                if (res != nullptr) g_env->DeleteLocalRef(res);
                if (jJar != nullptr) g_env->DeleteLocalRef(jJar);
                if (jParams != nullptr) g_env->DeleteLocalRef(jParams);
                g_env->DeleteLocalRef(runner);
            }
        }
    }
    return napiRet(env, ret);
}

static napi_value SetPanCredentials(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string ret;
    if (g_jvm == nullptr || g_env == nullptr) {
        ret = err("JVM not started, call jreStart first");
    } else {
        jclass runner = g_env->FindClass("SpiderRunner");
        if (runner == nullptr) {
            g_env->ExceptionClear();
            ret = err("FindClass SpiderRunner failed");
        } else {
            jmethodID mid = cachedMethod("setPanCredentials", "(Ljava/lang/String;)Ljava/lang/String;");
            if (mid == nullptr) {
                g_env->ExceptionClear();
                g_env->DeleteLocalRef(runner);
                ret = err("GetStaticMethodID setPanCredentials failed");
            } else {
                std::string input = argc > 0 ? napiGetStr(env, args[0]) : std::string("{}");
                jstring jInput = stdToJstring(g_env, input);
                jstring res = static_cast<jstring>(g_env->CallStaticObjectMethod(runner, mid, jInput));
                if (g_env->ExceptionCheck()) {
                    ret = err(withJniDetail("SpiderRunner.setPanCredentials threw exception", g_env));
                } else {
                    ret = jstringToStd(g_env, res);
                }
                if (res != nullptr) g_env->DeleteLocalRef(res);
                g_env->DeleteLocalRef(jInput);
                g_env->DeleteLocalRef(runner);
            }
        }
    }
    return napiRet(env, ret);
}

/**
 * fixJarUtf8(jarPath) —— 修复 dex2jar 产物 class 常量池 UTF8 错位（Go / Java 转换链路通用）。
 */
static napi_value FixJarUtf8Napi(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    std::string ret;
    if (argc < 1 || argv[0] == nullptr) {
        ret = err("need jarPath");
    } else if (g_jvm == nullptr || g_env == nullptr) {
        ret = err("JVM not started, call jreStart first");
    } else {
        jclass runner = g_env->FindClass("SpiderRunner");
        if (runner == nullptr) {
            g_env->ExceptionClear();
            ret = err("FindClass SpiderRunner failed");
        } else {
            jmethodID mid = cachedMethod("fixJarUtf8", "(Ljava/lang/String;)Ljava/lang/String;");
            if (mid == nullptr) {
                g_env->ExceptionClear();
                ret = err("GetStaticMethodID fixJarUtf8 failed");
            } else {
                jstring jJar = stdToJstring(g_env, napiGetStr(env, argv[0]));
                jstring result = static_cast<jstring>(g_env->CallStaticObjectMethod(runner, mid, jJar));
                if (g_env->ExceptionCheck()) {
                    ret = err(withJniDetail("SpiderRunner.fixJarUtf8 threw exception", g_env));
                } else {
                    ret = jstringToStd(g_env, result);
                }
                g_env->DeleteLocalRef(jJar);
                if (result != nullptr) g_env->DeleteLocalRef(result);
            }
            g_env->DeleteLocalRef(runner);
        }
    }
    return napiRet(env, ret);
}

static napi_value ConvertDexToJarNapi(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
    napi_value out;
    if (argc < 2 || argv[0] == nullptr || argv[1] == nullptr) {
        napi_create_string_utf8(env, "{\"ok\":false,\"error\":\"need src,dst\"}", NAPI_AUTO_LENGTH, &out);
        return out;
    }
    char src[4096] = {0};
    char dst[4096] = {0};
    size_t len = 0;
    napi_get_value_string_utf8(env, argv[0], src, sizeof(src), &len);
    napi_get_value_string_utf8(env, argv[1], dst, sizeof(dst), &len);
    char *p = ConvertDexToJar(src, dst);
    if (p != nullptr) {
        napi_create_string_utf8(env, p, NAPI_AUTO_LENGTH, &out);
        FreeString(p);
    } else {
        napi_create_string_utf8(env, "{\"ok\":false,\"error\":\"native returned null\"}", NAPI_AUTO_LENGTH, &out);
    }
    return out;
}

/** jreStopAsync —— 切到 Node 猫源时销毁 JVM。
 * 关键：JVM 由主线程 CreateJavaVM，DestroyJavaVM 前必须先由主线程 DetachCurrentThread，
 * 否则主线程作为唯一非 daemon Java 线程会让 DestroyJavaVM 永远等待。 */
struct JreStopWork {
    napi_env env;
    napi_deferred deferred;
    napi_async_work work;
    JavaVM *vm;
    jint rc;
};

static void JreStopExecute(napi_env env, void *data) {
    (void)env;
    JreStopWork *w = static_cast<JreStopWork *>(data);
    w->rc = w->vm->DestroyJavaVM();
}

static void JreStopComplete(napi_env env, napi_status status, void *data) {
    JreStopWork *w = static_cast<JreStopWork *>(data);
    if (status == napi_ok && w->deferred != nullptr) {
        napi_value out;
        napi_get_boolean(env, w->rc == JNI_OK, &out);
        napi_resolve_deferred(env, w->deferred, out);
        vmLogWrite(w->rc == JNI_OK ? "[jvm] destroyed for Node switch"
                                   : "[jvm] DestroyJavaVM failed");
    }
    napi_delete_async_work(env, w->work);
    delete w;
}

static napi_value JreStopAsync(napi_env env, napi_callback_info info) {
    (void)info;
    napi_value promise;
    napi_deferred deferred;
    if (napi_create_promise(env, &deferred, &promise) != napi_ok) { return nullptr; }
    std::lock_guard<std::mutex> lk(g_jvmStartMutex);
    if (g_jvm == nullptr) {
        napi_value out; napi_get_boolean(env, false, &out);
        napi_resolve_deferred(env, deferred, out);
        return promise;
    }
    // 【P0-1】仍有在途 JNI 调用时拒绝销毁：DestroyJavaVM 会释放堆/CodeCache/全局引用，
    // 正在 CallStaticObjectMethod 的 JNI 帧返回时会访问已释放内存 → SIGSEGV。
    // 调用方需先 drain 在途 spider 操作后重试（返回 false 表示"暂未销毁"）。
    if (g_inFlightJniOps.load(std::memory_order_acquire) > 0) {
        napi_value out; napi_get_boolean(env, false, &out);
        napi_resolve_deferred(env, deferred, out);
        vmLogWrite("[jvm] jreStop rejected: in-flight JNI ops active");
        return promise;
    }
    JavaVM *vm = g_jvm;
    // 主线程（CreateJavaVM 的线程）必须先脱离 VM，否则 DestroyJavaVM 会等它
    vm->DetachCurrentThread();
    g_jvm = nullptr;
    g_bootEnv = nullptr;
    {
        std::lock_guard<std::mutex> lk2(g_methodCacheMutex);
        g_runnerClass = nullptr;
        g_methodCache.clear();
    }
    // 递增代际：常驻 worker 的 thread_local JNIEnv 下次 getJniEnv() 时自动失效，
    // 避免复用已销毁 JVM 的悬空 env（JVM_IHashCode → SIGSEGV）。
    g_jvmGen.fetch_add(1, std::memory_order_release);
    JreStopWork *w = new JreStopWork();
    w->env = env; w->deferred = deferred; w->vm = vm; w->rc = JNI_ERR;
    napi_value name;
    napi_create_string_utf8(env, "jreStop", NAPI_AUTO_LENGTH, &name);
    if (napi_create_async_work(env, nullptr, name, JreStopExecute, JreStopComplete, w, &w->work) != napi_ok
        || napi_queue_async_work(env, w->work) != napi_ok) {
        napi_value out; napi_get_boolean(env, false, &out);
        napi_resolve_deferred(env, deferred, out);
    }
    return promise;
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"jreStart", nullptr, JreStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"jreStopAsync", nullptr, JreStopAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"call", nullptr, Call, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"convert", nullptr, Convert, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"callJar", nullptr, CallJar, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"guardWarmup", nullptr, GuardWarmup, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setPanCredentials", nullptr, SetPanCredentials, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setPanCredentialsAsync", nullptr, SetPanCredentialsAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getPanCredentialsAsync", nullptr, GetPanCredentialsAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"callProxy", nullptr, CallProxy, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"callAsync", nullptr, CallAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"callJarAsync", nullptr, CallJarAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"convertAsync", nullptr, ConvertAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"guardWarmupAsync", nullptr, GuardWarmupAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"callProxyAsync", nullptr, CallProxyAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"convertDexToJar", nullptr, ConvertDexToJarNapi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"fixJarUtf8", nullptr, FixJarUtf8Napi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"version", nullptr, Version, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"probeExecMem", nullptr, ProbeExecMem, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"readCrashLog", nullptr, ReadCrashLog, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"diagSoList", nullptr, DiagSoList, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"probeJre", nullptr, ProbeJre, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

} // namespace

extern "C" __attribute__((visibility("default"))) napi_value
napi_module_register_harmony(napi_env env, napi_value exports) {
    return Init(env, exports);
}

static napi_module jvmModule = {
    1, 0, "libjvm_napi.so", Init, "libjvm_napi.so", nullptr,
    {nullptr, nullptr, nullptr, nullptr}
};

extern "C" __attribute__((constructor)) void RegisterJvmModule() {
    napi_module_register(&jvmModule);
}
