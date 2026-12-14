//! okhttp3 骨架 shim
//!
//! CatVod spider 的主要 HTTP 入口之一。实现同步链路：
//!   OkHttpClient.newCall(Request).execute().body().string()
//! Request/Response 用 Native::Map 存字段，实际请求走 ureq（与 net_shims 一致）。
//!
//! 不支持：异步 enqueue、Interceptor、连接池、WebSocket。
use dexvm::vm::native::{NativeEntry, NatErr};
use dexvm::vm::object::Native;
use dexvm::vm::value::JValue;
use dexvm::vm::Vm;

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36";

fn read_str(vm: &Vm, v: JValue) -> String {
    match v {
        JValue::Obj(id) => match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::Str(s)) => s.clone(),
            Some(Native::StringBuilder(s)) => s.clone(),
            Some(Native::IntBox(i)) => i.to_string(),
            _ => String::new(),
        },
        JValue::Int(i) => i.to_string(),
        _ => String::new(),
    }
}

fn alloc_with(vm: &mut Vm, desc: &str, n: Native) -> JValue {
    match vm.ensure_class_by_desc(desc) {
        Ok(cid) => match vm.alloc_instance(cid) {
            Ok(oid) => {
                if let Some(o) = vm.arena.objects.get_mut(oid as usize) { o.native = Some(n); }
                JValue::Obj(oid)
            }
            Err(_) => JValue::Null,
        },
        Err(_) => JValue::Null,
    }
}

fn ensure_map(vm: &mut Vm, v: JValue) {
    if let JValue::Obj(id) = v {
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            if !matches!(o.native, Some(Native::Map(_))) {
                o.native = Some(Native::Map(Vec::new()));
            }
        }
    }
}

fn map_get(vm: &Vm, obj: JValue, key: &str) -> Option<JValue> {
    let id = match obj { JValue::Obj(i) => i, _ => return None };
    let entries = match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
        Some(Native::Map(e)) => e.clone(),
        _ => return None,
    };
    for (k, v) in entries {
        if read_str(vm, k) == key { return Some(v); }
    }
    None
}

fn map_put(vm: &mut Vm, obj: JValue, key: &str, val: JValue) {
    ensure_map(vm, obj);
    let id = match obj { JValue::Obj(i) => i, _ => return };
    let mut entries = match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
        Some(Native::Map(e)) => e.clone(),
        _ => Vec::new(),
    };
    entries.retain(|(k, _)| read_str(vm, *k) != key);
    let k = vm.alloc_string(key);
    entries.push((k, val));
    if let Some(o) = vm.arena.objects.get_mut(id as usize) {
        o.native = Some(Native::Map(entries));
    }
}

fn map_append(vm: &mut Vm, obj: JValue, key: &str, val: JValue) {
    // 多值 header：用 \n 连接
    let old = map_get(vm, obj, key).map(|v| read_str(vm, v)).unwrap_or_default();
    let newv = read_str(vm, val);
    let merged = if old.is_empty() { newv } else { format!("{}\n{}", old, newv) };
    let s = vm.alloc_string(&merged);
    map_put(vm, obj, key, s);
}

// ---------------- Request.Builder ----------------

fn builder_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if let Some(v) = args.first().copied() { ensure_map(vm, v); }
    Ok(JValue::Null)
}

fn builder_self(_vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(args.first().copied().unwrap_or(JValue::Null))
}

fn builder_url(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() >= 2 {
        let this = args[0];
        let u = args[1];
        map_put(vm, this, "url", u);
    }
    Ok(args.first().copied().unwrap_or(JValue::Null))
}

fn builder_add_header(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() >= 3 {
        let this = args[0];
        let k = read_str(vm, args[1]);
        let v = args[2];
        map_append(vm, this, &k, v);
    }
    Ok(args.first().copied().unwrap_or(JValue::Null))
}

fn builder_header(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() >= 3 {
        let this = args[0];
        let k = read_str(vm, args[1]);
        let v = args[2];
        map_put(vm, this, &k, v);
    }
    Ok(args.first().copied().unwrap_or(JValue::Null))
}

fn builder_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if let Some(this) = args.first().copied() {
        let m = vm.alloc_string("GET");
        map_put(vm, this, "method", m);
    }
    Ok(args.first().copied().unwrap_or(JValue::Null))
}

fn builder_post(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() >= 2 {
        let this = args[0];
        let m = vm.alloc_string("POST");
        map_put(vm, this, "method", m);
        map_put(vm, this, "body", args[1]);
    }
    Ok(args.first().copied().unwrap_or(JValue::Null))
}

