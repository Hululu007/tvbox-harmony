/*
 * QuickJS NAPI bridge for HarmonyOS NEXT (API 26).
 *
 * 暴露给 ArkTS 的最小接口：
 *   create(id: string): number          —— 建一个独立 JS 上下文，返回句柄
 *   eval(h: number, code: string): string —— 在指定上下文执行 JS，返回 JSON 字符串结果
 *   call(h: number, name: string, argsJson: string): string —— 调用上下文里挂好的函数
 *   destroy(h: number): void
 *   version(): string
 *
 * 与 ArkWeb V8 方案的区别：同步执行、无隐藏 Web 组件、无轮询 —— 多源并发搜索不受限。
 * HTTP/HTTPS 由 C++ socket + mbedtls 同步实现。
 * 仍不支持 .class Java spider（那需要 JVM，QuickJS 只是 JS 引擎）。
 */
#include <napi/native_api.h>
#include <string>
#include <vector>
#include <chrono>
#include <atomic>
#include <map>
#include <mutex>
#include <condition_variable>
#include <thread>
#include <memory>
#include <arpa/inet.h>
#include <netdb.h>
#include <sys/socket.h>
#include <unistd.h>
#include <cstring>
#include <cstdlib>
#include <cctype>
#include <cstdio>
#include <sys/time.h>
#include <mbedtls/ssl.h>
#include <mbedtls/md.h>
#include <mbedtls/entropy.h>
#include <mbedtls/ctr_drbg.h>
#include <mbedtls/x509_crt.h>
#include "quickjs/quickjs.h"

// mbedtls 3.x 的会话拷贝是库内导出符号，但公开头未声明；手工补原型以启用客户端会话复用
extern "C" int mbedtls_ssl_session_copy(mbedtls_ssl_session *dst, const mbedtls_ssl_session *src);

namespace {

struct Ctx {
    std::mutex mutex;   // 同一 handle 可能被检测/播放并发调用，串行化 QuickJS 上下文
    JSRuntime *rt;
    JSContext *ctx;
    Ctx(JSRuntime *r, JSContext *c) : rt(r), ctx(c) {}
    Ctx(const Ctx &) = delete;
    Ctx &operator=(const Ctx &) = delete;
    ~Ctx() {
        if (ctx) JS_FreeContext(ctx);
        if (rt) JS_FreeRuntime(rt);
    }
};

// shared_ptr 保活：Eval/Call 取出后即使别的线程 Destroy 了，
// 上下文也不会在调用过程中被释放（以前是裸指针 + 无锁 → UAF）。
std::map<int, std::shared_ptr<Ctx>> g_contexts;
std::mutex g_mutex;
int g_next = 1;
napi_ref g_bridgeRef = nullptr;

std::string escapeJson(const std::string &s); // 前向声明

std::string jsToJsonString(JSContext *ctx, JSValueConst value) {
    JSValue str = JS_JSONStringify(ctx, value, JS_UNDEFINED, JS_UNDEFINED);
    if (JS_IsException(str)) {
        JSValue ex = JS_GetException(ctx);
        const char *msg = JS_ToCString(ctx, ex);
        std::string out = msg ? msg : "unknown error";
        if (msg) JS_FreeCString(ctx, msg);
        JS_FreeValue(ctx, ex);
        // 异常串原样当成功结果返回会破坏 JSON 且吞真错误；统一包成 error 对象
        return "{\"error\":\"" + escapeJson(out) + "\"}";
    }
    const char *s = JS_ToCString(ctx, str);
    std::string out = s ? s : "";
    if (s) JS_FreeCString(ctx, s);
    JS_FreeValue(ctx, str);
    return out;
}

std::string getException(JSContext *ctx) {
    JSValue ex = JS_GetException(ctx);
    const char *msg = JS_ToCString(ctx, ex);
    std::string out = msg ? msg : "unknown error";
    if (msg) JS_FreeCString(ctx, msg);
    JS_FreeValue(ctx, ex);
    return out;
}

napi_value napiString(napi_env env, const std::string &s) {
    napi_value out;
    napi_create_string_utf8(env, s.c_str(), s.length(), &out);
    return out;
}

/** JSON 字符串转义（用于把响应体塞进 JSON 返回） */
std::string escapeJson(const std::string &s) {
    std::string out;
    out.reserve(s.length() + 32);
    for (size_t i = 0; i < s.length(); i++) {
        unsigned char c = (unsigned char)s[i];
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char b[8];
                    snprintf(b, sizeof(b), "\\u%04x", c);
                    out += b;
                } else {
                    out += (char)c;
                }
        }
    }
    return out;
}

/** 从扁平 JSON 取字符串字段（optionsJson 用；不处理嵌套对象） */
std::string jsonField(const std::string &json, const std::string &key) {
    std::string pat = "\"" + key + "\"";
    size_t p = json.find(pat);
    if (p == std::string::npos) return "";
    size_t c = json.find(':', p + pat.length());
    if (c == std::string::npos) return "";
    size_t i = c + 1;
    while (i < json.length() && (json[i] == ' ' || json[i] == '\t')) i++;
    if (i >= json.length()) return "";
    if (json[i] == '"') {
        std::string out;
        size_t j = i + 1;
        while (j < json.length()) {
            if (json[j] == '\\' && j + 1 < json.length()) {
                char e = json[j + 1];
                if (e == 'n') out += '\n';
                else if (e == 'r') out += '\r';
                else if (e == 't') out += '\t';
                else out += e;
                j += 2;
                continue;
            }
            if (json[j] == '"') break;
            out += json[j];
            j++;
        }
        return out;
    }
    size_t j = i;
    while (j < json.length() && json[j] != ',' && json[j] != '}') j++;
    return json.substr(i, j - i);
}

/**
 * 把 optionsJson 里的 headers 对象转成 HTTP 头行。
 * 跳过 accept-encoding —— 本层不做解压，带上会让响应体变二进制乱码。
 */
std::string jsonHeaders(const std::string &json) {
    size_t p = json.find("\"headers\"");
    if (p == std::string::npos) return "";
    size_t ob = json.find('{', p);
    if (ob == std::string::npos) return "";
    int depth = 0;
    size_t cb = std::string::npos;
    for (size_t i = ob; i < json.length(); i++) {
        if (json[i] == '{') depth++;
        else if (json[i] == '}') { depth--; if (depth == 0) { cb = i; break; } }
    }
    if (cb == std::string::npos) return "";
    std::string block = json.substr(ob + 1, cb - ob - 1);
    std::string out;
    out.reserve(block.size() + 16);
    size_t i = 0;
    while (i < block.length()) {
        size_t q1 = block.find('"', i);
        if (q1 == std::string::npos) break;
        size_t q2 = block.find('"', q1 + 1);
        if (q2 == std::string::npos) break;
        std::string k = block.substr(q1 + 1, q2 - q1 - 1);
        size_t colon = block.find(':', q2);
        if (colon == std::string::npos) break;
        size_t q3 = block.find('"', colon);
        if (q3 == std::string::npos) break;
        std::string v;
        size_t q4 = q3 + 1;
        while (q4 < block.length()) {
            if (block[q4] == '\\' && q4 + 1 < block.length()) { v += block[q4 + 1]; q4 += 2; continue; }
            if (block[q4] == '"') break;
            v += block[q4];
            q4++;
        }
        std::string lower;
        lower.reserve(k.length());
        for (size_t z = 0; z < k.length(); z++) lower += (char)tolower((unsigned char)k[z]);
        if (!k.empty() && lower != "headers" && lower != "accept-encoding" &&
            lower != "content-length" && lower != "connection" && lower != "host") {
            out += k + ": " + v + "\r\n";
        }
        i = q4 + 1;
    }
    return out;
}

