/*
 * python_napi.cpp —— 内嵌 CPython 3.12 运行时的 NAPI 桥接层
 *
 * 设计（参考 Guncat-Work-for-hmos 的 guncat_py.cpp，已在鸿蒙真机验证可行）：
 *   - 不链接 libpython，dlopen("libpython3.12.so") + dlsym 稳定 ABI 符号。
 *   - dladdr 反查 libpython 所在目录（应用 lib 目录），C 扩展也在那里，
 *     运行期并进 PYTHONPATH。
 *   - PYTHONHOME/PYTHONPATH/SSL_CERT_FILE 必须在 Py_Initialize 前设置：
 *     CPython 初始化时快照 os.environ，之后再 setenv Python 侧不可见。
 *   - 解释器常驻单实例；GIL 通过 PyGILState_Ensure/Release 获取。
 *   - pythonRun 采用 napi_create_async_work 异步执行，严禁在 UI 线程同步跑 Python，
 *     避免 Import/网络等待触发 THREAD_BLOCK_6S。原生侧有界并发池（默认 3 路），
 *     每次调用独立 globals 隔离命名空间；_socket/_ssl 阻塞时会释放 GIL，
 *     使多源网络等待期可重叠；超过上限的任务 FIFO 排队而不拒绝调用。
 *
 * 接口：
 *   pythonInit(home: string, extraPath: string, certFile: string): string
 *   pythonRun(code: string): Promise<string>
 *   pythonIsStarted(): boolean
 *   pythonLastError(): string
 *   pythonLibDir(): string
 *
 * pythonRun 结果约定：每次调用复制 __main__ 为独立 globals（继承一次性 boot 与
 * __py_spiders/__py_instances），launcher 把结果写入 __py_result、异常写入
 * __err_text；native 在持有 GIL 期间从该独立 dict 直读，不经 out/err 文件中转，
 * 消除每次调用约 10 次文件 IO，且不同调用之间无命名空间冲突。
 */
#include <napi/native_api.h>
#include "hilog/log.h"
#include <dlfcn.h>
#include <link.h>
#include <atomic>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <deque>
#include <mutex>
#include <sys/types.h>
#include <sys/stat.h>
#include <unistd.h>
#include <fcntl.h>

#define PY_DOMAIN 0x0001
#define PY_TAG "PythonNapi"
#define PY_LOGI(...) OH_LOG_Print(LOG_APP, LOG_INFO, PY_DOMAIN, PY_TAG, __VA_ARGS__)
#define PY_LOGE(...) OH_LOG_Print(LOG_APP, LOG_ERROR, PY_DOMAIN, PY_TAG, __VA_ARGS__)

// ===== libpython 稳定 ABI 符号 =====
typedef void (*FnPy_Initialize)();
typedef int (*FnPy_IsInitialized)();
typedef int (*FnPyRun_SimpleString)(const char*);
typedef int (*FnPyGILState_Ensure)();
typedef void (*FnPyGILState_Release)(int);
typedef void* (*FnPyEval_SaveThread)();
typedef void (*FnPy_FinalizeEx)();
typedef void* (*FnPyImport_AddModule)(const char*);
typedef void* (*FnPyModule_GetDict)(void*);
typedef void* (*FnPyDict_GetItemString)(void*, const char*);
typedef void* (*FnPyDict_Copy)(void*);
typedef void* (*FnPyRun_String)(const char*, int, void*, void*);
typedef void (*FnPy_DecRef)(void*);
typedef const char* (*FnPyUnicode_AsUTF8AndSize)(void*, ssize_t*);
typedef void (*FnPyErr_Clear)();

// Py_file_input (Include/cpython/compile.h, CPython 3.12)
static const int PY_FILE_INPUT = 257;

static void* g_handle = nullptr;
static FnPy_Initialize g_init = nullptr;
static FnPy_IsInitialized g_isInit = nullptr;
static FnPyRun_SimpleString g_runSimple = nullptr;
static FnPyRun_String g_runString = nullptr;
static FnPy_DecRef g_decRef = nullptr;
static FnPyGILState_Ensure g_gilEnsure = nullptr;
static FnPyGILState_Release g_gilRelease = nullptr;
static FnPyEval_SaveThread g_saveThread = nullptr;
static FnPy_FinalizeEx g_finalize = nullptr;
static FnPyImport_AddModule g_addModule = nullptr;
static FnPyModule_GetDict g_moduleGetDict = nullptr;
static FnPyDict_GetItemString g_dictGetItem = nullptr;
static FnPyDict_Copy g_dictCopy = nullptr;
static FnPyUnicode_AsUTF8AndSize g_unicodeAsUtf8 = nullptr;
static FnPyErr_Clear g_errClear = nullptr;
static std::string g_libDir;
static std::string g_lastError;
static int g_started = 0;
// 有界并发池：CPython 单 GIL，3 路足以让网络等待重叠，同时控制 GIL 争用与 FFRT 线程压力
static const int MAX_PY_CONCURRENCY = 3;
static std::atomic<int> g_active(0);

