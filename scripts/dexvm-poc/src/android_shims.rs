//! android.* 工具类 shim
//!
//! 只覆盖 CatVod spider 会用到的非 UI 类：Uri / Uri$Builder / TextUtils /
//! Environment / Base64 / Formatter / Context（返回空）。
//! UI 类（Activity/Dialog/View/Widget/Handler）不实现——鸿蒙侧无对应运行时。
use dexvm::vm::native::{NativeEntry, NatErr};
use dexvm::vm::object::{ArrayData, Native};
use dexvm::vm::value::JValue;
use dexvm::vm::Vm;

/// 返回 int 0 的通用 noop（Log.i/d/e/w 等）
fn shim_int(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(0)) }

fn read_str(vm: &Vm, v: JValue) -> String {
    match v {
        JValue::Obj(id) => match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::Str(s)) => s.clone(),
            Some(Native::StringBuilder(s)) => s.clone(),
            Some(Native::IntBox(i)) => i.to_string(),
            Some(Native::LongBox(i)) => i.to_string(),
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

// ---------------- Uri ----------------

fn uri_parse(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    Ok(alloc_with(vm, "Landroid/net/Uri;", Native::Str(s)))
}

fn uri_to_string(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    Ok(vm.alloc_string(&s))
}

fn split_scheme(u: &str) -> (String, String) {
    match u.find("://") {
        Some(i) => (u[..i].to_string(), u[i + 3..].to_string()),
        None => (String::new(), u.to_string()),
    }
}

fn uri_get_scheme(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let (scheme, _) = split_scheme(&s);
    Ok(vm.alloc_string(&scheme))
}

fn uri_get_host(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let (_, rest) = split_scheme(&s);
    let end = rest.find(|c| c == '/' || c == '?' || c == '#').unwrap_or(rest.len());
    let mut host = &rest[..end];
    if let Some(at) = host.rfind('@') { host = &host[at + 1..]; }
    if let Some(c) = host.rfind(':') { host = &host[..c]; }
    Ok(vm.alloc_string(host))
}

fn uri_get_port(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let (scheme, rest) = split_scheme(&s);
    let end = rest.find(|c| c == '/' || c == '?' || c == '#').unwrap_or(rest.len());
    let authority = &rest[..end];
    let port = authority.rfind(':')
        .and_then(|i| authority[i + 1..].parse::<i32>().ok())
        .unwrap_or_else(|| if scheme == "https" { 443 } else { -1 });
    Ok(JValue::Int(port))
}

fn uri_get_path(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let (_, rest) = split_scheme(&s);
    let path = match rest.find('/') {
        Some(i) => {
            let p = &rest[i..];
            let e = p.find(['?', '#']).unwrap_or(p.len());
            p[..e].to_string()
        }
        None => String::new(),
    };
    Ok(vm.alloc_string(&path))
}

fn uri_get_last_segment(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let (_, rest) = split_scheme(&s);
    let p = match rest.find('/') { Some(i) => &rest[i..], None => "" };
    let e = p.find(['?', '#']).unwrap_or(p.len());
    let path = &p[..e];
    let last = path.rsplit('/').find(|x| !x.is_empty()).unwrap_or("");
    Ok(vm.alloc_string(last))
}

fn uri_get_user_info(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let (_, rest) = split_scheme(&s);
    let end = rest.find(|c| c == '/' || c == '?' || c == '#').unwrap_or(rest.len());
    let authority = &rest[..end];
    let info = match authority.rfind('@') {
        Some(i) => authority[..i].to_string(),
        None => String::new(),
    };
    Ok(vm.alloc_string(&info))
}

fn uri_encode(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    Ok(vm.alloc_string(&out))
}

fn uri_decode(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let b: Vec<u8> = s.bytes().collect();
    let mut out: Vec<u8> = Vec::new();
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    Ok(vm.alloc_string(&String::from_utf8_lossy(&out)))
}

fn uri_build_upon(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    Ok(alloc_with(vm, "Landroid/net/Uri$Builder;", Native::Str(s)))
}

fn builder_build(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    Ok(alloc_with(vm, "Landroid/net/Uri;", Native::Str(s)))
}

fn builder_self(_vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(args.first().copied().unwrap_or(JValue::Null))
}

// ---------------- TextUtils / Environment / Base64 / Formatter ----------------

fn text_is_empty(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(if s.is_empty() { 1 } else { 0 }))
}