// 前向声明：QuickJS C 回调与 NAPI 导出共用的辅助函数
static std::string doBridgeCall(napi_env env, const std::string &name, const std::string &argsJson);
static std::string doHttpSync(napi_env env, const std::string &url, const std::string &optionsJson);
static std::string doHttpFullJson(const std::string &url, const std::string &optionsJson);

// ---- 跨线程桥：worker 线程调用 napi 桥函数必须切回主线程 ----
// evalAsync/callAsync 在 libuv worker 线程跑 QuickJS；脚本里的 __napiBridge
// （AES/gbk/sha/localSet 等）需要 napi_env，跨线程调 napi_call_function 是未定义行为会崩。
// 这里用 napi_threadsafe_function 把调用调度回主线程 + 条件变量同步等待结果。
struct BridgeRequest {
    std::string name;
    std::string args;
    std::string result;
    bool done = false;
    std::mutex mtx;
    std::condition_variable cv;
};
static napi_threadsafe_function g_bridgeTsfn = nullptr;
static std::thread::id g_mainThreadId;
static std::mutex g_bridgeTsfnMutex;

// 主线程 tsfn 回调：执行真正的 napi_call_function 并唤醒等待的 worker 线程
static void BridgeCallOnMainThread(napi_env env, napi_value js_callback,
                                   void *context, void *data);

/** QuickJS 全局函数：__napiBridge(name, argsJson) */
static JSValue JsNativeBridge(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    if (argc < 2) return JS_NewString(ctx, "");
    const char *n = JS_ToCString(ctx, argv[0]);
    const char *a = JS_ToCString(ctx, argv[1]);
    napi_env env = static_cast<napi_env>(JS_GetRuntimeOpaque(JS_GetRuntime(ctx)));
    std::string out;
    if (n && a && env) out = doBridgeCall(env, n, a);
    if (n) JS_FreeCString(ctx, n);
    if (a) JS_FreeCString(ctx, a);
    return JS_NewString(ctx, out.c_str());
}

/** QuickJS 全局函数：__napiHttp(url, optionsJson) */
static JSValue JsNativeHttp(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    if (argc < 1) return JS_NewString(ctx, "");
    const char *u = JS_ToCString(ctx, argv[0]);
    const char *o = argc > 1 ? JS_ToCString(ctx, argv[1]) : nullptr;
    napi_env env = static_cast<napi_env>(JS_GetRuntimeOpaque(JS_GetRuntime(ctx)));
    std::string out;
    if (u && env) out = doHttpSync(env, u, o ? o : "{}");
    if (u) JS_FreeCString(ctx, u);
    if (o) JS_FreeCString(ctx, o);
    return JS_NewString(ctx, out.c_str());
}

/** QuickJS 全局函数：__napiHttpFull(url, optionsJson) → {code, headers, content} */
static JSValue JsNativeHttpFull(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    if (argc < 1) return JS_NewString(ctx, "{}");
    const char *u = JS_ToCString(ctx, argv[0]);
    const char *o = argc > 1 ? JS_ToCString(ctx, argv[1]) : nullptr;
    napi_env env = static_cast<napi_env>(JS_GetRuntimeOpaque(JS_GetRuntime(ctx)));
    std::string out;
    if (u && env) out = doHttpFullJson(u, o ? o : "{}");
    if (u) JS_FreeCString(ctx, u);
    if (o) JS_FreeCString(ctx, o);
    return JS_NewString(ctx, out.c_str());
}

/** 在新建的 QuickJS 上下文里注册 __napiBridge / __napiHttp / __napiHttpFull */
static void registerQuickJsBridge(JSContext *ctx, napi_env env) {
    JS_SetRuntimeOpaque(JS_GetRuntime(ctx), env);
    JSValue b = JS_NewCFunction(ctx, JsNativeBridge, "__napiBridge", 2);
    JSValue h = JS_NewCFunction(ctx, JsNativeHttp, "__napiHttp", 2);
    JSValue f = JS_NewCFunction(ctx, JsNativeHttpFull, "__napiHttpFull", 2);
    JSValue g = JS_GetGlobalObject(ctx);
    JS_SetPropertyStr(ctx, g, "__napiBridge", b);
    JS_SetPropertyStr(ctx, g, "__napiHttp", h);
    JS_SetPropertyStr(ctx, g, "__napiHttpFull", f);
    JS_FreeValue(ctx, g);
}

/** ArkTS 注册包含原生函数的对象（pdfh/pd/pdfa/aesX/md5/base64/http 等） */
napi_value RegisterBridge(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1) return nullptr;
    {
        std::lock_guard<std::mutex> lk(g_mutex);
        if (g_bridgeRef) napi_delete_reference(env, g_bridgeRef);
        napi_create_reference(env, args[0], 1, &g_bridgeRef);
    }
    // 记录主线程；创建线程安全函数供 worker 线程的桥调用切回主线程执行。
    g_mainThreadId = std::this_thread::get_id();
    {
        std::lock_guard<std::mutex> lk(g_bridgeTsfnMutex);
        if (g_bridgeTsfn == nullptr) {
            napi_value resource = nullptr;
            napi_create_string_utf8(env, "QjsBridgeCall", NAPI_AUTO_LENGTH, &resource);
            napi_status st = napi_create_threadsafe_function(env, nullptr, nullptr, resource,
                0, 1, nullptr, nullptr, nullptr, BridgeCallOnMainThread, &g_bridgeTsfn);
            if (st != napi_ok) g_bridgeTsfn = nullptr;
        }
    }
    return nullptr;
}

/** 从 ArkTS 桥对象同步调用一个原生函数；argsJson 作为单个 JSON 字符串参数传入 */
static std::string doDirectBridgeCall(napi_env env, const std::string &name, const std::string &aj) {
    napi_ref ref = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_mutex);
        ref = g_bridgeRef;
    }
    if (!ref) return "";
    napi_value bridge;
    napi_get_reference_value(env, ref, &bridge);
    napi_value fn;
    if (napi_get_named_property(env, bridge, name.c_str(), &fn) != napi_ok) {
        return "";
    }
    napi_valuetype t;
    napi_typeof(env, fn, &t);
    if (t != napi_function) return "";
    napi_value arg, ret;
    napi_create_string_utf8(env, aj.c_str(), aj.length(), &arg);
    if (napi_call_function(env, bridge, fn, 1, &arg, &ret) != napi_ok) {
        napi_value ex;
        napi_get_and_clear_last_exception(env, &ex);
        return "";
    }
    size_t rlen = 0;
    napi_get_value_string_utf8(env, ret, nullptr, 0, &rlen);
    std::string result(rlen + 1, '\0');
    napi_get_value_string_utf8(env, ret, &result[0], rlen + 1, nullptr);
    result.resize(rlen);
    return result;
}

/** 主线程 tsfn 回调：在 napi 主线程执行桥调用，结果写回并唤醒 worker */
static void BridgeCallOnMainThread(napi_env env, napi_value js_callback,
                                   void *context, void *data) {
    (void)js_callback; (void)context;
    BridgeRequest *req = static_cast<BridgeRequest *>(data);
    if (req == nullptr) return;
    std::string result = doDirectBridgeCall(env, req->name, req->args);
    {
        std::lock_guard<std::mutex> lk(req->mtx);
        req->result = result;
        req->done = true;
    }
    req->cv.notify_one();
    // 主线程写完并唤醒后释放请求对象；worker 只在 done=true 时读 result，无 UAF。
    delete req;
}