static void set_err(const char* fmt, ...) {
  char buf[1024];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, sizeof(buf), fmt, ap);
  va_end(ap);
  g_lastError = buf;
}

static bool load_python_api() {
  if (g_handle != nullptr && g_init != nullptr) return true;
  g_handle = dlopen("libpython3.12.so", RTLD_NOW | RTLD_GLOBAL);
  if (g_handle == nullptr) {
    set_err("dlopen libpython3.12.so failed: %s", dlerror());
    PY_LOGE("load_python_api: %{public}s", g_lastError.c_str());
    return false;
  }
  g_init = reinterpret_cast<FnPy_Initialize>(dlsym(g_handle, "Py_Initialize"));
  g_isInit = reinterpret_cast<FnPy_IsInitialized>(dlsym(g_handle, "Py_IsInitialized"));
  g_runSimple = reinterpret_cast<FnPyRun_SimpleString>(dlsym(g_handle, "PyRun_SimpleString"));
  g_runString = reinterpret_cast<FnPyRun_String>(dlsym(g_handle, "PyRun_String"));
  g_decRef = reinterpret_cast<FnPy_DecRef>(dlsym(g_handle, "Py_DecRef"));
  g_gilEnsure = reinterpret_cast<FnPyGILState_Ensure>(dlsym(g_handle, "PyGILState_Ensure"));
  g_gilRelease = reinterpret_cast<FnPyGILState_Release>(dlsym(g_handle, "PyGILState_Release"));
  g_saveThread = reinterpret_cast<FnPyEval_SaveThread>(dlsym(g_handle, "PyEval_SaveThread"));
  g_finalize = reinterpret_cast<FnPy_FinalizeEx>(dlsym(g_handle, "Py_FinalizeEx"));
  g_addModule = reinterpret_cast<FnPyImport_AddModule>(dlsym(g_handle, "PyImport_AddModule"));
  g_moduleGetDict = reinterpret_cast<FnPyModule_GetDict>(dlsym(g_handle, "PyModule_GetDict"));
  g_dictGetItem = reinterpret_cast<FnPyDict_GetItemString>(dlsym(g_handle, "PyDict_GetItemString"));
  g_dictCopy = reinterpret_cast<FnPyDict_Copy>(dlsym(g_handle, "PyDict_Copy"));
  g_unicodeAsUtf8 = reinterpret_cast<FnPyUnicode_AsUTF8AndSize>(dlsym(g_handle, "PyUnicode_AsUTF8AndSize"));
  g_errClear = reinterpret_cast<FnPyErr_Clear>(dlsym(g_handle, "PyErr_Clear"));
  if (g_init == nullptr || g_runSimple == nullptr || g_runString == nullptr || g_decRef == nullptr ||
      g_gilEnsure == nullptr || g_gilRelease == nullptr || g_saveThread == nullptr ||
      g_addModule == nullptr || g_moduleGetDict == nullptr || g_dictGetItem == nullptr ||
      g_dictCopy == nullptr ||
      g_unicodeAsUtf8 == nullptr || g_errClear == nullptr) {
    set_err("libpython missing required symbols");
    PY_LOGE("load_python_api: %{public}s", g_lastError.c_str());
    return false;
  }
  Dl_info info;
  if (dladdr(reinterpret_cast<void*>(g_init), &info) != 0 && info.dli_fname != nullptr) {
    std::string p(info.dli_fname);
    size_t slash = p.find_last_of('/');
    if (slash != std::string::npos) g_libDir = p.substr(0, slash);
  }
  PY_LOGI("libpython loaded, libDir=%{public}s", g_libDir.c_str());
  return true;
}

/**
 * 在持有 GIL 时读取指定 globals dict[key]（须为 str），零文件 IO。
 * 任何 CPython 异常都立即 PyErr_Clear，避免污染后续执行。
 */