fn builder_build(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // Builder 本身就是 Map，直接复制成 Request
    let src = args.first().copied().unwrap_or(JValue::Null);
    let dst = alloc_with(vm, "Lokhttp3/Request;", Native::Map(Vec::new()));
    if let JValue::Obj(id) = src {
        if let Some(Native::Map(entries)) = vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            let entries = entries.clone();
            if let JValue::Obj(did) = dst {
                if let Some(o) = vm.arena.objects.get_mut(did as usize) {
                    o.native = Some(Native::Map(entries));
                }
            }
        }
    }
    Ok(dst)
}

// ---------------- RequestBody ----------------

fn body_create(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let b = alloc_with(vm, "Lokhttp3/RequestBody;", Native::Map(Vec::new()));
    // create(MediaType, String) / create(String, MediaType)
    let mut content = JValue::Null;
    for a in args.iter().skip(0) {
        if let JValue::Obj(_) = a {
            let s = read_str(vm, *a);
            if !s.contains('/') || s.contains('=') || s.contains('{') || s.contains('&') { content = *a; }
        }
    }
    map_put(vm, b, "content", content);
    Ok(b)
}

// ---------------- OkHttpClient / Call / Response ----------------

fn client_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if let Some(v) = args.first().copied() { ensure_map(vm, v); }
    Ok(JValue::Null)
}

fn client_new_call(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let call = alloc_with(vm, "Lokhttp3/Call;", Native::Map(Vec::new()));
    if args.len() >= 2 {
        map_put(vm, call, "request", args[1]);
    }
    Ok(call)
}

#[cfg(feature = "host-http")]
fn do_request(vm: &mut Vm, req: JValue) -> (i32, String) {
    let url = map_get(vm, req, "url").map(|v| read_str(vm, v)).unwrap_or_default();
    if std::env::var("DEXVM_TRACE_HTTP").is_ok() {
        eprintln!("[http] url={:?}", url);
    }
    if url.is_empty() { return (0, String::new()); }
    let method = map_get(vm, req, "method").map(|v| read_str(vm, v)).unwrap_or_else(|| "GET".into());
    let u = if url.starts_with("http") { url } else { format!("https://{}", url) };
    let body = map_get(vm, req, "body")
        .and_then(|b| map_get(vm, b, "content"))
        .map(|v| read_str(vm, v))
        .unwrap_or_default();

    // ureq 的 get/post builder 是不同类型，不能合并在一个 if/else 里
    let result = if method.eq_ignore_ascii_case("POST") {
        let cfg = ureq::Agent::config_builder().timeout_global(Some(std::time::Duration::from_secs(30))).build();
        cfg.new_agent().post(&u)
            .header("User-Agent", UA)
            .header("Content-Type", "application/x-www-form-urlencoded")
            .send(&body)
    } else {
        let cfg = ureq::Agent::config_builder().timeout_global(Some(std::time::Duration::from_secs(30))).build();
        cfg.new_agent().get(&u).header("User-Agent", UA).call()
    };
    match result {
        Ok(mut resp) => {
            let code = resp.status().as_u16() as i32;
            let text = resp.body_mut().read_to_string().unwrap_or_default();
            if std::env::var("DEXVM_TRACE_HTTP").is_ok() {
                eprintln!("[http] {} {} -> {} body={}B", method, u, code, text.len());
            }
            (code, text)
        }
        Err(e) => {
            eprintln!("[okhttp] {} {} -> {}", method, u, e);
            (0, String::new())
        }
    }
}

/// OHOS 构建：HTTP 走宿主回调，此处先返回空响应
#[cfg(not(feature = "host-http"))]
fn do_request(_vm: &mut Vm, _req: JValue) -> (i32, String) { (0, String::new()) }

fn call_execute(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let req = args.first().copied()
        .and_then(|c| map_get(vm, c, "request"))
        .unwrap_or(JValue::Null);
    let (code, text) = do_request(vm, req);
    let resp = alloc_with(vm, "Lokhttp3/Response;", Native::Map(Vec::new()));
    let code_v = JValue::Int(code);
    map_put(vm, resp, "code", code_v);
    let body_obj = alloc_with(vm, "Lokhttp3/ResponseBody;", Native::Map(Vec::new()));
    let s = vm.alloc_string(&text);
    map_put(vm, body_obj, "string", s);
    map_put(vm, resp, "body", body_obj);
    Ok(resp)
}

fn response_headers(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // 保留 Response 上的 header map 引用；当前实现不解析响应头
    let h = alloc_with(vm, "Lokhttp3/Headers;", Native::Map(Vec::new()));
    if let Some(r) = args.first().copied() {
        map_put(vm, r, "headers", h);
    }
    Ok(h)
}

fn headers_multimap(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/util/Map;", Native::Map(Vec::new())))
}