/** 从 JSON 字符串数组里取第一个字符串（桥参数形如 ["xxx"]） */
static std::string firstStringArg(const std::string &aj) {
    size_t q = aj.find('"');
    if (q == std::string::npos) return "";
    size_t e = aj.find('"', q + 1);
    if (e == std::string::npos) return "";
    std::string raw = aj.substr(q + 1, e - q - 1);
    // 处理常见转义（\n \" \\）；源脚本签名输入一般无复杂转义
    std::string out;
    out.reserve(raw.length());
    for (size_t i = 0; i < raw.length(); i++) {
        if (raw[i] == '\\' && i + 1 < raw.length()) {
            char c = raw[++i];
            if (c == 'n') out += '\n';
            else if (c == 'r') out += '\r';
            else if (c == 't') out += '\t';
            else if (c == 'b') out += '\b';
            else if (c == 'f') out += '\f';
            else if (c == 'u' && i + 4 < raw.length()) {
                // \uXXXX → UTF-8（与 JSON.parse 一致）
                unsigned int cp = 0;
                for (int k = 0; k < 4; k++) {
                    char h = raw[++i];
                    cp <<= 4;
                    if (h >= '0' && h <= '9') cp |= (h - '0');
                    else if (h >= 'a' && h <= 'f') cp |= (h - 'a' + 10);
                    else if (h >= 'A' && h <= 'F') cp |= (h - 'A' + 10);
                }
                if (cp < 0x80) out += static_cast<char>(cp);
                else if (cp < 0x800) {
                    out += static_cast<char>(0xC0 | (cp >> 6));
                    out += static_cast<char>(0x80 | (cp & 0x3F));
                } else {
                    out += static_cast<char>(0xE0 | (cp >> 12));
                    out += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
                    out += static_cast<char>(0x80 | (cp & 0x3F));
                }
            }
            else out += c;
        } else out += raw[i];
    }
    return out;
}

/**
 * 纯计算桥的 native 快速路径（P0-1 配套性能优化）：
 * md5/sha1/sha256 是搜索脚本签名计算的高频调用。若每次都走 tsfn 切回主线程，
 * 搜索时 12 源并发会让主线程事件循环被桥回调占满，worker 阻塞等待 → 搜索变慢。
 * 这些算法无需 napi（纯计算），直接用 mbedtls 在 worker 线程本地算，零往返。
 */
static bool nativeFastHash(const std::string &name, const std::string &aj, std::string *out) {
    mbedtls_md_type_t type;
    if (name == "md5") type = MBEDTLS_MD_MD5;
    else if (name == "sha1") type = MBEDTLS_MD_SHA1;
    else if (name == "sha256") type = MBEDTLS_MD_SHA256;
    else return false;
    const mbedtls_md_info_t *info = mbedtls_md_info_from_type(type);
    if (info == nullptr) return false;
    std::string input = firstStringArg(aj);
    unsigned char digest[64] = {0};
    if (mbedtls_md(info, reinterpret_cast<const unsigned char *>(input.data()),
                   input.length(), digest) != 0) return false;
    int dlen = mbedtls_md_get_size(info);
    static const char *hex = "0123456789abcdef";
    std::string result;
    result.reserve(dlen * 2);
    for (int i = 0; i < dlen; i++) {
        result += hex[(digest[i] >> 4) & 0xf];
        result += hex[digest[i] & 0xf];
    }
    *out = result;
    return true;
}

/**
 * 统一入口：主线程直接调；worker 线程经 tsfn 切回主线程并同步等待。
 * 严禁在 worker 线程直接 napi_call_function（env 属主线程，跨线程未定义行为会崩）。
 * 纯计算哈希优先走 native 快速路径，避免每次桥调用都跨线程往返。
 */
static std::string doBridgeCall(napi_env env, const std::string &name, const std::string &aj) {
    std::string fastOut;
    if (nativeFastHash(name, aj, &fastOut)) return fastOut;
    if (std::this_thread::get_id() == g_mainThreadId) {
        return doDirectBridgeCall(env, name, aj);
    }
    napi_threadsafe_function tsfn = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_bridgeTsfnMutex);
        tsfn = g_bridgeTsfn;
    }
    if (tsfn == nullptr) return "";  // 未注册桥：能力降级，不崩
    BridgeRequest *req = new BridgeRequest();
    req->name = name;
    req->args = aj;
    napi_status st = napi_call_threadsafe_function(tsfn, req, napi_tsfn_nonblocking);
    if (st != napi_ok) { delete req; return ""; }
    std::unique_lock<std::mutex> lk(req->mtx);
    // 主线程事件循环空闲时会处理 tsfn 回调；加超时兜底防止主线程异常导致永久等待。
    // 超时后不 delete（留给回调释放），只返回空串，避免与回调写 result 竞争。
    bool ok = req->cv.wait_for(lk, std::chrono::seconds(10), [req]() { return req->done; });
    if (!ok) return "";
    return req->result;
}

/** NAPI 导出：桥接调用（供 ArkTS 侧调试/直接调用） */
napi_value BridgeCall(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) return napiString(env, "");
    size_t nlen = 0, alen = 0;
    napi_get_value_string_utf8(env, args[0], nullptr, 0, &nlen);
    std::string name(nlen + 1, '\0');
    napi_get_value_string_utf8(env, args[0], &name[0], nlen + 1, nullptr);
    name.resize(nlen);
    napi_get_value_string_utf8(env, args[1], nullptr, 0, &alen);
    std::string aj(alen + 1, '\0');
    napi_get_value_string_utf8(env, args[1], &aj[0], alen + 1, nullptr);
    aj.resize(alen);
    return napiString(env, doBridgeCall(env, name, aj));
}

/** 同步 HTTP（仅 http:// 明文；https 需 TLS，由 ArkTS 侧异步桥处理） */
// ---- mbedtls 同步 TLS I/O ----
static int tlsSend(void *ctx, const unsigned char *buf, size_t len) {
    int fd = *static_cast<int *>(ctx);
    int n = static_cast<int>(send(fd, buf, len, 0));
    if (n < 0) return MBEDTLS_ERR_SSL_WANT_WRITE;
    return n;
}
static int tlsRecv(void *ctx, unsigned char *buf, size_t len) {
    int fd = *static_cast<int *>(ctx);
    int n = static_cast<int>(recv(fd, buf, len, 0));
    if (n < 0) return MBEDTLS_ERR_SSL_WANT_READ;
    return n;
}

/**
 * 按「DNS 解析后的地址」判私网 —— 只判字面 IP 挡不住 127.0.0.1.nip.io
 * 这类指向内网的域名。书源脚本可控 URL，必须在 connect 之前拦住。
 */