fn text_join(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // join(delimiter, Iterable/array)
    // static native: args[0] 占位，args[1]=delimiter，args[2]=iterable
    let delim = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let mut parts: Vec<String> = Vec::new();
    if let Some(v) = args.get(2).copied() {
        if let JValue::Obj(id) = v {
            if let Some(o) = vm.arena.objects.get(id as usize) {
                match &o.native {
                    Some(Native::List(items)) => {
                        for it in items.clone() { parts.push(read_str(vm, it)); }
                    }
                    Some(Native::Array(ArrayData::Obj(items))) => {
                        for it in items.clone() { parts.push(read_str(vm, it)); }
                    }
                    _ => {}
                }
            }
        }
    }
    Ok(vm.alloc_string(&parts.join(&delim)))
}

const EXTERNAL_STORAGE: &str = "/storage/emulated/0";

fn env_external_dir(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/io/File;", Native::Str(EXTERNAL_STORAGE.to_string())))
}

fn env_external_public(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let sub = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let p = if sub.is_empty() {
        EXTERNAL_STORAGE.to_string()
    } else {
        format!("{}/{}", EXTERNAL_STORAGE, sub)
    };
    Ok(alloc_with(vm, "Ljava/io/File;", Native::Str(p)))
}

fn base64_decode(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let bytes = b64_decode(&s);
    let items: Vec<i8> = bytes.iter().map(|b| *b as i8).collect();
    Ok(alloc_with(vm, "[B", Native::Array(ArrayData::Byte(items))))
}

fn base64_encode(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let mut bytes: Vec<u8> = Vec::new();
    if let Some(JValue::Obj(id)) = args.get(1).copied() {
        if let Some(o) = vm.arena.objects.get(id as usize) {
            if let Some(Native::Array(ArrayData::Byte(items))) = &o.native {
                for it in items { bytes.push(*it as u8); }
            }
        }
    }
    Ok(vm.alloc_string(&b64_encode(&bytes)))
}

/// android.util.Base64.encode([BI)[B —— 返回 byte 数组而非字符串
fn base64_encode_bytes(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let mut bytes: Vec<u8> = Vec::new();
    if let Some(JValue::Obj(id)) = args.get(1).copied() {
        if let Some(o) = vm.arena.objects.get(id as usize) {
            if let Some(Native::Array(ArrayData::Byte(items))) = &o.native {
                for it in items { bytes.push(*it as u8); }
            }
        }
    }
    let enc = b64_encode(&bytes);
    let items: Vec<i8> = enc.bytes().map(|b| b as i8).collect();
    Ok(alloc_with(vm, "[B", Native::Array(ArrayData::Byte(items))))
}

fn fmt_short_size(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let n = match args.get(1).copied() {
        Some(JValue::Int(i)) => i as f64,
        _ => 0.0,
    };
    let units = ["B", "KB", "MB", "GB", "TB"];
    let mut v = n;
    let mut u = 0;
    while v >= 1024.0 && u < units.len() - 1 { v /= 1024.0; u += 1; }
    Ok(vm.alloc_string(&format!("{:.2} {}", v, units[u])))
}

fn null_ret(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Null) }
fn empty_str(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(vm.alloc_string("")) }
fn zero_ret(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(0)) }

/// String.replaceAll 简化版：把 pattern 当字面量（去转义）替换
/// 覆盖 replaceAll("\\s+", "") 之类常见用法；不支持真正的正则
fn string_replace_all(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let pat = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let rep = read_str(vm, args.get(2).copied().unwrap_or(JValue::Null));
    // 常见字符类退化为具体字符
    let mut lit = pat.clone();
    for (from, to) in [("\\s+", " "), ("\\s", " "), ("\\d+", ""), ("\\d", "")] {
        if lit == from { lit = to.to_string(); }
    }
    if lit.starts_with('[') && lit.ends_with(']') {
        lit = String::new(); // 字符类无法简化，直接清空（等价于不替换）
        return Ok(vm.alloc_string(&s));
    }
    lit = lit.trim_start_matches('\\').to_string();
    Ok(vm.alloc_string(&s.replace(&lit, &rep)))
}

