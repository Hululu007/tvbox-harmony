//! Net shim —— CatVod 的 HTTP 入口（get/post/req）
//!
//! 主机测试用 ureq + rustls（纯 Rust，可交叉编译到 OHOS）。
//! 生产环境可改为回调到 C++ 层的 mbedtls 实现。
use dexvm::vm::native::{NativeEntry, NatErr};
use dexvm::vm::object::Native;
use dexvm::vm::value::JValue;
use dexvm::vm::Vm;

const UA: &str = "Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36";

fn read_str(vm: &Vm, v: JValue) -> String {
    match v {
        JValue::Obj(id) => match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::Str(s)) => s.clone(),
            Some(Native::StringBuilder(s)) => s.clone(),
            _ => String::new(),
        },
        _ => String::new(),
    }
}

#[cfg(feature = "host-http")]
fn fetch_get(url: &str) -> String {
    if url.is_empty() { return String::new(); }
    let u = if url.starts_with("http://") || url.starts_with("https://") {
        url.to_string()
    } else {
        format!("https://{}", url)
    };
    if std::env::var("DEXVM_DEBUG_NET").is_ok() { eprintln!("[net] GET {}", u); }
    let cfg = ureq::Agent::config_builder().timeout_global(Some(std::time::Duration::from_secs(30))).build();
    match cfg.new_agent().get(&u).header("User-Agent", UA).call() {
        Ok(mut resp) => {
            let st = resp.status();
            let body = resp.body_mut().read_to_string().unwrap_or_default();
            if std::env::var("DEXVM_DEBUG_NET").is_ok() {
                eprintln!("[net]   -> {} {} bytes", st, body.len());
            }
            body
        }
        Err(e) => {
            eprintln!("[net] GET {} failed: {}", u, e);
            String::new()
        }
    }
}

#[cfg(feature = "host-http")]
fn fetch_post(url: &str, body: &str) -> String {
    if url.is_empty() { return String::new(); }
    let u = if url.starts_with("http://") || url.starts_with("https://") {
        url.to_string()
    } else {
        format!("https://{}", url)
    };
    let cfg = ureq::Agent::config_builder().timeout_global(Some(std::time::Duration::from_secs(30))).build();
    match cfg.new_agent().post(&u)
        .header("User-Agent", UA)
        .header("Content-Type", "application/x-www-form-urlencoded")
        .send(body)
    {
        Ok(mut resp) => resp.body_mut().read_to_string().unwrap_or_default(),
        Err(e) => {
            eprintln!("[net] POST {} failed: {}", u, e);
            String::new()
        }
    }
}

/// OHOS 构建：HTTP 由宿主提供（C++ mbedtls 回调），此处先返回空
#[cfg(not(feature = "host-http"))]
fn fetch_get(_url: &str) -> String { String::new() }

#[cfg(not(feature = "host-http"))]
fn fetch_post(_url: &str, _body: &str) -> String { String::new() }

fn net_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let idx = if args.len() >= 2 { 1 } else { 0 };
    let url = read_str(vm, args.get(idx).copied().unwrap_or(JValue::Null));
    let body = fetch_get(&url);
    Ok(vm.alloc_string(&body))
}

fn net_post(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let url = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let body = read_str(vm, args.get(2).copied().unwrap_or(JValue::Null));
    let out = fetch_post(&url, &body);
    Ok(vm.alloc_string(&out))
}

fn net_req(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let url = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let opts = read_str(vm, args.get(2).copied().unwrap_or(JValue::Null));
    let out = if opts.contains("\"method\":\"post\"") || opts.contains("\"method\":\"POST\"") {
        fetch_post(&url, "")
    } else {
        fetch_get(&url)
    };
    Ok(vm.alloc_string(&out))
}

fn net_noop(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Null) }

fn net_true(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(1)) }

fn net_empty_str(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(vm.alloc_string(""))
}

macro_rules! e {
    ($name:expr, $sig:expr, $f:expr) => {
        NativeEntry { class: "Lcom/github/catvod/net/Net;", name: $name, sig: $sig, instance: false, f: $f }
    };
}

pub static NET_SHIMS: &[NativeEntry] = &[
    e!("get", "(Ljava/lang/String;)Ljava/lang/String;", net_get),
    e!("get", "(Ljava/lang/String;I)Ljava/lang/String;", net_get),
    e!("post", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;", net_post),
    e!("req", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;", net_req),
    e!("json", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;", net_post),
    e!("peek", "(Ljava/lang/String;)Ljava/lang/String;", net_get),
    e!("getCookie", "(Ljava/lang/String;)Ljava/lang/String;", net_empty_str),
    e!("setCookie", "(Ljava/lang/String;Ljava/lang/String;)Z", net_true),
    e!("clearCache", "()V", net_noop),
    e!("clearCache", "(Ljava/lang/String;)V", net_noop),
    e!("close", "()V", net_noop),
    e!("sleep", "(J)V", net_noop),
];