fn headers_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let k = args.get(1).copied().map(|v| read_str(vm, v)).unwrap_or_default();
    let v = args.first().copied().and_then(|h| map_get(vm, h, &k)).unwrap_or(JValue::Null);
    Ok(v)
}

fn response_body(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(args.first().copied().and_then(|r| map_get(vm, r, "body")).unwrap_or(JValue::Null))
}

fn response_code(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(args.first().copied().and_then(|r| map_get(vm, r, "code")).unwrap_or(JValue::Int(0)))
}

fn response_is_ok(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let c = response_code(vm, args)?;
    Ok(JValue::Int(if let JValue::Int(i) = c { (i >= 200 && i < 300) as i32 } else { 0 }))
}

fn body_string(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(args.first().copied().and_then(|b| map_get(vm, b, "string")).unwrap_or_else(|| vm.alloc_string("")))
}

fn null_ret(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Null) }
fn zero_ret(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(0)) }

macro_rules! e {
    ($cls:expr, $name:expr, $sig:expr, $inst:expr, $f:expr) => {
        NativeEntry { class: $cls, name: $name, sig: $sig, instance: $inst, f: $f }
    };
}

pub static OKHTTP_SHIMS: &[NativeEntry] = &[
    // Request.Builder
    e!("Lokhttp3/Request$Builder;", "<init>", "()V", true, builder_init),
    e!("Lokhttp3/Request$Builder;", "url", "(Ljava/lang/String;)Lokhttp3/Request$Builder;", true, builder_url),
    e!("Lokhttp3/Request$Builder;", "addHeader", "(Ljava/lang/String;Ljava/lang/String;)Lokhttp3/Request$Builder;", true, builder_add_header),
    e!("Lokhttp3/Request$Builder;", "header", "(Ljava/lang/String;Ljava/lang/String;)Lokhttp3/Request$Builder;", true, builder_header),
    e!("Lokhttp3/Request$Builder;", "removeHeader", "(Ljava/lang/String;)Lokhttp3/Request$Builder;", true, builder_self),
    e!("Lokhttp3/Request$Builder;", "get", "()Lokhttp3/Request$Builder;", true, builder_get),
    e!("Lokhttp3/Request$Builder;", "post", "(Lokhttp3/RequestBody;)Lokhttp3/Request$Builder;", true, builder_post),
    e!("Lokhttp3/Request$Builder;", "put", "(Lokhttp3/RequestBody;)Lokhttp3/Request$Builder;", true, builder_post),
    e!("Lokhttp3/Request$Builder;", "method", "(Ljava/lang/String;Lokhttp3/RequestBody;)Lokhttp3/Request$Builder;", true, builder_post),
    e!("Lokhttp3/Request$Builder;", "build", "()Lokhttp3/Request;", true, builder_build),
    // Request
    e!("Lokhttp3/Request;", "url", "()Lokhttp3/HttpUrl;", true, null_ret),
    e!("Lokhttp3/Request;", "method", "()Ljava/lang/String;", true, null_ret),
    e!("Lokhttp3/Request;", "newBuilder", "()Lokhttp3/Request$Builder;", true, builder_init),
    // RequestBody
    e!("Lokhttp3/RequestBody;", "create", "(Lokhttp3/MediaType;Ljava/lang/String;)Lokhttp3/RequestBody;", false, body_create),
    e!("Lokhttp3/RequestBody;", "create", "(Ljava/lang/String;Lokhttp3/MediaType;)Lokhttp3/RequestBody;", false, body_create),
    // MediaType
    e!("Lokhttp3/MediaType;", "parse", "(Ljava/lang/String;)Lokhttp3/MediaType;", false, null_ret),
    // OkHttpClient
    e!("Lokhttp3/OkHttpClient;", "<init>", "()V", true, client_init),
    e!("Lokhttp3/OkHttpClient;", "newBuilder", "()Lokhttp3/OkHttpClient$Builder;", true, client_init),
    e!("Lokhttp3/OkHttpClient;", "newCall", "(Lokhttp3/Request;)Lokhttp3/Call;", true, client_new_call),
    e!("Lokhttp3/OkHttpClient$Builder;", "<init>", "()V", true, client_init),
    e!("Lokhttp3/OkHttpClient$Builder;", "build", "()Lokhttp3/OkHttpClient;", true, client_init),
    e!("Lokhttp3/OkHttpClient$Builder;", "followRedirects", "(Z)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    e!("Lokhttp3/OkHttpClient$Builder;", "connectTimeout", "(JLjava/util/concurrent/TimeUnit;)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    e!("Lokhttp3/OkHttpClient$Builder;", "readTimeout", "(JLjava/util/concurrent/TimeUnit;)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    e!("Lokhttp3/OkHttpClient$Builder;", "writeTimeout", "(JLjava/util/concurrent/TimeUnit;)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    e!("Lokhttp3/OkHttpClient$Builder;", "callTimeout", "(JLjava/util/concurrent/TimeUnit;)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    e!("Lokhttp3/OkHttpClient$Builder;", "retryOnConnectionFailure", "(Z)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    e!("Lokhttp3/OkHttpClient$Builder;", "sslSocketFactory", "(Ljavax/net/ssl/SSLSocketFactory;Ljavax/net/ssl/X509TrustManager;)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    e!("Lokhttp3/OkHttpClient$Builder;", "hostnameVerifier", "(Ljavax/net/ssl/HostnameVerifier;)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    e!("Lokhttp3/OkHttpClient$Builder;", "dns", "(Lokhttp3/Dns;)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    e!("Lokhttp3/OkHttpClient$Builder;", "cookieJar", "(Lokhttp3/CookieJar;)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    e!("Lokhttp3/OkHttpClient$Builder;", "addInterceptor", "(Lokhttp3/Interceptor;)Lokhttp3/OkHttpClient$Builder;", true, builder_self),
    // Call
    e!("Lokhttp3/Call;", "execute", "()Lokhttp3/Response;", true, call_execute),
    e!("Lokhttp3/Call;", "cancel", "()V", true, null_ret),
    e!("Lokhttp3/Call;", "isCanceled", "()Z", true, zero_ret),
    // Response
    e!("Lokhttp3/Response;", "body", "()Lokhttp3/ResponseBody;", true, response_body),
    e!("Lokhttp3/Response;", "code", "()I", true, response_code),
    e!("Lokhttp3/Response;", "isSuccessful", "()Z", true, response_is_ok),
    e!("Lokhttp3/Response;", "headers", "()Lokhttp3/Headers;", true, response_headers),
    e!("Lokhttp3/Headers;", "get", "(Ljava/lang/String;)Ljava/lang/String;", true, headers_get),
    e!("Lokhttp3/Headers;", "toString", "()Ljava/lang/String;", true, headers_get),
    e!("Lokhttp3/Headers;", "names", "()Ljava/util/Set;", true, null_ret),
    e!("Lokhttp3/Headers;", "toMultimap", "()Ljava/util/Map;", true, headers_multimap),
    e!("Lokhttp3/Headers;", "size", "()I", true, zero_ret),
    e!("Lokhttp3/Headers;", "name", "(I)Ljava/lang/String;", true, null_ret),
    e!("Lokhttp3/Headers;", "value", "(I)Ljava/lang/String;", true, null_ret),
    e!("Lokhttp3/Response;", "message", "()Ljava/lang/String;", true, null_ret),
    e!("Lokhttp3/Response;", "close", "()V", true, null_ret),
    // FormBody.Builder
    e!("Lokhttp3/FormBody$Builder;", "<init>", "()V", true, builder_init),
    e!("Lokhttp3/FormBody$Builder;", "add", "(Ljava/lang/String;Ljava/lang/String;)Lokhttp3/FormBody$Builder;", true, builder_add_header),
    e!("Lokhttp3/FormBody$Builder;", "addEncoded", "(Ljava/lang/String;Ljava/lang/String;)Lokhttp3/FormBody$Builder;", true, builder_add_header),
    e!("Lokhttp3/FormBody$Builder;", "build", "()Lokhttp3/FormBody;", true, builder_build),
    e!("Lokhttp3/FormBody;", "toString", "()Ljava/lang/String;", true, null_ret),
    // MediaType.get
    e!("Lokhttp3/MediaType;", "get", "(Ljava/lang/String;)Lokhttp3/MediaType;", false, null_ret),
    // Dns / HttpUrl
    e!("Lokhttp3/Dns;", "lookup", "(Ljava/lang/String;)Ljava/util/List;", true, null_ret),
    e!("Lokhttp3/Dns$SYSTEM;", "lookup", "(Ljava/lang/String;)Ljava/util/List;", true, null_ret),
    e!("Lokhttp3/HttpUrl;", "parse", "(Ljava/lang/String;)Lokhttp3/HttpUrl;", false, null_ret),
    e!("Lokhttp3/HttpUrl;", "toString", "()Ljava/lang/String;", true, null_ret),
    // ResponseBody
    e!("Lokhttp3/ResponseBody;", "string", "()Ljava/lang/String;", true, body_string),
    e!("Lokhttp3/ResponseBody;", "bytes", "()[B", true, null_ret),
    e!("Lokhttp3/ResponseBody;", "close", "()V", true, null_ret),
];