static std::string py_dict_get_str(void* dict, const char* key) {
  if (dict == nullptr) return std::string();
  void* obj = g_dictGetItem(dict, key);
  if (obj == nullptr) { g_errClear(); return std::string(); }
  ssize_t len = 0;
  const char* utf8 = g_unicodeAsUtf8(obj, &len);
  if (utf8 == nullptr) { g_errClear(); return std::string(); }
  return std::string(utf8, static_cast<size_t>(len));
}

static std::string js_string_arg(napi_env env, napi_value v, size_t cap) {
  char* buf = new char[cap];
  size_t len = 0;
  napi_get_value_string_utf8(env, v, buf, cap, &len);
  std::string s(buf, len);
  delete[] buf;
  return s;
}

/**
 * pythonInit(home, extraPath, certFile) -> string
 * home: 应用沙箱 python 目录（含 lib/python3.12/python312.zip）
 * extraPath: 额外 PYTHONPATH（如 site-packages zip 路径），可为空
 * certFile: CA 证书包路径（供 ssl / urllib / requests 使用），可为空
 * 返回空串表示成功，否则错误信息
 */
static napi_value js_init(napi_env env, napi_callback_info info) {
  size_t argc = 3;
  napi_value args[3] = {nullptr, nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1 || args[0] == nullptr) {
    napi_throw_error(env, nullptr, "pythonInit requires home path");
    return nullptr;
  }
  std::string home = js_string_arg(env, args[0], 2048);
  std::string extra = (argc >= 2 && args[1] != nullptr) ? js_string_arg(env, args[1], 4096) : "";
  std::string certFile = (argc >= 3 && args[2] != nullptr) ? js_string_arg(env, args[2], 2048) : "";

  napi_value out;
  if (g_started) {
    napi_create_string_utf8(env, "", NAPI_AUTO_LENGTH, &out); return out;
  }
  g_lastError.clear();
  if (!load_python_api()) {
    napi_create_string_utf8(env, g_lastError.c_str(), NAPI_AUTO_LENGTH, &out); return out;
  }

  // 环境变量必须在 Py_Initialize 之前设置（CPython 会快照 os.environ）
  ::setenv("PYTHONHOME", home.c_str(), 1);
  // HOME/TMPDIR 指向应用沙箱：os.path.expanduser('~')、tempfile.gettempdir()
  // 以及部分 py 源的默认状态/缓存路径都需要可写目录，不能落到只读的 / 或 /tmp。
  std::string pyTmp = home + "/tmp";
  ::mkdir(pyTmp.c_str(), 0700);
  ::setenv("HOME", home.c_str(), 1);
  ::setenv("TMPDIR", pyTmp.c_str(), 1);
  ::setenv("TMP", pyTmp.c_str(), 1);
  ::setenv("TEMP", pyTmp.c_str(), 1);
  std::string pyPath = home + "/lib/python3.12/python312.zip";
  if (!extra.empty()) pyPath += ":" + extra;
  if (!g_libDir.empty()) pyPath += ":" + g_libDir;
  ::setenv("PYTHONPATH", pyPath.c_str(), 1);
  ::setenv("PYTHONUTF8", "1", 1);
  ::setenv("PYTHONIOENCODING", "utf-8", 1);
  ::setenv("PYTHONDONTWRITEBYTECODE", "1", 1);
  ::setenv("PYTHONNOUSERSITE", "1", 1);
  ::setenv("PYTHONWARNINGS", "ignore", 1);
  if (!certFile.empty()) {
    ::setenv("SSL_CERT_FILE", certFile.c_str(), 1);
    ::setenv("REQUESTS_CA_BUNDLE", certFile.c_str(), 1);
    ::setenv("CURL_CA_BUNDLE", certFile.c_str(), 1);
  }

  PY_LOGI("Py_Initialize with PYTHONHOME=%{public}s cert=%{public}s",
          home.c_str(), certFile.empty() ? "(none)" : certFile.c_str());
  g_init();
  if (g_isInit == nullptr || g_isInit() == 0) {
    set_err("Py_Initialize failed");
    PY_LOGE("Py_Initialize failed");
    napi_create_string_utf8(env, g_lastError.c_str(), NAPI_AUTO_LENGTH, &out); return out;
  }
  g_started = 1;
  // 一次性 Python 层 boot：通用导入、全局 spider 注册表、CA/超时只做一次，
  // 常驻 __main__ globals 并随每次 pythonRun 的 PyDict_Copy 继承到独立命名空间。
  // 在 Py_Initialize 之后、g_saveThread() 之前执行，当前线程仍持有 GIL。
  std::string boot = "import os, sys, json, traceback, socket\n";
  if (!certFile.empty()) {
    boot +=
        "os.environ[\"SSL_CERT_FILE\"] = r'" + certFile + "'\n"
        "os.environ[\"REQUESTS_CA_BUNDLE\"] = r'" + certFile + "'\n"
        "os.environ[\"CURL_CA_BUNDLE\"] = r'" + certFile + "'\n"
        "socket.setdefaulttimeout(15)\n"
        "try:\n"
        "    import certifi\n"
        "    certifi.where = lambda: r'" + certFile + "'\n"
        "except BaseException:\n"
        "    pass\n";
  }
  boot +=
      "if \"__py_spiders\" not in globals(): __py_spiders = {}\n"
      "if \"__py_instances\" not in globals(): __py_instances = {}\n";
  int brc = g_runSimple(boot.c_str());
  if (brc != 0) PY_LOGE("python boot script failed rc=%{public}d", brc);
  // Py_Initialize 会让当前(UI)线程持有 GIL；必须显式释放，否则异步 worker 线程
  // 调用 PyGILState_Ensure() 会永久等待导致任务卡死。
  g_saveThread();
  PY_LOGI("Py_Initialize OK, GIL released, PYTHONPATH=%{public}s", pyPath.c_str());
  napi_create_string_utf8(env, "", NAPI_AUTO_LENGTH, &out); return out;
}