static bool isPrivateAddr(const struct sockaddr *sa) {
    if (sa == nullptr) return true;
    if (sa->sa_family == AF_INET) {
        const uint32_t ip = ntohl(reinterpret_cast<const struct sockaddr_in *>(sa)->sin_addr.s_addr);
        const uint32_t a = ip >> 24, b = (ip >> 16) & 0xff;
        if (a == 0 || a == 10 || a == 127) return true;        // 0/8, 10/8, 127/8
        if (a == 172 && b >= 16 && b <= 31) return true;       // 172.16/12
        if (a == 192 && b == 168) return true;                 // 192.168/16
        if (a == 169 && b == 254) return true;                 // 169.254/16
        if (a == 100 && b >= 64 && b <= 127) return true;      // 100.64/10 CGNAT
        return false;
    }
    if (sa->sa_family == AF_INET6) {
        const uint8_t *p = reinterpret_cast<const struct sockaddr_in6 *>(sa)->sin6_addr.s6_addr;
        if (p[0] == 0 && p[1] == 0 && p[2] == 0 && p[3] == 0 && p[4] == 0 &&
            p[5] == 0 && p[6] == 0 && p[7] == 0 && p[8] == 0 && p[9] == 0 &&
            p[10] == 0 && p[11] == 0 && p[12] == 0 && p[13] == 0 && p[14] == 0 &&
            (p[15] == 0 || p[15] == 1)) return true;           // :: / ::1
        if ((p[0] & 0xfe) == 0xfc) return true;                // fc00::/7 ULA
        if (p[0] == 0xfe && (p[1] & 0xc0) == 0x80) return true; // fe80::/10 link-local
        return false;
    }
    return true;  // 未知地址族一律拒绝
}

/** 同步请求：tls=true 走 mbedtls，否则明文 socket */
struct HttpResponse {
    int code = 0;
    std::string headers;
    std::string body;
};

// 应用自带 CA bundle 的路径（HarmonyOS 上 /etc/ssl/* 对应用不可读，默认路径都打不开）
static std::string g_caBundlePath = "";

// JS 执行超时：所有 qjs eval/call 都发生在 ArkTS 单 JS 线程，thread_local 足够隔离。
// 恶意/死循环脚本在截止时间后被 QuickJS 中断，避免整个应用被卡死。
static thread_local int64_t g_jsDeadlineUs = 0;
static int JsDeadlineInterrupt(JSContext *ctx, void *opaque) {
    (void)ctx; (void)opaque;
    if (g_jsDeadlineUs <= 0) return 0;
    int64_t now = std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
    return now >= g_jsDeadlineUs ? 1 : 0;
}
struct JsDeadlineGuard {
    int64_t prev;
    explicit JsDeadlineGuard(int timeoutMs) : prev(g_jsDeadlineUs) {
        g_jsDeadlineUs = std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count() + (int64_t)timeoutMs * 1000;
    }
    ~JsDeadlineGuard() { g_jsDeadlineUs = prev; }
};
static std::atomic<int64_t> g_jsCallTimeoutMs{15000};


// TLS 全局配置：CA 证书解析/DRBG seed/SSL config 只做一次，避免每个请求重复解析 216KB bundle
static mbedtls_x509_crt g_tlsCa{};
static mbedtls_ssl_config g_tlsConf{};
static mbedtls_entropy_context g_tlsEntropy{};
static mbedtls_ctr_drbg_context g_tlsDrbg{};
// 客户端 TLS 会话复用：命中缓存可省去一次完整握手（检测期 12 并发尤其明显）
struct ClientSessionEntry {
    mbedtls_ssl_session session;
    std::chrono::steady_clock::time_point expires;
    bool valid = false;
};
static std::mutex g_clientSessionMutex;
static std::map<std::string, ClientSessionEntry> g_clientSessions;
static bool g_tlsConfigured = false;
static std::mutex g_tlsMutex;
static int tlsRandom(void *opaque, unsigned char *buf, size_t len) {
    (void)opaque;
    std::lock_guard<std::mutex> lk(g_tlsMutex);
    return mbedtls_ctr_drbg_random(&g_tlsDrbg, buf, len);
}
static bool copyClientSession(const std::string &key, mbedtls_ssl_session *out) {
    std::lock_guard<std::mutex> lk(g_clientSessionMutex);
    auto it = g_clientSessions.find(key);
    if (it == g_clientSessions.end() || !it->second.valid ||
        std::chrono::steady_clock::now() >= it->second.expires) return false;
    return mbedtls_ssl_session_copy(out, &it->second.session) == 0;
}
static void saveClientSession(const std::string &key, const mbedtls_ssl_session *src) {
    std::lock_guard<std::mutex> lk(g_clientSessionMutex);
    auto &e = g_clientSessions[key];
    if (e.valid) mbedtls_ssl_session_free(&e.session);
    mbedtls_ssl_session_init(&e.session);
    if (mbedtls_ssl_session_copy(&e.session, src) == 0) {
        e.valid = true;
        e.expires = std::chrono::steady_clock::now() + std::chrono::seconds(300);
    } else {
        e.valid = false;
    }
    if (g_clientSessions.size() > 64) {
        const auto now = std::chrono::steady_clock::now();
        for (auto it = g_clientSessions.begin(); it != g_clientSessions.end(); ) {
            if (!it->second.valid || now >= it->second.expires) {
                if (it->second.valid) mbedtls_ssl_session_free(&it->second.session);
                it = g_clientSessions.erase(it);
            } else {
                ++it;
            }
        }
    }
}
static bool ensureTlsConfigured() {
    std::lock_guard<std::mutex> lk(g_tlsMutex);
    if (g_tlsConfigured) return true;
    mbedtls_x509_crt_init(&g_tlsCa);
    mbedtls_ssl_config_init(&g_tlsConf);
    mbedtls_entropy_init(&g_tlsEntropy);
    mbedtls_ctr_drbg_init(&g_tlsDrbg);
    const char *seed = "tvbox-qjs-http";
    if (mbedtls_ctr_drbg_seed(&g_tlsDrbg, mbedtls_entropy_func, &g_tlsEntropy,
                              (const unsigned char *)seed, strlen(seed)) != 0) return false;
    if (mbedtls_ssl_config_defaults(&g_tlsConf, MBEDTLS_SSL_IS_CLIENT,
                                    MBEDTLS_SSL_TRANSPORT_STREAM,
                                    MBEDTLS_SSL_PRESET_DEFAULT) != 0) return false;
    bool caLoaded = false;
    if (!g_caBundlePath.empty()) {
        int arc = mbedtls_x509_crt_parse_file(&g_tlsCa, g_caBundlePath.c_str());
        if (arc == 0 || (arc > 0 && g_tlsCa.version != 0)) caLoaded = true;
    }
    if (!caLoaded) {
        static const char *CA_PATHS[] = {
            "/etc/ssl/cert.pem",
            "/etc/ssl/certs/ca-certificates.crt",
            "/system/etc/ssl/certs/ca-certificates.crt",
            "/system/etc/ssl/cert.pem",
        };
        for (const char *caPath : CA_PATHS) {
            int arc = mbedtls_x509_crt_parse_file(&g_tlsCa, caPath);
            if (arc == 0 || (arc > 0 && g_tlsCa.version != 0)) { caLoaded = true; break; }
        }
    }
    if (!caLoaded) return false; // fail-closed：没 CA 就不做 HTTPS
    mbedtls_ssl_conf_ca_chain(&g_tlsConf, &g_tlsCa, nullptr);
    mbedtls_ssl_conf_authmode(&g_tlsConf, MBEDTLS_SSL_VERIFY_REQUIRED);
    mbedtls_ssl_conf_rng(&g_tlsConf, tlsRandom, nullptr);
    g_tlsConfigured = true;
    return true;
}