/// 造一个 dummy Comparator（compare 恒为 0，排序不改变顺序）
fn mk_cmp(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/util/Comparator;", Native::Map(Vec::new())))
}

/// 原样返回第一个参数（用于 Function.apply / identity 等）
fn passthrough_arg(_vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(args.get(1).copied().unwrap_or(JValue::Null))
}

// ---- base64 手写（避免新依赖）----

const B64: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn b64_encode(data: &[u8]) -> String {
    let mut out = String::new();
    for chunk in data.chunks(3) {
        let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
        let n = ((b[0] as u32) << 16) | ((b[1] as u32) << 8) | b[2] as u32;
        out.push(B64[(n >> 18) as usize & 63] as char);
        out.push(B64[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 { B64[(n >> 6) as usize & 63] as char } else { '=' });
        out.push(if chunk.len() > 2 { B64[n as usize & 63] as char } else { '=' });
    }
    out
}

fn b64_decode(s: &str) -> Vec<u8> {
    let mut out = Vec::new();
    let mut buf = 0u32;
    let mut bits = 0;
    for c in s.bytes() {
        let v = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            b'=' => break,
            _ => continue,
        } as u32;
        buf = (buf << 6) | v;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((buf >> bits) as u8);
        }
    }
    out
}

macro_rules! e {
    ($cls:expr, $name:expr, $sig:expr, $inst:expr, $f:expr) => {
        NativeEntry { class: $cls, name: $name, sig: $sig, instance: $inst, f: $f }
    };
}


// ---------------- SharedPreferences 内存实现 ----------------
// catvod 的 App 工具类大量用 context.getSharedPreferences(...).getString/putString
// 存 cookie/token/站点配置。原来 Context.getSharedPreferences 直接返回 null，
// 调用方立刻 NPE（trace 里表现成 msg="" 的 throw）。
// 这里用 Native::Map 做一个进程内内存版，语义够 spider 用。
fn sp_new(vm: &mut Vm) -> JValue {
    match vm.ensure_class_by_desc("Landroid/content/SharedPreferences;") {
        Ok(cid) => JValue::Obj(vm.arena.alloc(cid, Vec::new(), Some(Native::Map(Vec::new())))),
        Err(_) => JValue::Null,
    }
}

fn sp_get_shared_preferences(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(sp_new(vm))
}

fn sp_get_string(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let key = args.get(1).copied().unwrap_or(JValue::Null);
    let dflt = args.get(2).copied().unwrap_or(JValue::Null);
    if let JValue::Obj(i) = this {
        if let Some(Native::Map(e)) = vm.arena.objects.get(i as usize).and_then(|o| o.native.as_ref()) {
            for (k, v) in e {
                if *k == key { return Ok(*v); }
            }
        }
    }
    Ok(dflt)
}

fn sp_get_int(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let key = args.get(1).copied().unwrap_or(JValue::Null);
    let dflt = args.get(2).copied().unwrap_or(JValue::Int(0));
    if let JValue::Obj(i) = this {
        if let Some(Native::Map(e)) = vm.arena.objects.get(i as usize).and_then(|o| o.native.as_ref()) {
            for (k, v) in e {
                if *k == key {
                    if let JValue::Int(x) = v { return Ok(JValue::Int(*x)); }
                }
            }
        }
    }
    Ok(dflt)
}

fn sp_get_bool(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let key = args.get(1).copied().unwrap_or(JValue::Null);
    let dflt = args.get(2).copied().unwrap_or(JValue::Int(0));
    if let JValue::Obj(i) = this {
        if let Some(Native::Map(e)) = vm.arena.objects.get(i as usize).and_then(|o| o.native.as_ref()) {
            for (k, v) in e {
                if *k == key {
                    if let JValue::Int(x) = v { return Ok(JValue::Int(*x)); }
                }
            }
        }
    }
    Ok(dflt)
}

fn sp_get_long(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let key = args.get(1).copied().unwrap_or(JValue::Null);
    let dflt = args.get(2).copied().unwrap_or(JValue::Long(0));
    if let JValue::Obj(i) = this {
        if let Some(Native::Map(e)) = vm.arena.objects.get(i as usize).and_then(|o| o.native.as_ref()) {
            for (k, v) in e {
                if *k == key {
                    if let JValue::Long(x) = v { return Ok(JValue::Long(*x)); }
                }
            }
        }
    }
    Ok(dflt)
}