// ===== 异步执行 =====
struct AsyncPyRun {
  napi_async_work work = nullptr;
  napi_deferred deferred = nullptr;
  std::string code;
  std::string result;
};

// 忙时 FIFO 队列：并发超过 MAX_PY_CONCURRENCY 的任务排队等待，
// 由 CompletePyRun 中的 DrainPending 依次触发，而不是直接 reject。
static std::deque<AsyncPyRun*> g_pending;
static std::mutex g_pendingMutex;

static std::string resolve_promise_error(napi_env env, napi_deferred deferred, const char* msg) {
  napi_value err;
  napi_create_string_utf8(env, msg, NAPI_AUTO_LENGTH, &err);
  napi_reject_deferred(env, deferred, err);
  return std::string();
}

/** 在 g_active 腾出名额后，按 FIFO 尽量填满并发池；需在 event loop 线程调用 */
static void DrainPending(napi_env env) {
  while (true) {
    AsyncPyRun* next = nullptr;
    {
      std::lock_guard<std::mutex> lock(g_pendingMutex);
      if (g_pending.empty()) return;
      int cur = g_active.fetch_add(1);
      if (cur < MAX_PY_CONCURRENCY) {
        next = g_pending.front();
        g_pending.pop_front();
      } else {
        g_active.fetch_sub(1);
        return;
      }
    }
    napi_status st = napi_queue_async_work(env, next->work);
    if (st != napi_ok) {
      g_active.fetch_sub(1);
      resolve_promise_error(env, next->deferred, "napi_queue_async_work failed (queued)");
      if (next->work != nullptr) napi_delete_async_work(env, next->work);
      delete next;
      continue;
    }
    return;
  }
}

static void ExecutePyRun(napi_env /*env*/, void* data) {
  AsyncPyRun* run = static_cast<AsyncPyRun*>(data);
  g_lastError.clear();

  int state = g_gilEnsure();
  // 每次调用复制 __main__ 作为独立 globals（继承 A 方案的一次性 boot 与
  // __py_spiders/__py_instances），业务 body 的 RESULT/__sp/__py_result 等
  // 全部落在 taskDict 内，天然隔离，为后续受控并发打基础。
  void* mainMod = g_addModule("__main__");
  void* bootDict = (mainMod != nullptr) ? g_moduleGetDict(mainMod) : nullptr;
  void* taskDict = (bootDict != nullptr) ? g_dictCopy(bootDict) : nullptr;
  void* res = nullptr;
  std::string errout;
  if (taskDict == nullptr) {
    g_errClear();
    run->result = "ERR:PyDict_Copy failed";
    PY_LOGE("pythonRun: PyDict_Copy failed");
  } else {
    res = g_runString(run->code.c_str(), PY_FILE_INPUT, taskDict, taskDict);
    errout = py_dict_get_str(taskDict, "__err_text");
    run->result = py_dict_get_str(taskDict, "__py_result");
    g_decRef(taskDict);
    if (res != nullptr) g_decRef(res);
    else g_errClear();
  }
  g_gilRelease(state);

  if (!errout.empty()) {
    run->result = "ERR:" + errout;
  }
  if (run->result.empty() && res == nullptr) {
    run->result = "ERR:PyRun_String failed";
  }
  PY_LOGI("pythonRun rc=%{public}d resultLen=%{public}zu", res != nullptr ? 0 : -1, run->result.size());
}