// DNS 短缓存：避免每次 QuickJS 请求都重新 getaddrinfo（仍然只缓存非内网地址）
struct DnsAddr {
    sockaddr_storage addr;
    socklen_t len;
    int family;
    int socktype;
    int protocol;
};
struct DnsCacheEntry {
    std::chrono::steady_clock::time_point expires;
    std::vector<DnsAddr> addrs;
};
// DNS 按 host:port single-flight：12 并发打同一域名时只做一次 getaddrinfo
struct DnsInflight {
    std::mutex m;
    std::condition_variable cv;
    bool done = false;
    bool ok = false;
    std::vector<DnsAddr> addrs;
};
static std::mutex g_dnsMutex;
static std::map<std::string, DnsCacheEntry> g_dnsCache;
static std::mutex g_dnsInflightMutex;
static std::map<std::string, std::shared_ptr<DnsInflight>> g_dnsInflight;
static const int kDnsTtlSec = 60;

static bool resolveAllowedAddrs(const std::string &host, const std::string &port,
                                std::vector<DnsAddr> &out) {
    struct addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = nullptr;
    if (getaddrinfo(host.c_str(), port.c_str(), &hints, &res) != 0) return false;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        if (isPrivateAddr(ai->ai_addr)) continue;
        if (ai->ai_addrlen > sizeof(sockaddr_storage)) continue;
        DnsAddr da{};
        memcpy(&da.addr, ai->ai_addr, ai->ai_addrlen);
        da.len = ai->ai_addrlen;
        da.family = ai->ai_family;
        da.socktype = ai->ai_socktype;
        da.protocol = ai->ai_protocol;
        out.push_back(da);
    }
    freeaddrinfo(res);
    return !out.empty();
}

static bool resolveCached(const std::string &host, const std::string &port,
                          std::vector<DnsAddr> &out) {
    const std::string key = host + ":" + port;
    const auto now = std::chrono::steady_clock::now();
    {
        std::lock_guard<std::mutex> lk(g_dnsMutex);
        auto it = g_dnsCache.find(key);
        if (it != g_dnsCache.end() && now < it->second.expires) {
            out = it->second.addrs;
            return true;
        }
    }
    std::shared_ptr<DnsInflight> flight;
    bool leader = false;
    {
        std::lock_guard<std::mutex> lk(g_dnsInflightMutex);
        auto it = g_dnsInflight.find(key);
        if (it != g_dnsInflight.end()) {
            flight = it->second;
        } else {
            flight = std::make_shared<DnsInflight>();
            g_dnsInflight[key] = flight;
            leader = true;
        }
    }
    if (!leader) {
        std::unique_lock<std::mutex> lk(flight->m);
        if (!flight->cv.wait_for(lk, std::chrono::milliseconds(2500),
                                 [&flight]() { return flight->done; })) return false;
        out = flight->addrs;
        return flight->ok;
    }
    bool ok = resolveAllowedAddrs(host, port, out);
    if (ok) {
        std::lock_guard<std::mutex> lk(g_dnsMutex);
        if (g_dnsCache.size() > 512) g_dnsCache.clear();
        g_dnsCache[key] = DnsCacheEntry{
            std::chrono::steady_clock::now() + std::chrono::seconds(kDnsTtlSec), out};
    }
    {
        std::lock_guard<std::mutex> lk(flight->m);
        flight->ok = ok;
        flight->addrs = out;
        flight->done = true;
    }
    flight->cv.notify_all();
    {
        std::lock_guard<std::mutex> lk(g_dnsInflightMutex);
        auto it = g_dnsInflight.find(key);
        if (it != g_dnsInflight.end() && it->second == flight) g_dnsInflight.erase(it);
    }
    return ok;
}

static void invalidateDns(const std::string &host, const std::string &port) {
    std::lock_guard<std::mutex> lk(g_dnsMutex);
    g_dnsCache.erase(host + ":" + port);
}

// HTTP 超时：全源检测时临时收紧到 2.5s，避免同步 HTTP 卡住 ArkTS 主线程触发系统 3s 冻结杀进程
static std::atomic<int64_t> g_httpTimeoutMs{12000};

static void setSockTimeout(int fd, int64_t ms) {
    if (ms <= 0) ms = 1;
    struct timeval tv{};
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (ms % 1000) * 1000;
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
}

struct SslSessionGuard {
    mbedtls_ssl_session session;
    SslSessionGuard() { mbedtls_ssl_session_init(&session); }
    ~SslSessionGuard() { mbedtls_ssl_session_free(&session); }
};