fn sp_edit(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // Editor 直接复用同一个 Map 对象（apply/commit 不需要额外同步）
    let _ = vm;
    Ok(args.first().copied().unwrap_or(JValue::Null))
}

/// Editor.putXxx(key, value) -> Editor（存进同一个 Map，返回 this）
fn sp_put(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let key = args.get(1).copied().unwrap_or(JValue::Null);
    let val = args.get(2).copied().unwrap_or(JValue::Null);
    if let JValue::Obj(i) = this {
        if let Some(Native::Map(e)) = vm.arena.objects.get_mut(i as usize).and_then(|o| o.native.as_mut()) {
            let mut found = false;
            for (k, v) in e.iter_mut() {
                if *k == key { *v = val; found = true; break; }
            }
            if !found { e.push((key, val)); }
        }
    }
    Ok(this)
}

fn sp_bool_returning(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    // commit/apply 返回 this/true
    Ok(this)
}


/// InitOrigin.context() 原本返回静态单例里的 Application 字段，该字段只在
/// InitOrigin.init(Context) 里赋值，而 init() 会调 native 的
/// Lcom/wexfnw/libso/LoadNiMa;.init()（.so 加载器，dexvm 无 JNI bridge）。
/// 直接覆盖 context() 返回一个 stub Context，绕开 native 加载。
fn initorigin_context(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    let cid = vm
        .ensure_class_by_desc("Landroid/app/Application;")
        .map_err(NatErr::Fatal)?;
    Ok(JValue::Obj(
        vm.arena.alloc(cid, Vec::new(), Some(Native::Map(Vec::new()))),
    ))
}


/// Context/Application 的常见取子对象方法。返回非 null 的 stub，
/// 让调用方继续走 —— 直接给 null 会在调用点上炸成 msg="" 的 NPE，
/// 极难反查是哪个 Context 方法缺失。
fn generic_ctx_child(vm: &mut Vm, args: &[JValue], desc: &str) -> Result<JValue, NatErr> {
    // getApplicationContext() 这类返回自身的，直接把 this 还回去
    if desc == "self" {
        return Ok(args.first().copied().unwrap_or(JValue::Null));
    }
    let cid = vm.ensure_class_by_desc(desc).map_err(NatErr::Fatal)?;
    Ok(JValue::Obj(
        vm.arena.alloc(cid, Vec::new(), Some(Native::Map(Vec::new()))),
    ))
}

fn ctx_get_content_resolver(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    generic_ctx_child(vm, args, "Landroid/content/ContentResolver;")
}

fn ctx_get_application_context(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    generic_ctx_child(vm, args, "self")
}

fn ctx_get_resources(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    generic_ctx_child(vm, args, "Landroid/content/res/Resources;")
}

fn ctx_get_assets(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    generic_ctx_child(vm, args, "Landroid/content/res/AssetManager;")
}

fn ctx_get_main_looper(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    generic_ctx_child(vm, args, "Landroid/os/Looper;")
}


/// Settings.Secure/System/Global.getString(ContentResolver, key)
/// spider 常拿它读 ANDROID_ID 之类的设备标识做指纹。
/// 返回一个稳定的假值（同一进程内恒定，跨进程也恒定），足够业务用。
fn settings_get_string(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let key = args.get(1).copied().map(|v| read_str(vm, v)).unwrap_or_default();
    let val = match key.as_str() {
        "android_id" => "a1b2c3d4e5f60708",
        _ => "",
    };
    Ok(vm.alloc_string(val))
}

fn settings_get_int(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let _ = vm;
    let dflt = args.get(2).copied().unwrap_or(JValue::Int(0));
    Ok(dflt)
}

