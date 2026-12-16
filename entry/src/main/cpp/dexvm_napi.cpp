/**
 * dexvm_napi - 把 Rust dexvm C ABI 暴露给 ArkTS
 * 与 qjs_napi.cpp 同构：NAPI_MODULE 注册，函数返回 JSON 字符串。
 */
#include <napi/native_api.h>
#include <string>
#include <vector>
#include <mutex>
#include "dexvm_bridge.h"

namespace {

// dexvm 的 Rust CTXS 是全局静态容器；序列化所有 native 访问，避免多 worker 并发踩踏。
static std::mutex g_dexMutex;

static std::string GetStr(napi_env env, napi_value v) {
  if (v == nullptr) return "";
  size_t len = 0;
  napi_get_value_string_utf8(env, v, nullptr, 0, &len);
  std::string s(len + 1, '\0');
  napi_get_value_string_utf8(env, v, &s[0], s.size(), &len);
  s.resize(len);
  return s;
}

static napi_value Err(napi_env env, const char* msg) {
  napi_value out;
  napi_create_string_utf8(env, msg, NAPI_AUTO_LENGTH, &out);
  return out;
}

/** loadDex(arrayBuffer): number —— 返回 handle，0 失败 */
static napi_value LoadDex(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc < 1 || argv[0] == nullptr) return Err(env, "{\"ok\":false,\"error\":\"no arg\"}");
  void* data = nullptr;
  size_t len = 0;
  if (napi_get_arraybuffer_info(env, argv[0], &data, &len) != napi_ok || data == nullptr) {
    return Err(env, "{\"ok\":false,\"error\":\"not arraybuffer\"}");
  }
  uint64_t h = 0;
  { std::lock_guard<std::mutex> lk(g_dexMutex); h = dexvm_load(static_cast<const uint8_t*>(data), len); }
  napi_value out;
  napi_create_int64(env, static_cast<int64_t>(h), &out);
  return out;
}

/** call(handle, class, method, argsJson): string(JSON) */
static napi_value Call(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4] = {nullptr, nullptr, nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc < 3 || argv[0] == nullptr || argv[1] == nullptr || argv[2] == nullptr) {
    return Err(env, "{\"ok\":false,\"error\":\"need handle/class/method\"}");
  }
  int64_t h = 0;
  napi_get_value_int64(env, argv[0], &h);
  std::string cls = GetStr(env, argv[1]);
  std::string mth = GetStr(env, argv[2]);
  std::string args = argc >= 4 ? GetStr(env, argv[3]) : "[]";

  char* p = nullptr;
  { std::lock_guard<std::mutex> lk(g_dexMutex); p = dexvm_call(static_cast<uint64_t>(h), cls.c_str(), mth.c_str(), args.c_str()); }
  napi_value out;
  if (p != nullptr) {
    napi_create_string_utf8(env, p, NAPI_AUTO_LENGTH, &out);
    dexvm_free_str(p);
  } else {
    napi_create_string_utf8(env, "{\"ok\":false}", NAPI_AUTO_LENGTH, &out);
  }
  return out;
}

/** destroy(handle): number */
static napi_value Destroy(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  int64_t h = 0;
  if (argc >= 1 && argv[0] != nullptr) napi_get_value_int64(env, argv[0], &h);
  napi_value out;
  int rc = 0;
  { std::lock_guard<std::mutex> lk(g_dexMutex); rc = dexvm_destroy(static_cast<uint64_t>(h)); }
  napi_create_int32(env, rc, &out);
  return out;
}


// ===== 异步 NAPI：大 dex 解析/调用移到 worker 线程，避免阻塞 ArkTS 主线程 =====
struct DexLoadJob {
  std::vector<uint8_t> data;
  uint64_t handle = 0;
  napi_async_work work = nullptr;
  napi_deferred deferred = nullptr;
};

static void DexLoadExecute(napi_env /*env*/, void* raw) {
  DexLoadJob* job = static_cast<DexLoadJob*>(raw);
  std::lock_guard<std::mutex> lk(g_dexMutex);
  job->handle = dexvm_load(job->data.empty() ? nullptr : job->data.data(), job->data.size());
}

static void DexLoadComplete(napi_env env, napi_status status, void* raw) {
  DexLoadJob* job = static_cast<DexLoadJob*>(raw);
  uint64_t h = (status == napi_ok) ? job->handle : 0;
  napi_value out;
  napi_create_int64(env, static_cast<int64_t>(h), &out);
  napi_resolve_deferred(env, job->deferred, out);
  napi_delete_async_work(env, job->work);
  delete job;
}