static HttpResponse fetchUrl(const std::string &hostport, const std::string &host,
                             const std::string &port, const std::string &path, bool tls,
                             const std::string &method, const std::string &extraHeaders,
                             const std::string &reqBody) {
    HttpResponse hr;
    // 绝对截止时间：SO_RCVTIMEO 只限制单次 recv，慢速滴流响应必须整体掐断。
    // 12s：检测/搜索的硬超时是 10~15s，缩短后底层请求不会长时间挂在后台。
    const int64_t kHttpTimeoutMs = g_httpTimeoutMs.load();
    const auto httpDeadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(kHttpTimeoutMs);
    const size_t kMaxBodyBytes = 16 * 1024 * 1024;
    std::vector<DnsAddr> addrs;
    if (!resolveCached(host, port, addrs)) {
        hr.body = "blocked: host resolves to a private address";
        return hr;
    }
    int fd = -1;
    for (const DnsAddr &da : addrs) {
        fd = socket(da.family, da.socktype, da.protocol);
        if (fd < 0) continue;
        // 单次 recv/send 也必须受总截止时间约束：TLS 握手阶段单独收紧，
        // 避免慢握手让一次 drpy 调用卡住主线程 >3s 触发系统冻结杀进程。
        setSockTimeout(fd, kHttpTimeoutMs);
        if (connect(fd, reinterpret_cast<const struct sockaddr *>(&da.addr), da.len) == 0) break;
        close(fd); fd = -1;
    }
    if (fd < 0) {
        invalidateDns(host, port);
        hr.body = "blocked: host resolves to a private address";
        return hr;
    }

    mbedtls_ssl_context ssl{};
    bool sslInited = false;
    bool tlsReady = false;
    if (tls) {
        // 全局 CA/config/DRBG 只初始化一次（见 ensureTlsConfigured）
        if (!ensureTlsConfigured()) {
            hr.body = "TLS CA not available: certificate verification refused";
            goto cleanup;
        }
        mbedtls_ssl_init(&ssl);
        sslInited = true;
        if (mbedtls_ssl_setup(&ssl, &g_tlsConf) != 0) goto cleanup;
        mbedtls_ssl_set_bio(&ssl, &fd, tlsSend, tlsRecv, nullptr);
        mbedtls_ssl_set_hostname(&ssl, host.c_str());
        // 复用同 hostport 的会话（TLS 1.2 session id / TLS 1.3 ticket）
        SslSessionGuard saved;
        if (copyClientSession(hostport, &saved.session)) {
            mbedtls_ssl_set_session(&ssl, &saved.session);
        }
        // 握手纳入总截止：按剩余时间收紧 socket 超时，检测期（2.5s）握手上限 2s，
        // 避免 mbedtls_ssl_handshake 内部多次 recv 累积超出 httpDeadline。
        int64_t handshakeRemain = std::chrono::duration_cast<std::chrono::milliseconds>(
            httpDeadline - std::chrono::steady_clock::now()).count();
        if (handshakeRemain <= 0) goto cleanup;
        int64_t handshakeCap = (kHttpTimeoutMs <= 2500) ? 2000 : 4000;
        setSockTimeout(fd, handshakeRemain < handshakeCap ? handshakeRemain : handshakeCap);
        if (mbedtls_ssl_handshake(&ssl) != 0) goto cleanup;
        if (std::chrono::steady_clock::now() >= httpDeadline) goto cleanup;
        // 保存协商出的会话供下次连接复用（失败静默忽略，不影响本次请求）
        {
            SslSessionGuard negotiated;
            if (mbedtls_ssl_get_session(&ssl, &negotiated.session) == 0) {
                saveClientSession(hostport, &negotiated.session);
            }
        }
        // 握手后恢复为总截止时间剩余值，继续约束请求/响应读写
        int64_t bodyRemain = std::chrono::duration_cast<std::chrono::milliseconds>(
            httpDeadline - std::chrono::steady_clock::now()).count();
        if (bodyRemain <= 0) goto cleanup;
        setSockTimeout(fd, bodyRemain);
        tlsReady = true;
    } else {
        int64_t bodyRemain = std::chrono::duration_cast<std::chrono::milliseconds>(
            httpDeadline - std::chrono::steady_clock::now()).count();
        if (bodyRemain <= 0) goto cleanup;
        setSockTimeout(fd, bodyRemain);
    }

    {
        std::string m = method.empty() ? "GET" : method;
        std::string req = m + " " + path + " HTTP/1.1\r\nHost: " + hostport + "\r\n";
        req += "User-Agent: Mozilla/5.0\r\nAccept: */*\r\nConnection: close\r\n";
        if (!extraHeaders.empty()) req += extraHeaders;
        if (!reqBody.empty()) req += "Content-Length: " + std::to_string(reqBody.length()) + "\r\n";
        req += "\r\n";
        if (!reqBody.empty()) req += reqBody;
        const unsigned char *p = (const unsigned char *)req.c_str();
        size_t left = req.length();
        while (left > 0) {
            if (std::chrono::steady_clock::now() >= httpDeadline) { hr.body = "HTTP deadline exceeded"; goto cleanup; }
            int n = tls ? mbedtls_ssl_write(&ssl, p, left) : (int)send(fd, p, left, 0);
            if (n <= 0) break;
            p += n; left -= n;
        }
        std::string resp;
        char buf[8192];
        while (true) {
            if (std::chrono::steady_clock::now() >= httpDeadline) { hr.body = "HTTP deadline exceeded"; goto cleanup; }
            int n = tls ? mbedtls_ssl_read(&ssl, (unsigned char *)buf, sizeof(buf))
                        : (int)recv(fd, buf, sizeof(buf), 0);
            if (n <= 0) break;
            if (resp.size() + (size_t)n > kMaxBodyBytes) { hr.body = "HTTP body too large"; goto cleanup; }
            resp.append(buf, n);
        }
        size_t pos = resp.find("\r\n\r\n");
        if (pos == std::string::npos) goto cleanup;
        hr.headers.assign(resp, 0, pos);
        {
            size_t sp = hr.headers.find(' ');
            if (sp != std::string::npos) hr.code = atoi(hr.headers.c_str() + sp + 1);
        }
        if (resp.find("Transfer-Encoding: chunked") != std::string::npos ||
            resp.find("transfer-encoding: chunked") != std::string::npos) {
            // 直接在 resp 后半段按 chunk 解析到 hr.body，省掉 body/out 两次整包 copy
            hr.body.reserve(resp.size() - pos);
            size_t q = pos + 4;
            while (q < resp.length()) {
                size_t eol = resp.find("\r\n", q);
                if (eol == std::string::npos) break;
                size_t cl = strtol(resp.substr(q, eol - q).c_str(), nullptr, 16);
                if (cl == 0) break;
                q = eol + 2;
                if (q + cl > resp.length()) break;
                hr.body.append(resp, q, cl);
                q += cl + 2;
            }
        } else {
            // 非 chunked：原地 erase 头后 move，避免 substr 再分配一份响应体
            resp.erase(0, pos + 4);
            hr.body = std::move(resp);
        }
        if (tlsReady) mbedtls_ssl_close_notify(&ssl);
        // 必须统一走 cleanup：ssl/conf/drbg/entropy/cacert 都要释放。
        // 以前这里直接 return，正常 HTTPS 请求每次都泄漏这五个上下文。
        goto cleanup;
    }
cleanup:
    // 只要 mbedtls_ssl_init 调过（tls==true），setup/handshake 失败也要释放 ssl；
    // CA/config/DRBG 是进程级全局缓存，不随请求释放。
    if (sslInited) mbedtls_ssl_free(&ssl);
    close(fd);
    return hr;
}

static HttpResponse doHttpFull(const std::string &url, const std::string &optionsJson) {
    HttpResponse hr;
    bool tls = url.rfind("https://", 0) == 0;
    const std::string prefix = tls ? "https://" : "http://";
    if (url.rfind(prefix, 0) != 0) return hr;
    std::string rest = url.substr(prefix.length());
    size_t slash = rest.find('/');
    std::string hostport = slash == std::string::npos ? rest : rest.substr(0, slash);
    std::string path = slash == std::string::npos ? "/" : rest.substr(slash);
    std::string host = hostport, port = tls ? "443" : "80";
    size_t colon = hostport.find(':');
    if (colon != std::string::npos) {
        host = hostport.substr(0, colon);
        port = hostport.substr(colon + 1);
    }
    std::string method = jsonField(optionsJson, "method");
    std::string body = jsonField(optionsJson, "body");
    if (body.empty()) body = jsonField(optionsJson, "data");
    std::string hdrs = jsonHeaders(optionsJson);
    return fetchUrl(hostport, host, port, path, tls, method, hdrs, body);
}

static std::string doHttpSync(napi_env env, const std::string &url, const std::string &optionsJson) {
    (void)env;
    return doHttpFull(url, optionsJson).body;
}

/** 完整响应：{code, headers:{k:v}, content} —— 给 drpy 的 req(url,obj) 用 */
static std::string doHttpFullJson(const std::string &url, const std::string &optionsJson) {
    HttpResponse hr = doHttpFull(url, optionsJson);
    std::string hdrJson = "{";
    bool first = true;
    size_t p = 0;
    while (p < hr.headers.length()) {
        size_t eol = hr.headers.find("\r\n", p);
        if (eol == std::string::npos) break;
        std::string line = hr.headers.substr(p, eol - p);
        p = eol + 2;
        size_t c = line.find(':');
        if (c == std::string::npos) continue;
        std::string k = line.substr(0, c);
        std::string v = line.substr(c + 1);
        while (!v.empty() && (v[0] == ' ' || v[0] == '\t')) v.erase(0, 1);
        std::string lower;
        lower.reserve(k.length());
        for (size_t z = 0; z < k.length(); z++) lower += (char)tolower((unsigned char)k[z]);
        if (lower == "set-cookie" && hdrJson.length() > 1) {
            // 多个 Set-Cookie 合并成一条（drpy 侧按 ; 拆分用）
            hdrJson += ",\"Set-Cookie\":\"" + escapeJson(v) + "\"";
            continue;
        }
        if (!first) hdrJson += ",";
        hdrJson += "\"" + escapeJson(k) + "\":\"" + escapeJson(v) + "\"";
        first = false;
    }
    hdrJson += "}";
    std::string out;
    out.reserve(hdrJson.size() + hr.body.size() + 64);
    out += "{\"code\":";
    out += std::to_string(hr.code);
    out += ",\"headers\":";
    out += hdrJson;
    out += ",\"content\":\"";
    out += escapeJson(hr.body);
    out += "\"}";
    return out;
}