pub static ANDROID_SHIMS: &[NativeEntry] = &[
    e!("Landroid/provider/Settings$Secure;", "getString", "(Landroid/content/ContentResolver;Ljava/lang/String;)Ljava/lang/String;", false, settings_get_string),
    e!("Landroid/provider/Settings$Secure;", "getInt", "(Landroid/content/ContentResolver;Ljava/lang/String;I)I", false, settings_get_int),
    e!("Landroid/provider/Settings$System;", "getString", "(Landroid/content/ContentResolver;Ljava/lang/String;)Ljava/lang/String;", false, settings_get_string),
    e!("Landroid/provider/Settings$System;", "getInt", "(Landroid/content/ContentResolver;Ljava/lang/String;I)I", false, settings_get_int),
    e!("Landroid/provider/Settings$Global;", "getString", "(Landroid/content/ContentResolver;Ljava/lang/String;)Ljava/lang/String;", false, settings_get_string),
    e!("Landroid/provider/Settings$Global;", "getInt", "(Landroid/content/ContentResolver;Ljava/lang/String;I)I", false, settings_get_int),

    e!("Landroid/app/Application;", "getContentResolver", "()Landroid/content/ContentResolver;", true, ctx_get_content_resolver),
    e!("Landroid/app/Application;", "getApplicationContext", "()Landroid/content/Context;", true, ctx_get_application_context),
    e!("Landroid/app/Application;", "getResources", "()Landroid/content/res/Resources;", true, ctx_get_resources),
    e!("Landroid/app/Application;", "getAssets", "()Landroid/content/res/AssetManager;", true, ctx_get_assets),
    e!("Landroid/app/Application;", "getMainLooper", "()Landroid/os/Looper;", true, ctx_get_main_looper),
    e!("Landroid/content/Context;", "getContentResolver", "()Landroid/content/ContentResolver;", true, ctx_get_content_resolver),
    e!("Landroid/content/Context;", "getApplicationContext", "()Landroid/content/Context;", true, ctx_get_application_context),
    e!("Landroid/content/Context;", "getResources", "()Landroid/content/res/Resources;", true, ctx_get_resources),
    e!("Landroid/content/Context;", "getAssets", "()Landroid/content/res/AssetManager;", true, ctx_get_assets),
    e!("Landroid/content/Context;", "getMainLooper", "()Landroid/os/Looper;", true, ctx_get_main_looper),

    e!("Landroid/app/Application;", "getSharedPreferences", "(Ljava/lang/String;I)Landroid/content/SharedPreferences;", true, sp_get_shared_preferences),
    e!("Landroid/app/Application;", "getPackageName", "()Ljava/lang/String;", true, empty_str),
    e!("Landroid/app/Application;", "getCacheDir", "()Ljava/io/File;", true, null_ret),
    e!("Landroid/app/Application;", "getFilesDir", "()Ljava/io/File;", true, null_ret),
    e!("Landroid/app/Application;", "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;", true, null_ret),

    e!("Lcom/github/catvod/spider/InitOrigin;", "context", "()Landroid/app/Application;", false, initorigin_context),

    // SharedPreferences
    e!("Landroid/content/Context;", "getSharedPreferences", "(Ljava/lang/String;I)Landroid/content/SharedPreferences;", true, sp_get_shared_preferences),
    e!("Landroid/content/SharedPreferences;", "getString", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;", true, sp_get_string),
    e!("Landroid/content/SharedPreferences;", "getInt", "(Ljava/lang/String;I)I", true, sp_get_int),
    e!("Landroid/content/SharedPreferences;", "getBoolean", "(Ljava/lang/String;Z)Z", true, sp_get_bool),
    e!("Landroid/content/SharedPreferences;", "getLong", "(Ljava/lang/String;J)J", true, sp_get_long),
    e!("Landroid/content/SharedPreferences;", "edit", "()Landroid/content/SharedPreferences$Editor;", true, sp_edit),
    e!("Landroid/content/SharedPreferences$Editor;", "putString", "(Ljava/lang/String;Ljava/lang/String;)Landroid/content/SharedPreferences$Editor;", true, sp_put),
    e!("Landroid/content/SharedPreferences$Editor;", "putInt", "(Ljava/lang/String;I)Landroid/content/SharedPreferences$Editor;", true, sp_put),
    e!("Landroid/content/SharedPreferences$Editor;", "putBoolean", "(Ljava/lang/String;Z)Landroid/content/SharedPreferences$Editor;", true, sp_put),
    e!("Landroid/content/SharedPreferences$Editor;", "putLong", "(Ljava/lang/String;J)Landroid/content/SharedPreferences$Editor;", true, sp_put),
    e!("Landroid/content/SharedPreferences$Editor;", "apply", "()V", true, sp_bool_returning),
    e!("Landroid/content/SharedPreferences$Editor;", "commit", "()Z", true, sp_bool_returning),

    // Uri
    e!("Landroid/net/Uri;", "parse", "(Ljava/lang/String;)Landroid/net/Uri;", false, uri_parse),
    e!("Landroid/net/Uri;", "toString", "()Ljava/lang/String;", true, uri_to_string),
    e!("Landroid/net/Uri;", "getScheme", "()Ljava/lang/String;", true, uri_get_scheme),
    e!("Landroid/net/Uri;", "getHost", "()Ljava/lang/String;", true, uri_get_host),
    e!("Landroid/net/Uri;", "getPort", "()I", true, uri_get_port),
    e!("Landroid/net/Uri;", "getPath", "()Ljava/lang/String;", true, uri_get_path),
    e!("Landroid/net/Uri;", "getLastPathSegment", "()Ljava/lang/String;", true, uri_get_last_segment),
    e!("Landroid/net/Uri;", "getUserInfo", "()Ljava/lang/String;", true, uri_get_user_info),
    e!("Landroid/net/Uri;", "encode", "(Ljava/lang/String;)Ljava/lang/String;", false, uri_encode),
    e!("Landroid/net/Uri;", "decode", "(Ljava/lang/String;)Ljava/lang/String;", false, uri_decode),
    e!("Landroid/net/Uri;", "buildUpon", "()Landroid/net/Uri$Builder;", true, uri_build_upon),
    // Uri$Builder
    e!("Landroid/net/Uri$Builder;", "build", "()Landroid/net/Uri;", true, builder_build),
    e!("Landroid/net/Uri$Builder;", "fragment", "(Ljava/lang/String;)Landroid/net/Uri$Builder;", true, builder_self),
    e!("Landroid/net/Uri$Builder;", "path", "(Ljava/lang/String;)Landroid/net/Uri$Builder;", true, builder_self),
    e!("Landroid/net/Uri$Builder;", "query", "(Ljava/lang/String;)Landroid/net/Uri$Builder;", true, builder_self),
    // TextUtils
    e!("Landroid/text/TextUtils;", "isEmpty", "(Ljava/lang/CharSequence;)Z", false, text_is_empty),
    e!("Landroid/text/TextUtils;", "join", "(Ljava/lang/CharSequence;Ljava/lang/Iterable;)Ljava/lang/String;", false, text_join),
    e!("Landroid/text/TextUtils;", "join", "(Ljava/lang/CharSequence;[Ljava/lang/Object;)Ljava/lang/String;", false, text_join),
    // Environment
    e!("Landroid/os/Environment;", "getExternalStorageDirectory", "()Ljava/io/File;", false, env_external_dir),
    e!("Landroid/os/Environment;", "getExternalStoragePublicDirectory", "(Ljava/lang/String;)Ljava/io/File;", false, env_external_public),
    // Base64
    e!("Landroid/util/Base64;", "decode", "(Ljava/lang/String;I)[B", false, base64_decode),
    // android.util.Log 日志空壳（siteconfig 下载链用）
    e!("Landroid/util/Log;", "i", "(Ljava/lang/String;Ljava/lang/String;)I", false, shim_int),
    e!("Landroid/util/Log;", "d", "(Ljava/lang/String;Ljava/lang/String;)I", false, shim_int),
    e!("Landroid/util/Log;", "e", "(Ljava/lang/String;Ljava/lang/String;)I", false, shim_int),
    e!("Landroid/util/Log;", "w", "(Ljava/lang/String;Ljava/lang/String;)I", false, shim_int),
    e!("Landroid/util/Base64;", "encodeToString", "([BI)Ljava/lang/String;", false, base64_encode),
    e!("Landroid/util/Base64;", "encode", "([BI)[B", false, base64_encode_bytes),
    // Formatter
    e!("Landroid/text/format/Formatter;", "formatShortFileSize", "(Landroid/content/Context;J)Ljava/lang/String;", false, fmt_short_size),
    // Context（返回空，调用方一般能容忍）
    e!("Landroid/content/Context;", "getPackageName", "()Ljava/lang/String;", true, empty_str),
    e!("Landroid/content/Context;", "getCacheDir", "()Ljava/io/File;", true, null_ret),
    e!("Landroid/content/Context;", "getFilesDir", "()Ljava/io/File;", true, null_ret),
    e!("Landroid/content/Context;", "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;", true, null_ret),
    e!("Landroid/content/Context;", "getResources", "()Landroid/content/res/Resources;", true, null_ret),
    e!("Landroid/content/Context;", "getPackageManager", "()Landroid/content/pm/PackageManager;", true, null_ret),
    // Looper
    e!("Landroid/os/Looper;", "prepare", "()V", false, null_ret),
    e!("Landroid/os/Looper;", "myLooper", "()Landroid/os/Looper;", false, null_ret),
    e!("Landroid/os/Looper;", "getMainLooper", "()Landroid/os/Looper;", false, null_ret),
    e!("Landroid/os/Looper;", "loop", "()V", false, null_ret),
    // DisplayMetrics
    e!("Landroid/util/DisplayMetrics;", "density", "F", true, zero_ret),
    // java.util.function.*（Java 8 函数式接口）—— 让类解析通过
    e!("Ljava/util/function/Function;", "apply", "(Ljava/lang/Object;)Ljava/lang/Object;", true, passthrough_arg),
    e!("Ljava/util/function/Function;", "identity", "()Ljava/util/function/Function;", false, passthrough_arg),
    e!("Ljava/util/function/Consumer;", "accept", "(Ljava/lang/Object;)V", true, null_ret),
    e!("Ljava/util/function/BiConsumer;", "accept", "(Ljava/lang/Object;Ljava/lang/Object;)V", true, null_ret),
    e!("Ljava/util/function/Supplier;", "get", "()Ljava/lang/Object;", true, null_ret),
    e!("Ljava/util/function/Predicate;", "test", "(Ljava/lang/Object;)Z", true, zero_ret),
    e!("Ljava/util/function/IntUnaryOperator;", "applyAsInt", "(I)I", true, passthrough_arg),
    e!("Ljava/util/function/ToIntFunction;", "applyAsInt", "(Ljava/lang/Object;)I", true, zero_ret),
    e!("Ljava/util/function/BinaryOperator;", "apply", "(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;", true, passthrough_arg),
    // java.util.Comparator —— 排序用；返回 dummy，compare 一律 0（不改变顺序）
    e!("Ljava/util/Comparator;", "comparing", "(Ljava/util/function/Function;)Ljava/util/Comparator;", false, mk_cmp),
    e!("Ljava/util/Comparator;", "comparingInt", "(Ljava/util/function/ToIntFunction;)Ljava/util/Comparator;", false, mk_cmp),
    e!("Ljava/util/Comparator;", "comparingLong", "(Ljava/util/function/ToIntFunction;)Ljava/util/Comparator;", false, mk_cmp),
    e!("Ljava/util/Comparator;", "naturalOrder", "()Ljava/util/Comparator;", false, mk_cmp),
    e!("Ljava/util/Comparator;", "reverseOrder", "()Ljava/util/Comparator;", false, mk_cmp),
    e!("Ljava/util/Comparator;", "compare", "(Ljava/lang/Object;Ljava/lang/Object;)I", true, zero_ret),
    e!("Ljava/util/Comparator;", "thenComparing", "(Ljava/util/Comparator;)Ljava/util/Comparator;", true, builder_self),
    e!("Ljava/util/Comparator;", "reversed", "()Ljava/util/Comparator;", true, builder_self),
    // java.lang.String 补充（dexvm 未实现 replaceAll）
    e!("Ljava/lang/String;", "replaceAll", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;", true, string_replace_all),
    e!("Ljava/util/Comparator;", "thenComparing", "(Ljava/util/function/Function;)Ljava/util/Comparator;", true, builder_self),
    e!("Ljava/util/Comparator;", "thenComparingInt", "(Ljava/util/function/ToIntFunction;)Ljava/util/Comparator;", true, builder_self),
    e!("Ljava/util/Comparator;", "thenComparingLong", "(Ljava/util/function/ToIntFunction;)Ljava/util/Comparator;", true, builder_self),
];