static napi_value LoadDexAsync(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value argv[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  DexLoadJob* job = new DexLoadJob();
  if (argc >= 1 && argv[0] != nullptr) {
    void* data = nullptr;
    size_t len = 0;
    if (napi_get_arraybuffer_info(env, argv[0], &data, &len) == napi_ok && data != nullptr && len > 0) {
      const uint8_t* p = static_cast<const uint8_t*>(data);
      job->data.assign(p, p + len);
    }
  }
  napi_value promise;
  napi_create_promise(env, &job->deferred, &promise);
  napi_value resName;
  napi_create_string_utf8(env, "dexLoad", NAPI_AUTO_LENGTH, &resName);
  if (napi_create_async_work(env, nullptr, resName, DexLoadExecute, DexLoadComplete,
                             job, &job->work) != napi_ok || job->work == nullptr) {
    napi_value zero;
    napi_create_int64(env, 0, &zero);
    napi_resolve_deferred(env, job->deferred, zero);
    delete job;
    return promise;
  }
  if (napi_queue_async_work(env, job->work) != napi_ok) {
    napi_value zero;
    napi_create_int64(env, 0, &zero);
    napi_resolve_deferred(env, job->deferred, zero);
    napi_delete_async_work(env, job->work);
    delete job;
  }
  return promise;
}

struct DexCallJob {
  uint64_t handle = 0;
  std::string cls;
  std::string mth;
  std::string args;
  std::string result;
  napi_async_work work = nullptr;
  napi_deferred deferred = nullptr;
};

static void DexCallExecute(napi_env /*env*/, void* raw) {
  DexCallJob* job = static_cast<DexCallJob*>(raw);
  std::lock_guard<std::mutex> lk(g_dexMutex);
  char* p = dexvm_call(job->handle, job->cls.c_str(), job->mth.c_str(), job->args.c_str());
  if (p != nullptr) {
    job->result = p;
    dexvm_free_str(p);
  } else {
    job->result = "{\"ok\":false}";
  }
}

static void DexCallComplete(napi_env env, napi_status status, void* raw) {
  DexCallJob* job = static_cast<DexCallJob*>(raw);
  const std::string text = (status == napi_ok) ? job->result : std::string("{\"ok\":false}");
  napi_value out;
  napi_create_string_utf8(env, text.c_str(), text.size(), &out);
  napi_resolve_deferred(env, job->deferred, out);
  napi_delete_async_work(env, job->work);
  delete job;
}

static napi_value CallAsync(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4] = {nullptr, nullptr, nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  DexCallJob* job = new DexCallJob();
  if (argc >= 1 && argv[0] != nullptr) {
    int64_t h = 0;
    napi_get_value_int64(env, argv[0], &h);
    job->handle = static_cast<uint64_t>(h);
  }
  job->cls = argc >= 2 ? GetStr(env, argv[1]) : "";
  job->mth = argc >= 3 ? GetStr(env, argv[2]) : "";
  job->args = argc >= 4 ? GetStr(env, argv[3]) : "[]";
  napi_value promise;
  napi_create_promise(env, &job->deferred, &promise);
  napi_value resName;
  napi_create_string_utf8(env, "dexCall", NAPI_AUTO_LENGTH, &resName);
  if (napi_create_async_work(env, nullptr, resName, DexCallExecute, DexCallComplete,
                             job, &job->work) != napi_ok || job->work == nullptr) {
    napi_value fail;
    napi_create_string_utf8(env, "{\"ok\":false}", NAPI_AUTO_LENGTH, &fail);
    napi_resolve_deferred(env, job->deferred, fail);
    delete job;
    return promise;
  }
  if (napi_queue_async_work(env, job->work) != napi_ok) {
    napi_value fail;
    napi_create_string_utf8(env, "{\"ok\":false}", NAPI_AUTO_LENGTH, &fail);
    napi_resolve_deferred(env, job->deferred, fail);
    napi_delete_async_work(env, job->work);
    delete job;
  }
  return promise;
}

/** version(): string */
static napi_value Version(napi_env env, napi_callback_info /*info*/) {
  napi_value out;
  napi_create_string_utf8(env, dexvm_version(), NAPI_AUTO_LENGTH, &out);
  return out;
}

/** registerNative(): number —— 预留，第 4 步填 TVBox shim */
static napi_value RegisterNative(napi_env env, napi_callback_info /*info*/) {
  napi_value out;
  napi_create_int32(env, dexvm_register_native(), &out);
  return out;
}

static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"loadDex", nullptr, LoadDex, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"loadDexAsync", nullptr, LoadDexAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"call", nullptr, Call, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"callAsync", nullptr, CallAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"destroy", nullptr, Destroy, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"version", nullptr, Version, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"registerNative", nullptr, RegisterNative, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

}  // namespace

extern "C" __attribute__((visibility("default"))) napi_value
napi_module_register_harmony(napi_env env, napi_value exports) {
  return Init(env, exports);
}