napi_value Create(napi_env env, napi_callback_info info) {
    size_t argc = 0;
    napi_get_cb_info(env, info, &argc, nullptr, nullptr, nullptr);
    JSRuntime *rt = JS_NewRuntime();
    if (!rt) return nullptr;
    JSContext *ctx = JS_NewContext(rt);
    if (!ctx) { JS_FreeRuntime(rt); return nullptr; }
    // 不可信书源脚本：限制内存 + 执行超时中断，避免死循环/大分配卡死或 OOM
    JS_SetMemoryLimit(rt, (size_t)96 * 1024 * 1024);
    JS_SetInterruptHandler(rt, JsDeadlineInterrupt, nullptr);
    registerQuickJsBridge(ctx, env);
    // 注入全局函数：QuickJS 脚本通过这些函数回调 NAPI 桥与同步 HTTP（引导 eval 不持全局锁）
    const char *boot =
      "function __nativeBridge(n, a) { return __napiBridge(n, a); }\n"
      "function __httpSync(u, o) { return __napiHttp(u, o); }\n";
    JSValue bootRes = JS_Eval(ctx, boot, strlen(boot), "<bootstrap>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(bootRes)) JS_FreeValue(ctx, JS_GetException(ctx));
    JS_FreeValue(ctx, bootRes);
    std::lock_guard<std::mutex> lk(g_mutex);
    int h = g_next++;
    // 必须直接构造：以前 make_shared<Ctx>(Ctx{rt, ctx}) 拷贝后临时对象析构
    // 立刻 JS_FreeRuntime，共享指针里拿到的是已释放的 rt/ctx（UAF 闪退）。
    g_contexts[h] = std::make_shared<Ctx>(rt, ctx);

    napi_value out;
    napi_create_int32(env, h, &out);
    return out;
}

std::shared_ptr<Ctx> findCtx(int h) {
    std::lock_guard<std::mutex> lk(g_mutex);
    auto it = g_contexts.find(h);
    return it == g_contexts.end() ? nullptr : it->second;
}

/** 在指定上下文执行代码；调用方负责持 Ctx 共享指针与超时守卫 */
static std::string runEvalCode(const std::shared_ptr<Ctx> &c, const std::string &code) {
    std::lock_guard<std::mutex> ctxLock(c->mutex);
    JSValue v = JS_Eval(c->ctx, code.c_str(), code.length(), "<spider>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(v)) {
        std::string e = getException(c->ctx);
        JS_FreeValue(c->ctx, v);
        return "{\"error\":\"" + escapeJson(e) + "\"}";
    }
    std::string out = jsToJsonString(c->ctx, v);
    JS_FreeValue(c->ctx, v);
    return out;
}

/** 调用上下文里挂好的函数；argsJson 是参数数组，展开成多参数调用 */
static std::string runCallMethod(const std::shared_ptr<Ctx> &c,
                                 const std::string &name, const std::string &aj) {
    std::lock_guard<std::mutex> ctxLock(c->mutex);
    JSValue global = JS_GetGlobalObject(c->ctx);
    JSValue fn = JS_GetPropertyStr(c->ctx, global, name.c_str());
    JS_FreeValue(c->ctx, global);
    if (!JS_IsFunction(c->ctx, fn)) {
        JS_FreeValue(c->ctx, fn);
        return "{\"error\":\"not a function: " + name + "\"}";
    }
    JSValue argv = JS_ParseJSON(c->ctx, aj.c_str(), aj.length(), nullptr);
    if (JS_IsException(argv)) {
        JS_FreeValue(c->ctx, JS_GetException(c->ctx));
        JS_FreeValue(c->ctx, fn);
        return "{\"error\":\"bad args json\"}";
    }
    std::vector<JSValue> callArgs;
    if (JS_IsArray(argv)) {
        JSValue lenv = JS_GetPropertyStr(c->ctx, argv, "length");
        int32_t n = 0;
        if (!JS_IsException(lenv)) {
            JS_ToInt32(c->ctx, &n, lenv);
            JS_FreeValue(c->ctx, lenv);
            for (int32_t i = 0; i < n; i++) callArgs.push_back(JS_GetPropertyUint32(c->ctx, argv, i));
        }
    } else {
        callArgs.push_back(JS_DupValue(c->ctx, argv));
    }
    JSValue ret = JS_Call(c->ctx, fn, JS_UNDEFINED, (int)callArgs.size(),
                          callArgs.empty() ? nullptr : callArgs.data());
    for (auto &a : callArgs) JS_FreeValue(c->ctx, a);
    JS_FreeValue(c->ctx, argv);
    JS_FreeValue(c->ctx, fn);
    if (JS_IsException(ret)) {
        std::string e = getException(c->ctx);
        JS_FreeValue(c->ctx, ret);
        return "{\"error\":\"" + escapeJson(e) + "\"}";
    }
    if (JS_IsPromise(ret)) {
        JSRuntime *rt = c->rt;
        for (int guard = 0; guard < 200000; guard++) {
            JSContext *pctx = nullptr;
            if (JS_ExecutePendingJob(rt, &pctx) <= 0) break;
        }
        JSPromiseStateEnum st = JS_PromiseState(c->ctx, ret);
        if (st == JS_PROMISE_FULFILLED) {
            JSValue res = JS_PromiseResult(c->ctx, ret);
            JS_FreeValue(c->ctx, ret);
            ret = res;
        } else if (st == JS_PROMISE_REJECTED) {
            JSValue err = JS_PromiseResult(c->ctx, ret);
            const char *msg = JS_ToCString(c->ctx, err);
            std::string em = msg ? msg : "promise rejected";
            if (msg) JS_FreeCString(c->ctx, msg);
            JS_FreeValue(c->ctx, err);
            JS_FreeValue(c->ctx, ret);
            return "{\"error\":\"" + escapeJson(em) + "\"}";
        } else {
            JS_FreeValue(c->ctx, ret);
            return "{\"error\":\"promise pending (async not resolved)\"}";
        }
    }
    std::string out = jsToJsonString(c->ctx, ret);
    JS_FreeValue(c->ctx, ret);
    return out;
}

static std::string readArgString(napi_env env, napi_value v) {
    size_t len = 0;
    napi_get_value_string_utf8(env, v, nullptr, 0, &len);
    std::string s(len + 1, '\0');
    napi_get_value_string_utf8(env, v, &s[0], len + 1, nullptr);
    s.resize(len);
    return s;
}

napi_value Eval(napi_env env, napi_callback_info info) {
    JsDeadlineGuard deadlineGuard(g_jsCallTimeoutMs.load());
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) return napiString(env, "{\"error\":\"eval needs (handle, code)\"}");
    int32_t h = 0;
    napi_get_value_int32(env, args[0], &h);
    std::shared_ptr<Ctx> c = findCtx(h);
    if (!c) return napiString(env, "{\"error\":\"invalid handle\"}");
    return napiString(env, runEvalCode(c, readArgString(env, args[1])));
}

napi_value Call(napi_env env, napi_callback_info info) {
    JsDeadlineGuard deadlineGuard(g_jsCallTimeoutMs.load());
    size_t argc = 3;
    napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 3) return napiString(env, "{\"error\":\"call needs (handle, name, argsJson)\"}");
    int32_t h = 0;
    napi_get_value_int32(env, args[0], &h);
    std::shared_ptr<Ctx> c = findCtx(h);
    if (!c) return napiString(env, "{\"error\":\"invalid handle\"}");
    return napiString(env, runCallMethod(c, readArgString(env, args[1]), readArgString(env, args[2])));
}