static void CompletePyRun(napi_env env, napi_status status, void* data) {
  AsyncPyRun* run = static_cast<AsyncPyRun*>(data);
  if (status != napi_ok) {
    resolve_promise_error(env, run->deferred, "Python async work cancelled/failed");
  } else {
    napi_value result;
    napi_create_string_utf8(env, run->result.c_str(), NAPI_AUTO_LENGTH, &result);
    napi_resolve_deferred(env, run->deferred, result);
  }
  if (run->work != nullptr) napi_delete_async_work(env, run->work);
  delete run;

  // 释放一个名额并尽量填满并发池；成功入队的任务由它自己的 CompletePyRun 继续 drain
  g_active.fetch_sub(1);
  DrainPending(env);
}

/**
 * pythonRun(code) -> Promise<string>
 * launcher 约定：结果写独立 globals 的 __py_result，异常写 __err_text；
 * native 在持有 GIL 期间直接读回并 resolve，零文件 IO。
 */
static napi_value js_run(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  napi_deferred deferred = nullptr;
  napi_value promise = nullptr;
  if (napi_create_promise(env, &deferred, &promise) != napi_ok) {
    napi_value undef; napi_get_undefined(env, &undef); return undef;
  }
  if (argc < 1 || args[0] == nullptr) {
    resolve_promise_error(env, deferred, "pythonRun requires code");
    return promise;
  }
  if (!g_started) {
    resolve_promise_error(env, deferred, "Python not initialized");
    return promise;
  }

  // 忙时入队等待，而不是拒绝（此前并发 py 源初始化会互相失败）
  AsyncPyRun* run = new (std::nothrow) AsyncPyRun();
  if (run == nullptr) {
    resolve_promise_error(env, deferred, "Out of memory");
    return promise;
  }
  run->deferred = deferred;
  run->code = js_string_arg(env, args[0], 262144);

  napi_value resourceName;
  napi_create_string_utf8(env, "libpython_napi.run", NAPI_AUTO_LENGTH, &resourceName);
  napi_status st = napi_create_async_work(env, nullptr, resourceName, ExecutePyRun, CompletePyRun, run, &run->work);
  if (st != napi_ok) {
    delete run;
    resolve_promise_error(env, deferred, "napi_create_async_work failed");
    return promise;
  }

  // 有界并发池：超过 MAX_PY_CONCURRENCY 的任务进入 FIFO 队列，
  // 由 CompletePyRun 中的 DrainPending 在名额释放后按序触发。
  int cur = 0;
  {
    std::lock_guard<std::mutex> lock(g_pendingMutex);
    cur = g_active.fetch_add(1);
    if (cur >= MAX_PY_CONCURRENCY) {
      g_active.fetch_sub(1);
      PY_LOGI("pythonRun queued, active=%{public}d pending=%{public}zu", cur, g_pending.size() + 1);
      g_pending.push_back(run);
      return promise;
    }
  }

  st = napi_queue_async_work(env, run->work);
  if (st != napi_ok) {
    g_active.fetch_sub(1);
    if (run->work != nullptr) napi_delete_async_work(env, run->work);
    delete run;
    resolve_promise_error(env, deferred, "napi_queue_async_work failed");
    return promise;
  }
  PY_LOGI("pythonRun scheduled, active=%{public}d", cur + 1);
  return promise;
}

static napi_value js_is_started(napi_env env, napi_callback_info info) {
  napi_value out; napi_get_boolean(env, g_started ? true : false, &out); return out;
}

static napi_value js_last_error(napi_env env, napi_callback_info info) {
  napi_value out; napi_create_string_utf8(env, g_lastError.c_str(), NAPI_AUTO_LENGTH, &out); return out;
}

static napi_value js_lib_dir(napi_env env, napi_callback_info info) {
  napi_value out; napi_create_string_utf8(env, g_libDir.c_str(), NAPI_AUTO_LENGTH, &out); return out;
}

static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"pythonInit", nullptr, js_init, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"pythonRun", nullptr, js_run, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"pythonIsStarted", nullptr, js_is_started, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"pythonLastError", nullptr, js_last_error, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"pythonLibDir", nullptr, js_lib_dir, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

static napi_module pythonModule = {
  1, 0, "libpython_napi.so", Init, "libpython_napi.so", nullptr, {nullptr, nullptr, nullptr, nullptr}
};

__attribute__((constructor)) static void RegisterPythonModule(void) {
  napi_module_register(&pythonModule);
}