struct JsWorkData {
    napi_deferred deferred = nullptr;
    napi_async_work work = nullptr;
    int handle = 0;
    bool isCall = false;
    std::string name;
    std::string code;
    std::string args;
    std::string result;
};

/** 在 libuv 线程池执行 JS：主线程不再被 drpy 同步 HTTP/脚本卡住 */
static void JsWorkExecute(napi_env env, void *data) {
    (void)env;
    JsWorkData *d = static_cast<JsWorkData *>(data);
    JsDeadlineGuard deadlineGuard(g_jsCallTimeoutMs.load());
    std::shared_ptr<Ctx> c = findCtx(d->handle);
    if (!c) { d->result = "{\"error\":\"invalid handle\"}"; return; }
    d->result = d->isCall ? runCallMethod(c, d->name, d->args) : runEvalCode(c, d->code);
}

static void JsWorkComplete(napi_env env, napi_status status, void *data) {
    JsWorkData *d = static_cast<JsWorkData *>(data);
    napi_value result = nullptr;
    std::string out = (status == napi_ok) ? d->result : "{\"error\":\"async work failed\"}";
    napi_create_string_utf8(env, out.c_str(), out.length(), &result);
    if (d->deferred != nullptr) napi_resolve_deferred(env, d->deferred, result);
    if (d->work != nullptr) napi_delete_async_work(env, d->work);
    delete d;
}

static napi_value queueJsWork(napi_env env, napi_callback_info info, bool isCall) {
    size_t argc = isCall ? 3 : 2;
    napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    napi_deferred deferred = nullptr;
    napi_value promise = nullptr;
    napi_create_promise(env, &deferred, &promise);
    JsWorkData *d = new JsWorkData();
    d->deferred = deferred;
    d->isCall = isCall;
    if (argc > 0) napi_get_value_int32(env, args[0], &d->handle);
    if (isCall && argc >= 3) {
        d->name = readArgString(env, args[1]);
        d->args = readArgString(env, args[2]);
    } else if (argc >= 2) {
        d->code = readArgString(env, args[1]);
    }
    napi_value resource = nullptr;
    napi_create_string_utf8(env, isCall ? "QjsCallAsync" : "QjsEvalAsync", NAPI_AUTO_LENGTH, &resource);
    // P1-6：检查异步工作创建/入队返回值，失败时 reject 并释放，避免 Promise 永不兑现 + 内存泄漏
    napi_status st = napi_create_async_work(env, nullptr, resource, JsWorkExecute, JsWorkComplete, d, &d->work);
    if (st != napi_ok) {
        napi_value err = nullptr;
        napi_create_string_utf8(env, "{\"error\":\"create async work failed\"}", NAPI_AUTO_LENGTH, &err);
        napi_reject_deferred(env, deferred, err);
        delete d;
        return promise;
    }
    st = napi_queue_async_work(env, d->work);
    if (st != napi_ok) {
        napi_value err = nullptr;
        napi_create_string_utf8(env, "{\"error\":\"queue async work failed\"}", NAPI_AUTO_LENGTH, &err);
        napi_reject_deferred(env, deferred, err);
        d->work = nullptr;  // complete 不会执行，避免重复 delete
        delete d;
        return promise;
    }
    return promise;
}

napi_value EvalAsync(napi_env env, napi_callback_info info) { return queueJsWork(env, info, false); }
napi_value CallAsync(napi_env env, napi_callback_info info) { return queueJsWork(env, info, true); }

napi_value Destroy(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1 || args[0] == nullptr) return nullptr;
    int32_t h = 0;
    napi_get_value_int32(env, args[0], &h);
    std::shared_ptr<Ctx> target;
    {
        std::lock_guard<std::mutex> lk(g_mutex);
        auto it = g_contexts.find(h);
        if (it == g_contexts.end()) return nullptr;
        target = it->second;   // 保活：正在 Eval/Call 的线程仍安全
        g_contexts.erase(it);
    }
    // 锁外释放；若还有使用者，shared_ptr 引用计数 >1，析构会等它们结束
    target.reset();
    return nullptr;
}

napi_value Version(napi_env env, napi_callback_info info) {
    return napiString(env, JS_GetVersion());
}

/** NAPI 导出：同步 HTTP（供 ArkTS 直接调用） */
napi_value HttpSync(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1 || args[0] == nullptr) return napiString(env, "");
    if (argc < 2 || args[1] == nullptr) return napiString(env, "");
    size_t len = 0;
    napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
    std::string url(len + 1, '\0');
    napi_get_value_string_utf8(env, args[0], &url[0], len + 1, nullptr);
    url.resize(len);
    size_t olen = 0;
    napi_get_value_string_utf8(env, args[1], nullptr, 0, &olen);
    std::string opts(olen + 1, '\0');
    napi_get_value_string_utf8(env, args[1], &opts[0], olen + 1, nullptr);
    opts.resize(olen);
    return napiString(env, doHttpSync(env, url, opts));
}

napi_value SetCaFile(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1 || args[0] == nullptr) return nullptr;
    size_t len = 0;
    napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
    std::string path(len + 1, '\0');
    napi_get_value_string_utf8(env, args[0], &path[0], len + 1, nullptr);
    path.resize(len);
    // 与 ensureTlsConfigured 的读取统一由 g_tlsMutex 保护，避免并发写 std::string 数据竞争
    {
        std::lock_guard<std::mutex> lk(g_tlsMutex);
        g_caBundlePath = path;
    }
    return nullptr;
}

/** setTimeouts(jsMs, httpMs): 检测期收紧同步调用上限，结束后恢复默认值 */
napi_value SetTimeouts(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t jsMs = 15000, httpMs = 12000;
    if (argc >= 1) napi_get_value_int64(env, args[0], &jsMs);
    if (argc >= 2) napi_get_value_int64(env, args[1], &httpMs);
    if (jsMs < 500) jsMs = 500;
    if (httpMs < 500) httpMs = 500;
    g_jsCallTimeoutMs.store(jsMs);
    g_httpTimeoutMs.store(httpMs);
    return nullptr;
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"create", nullptr, Create, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"eval", nullptr, Eval, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setTimeouts", nullptr, SetTimeouts, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"call", nullptr, Call, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"evalAsync", nullptr, EvalAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"callAsync", nullptr, CallAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"destroy", nullptr, Destroy, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"version", nullptr, Version, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"registerBridge", nullptr, RegisterBridge, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"bridgeCall", nullptr, BridgeCall, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"httpSync", nullptr, HttpSync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setCaFile", nullptr, SetCaFile, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

} // namespace

extern "C" __attribute__((visibility("default"))) napi_value
napi_module_register_harmony(napi_env env, napi_value exports) {
    return Init(env, exports);
}

static napi_module qjsModule = {
    1,                          // nm_version
    0,                          // nm_flags
    "libqjs_napi.so",           // nm_filename
    Init,                       // nm_register_func
    "libqjs_napi.so",           // nm_modname
    nullptr,                    // nm_priv
    {nullptr, nullptr, nullptr, nullptr} // reserved
};

extern "C" __attribute__((constructor)) void RegisterQjsModule() {
    napi_module_register(&qjsModule);
}
