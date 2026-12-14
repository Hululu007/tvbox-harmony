//! JDK / Android 常用类补丁 shim
//!
//! dexvm 的 java feature 覆盖了大部分 java.lang/util，但缺：
//! - java.io.File（Local/WebDAV/Samba spider 必需）
//! - java.util.concurrent.Executors
//! - java.lang.Class.getType 等反射方法
//! - android.os.Handler（用同步执行代替消息队列）
//!
//! File 用 std::fs 真实现；线程池/Handler 退化为同步执行。
use dexvm::vm::native::{NativeEntry, NatErr};
use dexvm::vm::object::Native;
use dexvm::vm::value::JValue;
use dexvm::vm::Vm;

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

fn null_ret(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Null) }
/// Class.forName：返回真实 Class 对象（Gson/反射初始化要用），找不到类时返回 null 让上层走 catch。
fn class_for_name2(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let name = match args.get(0) {
        Some(JValue::Obj(oid)) => match vm.arena.objects.get(*oid as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::Str(s)) => s.clone(),
            _ => return Ok(JValue::Null),
        },
        _ => return Ok(JValue::Null),
    };
    let desc = if name.starts_with('[') { name.clone() } else { format!("L{};", name.replace('.', "/")) };
    match vm.ensure_class_by_desc(&desc) {
        Ok(c) => vm.class_obj(c).map_err(|e| NatErr::Fatal(e)),
        // 类不在 dex（多是 Android 系统类）：返回 java/lang/Object 的 Class 壳，
        // 避免后续 invoke-virtual(getMethod) 因 null receiver 抛 NPE；getMethod 本身是 noop。
        Err(_) => {
            let fallback = vm.ensure_class_by_desc("Ljava/lang/Object;").map_err(|e| NatErr::Fatal(e))?;
            vm.class_obj(fallback).map_err(|e| NatErr::Fatal(e))
        }
    }
}
fn currency_get_instance(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Null)
}
fn void_ret(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Null) }
fn zero_ret(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(0)) }
fn one_ret(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(1)) }
fn empty_str(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(vm.alloc_string("")) }
fn this_ret(_vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(args.first().copied().unwrap_or(JValue::Null))
}



fn biginteger_ctor(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/math/BigInteger;", Native::Map(Vec::new())))
}

fn sqlite_ctor(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Landroid/database/sqlite/SQLiteOpenHelper;", Native::Map(Vec::new())))
}

fn qbsdk_is_inited(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(0)) }

fn qbsdk_ctor(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Lcom/tencent/smtt/sdk/QbSdk;", Native::Map(Vec::new())))
}

fn clock_long(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    use std::time::{SystemTime, UNIX_EPOCH};
    let ms = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0);
    Ok(JValue::Long(ms))
}

fn runnable_ctor(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/lang/Runnable;", Native::Map(Vec::new())))
}

fn runnable_run(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Null) }

// ---------------- android.util.LruCache ----------------
fn lru_entries(vm: &Vm, args: &[JValue]) -> Vec<(JValue, JValue)> {
    match args.first().copied() {
        Some(JValue::Obj(id)) => vm.arena.objects.get(id as usize)
            .and_then(|o| o.native.as_ref())
            .and_then(|n| if let Native::Map(e) = n { Some(e.clone()) } else { None })
            .unwrap_or_default(),
        _ => Vec::new(),
    }
}

fn lru_ctor(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Landroid/util/LruCache;", Native::Map(Vec::new())))
}

fn lru_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let key = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    for (k, v) in lru_entries(vm, args) {
        if read_str(vm, k) == key { return Ok(v); }
    }
    Ok(JValue::Null)
}

fn lru_put(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let key = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let val = args.get(2).copied().unwrap_or(JValue::Null);
    if let Some(JValue::Obj(id)) = args.first().copied() {
        // 先在不可变借用期把 key 全转成 String，避免与后面的 mutable 借用冲突
        let keys: Vec<String> = match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::Map(es)) => es.iter().map(|(k, _)| read_str(vm, *k)).collect(),
            _ => Vec::new(),
        };
        let key_j = vm.alloc_string(&key);
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            if let Some(Native::Map(es)) = o.native.as_mut() {
                if let Some(pos) = keys.iter().position(|s| s == &key) {
                    let old = es[pos].1;
                    es[pos].1 = val;
                    return Ok(old);
                }
                es.push((key_j, val));
            }
        }
    }
    Ok(JValue::Null)
}

fn lru_remove(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let key = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    if let Some(JValue::Obj(id)) = args.first().copied() {
        let keys: Vec<String> = match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::Map(es)) => es.iter().map(|(k, _)| read_str(vm, *k)).collect(),
            _ => Vec::new(),
        };
        if let Some(pos) = keys.iter().position(|s| s == &key) {
            if let Some(o) = vm.arena.objects.get_mut(id as usize) {
                if let Some(Native::Map(es)) = o.native.as_mut() {
                    if pos < es.len() { return Ok(es.remove(pos).1); }
                }
            }
        }
    }
    Ok(JValue::Null)
}

fn lru_size(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Int(lru_entries(vm, args).len() as i32))
}

fn lru_clear(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if let Some(JValue::Obj(id)) = args.first().copied() {
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            if let Some(Native::Map(es)) = o.native.as_mut() { es.clear(); }
        }
    }
    Ok(JValue::Null)
}

fn lru_eviction_count(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(0)) }
fn lru_hit_count(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(0)) }
fn lru_miss_count(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(0)) }
fn lru_max_size(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Int(1000)) }

// ---------------- java.net 编解码 ----------------

fn url_encode(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // static native: args[0] 是占位，args[1] 才是 Java 第一个参数
    let s = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'*' => out.push(b as char),
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    Ok(vm.alloc_string(&out))
}

fn url_decode(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let b: Vec<u8> = s.bytes().collect();
    let mut out: Vec<u8> = Vec::new();
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) { out.push(v); i += 3; continue; }
        }
        if b[i] == b'+' { out.push(b' '); i += 1; continue; }
        out.push(b[i]);
        i += 1;
    }
    Ok(vm.alloc_string(&String::from_utf8_lossy(&out)))
}

// ---------------- 补充缺失类 / 方法 ----------------

/// Character.isWhitespace(int)
fn char_is_whitespace_int(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let c = match args.get(1).copied().unwrap_or(JValue::Int(0)) {
        JValue::Int(i) => char::from_u32(i as u32).unwrap_or(' '),
        _ => ' ',
    };
    Ok(JValue::Int(c.is_whitespace() as i32))
}

/// Character.isWhitespace(char)
fn char_is_whitespace(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let c = match args.get(1).copied().unwrap_or(JValue::Int(0)) {
        JValue::Int(i) => i as u8 as char,
        _ => ' ',
    };
    Ok(JValue::Int(c.is_whitespace() as i32))
}

/// java.lang.reflect.Method.invoke(Object, Object[]) —— 反射调用暂不支持，返回 null
fn method_invoke(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    // 反射探测的 Method 都是 noop 壳：调用结果按 Boolean(false) 返回，
    // 避免 payload 对返回值调 booleanValue() 时因 null receiver 抛 NPE。
    Ok(alloc_with(vm, "Ljava/lang/Boolean;", Native::BoolBox(false)))
}

/// Method.getName
fn method_name(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(vm.alloc_string("")) }

// ---------------- javax.net SSL 系列（spider 常自定义信任）----------------

fn ssl_factory(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljavax/net/ssl/SSLSocketFactory;", Native::Map(Vec::new())))
}
fn socket_factory(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljavax/net/SocketFactory;", Native::Map(Vec::new())))
}
fn ssl_context(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljavax/net/ssl/SSLContext;", Native::Map(Vec::new())))
}
fn null_arr(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "[Ljavax/net/ssl/TrustManager;",
        Native::Array(dexvm::vm::object::ArrayData::Obj(Vec::new()))))
}

/// Context 方法（fake Context 用）：返回 File/字符串，避免 NPE
fn ctx_get_dir(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/io/File;", Native::Str("/tmp".into())))
}

fn ctx_get_str(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(vm.alloc_string("com.wyf.tvbox"))
}

/// FileInputStream.available() —— 用 metadata 长度，无法定位时返回 0
fn fis_available(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Int(0))
}

/// Character.isSpaceChar(int)
fn char_is_space_char(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let c = match args.get(1).copied().unwrap_or(JValue::Int(0)) {
        JValue::Int(i) => char::from_u32(i as u32).unwrap_or(' '),
        _ => ' ',
    };
    Ok(JValue::Int(c.is_whitespace() as i32))
}

/// StringBuilder.lastIndexOf(String) —— 用当前 Str payload
fn sb_last_index_of(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let needle = args.get(1).copied().map(|v| read_str(vm, v)).unwrap_or_default();
    let hay = args.first().copied().map(|v| read_str(vm, v)).unwrap_or_default();
    Ok(JValue::Int(hay.rfind(&needle).map(|i| i as i32).unwrap_or(-1)))
}

/// Charset.forName / defaultCharset → 一律返回 UTF-8 Charset
fn charset_for_name(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/nio/charset/Charset;", Native::Str("UTF-8".into())))
}

fn charset_to_string(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(vm.alloc_string("UTF-8"))
}

/// 取 byte[] 的原始字节
fn bytes_payload(vm: &Vm, v: JValue) -> Vec<u8> {
    if let JValue::Obj(id) = v {
        if let Some(o) = vm.arena.objects.get(id as usize) {
            if let Some(Native::Array(dexvm::vm::object::ArrayData::Byte(b))) = o.native.as_ref() {
                return b.iter().map(|&x| x as u8).collect();
            }
        }
    }
    Vec::new()
}

/// new String(byte[], String charset) / new String(byte[])
fn str_init_bytes_charset(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let b = bytes_payload(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let s = String::from_utf8_lossy(&b).to_string();
    if let Some(JValue::Obj(id)) = args.first().copied() {
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            o.native = Some(Native::Str(s));
        }
    }
    Ok(JValue::Null)
}

fn str_init_bytes(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    str_init_bytes_charset(vm, args)
}

/// ByteArrayOutputStream.toString(String charset) —— dexvm 只认小写 charset 名
fn baos_to_string(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let bytes = match args.first().copied() {
        Some(JValue::Obj(id)) => match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::ByteArrayOutputStream(b)) => b.clone(),
            _ => Vec::new(),
        },
        _ => Vec::new(),
    };
    Ok(vm.alloc_string(&String::from_utf8_lossy(&bytes)))
}

// ---------------- java.io 补构造 ----------------

/// new ByteArrayOutputStream(int size) —— dexvm 只注册了无参构造
fn baos_init_size(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if let Some(JValue::Obj(id)) = args.first().copied() {
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            o.native = Some(Native::ByteArrayOutputStream(Vec::new()));
        }
    }
    Ok(JValue::Null)
}

/// ByteArrayOutputStream.writeTo(OutputStream) —— 暂无真实现，no-op
fn void_ret2(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Null) }
fn alloc_properties(vm: &mut Vm, _: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/util/Properties;", Native::Map(Vec::new())))
}
fn alloc_protocol(vm: &mut Vm, _: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Lokhttp3/Protocol;", Native::Map(Vec::new())))
}
fn alloc_content_resolver(vm: &mut Vm, _: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Landroid/content/ContentResolver;", Native::Map(Vec::new())))
}
fn alloc_tree_set(vm: &mut Vm, _: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/util/TreeSet;", Native::Map(Vec::new())))
}


fn long_zero_ret(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Long(0)) }

// ---------------- CatVod 内部类 / Android 反射 ----------------

/// CatVod 的 SpiderDebug.log —— 直接打到 stderr 便于观察
fn debug_log(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let mut parts: Vec<String> = Vec::new();
    for a in args.iter().skip(1) {
        let s = read_str(vm, *a);
        if !s.is_empty() { parts.push(s); }
    }
    if !parts.is_empty() { eprintln!("[SpiderDebug] {}", parts.join(" | ")); }
    Ok(JValue::Null)
}

/// ActivityThread.currentApplication() —— 无 Activity 环境，返回 null
/// CatVod Net/OkHttp.client() —— 返回一个新的 OkHttpClient
fn net_client(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Lokhttp3/OkHttpClient;", Native::Map(Vec::new())))
}

/// Class.getMethod / getDeclaredMethod —— 返回 stub Method（反射调用暂不支持）
fn class_get_method(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/lang/reflect/Method;", Native::Map(Vec::new())))
}

/// getDeclaredConstructor/getConstructor：返回 Constructor 空壳（Gson 会调 setAccessible）
fn ctor_shell(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/lang/reflect/Constructor;", Native::Map(Vec::new())))
}
/// getOwnerType：返回 Opaque Type 对象——b1.i.k 的类型判断会 fallthrough 到默认分支，
/// 既满足 b1.g.<init> 的 owner!=null 检查，又不会被递归 canonicalize。
fn owner_shell(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/lang/reflect/Type;", Native::Opaque))
}
/// getDeclaringClass/getOwnerType：返回稳定的 java/lang/Object Class 单例。
/// 关键：Gson 的 canonicalize 用 HashMap 做循环检测，每次新建对象会绕过检测导致无限递归。
fn declaring_class(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    let c = vm.ensure_class_by_desc("Ljava/lang/Object;").map_err(|e| NatErr::Fatal(e))?;
    vm.class_obj(c).map_err(|e| NatErr::Fatal(e)) // class_obj 内部有 class_obj 缓存，返回同一 oid
}
fn empty_array_obj(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "[Ljava/lang/reflect/Method;",
        Native::Array(dexvm::vm::object::ArrayData::Obj(Vec::new()))))
}

// ---------------- java.io.File（真实现）----------------

fn file_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.is_empty() { return Ok(JValue::Null); }
    let path = if args.len() >= 3 {
        // File(File parent, String child)
        let parent = read_str(vm, args[1]);
        let child = read_str(vm, args[2]);
        if parent.is_empty() { child } else { format!("{}/{}", parent.trim_end_matches('/'), child) }
    } else if args.len() == 2 {
        let a = args[1];
        match a {
            JValue::Obj(_) => {
                // File(File parent) 少见；File(String)
                let s = read_str(vm, a);
                if s.is_empty() { String::new() } else { s }
            }
            _ => read_str(vm, a),
        }
    } else {
        String::new()
    };
    if let JValue::Obj(id) = args[0] {
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            o.native = Some(Native::Str(path));
        }
    }
    Ok(JValue::Null)
}

fn file_path(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    Ok(vm.alloc_string(&p))
}

fn file_abs(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let abs = if p.starts_with('/') {
        p
    } else {
        std::env::current_dir().map(|d| d.join(&p).to_string_lossy().to_string())
            .unwrap_or(p)
    };
    Ok(vm.alloc_string(&abs))
}

fn file_name(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let n = p.trim_end_matches('/').rsplit('/').next().unwrap_or("").to_string();
    Ok(vm.alloc_string(&n))
}

fn file_exists(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(std::path::Path::new(&p).exists() as i32))
}

fn file_is_dir(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(std::path::Path::new(&p).is_dir() as i32))
}

fn file_is_file(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(std::path::Path::new(&p).is_file() as i32))
}

fn file_length(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let n = std::fs::metadata(&p).map(|m| m.len() as i64).unwrap_or(0);
    Ok(JValue::Int(n as i32))
}

fn file_last_modified(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let t = std::fs::metadata(&p).ok()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    Ok(JValue::Int(t as i32))
}

fn file_delete(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let ok = if std::path::Path::new(&p).is_dir() {
        std::fs::remove_dir_all(&p).is_ok()
    } else {
        std::fs::remove_file(&p).is_ok()
    };
    Ok(JValue::Int(ok as i32))
}

fn file_mkdirs(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let ok = std::path::Path::new(&p).is_dir() || std::fs::create_dir_all(&p).is_ok();
    Ok(JValue::Int(ok as i32))
}

fn file_list(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let mut names: Vec<JValue> = Vec::new();
    if let Ok(rd) = std::fs::read_dir(&p) {
        for e in rd.flatten() {
            let n = e.file_name().to_string_lossy().to_string();
            let s = vm.alloc_string(&n);
            names.push(s);
        }
    }
    Ok(alloc_with(vm, "[Ljava/lang/String;", Native::Array(dexvm::vm::object::ArrayData::Obj(names))))
}

fn file_list_files(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let p = read_str(vm, args.first().copied().unwrap_or(JValue::Null));
    let mut items: Vec<JValue> = Vec::new();
    if let Ok(rd) = std::fs::read_dir(&p) {
        for e in rd.flatten() {
            let full = e.path().to_string_lossy().to_string();
            let f = alloc_with(vm, "Ljava/io/File;", Native::Str(full));
            items.push(f);
        }
    }
    Ok(alloc_with(vm, "[Ljava/io/File;", Native::Array(dexvm::vm::object::ArrayData::Obj(items))))
}

// ---------------- java.util.concurrent.Executors ----------------

fn executors_pool(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Ljava/util/concurrent/ExecutorService;", Native::Map(Vec::new())))
}

fn executor_submit(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    // 没有真线程池：不执行 Runnable，返回 dummy Future（避免伪造 Target 崩溃）
    Ok(alloc_with(vm, "Ljava/util/concurrent/Future;", Native::Map(Vec::new())))
}

fn executor_shutdown(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Null) }

// ---------------- android.os.Handler ----------------

fn handler_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if let Some(JValue::Obj(id)) = args.first().copied() {
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            o.native = Some(Native::Map(Vec::new()));
        }
    }
    Ok(JValue::Null)
}

/// Handler.post(Runnable)：无消息循环，仅返回 true
fn handler_post(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Int(1))
}

/// 预创建一批外部类 —— dexvm 只在 register 时记 host_natives，
/// 若类从未被 ensure，DEX 里对它的引用会报 "class not found"。
pub fn preload_classes(vm: &mut Vm) {
    const DESCS: &[&str] = &[
        "Ljavax/net/ssl/SSLSocket;", "Ljavax/net/ssl/SSLSession;", "Ljavax/net/ssl/SSLContext;",
        "Ljavax/net/ssl/SSLSocketFactory;", "Ljavax/net/ssl/X509TrustManager;", "Ljavax/net/ssl/TrustManager;",
        "Ljavax/net/ssl/KeyManager;", "Ljavax/net/SocketFactory;", "Ljavax/net/ssl/HostnameVerifier;", "Ljavax/net/ssl/HttpsURLConnection;",
        "Ljava/net/HttpURLConnection;", "Ljava/net/URLConnection;", "Ljava/net/URL;", "Ljava/net/URI;",
        "Lokhttp3/OkHttpClient;", "Lokhttp3/OkHttpClient$Builder;", "Lokhttp3/Request;", "Lokhttp3/Request$Builder;",
        "Lokhttp3/Response;", "Lokhttp3/ResponseBody;", "Lokhttp3/Call;", "Lokhttp3/RequestBody;",
        "Lokhttp3/MediaType;", "Lokhttp3/Headers;", "Lokhttp3/HttpUrl;", "Lokhttp3/CookieJar;", "Lokhttp3/Dns;",
        "Lokhttp3/Interceptor;",
        "Ljava/util/concurrent/ExecutorService;", "Ljava/util/concurrent/Future;",
        "Ljava/util/concurrent/ScheduledExecutorService;", "Ljava/util/concurrent/TimeUnit;",
        "Ljava/lang/reflect/Method;", "Ljava/lang/reflect/Type;", "Ljava/lang/reflect/Field;",
        "Ljava/io/File;", "Ljava/io/FileInputStream;", "Ljava/io/FileOutputStream;", "Ljava/io/InputStreamReader;",
        "Ljava/io/ByteArrayOutputStream;", "Ljava/io/ByteArrayInputStream;", "Ljava/io/StringReader;",
        "Ljava/net/Socket;", "Ljava/nio/charset/Charset;", "Ljava/security/SecureRandom;",
        "Landroid/os/Handler;", "Landroid/os/Looper;", "Landroid/os/Message;", "Landroid/app/Activity;",
        "Landroid/app/Application;", "Landroid/app/ActivityThread;",
        "Lcom/github/catvod/crawler/Spider;", "Lcom/github/catvod/crawler/SpiderDebug;",
        "Lcom/github/catvod/net/OkHttp;", "Lcom/github/catvod/net/Net;",
        "Ljava/util/concurrent/atomic/AtomicLong;",
    ];
    for d in DESCS {
        let _ = vm.ensure_class_by_desc(d);
    }
}


// ---------------- java.util.BitSet ----------------
// payload 里 spider 用它做已抓取集合；dexvm 无内置，用全局表 + LongBox(id) 承载。
use std::sync::{Mutex, OnceLock};
static BITSETS: OnceLock<Mutex<std::collections::HashMap<u64, Vec<u64>>>> = OnceLock::new();
static NEXT_BITSET_ID: OnceLock<Mutex<u64>> = OnceLock::new();

fn bitsets() -> &'static Mutex<std::collections::HashMap<u64, Vec<u64>>> {
    BITSETS.get_or_init(|| Mutex::new(std::collections::HashMap::new()))
}
fn next_bitset_id() -> u64 {
    let m = NEXT_BITSET_ID.get_or_init(|| Mutex::new(1));
    let mut g = m.lock().unwrap();
    let id = *g;
    *g += 1;
    id
}
fn bitset_id(vm: &Vm, v: JValue) -> Option<u64> {
    if let JValue::Obj(id) = v {
        if let Some(o) = vm.arena.objects.get(id as usize) {
            if let Some(Native::LongBox(n)) = o.native.as_ref() {
                return Some(*n as u64);
            }
        }
    }
    None
}

fn bitset_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = next_bitset_id();
    bitsets().lock().unwrap().insert(id, Vec::new());
    if let Some(JValue::Obj(oid)) = args.first().copied() {
        if let Some(o) = vm.arena.objects.get_mut(oid as usize) {
            o.native = Some(Native::LongBox(id as i64));
        }
    }
    Ok(JValue::Null)
}

fn bitset_set(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = match bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)) { Some(i) => i, None => return Ok(JValue::Null) };
    let idx = match args.get(1) { Some(JValue::Int(i)) => *i as usize, _ => return Ok(JValue::Null) };
    let mut g = bitsets().lock().unwrap();
    if let Some(words) = g.get_mut(&id) {
        let w = idx / 64;
        if words.len() <= w { words.resize(w + 1, 0); }
        words[w] |= 1u64 << (idx % 64);
    }
    Ok(JValue::Null)
}

fn bitset_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = match bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)) { Some(i) => i, None => return Ok(JValue::Int(0)) };
    let idx = match args.get(1) { Some(JValue::Int(i)) => *i as usize, _ => return Ok(JValue::Int(0)) };
    let g = bitsets().lock().unwrap();
    let hit = g.get(&id).map(|w| {
        let wi = idx / 64;
        wi < w.len() && (w[wi] >> (idx % 64)) & 1 == 1
    }).unwrap_or(false);
    Ok(JValue::Int(hit as i32))
}

fn bitset_length(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = match bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)) { Some(i) => i, None => return Ok(JValue::Int(0)) };
    let g = bitsets().lock().unwrap();
    let mut len = 0usize;
    if let Some(words) = g.get(&id) {
        for (wi, w) in words.iter().enumerate() {
            if *w != 0 { len = wi * 64 + (64 - w.leading_zeros() as usize); }
        }
    }
    Ok(JValue::Int(len as i32))
}


// ---------------- java.util.concurrent.atomic.*Array / Reference ----------------
// okhttp 内部用它们做连接池计数；用全局表 + LongBox(id) 承载。
static ARRAYS_I: OnceLock<Mutex<std::collections::HashMap<u64, Vec<i32>>>> = OnceLock::new();
static ARRAYS_J: OnceLock<Mutex<std::collections::HashMap<u64, Vec<i64>>>> = OnceLock::new();
static REFS: OnceLock<Mutex<std::collections::HashMap<u64, JValue>>> = OnceLock::new();
static NEXT_AID: OnceLock<Mutex<u64>> = OnceLock::new();

fn arrays_i() -> &'static Mutex<std::collections::HashMap<u64, Vec<i32>>> { ARRAYS_I.get_or_init(|| Mutex::new(std::collections::HashMap::new())) }
fn arrays_j() -> &'static Mutex<std::collections::HashMap<u64, Vec<i64>>> { ARRAYS_J.get_or_init(|| Mutex::new(std::collections::HashMap::new())) }
fn refs() -> &'static Mutex<std::collections::HashMap<u64, JValue>> { REFS.get_or_init(|| Mutex::new(std::collections::HashMap::new())) }
fn next_aid() -> u64 {
    let m = NEXT_AID.get_or_init(|| Mutex::new(1_000_000));
    let mut g = m.lock().unwrap();
    let id = *g; *g += 1; id
}
fn set_native_id(vm: &mut Vm, v: JValue, id: u64) {
    if let JValue::Obj(oid) = v {
        if let Some(o) = vm.arena.objects.get_mut(oid as usize) { o.native = Some(Native::LongBox(id as i64)); }
    }
}

fn ia_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let n = match args.get(1) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let id = next_aid();
    arrays_i().lock().unwrap().insert(id, vec![0; n]);
    set_native_id(vm, args.first().copied().unwrap_or(JValue::Null), id);
    Ok(JValue::Null)
}
fn ia_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)).unwrap_or(0);
    let idx = match args.get(1) { Some(JValue::Int(i)) => *i as usize, _ => 0 };
    let g = arrays_i().lock().unwrap();
    Ok(JValue::Int(g.get(&id).and_then(|v| v.get(idx).copied()).unwrap_or(0)))
}
fn ia_set(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)).unwrap_or(0);
    let idx = match args.get(1) { Some(JValue::Int(i)) => *i as usize, _ => return Ok(JValue::Null) };
    let val = match args.get(2) { Some(JValue::Int(i)) => *i, _ => 0 };
    let mut g = arrays_i().lock().unwrap();
    if let Some(v) = g.get_mut(&id) { if idx < v.len() { v[idx] = val; } }
    Ok(JValue::Null)
}
fn ia_len(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)).unwrap_or(0);
    let g = arrays_i().lock().unwrap();
    Ok(JValue::Int(g.get(&id).map(|v| v.len()).unwrap_or(0) as i32))
}

fn la_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let n = match args.get(1) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let id = next_aid();
    arrays_j().lock().unwrap().insert(id, vec![0; n]);
    set_native_id(vm, args.first().copied().unwrap_or(JValue::Null), id);
    Ok(JValue::Null)
}
fn la_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)).unwrap_or(0);
    let idx = match args.get(1) { Some(JValue::Int(i)) => *i as usize, _ => 0 };
    let g = arrays_j().lock().unwrap();
    Ok(JValue::Long(g.get(&id).and_then(|v| v.get(idx).copied()).unwrap_or(0)))
}
fn la_set(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)).unwrap_or(0);
    let idx = match args.get(1) { Some(JValue::Int(i)) => *i as usize, _ => return Ok(JValue::Null) };
    let val = match args.get(2) { Some(JValue::Long(v)) => *v, Some(JValue::Int(v)) => *v as i64, _ => 0 };
    let mut g = arrays_j().lock().unwrap();
    if let Some(v) = g.get_mut(&id) { if idx < v.len() { v[idx] = val; } }
    Ok(JValue::Null)
}
fn la_len(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)).unwrap_or(0);
    let g = arrays_j().lock().unwrap();
    Ok(JValue::Int(g.get(&id).map(|v| v.len()).unwrap_or(0) as i32))
}

fn ref_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let init = args.get(1).copied().unwrap_or(JValue::Null);
    let id = next_aid();
    refs().lock().unwrap().insert(id, init);
    set_native_id(vm, args.first().copied().unwrap_or(JValue::Null), id);
    Ok(JValue::Null)
}
fn ref_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)).unwrap_or(0);
    let g = refs().lock().unwrap();
    Ok(g.get(&id).copied().unwrap_or(JValue::Null))
}
fn ref_set(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)).unwrap_or(0);
    let v = args.get(1).copied().unwrap_or(JValue::Null);
    refs().lock().unwrap().insert(id, v);
    Ok(JValue::Null)
}
fn ref_get_and_set(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)).unwrap_or(0);
    let nv = args.get(1).copied().unwrap_or(JValue::Null);
    let mut g = refs().lock().unwrap();
    let old = g.get(&id).copied().unwrap_or(JValue::Null);
    g.insert(id, nv);
    Ok(old)
}
fn ref_cas(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let id = bitset_id(vm, args.first().copied().unwrap_or(JValue::Null)).unwrap_or(0);
    let expect = args.get(1).copied().unwrap_or(JValue::Null);
    let nv = args.get(2).copied().unwrap_or(JValue::Null);
    let mut g = refs().lock().unwrap();
    let cur = g.get(&id).copied().unwrap_or(JValue::Null);
    let same = match (cur, expect) {
        (JValue::Null, JValue::Null) => true,
        (JValue::Obj(a), JValue::Obj(b)) => a == b,
        (JValue::Int(a), JValue::Int(b)) => a == b,
        (JValue::Long(a), JValue::Long(b)) => a == b,
        _ => false,
    };
    if same { g.insert(id, nv); Ok(JValue::Int(1)) } else { Ok(JValue::Int(0)) }
}


// ---------------- java.util.concurrent.TimeUnit ----------------
// payload 的混淆工具类在 <clinit> 里就 sget-object TimeUnit.SECONDS + toMillis，
// 缺了会让整个类初始化抛异常。单位用编号存在 IntBox：0=ns 1=us 2=ms 3=s 4=min 5=h 6=d
const UNIT_NS: [i64; 7] = [1, 1_000, 1_000_000, 1_000_000_000, 60_000_000_000, 3_600_000_000_000, 86_400_000_000_000];

fn tu_unit(vm: &Vm, v: JValue) -> i64 {
    if let JValue::Obj(id) = v {
        if let Some(o) = vm.arena.objects.get(id as usize) {
            if let Some(Native::IntBox(i)) = o.native.as_ref() {
                if *i >= 0 && (*i as usize) < UNIT_NS.len() { return UNIT_NS[*i as usize]; }
            }
        }
    }
    UNIT_NS[3] // 默认按秒
}
fn as_long(v: JValue) -> i64 {
    match v { JValue::Long(l) => l, JValue::Int(i) => i as i64, _ => 0 }
}
fn tu_to_nanos(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let u = tu_unit(vm, args.first().copied().unwrap_or(JValue::Null));
    let n = as_long(args.get(1).copied().unwrap_or(JValue::Null));
    Ok(JValue::Long(n.saturating_mul(u)))
}
fn tu_to_millis(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let u = tu_unit(vm, args.first().copied().unwrap_or(JValue::Null));
    let n = as_long(args.get(1).copied().unwrap_or(JValue::Null));
    Ok(JValue::Long(n.saturating_mul(u) / 1_000_000))
}
fn tu_convert(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let from = tu_unit(vm, args.first().copied().unwrap_or(JValue::Null));
    let n = as_long(args.get(1).copied().unwrap_or(JValue::Null));
    let to = tu_unit(vm, args.get(2).copied().unwrap_or(JValue::Null));
    Ok(JValue::Long(if to == 0 { n.saturating_mul(from) } else { n.saturating_mul(from) / to }))
}


// ---------------- java.io.StringReader 真实现 ----------------
// payload 的 HTML 实体解码器（merge.x3.l）靠它逐字符读取；
// 原来 <init> 用 void_ret2 不保存内容、read() 恒返回 0，会抛
// "Unexpected count of entities loaded"。
// 状态：native 里存「剩余内容」，每次 read 消费一个字符。
fn sr_payload_mut<'a>(vm: &'a mut Vm, v: JValue) -> Option<&'a mut String> {
    if let JValue::Obj(id) = v {
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            if let Some(Native::StringBuilder(s)) = o.native.as_mut() {
                return Some(s);
            }
        }
    }
    None
}

fn sr_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let text = read_str(vm, args.get(1).copied().unwrap_or(JValue::Null));
    if let JValue::Obj(oid) = args.first().copied().unwrap_or(JValue::Null) {
        if let Some(o) = vm.arena.objects.get_mut(oid as usize) {
            o.native = Some(Native::StringBuilder(text));
        }
    }
    Ok(JValue::Null)
}

fn sr_read(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let Some(rem) = sr_payload_mut(vm, this) else { return Ok(JValue::Int(-1)); };
    let mut it = rem.chars();
    match it.next() {
        Some(c) => {
            *rem = it.collect();
            Ok(JValue::Int(c as i32))
        }
        None => Ok(JValue::Int(-1)),
    }
}

fn sr_read_buf(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // read(char[] buf, int off, int len) -> 实际读到的字符数
    let this = args.first().copied().unwrap_or(JValue::Null);
    let off = match args.get(2) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let len = match args.get(3) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let Some(rem) = sr_payload_mut(vm, this) else { return Ok(JValue::Int(-1)); };
    let take: String = rem.chars().take(len).collect();
    if take.is_empty() { return Ok(JValue::Int(-1)); }
    let n = take.chars().count();
    *rem = rem.chars().skip(n).collect();
    // 写回 char[]：dexvm 用 ArrayData::Char(Vec<u16>) 表示
    if let Some(JValue::Obj(buf_id)) = args.get(1).copied() {
        if let Some(Native::Array(arr)) = vm.arena.objects.get(buf_id as usize).and_then(|o| o.native.as_ref()).cloned() {
            let mut data = arr;
            if let dexvm::vm::object::ArrayData::Char(v) = &mut data {
                for (i, c) in take.chars().enumerate() {
                    let idx = off + i;
                    if idx < v.len() { v[idx] = c as u16; }
                }
            }
            if let Some(o) = vm.arena.objects.get_mut(buf_id as usize) { o.native = Some(Native::Array(data)); }
        }
    }
    Ok(JValue::Int(n as i32))
}


// ---------------- java.io.Reader 基类方法走 payload ----------------
// payload 的混淆 Reader 子类（merge.y3.a）持有 StringReader，却调基类
// Reader.skip/read；桩实现返回 0 会让它读不到内容，抛
// "Unexpected count of entities loaded"。
fn rd_skip(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let n = match args.get(1) { Some(JValue::Long(v)) => *v, Some(JValue::Int(v)) => *v as i64, _ => 0 };
    if std::env::var("DEXVM_TRACE_IO").is_ok() {
        let desc = match this { JValue::Obj(id) => vm.class_desc_str(vm.arena.objects[id as usize].class).to_string(), _ => "<not-obj>".into() };
        let kind = match this { JValue::Obj(id) => match vm.arena.objects[id as usize].native.as_ref() {
            Some(Native::StringBuilder(_)) => "StringBuilder".to_string(),
            Some(other) => format!("{:?}", std::mem::discriminant(other)),
            None => "none".to_string() }, _ => "-".into() };
        eprintln!("[rd_skip] recv={} payload={} n={}", desc, kind, n);
    }
    let Some(rem) = sr_payload_mut(vm, this) else { return Ok(JValue::Long(0)); };
    let n = n.max(0) as usize;
    let skipped = rem.chars().take(n).count();
    *rem = rem.chars().skip(skipped).collect();
    Ok(JValue::Long(skipped as i64))
}

fn rd_read(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    // 有 char[] 参数时走带缓冲的版本
    if args.len() >= 2 {
        if let Some(JValue::Obj(_)) = args.get(1) { return sr_read_buf(vm, args); }
    }
    sr_read(vm, args)
}

macro_rules! e {
    ($cls:expr, $name:expr, $sig:expr, $inst:expr, $f:expr) => {
        NativeEntry { class: $cls, name: $name, sig: $sig, instance: $inst, f: $f }
    };
}


// ---------------- java.lang.String / StringReader 补充实现 ----------------
// dexvm 内核的 String 只有 <init>()V / length / charAt；
// payload 实际会用到 String(int[],int,int)、String(char[]) 和一批常用只读方法。
// StringReader 也缺 skip/close/mark/reset 和 read(char[],int,int)。
fn str_arg(vm: &Vm, v: JValue) -> String { read_str(vm, v) }

fn str_init_cp(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let off = match args.get(2) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let cnt = match args.get(3) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let mut out = String::new();
    if let Some(JValue::Obj(aid)) = args.get(1).copied() {
        if let Some(Native::Array(dexvm::vm::object::ArrayData::Int(v))) =
            vm.arena.objects.get(aid as usize).and_then(|o| o.native.as_ref()) {
            for &cp in v.iter().skip(off).take(cnt) {
                if let Some(c) = char::from_u32(cp as u32) { out.push(c); }
            }
        }
    }
    if let Some(JValue::Obj(oid)) = args.first().copied() {
        if let Some(o) = vm.arena.objects.get_mut(oid as usize) { o.native = Some(Native::Str(out)); }
    }
    Ok(JValue::Null)
}

fn str_init_chars(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let off = match args.get(2) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let cnt: Option<usize> = match args.get(3) { Some(JValue::Int(i)) => Some((*i).max(0) as usize), _ => None };
    let mut out = String::new();
    if let Some(JValue::Obj(aid)) = args.get(1).copied() {
        if let Some(Native::Array(dexvm::vm::object::ArrayData::Char(v))) =
            vm.arena.objects.get(aid as usize).and_then(|o| o.native.as_ref()) {
            let take_n = cnt.unwrap_or(v.len());
            for &c in v.iter().skip(off).take(take_n) {
                out.push(char::from_u32(c as u32).unwrap_or('\u{fffd}'));
            }
        }
    }
    if let Some(JValue::Obj(oid)) = args.first().copied() {
        if let Some(o) = vm.arena.objects.get_mut(oid as usize) { o.native = Some(Native::Str(out)); }
    }
    Ok(JValue::Null)
}

fn str_to_char_array(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let data: Vec<u16> = s.chars().map(|c| c as u32 as u16).collect();
    let cid = vm.ensure_class_by_desc("Ljava/lang/String;").unwrap_or(0);
    Ok(JValue::Obj(vm.arena.alloc(cid, Vec::new(),
        Some(Native::Array(dexvm::vm::object::ArrayData::Char(data))))))
}

fn str_substring(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let chars: Vec<char> = s.chars().collect();
    let b = match args.get(1) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let e = match args.get(2) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => chars.len() };
    let out: String = chars.iter().skip(b).take(e.saturating_sub(b)).collect();
    Ok(vm.alloc_string(&out))
}

fn str_index_of(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let sub = str_arg(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let from = match args.get(2) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let chars: Vec<char> = s.chars().collect();
    if from > chars.len() { return Ok(JValue::Int(-1)); }
    let tail: String = chars[from..].iter().collect();
    match tail.find(&sub as &str) {
        Some(pos) => Ok(JValue::Int((from + tail[..pos].chars().count()) as i32)),
        None => Ok(JValue::Int(-1)),
    }
}

fn str_contains(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let sub = str_arg(vm, args.get(1).copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(if s.contains(&sub as &str) { 1 } else { 0 }))
}

fn str_starts_with(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let p = str_arg(vm, args.get(1).copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(if s.starts_with(&p as &str) { 1 } else { 0 }))
}

fn str_ends_with(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let p = str_arg(vm, args.get(1).copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(if s.ends_with(&p as &str) { 1 } else { 0 }))
}

fn str_trim(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let t = s.trim().to_string();
    Ok(vm.alloc_string(&t))
}

fn str_replace(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let a = str_arg(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let b = str_arg(vm, args.get(2).copied().unwrap_or(JValue::Null));
    let out = if a.chars().count() == 1 && b.chars().count() == 1 {
        let ca = a.chars().next().unwrap();
        let cb = b.chars().next().unwrap();
        s.chars().map(|c| if c == ca { cb } else { c }).collect::<String>()
    } else { s.replace(&a as &str, &b as &str) };
    Ok(vm.alloc_string(&out))
}

fn str_split(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let sep = str_arg(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let parts: Vec<String> = if sep.is_empty() {
        s.chars().map(|c| c.to_string()).collect()
    } else { s.split(&sep as &str).map(|x| x.to_string()).collect() };
    let cid = vm.ensure_class_by_desc("Ljava/lang/String;").unwrap_or(0);
    let vals: Vec<JValue> = parts.iter().map(|p| vm.alloc_string(p)).collect();
    Ok(JValue::Obj(vm.arena.alloc(cid, Vec::new(),
        Some(Native::Array(dexvm::vm::object::ArrayData::Obj(vals))))))
}

fn str_concat(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let t = str_arg(vm, args.get(1).copied().unwrap_or(JValue::Null));
    let out = format!("{}{}", s, t);
    Ok(vm.alloc_string(&out))
}

fn str_is_empty(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(if s.is_empty() { 1 } else { 0 }))
}

fn str_value_of_obj(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let v = args.first().copied().unwrap_or(JValue::Null);
    let out = match v {
        JValue::Null => "null".to_string(),
        JValue::Int(i) => i.to_string(),
        JValue::Long(l) => l.to_string(),
        JValue::Float(f) => f.to_string(),
        JValue::Double(d) => d.to_string(),
        other => read_str(vm, other),
    };
    Ok(vm.alloc_string(&out))
}

fn sr_skip2(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let n = match args.get(1) { Some(JValue::Long(v)) => (*v).max(0) as usize, _ => 0 };
    let Some(rem) = sr_payload_mut(vm, this) else { return Ok(JValue::Long(0)); };
    let total = rem.chars().count();
    let take = n.min(total);
    *rem = rem.chars().skip(take).collect();
    Ok(JValue::Long(take as i64))
}

fn sr_read_buf3(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    sr_read_buf(vm, args)
}

fn sr_read_buf2(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let len = match args.get(1).copied() {
        Some(JValue::Obj(id)) => vm.arena.objects.get(id as usize)
            .and_then(|o| o.native.as_ref())
            .map(|n| match n {
                Native::Array(dexvm::vm::object::ArrayData::Char(v)) => v.len(),
                _ => 0,
            }).unwrap_or(0),
        _ => 0,
    };
    let a2 = [args[0], args[1], JValue::Int(0), JValue::Int(len as i32)];
    sr_read_buf(vm, &a2)
}

fn void_ret_ignore(_vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> { Ok(JValue::Null) }


fn str_region_matches(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // regionMatches(boolean ignoreCase, int toffset, String other, int ooffset, int len)
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let ignore = matches!(args.get(1), Some(JValue::Int(v)) if *v != 0);
    let toff = match args.get(2) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let other = str_arg(vm, args.get(3).copied().unwrap_or(JValue::Null));
    let ooff = match args.get(4) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let len = match args.get(5) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let a: Vec<char> = s.chars().skip(toff).take(len).collect();
    let b: Vec<char> = other.chars().skip(ooff).take(len).collect();
    if a.len() != len || b.len() != len { return Ok(JValue::Int(0)); }
    let eq = if ignore {
        a.iter().zip(b.iter()).all(|(x, y)| x.to_lowercase().eq(y.to_lowercase()))
    } else { a == b };
    if std::env::var("DEXVM_TRACE_RM").is_ok() {
        eprintln!("[rm] self={:?} toff={} other={:?} ooff={} len={} ignore={} -> {}",
            s.chars().take(30).collect::<String>(), toff,
            other.chars().take(30).collect::<String>(), ooff, len, ignore, eq);
    }
    Ok(JValue::Int(if eq { 1 } else { 0 }))
}

fn str_equals(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let a = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let b = str_arg(vm, args.get(1).copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(if a == b { 1 } else { 0 }))
}

fn str_equals_ignore_case(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let a = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let b = str_arg(vm, args.get(1).copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(if a.to_lowercase() == b.to_lowercase() { 1 } else { 0 }))
}

fn str_compare_to(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let a = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let b = str_arg(vm, args.get(1).copied().unwrap_or(JValue::Null));
    Ok(JValue::Int(match a.cmp(&b) {
        std::cmp::Ordering::Less => -1,
        std::cmp::Ordering::Equal => 0,
        std::cmp::Ordering::Greater => 1,
    }))
}

fn str_hash_code(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // Java String.hashCode: s[0]*31^(n-1) + ... + s[n-1]
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let mut h: i32 = 0;
    for c in s.chars() { h = h.wrapping_mul(31).wrapping_add(c as u32 as i32); }
    Ok(JValue::Int(h))
}

fn str_char_at(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let i = match args.get(1) { Some(JValue::Int(v)) => (*v).max(0) as usize, _ => 0 };
    let c = s.chars().nth(i).unwrap_or('\0');
    Ok(JValue::Int(c as u32 as i32))
}

fn str_to_lower(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let t = s.to_lowercase();
    Ok(vm.alloc_string(&t))
}

fn str_to_upper(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let t = s.to_uppercase();
    Ok(vm.alloc_string(&t))
}


fn str_region_matches4(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // regionMatches(int toffset, String other, int ooffset, int len)  —— 无 ignoreCase
    let s = str_arg(vm, args.first().copied().unwrap_or(JValue::Null));
    let toff = match args.get(1) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let other = str_arg(vm, args.get(2).copied().unwrap_or(JValue::Null));
    let ooff = match args.get(3) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let len = match args.get(4) { Some(JValue::Int(i)) => (*i).max(0) as usize, _ => 0 };
    let a: Vec<char> = s.chars().skip(toff).take(len).collect();
    let b: Vec<char> = other.chars().skip(ooff).take(len).collect();
    if a.len() != len || b.len() != len { return Ok(JValue::Int(0)); }
    Ok(JValue::Int(if a == b { 1 } else { 0 }))
}


/// Character.isDigit(char)
fn char_is_digit(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let c = match args.get(1).copied().unwrap_or(JValue::Int(0)) {
        JValue::Int(i) => char::from_u32(i as u32).unwrap_or('\0'),
        _ => '\0',
    };
    Ok(JValue::Int(c.is_ascii_digit() as i32))
}

/// Character.isLetterOrDigit(char) —— jsoup 的 TokenQueue.matchesWord() 靠它
/// 判断"这是不是一个标签名"。之前误注册成 char_is_whitespace，
/// 导致 isLetterOrDigit('d') 返回 false，所有 CSS 标签选择器都解析失败。
fn char_is_letter_or_digit(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let c = match args.get(1).copied().unwrap_or(JValue::Int(0)) {
        JValue::Int(i) => char::from_u32(i as u32).unwrap_or('\0'),
        _ => '\0',
    };
    let r = c.is_alphanumeric();
    if std::env::var("DEXVM_TRACE_CHAR").is_ok() {
        eprintln!("[char] isLetterOrDigit({:?} = {}) -> {}", c, c as u32, r);
    }
    Ok(JValue::Int(r as i32))
}

fn char_is_letter(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let c = match args.get(1).copied().unwrap_or(JValue::Int(0)) {
        JValue::Int(i) => char::from_u32(i as u32).unwrap_or('\0'),
        _ => '\0',
    };
    Ok(JValue::Int(c.is_alphabetic() as i32))
}


/// TreeMap：WexAiJuXiaFan 用 new TreeMap(Map) 做深拷贝。
/// Native::Map 的条目类型是 (JValue, JValue)，key 也必须是 JValue（字符串对象）。
fn treemap_init_empty(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    if let JValue::Obj(i) = this {
        if let Some(o) = vm.arena.objects.get_mut(i as usize) {
            o.native = Some(Native::Map(Vec::new()));
        }
    }
    Ok(JValue::Null)
}

fn treemap_init_map(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let src = args.get(1).copied().unwrap_or(JValue::Null);
    let entries: Vec<(JValue, JValue)> = match src {
        JValue::Obj(id) => match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::Map(e)) => e.clone(),
            _ => Vec::new(),
        },
        _ => Vec::new(),
    };
    if let JValue::Obj(i) = this {
        if let Some(o) = vm.arena.objects.get_mut(i as usize) {
            o.native = Some(Native::Map(entries));
        }
    }
    Ok(JValue::Null)
}

fn treemap_put(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let k = args.get(1).copied().unwrap_or(JValue::Null);
    let v = args.get(2).copied().unwrap_or(JValue::Null);
    if let JValue::Obj(i) = this {
        if let Some(o) = vm.arena.objects.get_mut(i as usize) {
            if let Some(Native::Map(e)) = o.native.as_mut() {
                let mut found = false;
                for (k2, v2) in e.iter_mut() {
                    if *k2 == k { *v2 = v; found = true; break; }
                }
                if !found { e.push((k, v)); }
            }
        }
    }
    Ok(JValue::Null)
}

fn treemap_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let k = args.get(1).copied().unwrap_or(JValue::Null);
    if let JValue::Obj(i) = this {
        if let Some(Native::Map(e)) = vm.arena.objects.get(i as usize).and_then(|o| o.native.as_ref()) {
            for (k2, v2) in e {
                if *k2 == k { return Ok(*v2); }
            }
        }
    }
    Ok(JValue::Null)
}

fn treemap_size(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    if let JValue::Obj(i) = this {
        if let Some(Native::Map(e)) = vm.arena.objects.get(i as usize).and_then(|o| o.native.as_ref()) {
            return Ok(JValue::Int(e.len() as i32));
        }
    }
    Ok(JValue::Int(0))
}

/// KeyFactory.getInstance(String) —— WexAiYiYs 用它做签名/解密。
/// 返回一个非 null 的占位对象，让后续 generatePublic 之类的调用能走到（返回 null）。
fn keyfactory_get_instance(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    let cid = vm.ensure_class_by_desc("Ljava/security/KeyFactory;").unwrap_or(0);
    Ok(JValue::Obj(vm.arena.alloc(cid, Vec::new(), Some(Native::Map(Vec::new())))))
}


/// Gson 的 TypeToken 无参构造器会做：
///   Type sup = getClass().getGenericSuperclass();
///   if (!(sup instanceof ParameterizedType)) throw "Must only create direct subclasses of TypeToken";
/// dexvm 没有泛型擦除信息，Class shim 只能给出 null。这里造一个 ParameterizedType
/// stub，让校验通过，并把 getActualTypeArguments()[0] 给成 Object.class
/// （spider 拿到的都是 Map/List 这种，按 Object 反序列化后续还能用）。
/// Native::Map 里按字符串 key 取值（jdk_shims 本地版）
fn jmap_get(vm: &Vm, obj: JValue, key: &str) -> Option<JValue> {
    let JValue::Obj(oid) = obj else { return None };
    let entries = match vm.arena.objects.get(oid as usize)?.native.as_ref()? {
        Native::Map(e) => e.clone(),
        _ => return None,
    };
    for (k, v) in entries {
        if read_str(vm, k) == key { return Some(v); }
    }
    None
}

/// Native::Map 里按字符串 key 写值（jdk_shims 本地版）
fn jmap_put(vm: &mut Vm, obj: JValue, key: &str, val: JValue) {
    let JValue::Obj(oid) = obj else { return };
    let mut entries = match vm.arena.objects.get(oid as usize).and_then(|o| o.native.as_ref()) {
        Some(Native::Map(e)) => e.clone(),
        _ => Vec::new(),
    };
    entries.retain(|(k, _)| read_str(vm, *k) != key);
    let k = vm.alloc_string(key);
    entries.push((k, val));
    if let Some(o) = vm.arena.objects.get_mut(oid as usize) {
        o.native = Some(Native::Map(entries));
    }
}

/// 静态分析（ttanalyze + checkcast 恢复）得出的 TypeToken 子类 → 真实泛型：
/// (rawType descriptor, [元素类型 descriptor...])
/// R8 剥离了 Signature 属性，但 checkcast/const-class 保留在字节码里。
fn static_type_token(tt_desc: &str) -> Option<(&'static str, Vec<&'static str>)> {
    // tt_desc 是点分类名（com.github.catvod.spider.merge.l.f），非 descriptor
    let d = tt_desc.trim_start_matches("com.github.catvod.spider.merge.");
    match d {
        "l.f" | "l.g" => Some(("Ljava/util/LinkedHashMap;", vec!["Ljava/lang/String;", "Ljava/lang/Object;"])),
        "m0.a" => Some(("Ljava/util/ArrayList;", vec!["Lcom/github/catvod/spider/merge/m0/g;"])),
        "m.a" | "m.c" | "m0.b" | "o.f" | "p.d" | "s.a" | "t.a" | "u.a" | "w.b" | "w.d" =>
            Some(("Ljava/util/ArrayList;", vec!["Ljava/lang/Object;"])),
        _ => None,
    }
}

/// 构造一个 ParameterizedType 壳：raw=raw_desc, actualArgs=arg_descs 的 Class 对象
fn make_pt_shell(vm: &mut Vm, raw_desc: &str, arg_descs: &[&str]) -> JValue {
    let ptid = vm.ensure_class_by_desc("Ljava/lang/reflect/ParameterizedType;").unwrap_or(0);
    let oid = vm.arena.alloc(ptid, Vec::new(), Some(Native::Map(Vec::new())));
    if let Ok(rid) = vm.ensure_class_by_desc(raw_desc) {
        if let Ok(obj) = vm.class_obj(rid) { jmap_put(vm, JValue::Obj(oid), "__raw", obj); }
    }
    let mut objs = Vec::new();
    for d in arg_descs {
        if let Ok(id) = vm.ensure_class_by_desc(d) {
            if let Ok(obj) = vm.class_obj(id) { objs.push(obj); }
        }
    }
    let aid = vm.ensure_class_by_desc("[Ljava/lang/reflect/Type;").unwrap_or(0);
    let arr = vm.arena.alloc(aid, Vec::new(), Some(Native::Array(dexvm::vm::object::ArrayData::Obj(objs))));
    jmap_put(vm, JValue::Obj(oid), "__args", JValue::Obj(arr));
    JValue::Obj(oid)
}

fn class_generic_superclass(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let ptid = vm.ensure_class_by_desc("Ljava/lang/reflect/ParameterizedType;").map_err(NatErr::Fatal)?;
    let oid = vm.arena.alloc(ptid, Vec::new(), Some(Native::Map(Vec::new())));
    // 接收者 = TypeToken 子类的 Class 对象，取它的 descriptor 查静态表
    let tt_desc = args.first().and_then(|v| {
        let JValue::Obj(cid) = v else { return None };
        let native = vm.arena.objects.get(*cid as usize)?.native.as_ref()?;
        match native {
            Native::ClassObj(dexvm::vm::object::ClassOrPrim::Class(c)) => Some(vm.class_desc_str(*c).to_string()),
            _ => None,
        }
    });
    if let Some(desc) = tt_desc.as_deref() {
        if let Some((raw, elems)) = static_type_token(desc) {
            // TypeToken 校验用 if-Ne 比较 getRawType()==g1/a.class，必须返回 g1/a.class；
            // 真实反序列化类型靠 __args 传，不放 __raw（否则校验失败）。
            if let Ok(g1a) = vm.ensure_class_by_desc("Lcom/github/catvod/spider/merge/g1/a;") {
                if let Ok(raw_obj) = vm.class_obj(g1a) {
                    jmap_put(vm, JValue::Obj(oid), "__raw", raw_obj);
                }
            }
            // 关键：Gson 取 actualArgs[0] 作为反序列化目标类型。
            // 正确结构是 g1/a<raw<elems...>>：外层 actualArgs[0] = 内层 PT(raw<elems>)。
            // 之前直接把 elems 的 Class 放进外层 args，导致 Gson 取 args[0]=String.class
            // 期望根是 String → "Expected a string but was BEGIN_OBJECT"。
            let inner = make_pt_shell(vm, raw, &elems);
            let aid = vm.ensure_class_by_desc("[Ljava/lang/reflect/Type;").unwrap_or(0);
            let arr = vm.arena.alloc(aid, Vec::new(), Some(Native::Array(dexvm::vm::object::ArrayData::Obj(vec![inner]))));
            jmap_put(vm, JValue::Obj(oid), "__args", JValue::Obj(arr));
        }
    }
    Ok(JValue::Obj(oid))
}

/// 每个 spider 开始前重置（保留 API 兼容，静态映射方案已不依赖计数）
pub fn reset_type_token_nth() {}

fn pt_get_raw_type(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // 从 PT 壳自身的 __raw 读（class_generic_superclass 按 TypeToken 子类静态分析填入）。
    if let Some(JValue::Obj(oid)) = args.first() {
        if let Some(raw) = jmap_get(vm, JValue::Obj(*oid), "__raw") {
            return Ok(raw);
        }
    }
    // 兜底 Object.class（未知 TypeToken 子类）
    let cid = vm.ensure_class_by_desc("Ljava/lang/Object;").map_err(NatErr::Fatal)?;
    vm.class_obj(cid).map_err(NatErr::Fatal)
}

fn pt_get_actual_type_args(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // 优先从 PT 壳 __args 读（静态分析恢复的元素类型）
    if let Some(JValue::Obj(oid)) = args.first() {
        if let Some(JValue::Obj(aid)) = jmap_get(vm, JValue::Obj(*oid), "__args") {
            return Ok(JValue::Obj(aid));
        }
    }
    let cid = vm.ensure_class_by_desc("Ljava/lang/Object;").map_err(NatErr::Fatal)?;
    let obj = vm.class_obj(cid).map_err(NatErr::Fatal)?;
    let aid = vm.ensure_class_by_desc("[Ljava/lang/reflect/Type;").unwrap_or(0);
    Ok(JValue::Obj(vm.arena.alloc(
        aid, Vec::new(),
        Some(Native::Array(dexvm::vm::object::ArrayData::Obj(vec![obj, obj]))),
    )))
}

pub static JDK_SHIMS: &[NativeEntry] = &[
    // java.util.Currency —— Guard payload 的某些类 <clinit> 会取 Currency.getInstance(Locale)，
    // 它只用于格式化显示，返回 null 即可让代码走 fallback（不要抛类未找到）。
    e!("Ljava/util/Currency;", "getInstance", "(Ljava/util/Locale;)Ljava/util/Currency;", false, currency_get_instance),
    e!("Ljava/util/Currency;", "getInstance", "(Ljava/lang/String;)Ljava/util/Currency;", false, currency_get_instance),
    e!("Ljava/util/Currency;", "getCurrencyCode", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/util/Currency;", "getSymbol", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/util/Currency;", "getSymbol", "(Ljava/util/Locale;)Ljava/lang/String;", true, empty_str),
    e!("Ljava/util/Currency;", "getDefaultFractionDigits", "()I", true, zero_ret),
    e!("Ljava/lang/reflect/ParameterizedType;", "getRawType", "()Ljava/lang/reflect/Type;", true, pt_get_raw_type),
    e!("Ljava/lang/reflect/ParameterizedType;", "getActualTypeArguments", "()[Ljava/lang/reflect/Type;", true, pt_get_actual_type_args),
    e!("Ljava/lang/reflect/ParameterizedType;", "getOwnerType", "()Ljava/lang/reflect/Type;", true, null_ret),
    // WildcardType / GenericArrayType 常用 getter（Gson 反射用）
    e!("Ljava/lang/reflect/WildcardType;", "getUpperBounds", "()[Ljava/lang/reflect/Type;", true, empty_array_obj),
    e!("Ljava/lang/reflect/WildcardType;", "getLowerBounds", "()[Ljava/lang/reflect/Type;", true, empty_array_obj),
    e!("Ljava/lang/reflect/GenericArrayType;", "getGenericComponentType", "()Ljava/lang/reflect/Type;", true, declaring_class),
    e!("Ljava/lang/reflect/TypeVariable;", "getBounds", "()[Ljava/lang/reflect/Type;", true, empty_array_obj),
    e!("Ljava/lang/reflect/TypeVariable;", "getName", "()Ljava/lang/String;", true, empty_str),


    e!("Ljava/util/TreeMap;", "<init>", "()V", true, treemap_init_empty),
    e!("Ljava/util/TreeMap;", "<init>", "(Ljava/util/Map;)V", true, treemap_init_map),
    e!("Ljava/util/TreeMap;", "put", "(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;", true, treemap_put),
    e!("Ljava/util/TreeMap;", "get", "(Ljava/lang/Object;)Ljava/lang/Object;", true, treemap_get),
    e!("Ljava/util/TreeMap;", "size", "()I", true, treemap_size),
    e!("Ljava/security/KeyFactory;", "getInstance", "(Ljava/lang/String;)Ljava/security/KeyFactory;", false, keyfactory_get_instance),

    // java.util.BitSet
    e!("Ljava/util/BitSet;", "<init>", "()V", true, bitset_init),
    e!("Ljava/util/BitSet;", "set", "(I)V", true, bitset_set),
    e!("Ljava/util/BitSet;", "get", "(I)Z", true, bitset_get),
    e!("Ljava/util/BitSet;", "length", "()I", true, bitset_length),
    // atomic arrays / reference
    e!("Ljava/util/concurrent/atomic/AtomicIntegerArray;", "<init>", "(I)V", true, ia_init),
    e!("Ljava/util/concurrent/atomic/AtomicIntegerArray;", "get", "(I)I", true, ia_get),
    e!("Ljava/util/concurrent/atomic/AtomicIntegerArray;", "set", "(II)V", true, ia_set),
    e!("Ljava/util/concurrent/atomic/AtomicIntegerArray;", "length", "()I", true, ia_len),
    e!("Ljava/util/concurrent/atomic/AtomicLongArray;", "<init>", "(I)V", true, la_init),
    e!("Ljava/util/concurrent/atomic/AtomicLongArray;", "get", "(I)J", true, la_get),
    e!("Ljava/util/concurrent/atomic/AtomicLongArray;", "set", "(IJ)V", true, la_set),
    e!("Ljava/util/concurrent/atomic/AtomicLongArray;", "length", "()I", true, la_len),
    // AtomicLong：类壳 + noop 方法（Guard payload 只在字段初始化里 new，值不参与抓取逻辑）
    e!("Ljava/lang/reflect/TypeVariable;", "<init>", "()V", true, void_ret2),
    e!("Ljava/lang/reflect/TypeVariable;", "getTime", "()J", true, long_zero_ret),
    e!("Ljava/lang/reflect/TypeVariable;", "toString", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/lang/reflect/GenericArrayType;", "<init>", "()V", true, void_ret2),
    e!("Ljava/lang/reflect/GenericArrayType;", "getTime", "()J", true, long_zero_ret),
    e!("Ljava/lang/reflect/GenericArrayType;", "toString", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/lang/reflect/WildcardType;", "<init>", "()V", true, void_ret2),
    e!("Ljava/lang/reflect/WildcardType;", "getTime", "()J", true, long_zero_ret),
    e!("Ljava/lang/reflect/WildcardType;", "toString", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/sql/Date;", "<init>", "()V", true, void_ret2),
    e!("Ljava/sql/Date;", "getTime", "()J", true, long_zero_ret),
    e!("Ljava/sql/Date;", "toString", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/sql/Date;", "valueOf", "(Ljava/lang/String;)LDate;", false, null_ret),
    e!("Ljava/sql/Timestamp;", "<init>", "()V", true, void_ret2),
    e!("Ljava/sql/Timestamp;", "getTime", "()J", true, long_zero_ret),
    e!("Ljava/sql/Timestamp;", "toString", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/sql/Timestamp;", "valueOf", "(Ljava/lang/String;)LTimestamp;", false, null_ret),
    e!("Ljava/io/Writer;", "<init>", "()V", true, void_ret2),
    e!("Ljava/io/Writer;", "write", "(Ljava/lang/String;)V", true, void_ret2),
    e!("Ljava/io/Writer;", "flush", "()V", true, void_ret2),
    e!("Ljava/io/Writer;", "close", "()V", true, void_ret2),
    e!("Ljava/lang/ReflectiveOperationException;", "<init>", "()V", true, void_ret2),
    e!("Ljava/lang/ReflectiveOperationException;", "<init>", "(Ljava/lang/String;)V", true, void_ret2),
    e!("Ljava/lang/reflect/Modifier;", "<init>", "()V", true, void_ret2),
    e!("Ljava/lang/reflect/Modifier;", "<init>", "(Ljava/lang/String;)V", true, void_ret2),
    e!("Ljava/lang/ThreadLocal;", "remove", "()V", true, void_ret2),
    e!("Ljava/lang/Boolean;", "booleanValue", "()Z", true, zero_ret),
    e!("Ljava/lang/Boolean;", "valueOf", "(Z)Ljava/lang/Boolean;", false, null_ret),
    e!("Ljava/lang/Boolean;", "parseBoolean", "(Ljava/lang/String;)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isStatic", "(I)Z", false, one_ret),
    e!("Ljava/lang/reflect/Modifier;", "isPublic", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isPrivate", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isProtected", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isFinal", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isAbstract", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isInterface", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isSynthetic", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isNative", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isTransient", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isVolatile", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "isStrict", "(I)Z", false, zero_ret),
    e!("Ljava/lang/reflect/Modifier;", "toString", "(I)Ljava/lang/String;", false, empty_str),
    e!("Ljava/sql/Time;", "<init>", "()V", true, void_ret2),
    e!("Ljava/sql/Time;", "<init>", "(J)V", true, void_ret2),
    e!("Ljava/sql/Time;", "<init>", "(Ljava/lang/String;)V", true, void_ret2),
    e!("Ljava/sql/Time;", "getTime", "()J", true, long_zero_ret),
    e!("Ljava/sql/Time;", "toString", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/lang/annotation/Annotation;", "<init>", "()V", true, void_ret2),
    e!("Ljava/lang/annotation/Annotation;", "<init>", "(J)V", true, void_ret2),
    e!("Ljava/lang/annotation/Annotation;", "<init>", "(Ljava/lang/String;)V", true, void_ret2),
    e!("Ljava/lang/annotation/Annotation;", "getTime", "()J", true, long_zero_ret),
    e!("Ljava/lang/annotation/Annotation;", "toString", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/util/EnumSet;", "<init>", "()V", true, void_ret2),
    e!("Ljava/util/EnumSet;", "of", "(Ljava/lang/Class;)Ljava/util/EnumSet;", false, null_ret),
    e!("Ljava/util/EnumSet;", "add", "(Ljava/lang/Object;)Z", true, one_ret),
    e!("Ljava/util/EnumSet;", "contains", "(Ljava/lang/Object;)Z", true, zero_ret),
    e!("Ljava/util/EnumSet;", "iterator", "()Ljava/util/Iterator;", true, null_ret),
    e!("Ljava/util/EnumSet;", "size", "()I", true, zero_ret),
    e!("Ljava/util/EnumMap;", "<init>", "()V", true, void_ret2),
    e!("Ljava/util/EnumMap;", "of", "(Ljava/lang/Class;)Ljava/util/EnumSet;", false, null_ret),
    e!("Ljava/util/EnumMap;", "add", "(Ljava/lang/Object;)Z", true, one_ret),
    e!("Ljava/util/EnumMap;", "contains", "(Ljava/lang/Object;)Z", true, zero_ret),
    e!("Ljava/util/EnumMap;", "iterator", "()Ljava/util/Iterator;", true, null_ret),
    e!("Ljava/util/EnumMap;", "size", "()I", true, zero_ret),
    e!("Lokhttp3/EventListener$Factory;", "<init>", "()V", true, void_ret2),
    e!("Lokhttp3/EventListener$Factory;", "toString", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/lang/Void;", "<init>", "()V", true, void_ret2),
    // 订阅源实测缺失的系统类（DuanJuAiQiMiao/WexAiWenCai/WexAiYueYue）
    e!("Ljava/util/Properties;", "<init>", "()V", true, alloc_properties),
    e!("Ljava/util/Properties;", "getProperty", "(Ljava/lang/String;)Ljava/lang/String;", true, empty_str),
    e!("Ljava/util/Properties;", "setProperty", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/Object;", true, null_ret),
    e!("Ljava/util/Properties;", "load", "(Ljava/io/InputStream;)V", true, void_ret2),
    e!("Lokhttp3/Protocol;", "<init>", "()V", true, alloc_protocol),
    e!("Landroid/content/ContentResolver;", "<init>", "()V", true, alloc_content_resolver),
    e!("Ljava/util/TreeMap;", "entrySet", "()Ljava/util/Set;", true, alloc_tree_set),
    e!("Ljava/util/concurrent/atomic/AtomicLong;", "<init>", "()V", true, void_ret2),
    e!("Ljava/util/concurrent/atomic/AtomicLong;", "<init>", "(J)V", true, void_ret2),
    e!("Ljava/util/concurrent/atomic/AtomicLong;", "get", "()J", true, long_zero_ret),
    e!("Ljava/util/concurrent/atomic/AtomicLong;", "set", "(J)V", true, void_ret2),
    e!("Ljava/util/concurrent/atomic/AtomicLong;", "getAndIncrement", "()J", true, long_zero_ret),
    e!("Ljava/util/concurrent/atomic/AtomicLong;", "incrementAndGet", "()J", true, long_zero_ret),
    e!("Ljava/util/concurrent/atomic/AtomicLong;", "addAndGet", "(J)J", true, long_zero_ret),
    e!("Ljava/util/concurrent/atomic/AtomicReference;", "<init>", "()V", true, ref_init),
    e!("Ljava/util/concurrent/atomic/AtomicReference;", "<init>", "(Ljava/lang/Object;)V", true, ref_init),
    e!("Ljava/util/concurrent/atomic/AtomicReference;", "get", "()Ljava/lang/Object;", true, ref_get),
    e!("Ljava/util/concurrent/atomic/AtomicReference;", "set", "(Ljava/lang/Object;)V", true, ref_set),
    e!("Ljava/util/concurrent/atomic/AtomicReference;", "getAndSet", "(Ljava/lang/Object;)Ljava/lang/Object;", true, ref_get_and_set),
    e!("Ljava/util/concurrent/atomic/AtomicReference;", "compareAndSet", "(Ljava/lang/Object;Ljava/lang/Object;)Z", true, ref_cas),
    // java.io.Reader 基类：payload 里的混淆 Reader 子类会调基类方法，
    // 缺了会被 auto_stub 成空类返回 null，触发 OkHttp "Must be true" 断言。
    e!("Ljava/io/Reader;", "markSupported", "()Z", true, one_ret),
    e!("Ljava/io/Reader;", "ready", "()Z", true, one_ret),
    e!("Ljava/io/Reader;", "read", "()I", true, rd_read),
    e!("Ljava/io/Reader;", "read", "([C)I", true, rd_read),
    e!("Ljava/io/Reader;", "read", "([CII)I", true, rd_read),
    e!("Ljava/io/Reader;", "close", "()V", true, void_ret2),
    e!("Ljava/io/Reader;", "skip", "(J)J", true, rd_skip),
    // InputStream 同理
    e!("Ljava/io/InputStream;", "markSupported", "()Z", true, one_ret),
    e!("Ljava/io/InputStream;", "available", "()I", true, zero_ret),
    e!("Ljava/io/InputStream;", "read", "()I", true, zero_ret),
    e!("Ljava/io/InputStream;", "read", "([B)I", true, zero_ret),
    e!("Ljava/io/InputStream;", "read", "([BII)I", true, zero_ret),
    e!("Ljava/io/InputStream;", "close", "()V", true, void_ret2),
    e!("Ljava/io/InputStream;", "skip", "(J)J", true, long_zero_ret),
    // java.util.concurrent.TimeUnit
    e!("Ljava/util/concurrent/TimeUnit;", "toNanos", "(J)J", true, tu_to_nanos),
    e!("Ljava/util/concurrent/TimeUnit;", "toMillis", "(J)J", true, tu_to_millis),
    e!("Ljava/util/concurrent/TimeUnit;", "convert", "(JLjava/util/concurrent/TimeUnit;)J", true, tu_convert),
    // java.io.File
    e!("Ljava/io/File;", "<init>", "(Ljava/lang/String;)V", true, file_init),
    e!("Ljava/io/File;", "<init>", "(Ljava/io/File;Ljava/lang/String;)V", true, file_init),
    e!("Ljava/io/File;", "<init>", "(Ljava/lang/String;Ljava/lang/String;)V", true, file_init),
    e!("Ljava/io/File;", "getPath", "()Ljava/lang/String;", true, file_path),
    e!("Ljava/io/File;", "getAbsolutePath", "()Ljava/lang/String;", true, file_abs),
    e!("Ljava/io/File;", "getName", "()Ljava/lang/String;", true, file_name),
    e!("Ljava/io/File;", "getParent", "()Ljava/lang/String;", true, file_path),
    e!("Ljava/io/File;", "exists", "()Z", true, file_exists),
    e!("Ljava/io/File;", "isDirectory", "()Z", true, file_is_dir),
    e!("Ljava/io/File;", "isFile", "()Z", true, file_is_file),
    e!("Ljava/io/File;", "length", "()J", true, file_length),
    e!("Ljava/io/File;", "lastModified", "()J", true, file_last_modified),
    e!("Ljava/io/File;", "delete", "()Z", true, file_delete),
    e!("Ljava/io/File;", "mkdirs", "()Z", true, file_mkdirs),
    e!("Ljava/io/File;", "mkdir", "()Z", true, file_mkdirs),
    e!("Ljava/io/File;", "list", "()[Ljava/lang/String;", true, file_list),
    e!("Ljava/io/File;", "listFiles", "()[Ljava/io/File;", true, file_list_files),
    e!("Ljava/io/File;", "toString", "()Ljava/lang/String;", true, file_path),
    // java.util.concurrent.Executors
    // ExecutorCompletionService：并发下载 siteconfig 用，空壳 noop
    e!("Ljava/util/concurrent/ExecutorCompletionService;", "<init>", "(Ljava/util/concurrent/Executor;)V", true, null_ret),
    // 并发接口空壳（Callable/Future/Runnable 等）
    e!("Ljava/util/concurrent/Callable;", "call", "()Ljava/lang/Object;", true, null_ret),
    e!("Ljava/util/concurrent/Future;", "get", "()Ljava/lang/Object;", true, null_ret),
    e!("Ljava/util/concurrent/Future;", "get", "(JLjava/util/concurrent/TimeUnit;)Ljava/lang/Object;", true, null_ret),
    e!("Ljava/util/concurrent/Future;", "isDone", "()Z", true, null_ret),
    e!("Ljava/util/concurrent/Future;", "cancel", "(Z)Z", true, null_ret),
    e!("Ljava/util/concurrent/ExecutorCompletionService;", "submit", "(Ljava/util/concurrent/Callable;)Ljava/util/concurrent/Future;", true, null_ret),
    e!("Ljava/util/concurrent/ExecutorCompletionService;", "poll", "(JLjava/util/concurrent/TimeUnit;)Ljava/util/concurrent/Future;", true, null_ret),
    e!("Ljava/util/concurrent/ExecutorCompletionService;", "take", "()Ljava/util/concurrent/Future;", true, null_ret),
    e!("Ljava/util/concurrent/Executors;", "newFixedThreadPool", "(I)Ljava/util/concurrent/ExecutorService;", false, executors_pool),
    e!("Ljava/util/concurrent/Executors;", "newSingleThreadExecutor", "()Ljava/util/concurrent/ExecutorService;", false, executors_pool),
    e!("Ljava/util/concurrent/Executors;", "newCachedThreadPool", "()Ljava/util/concurrent/ExecutorService;", false, executors_pool),
    e!("Ljava/util/concurrent/Executors;", "newScheduledThreadPool", "(I)Ljava/util/concurrent/ScheduledExecutorService;", false, executors_pool),
    e!("Ljava/util/concurrent/ExecutorService;", "submit", "(Ljava/lang/Runnable;)Ljava/util/concurrent/Future;", true, executor_submit),
    e!("Ljava/util/concurrent/ExecutorService;", "submit", "(Ljava/util/concurrent/Callable;)Ljava/util/concurrent/Future;", true, executor_submit),
    e!("Ljava/util/concurrent/ExecutorService;", "execute", "(Ljava/lang/Runnable;)V", true, executor_submit),
    e!("Ljava/util/concurrent/ExecutorService;", "shutdown", "()V", true, executor_shutdown),
    e!("Ljava/util/concurrent/ExecutorService;", "shutdownNow", "()Ljava/util/List;", true, executor_shutdown),
    // java.io.ByteArrayOutputStream
    e!("Ljava/io/ByteArrayOutputStream;", "<init>", "(I)V", true, baos_init_size),
    e!("Ljava/io/ByteArrayOutputStream;", "writeTo", "(Ljava/io/OutputStream;)V", true, void_ret2),
    e!("Ljava/io/ByteArrayOutputStream;", "reset", "()V", true, void_ret2),
    e!("Ljava/io/ByteArrayOutputStream;", "size", "()I", true, zero_ret),
    // java.io.InputStreamReader
    e!("Ljava/io/InputStreamReader;", "<init>", "(Ljava/io/InputStream;)V", true, void_ret2),
    e!("Ljava/io/InputStreamReader;", "<init>", "(Ljava/io/InputStream;Ljava/lang/String;)V", true, void_ret2),
    e!("Ljava/io/InputStreamReader;", "read", "()I", true, zero_ret),
    e!("Ljava/io/InputStreamReader;", "close", "()V", true, void_ret2),
    // java.nio.charset.Charset —— dexvm 的 normalize_charset 不认 "UTF-8" 等人写法，
    // 直接宽容返回 UTF-8 的 Charset 实例
    e!("Ljava/nio/charset/Charset;", "forName", "(Ljava/lang/String;)Ljava/nio/charset/Charset;", false, charset_for_name),
    e!("Ljava/nio/charset/Charset;", "isSupported", "(Ljava/lang/String;)Z", false, one_ret),
    e!("Ljava/nio/charset/Charset;", "name", "()Ljava/lang/String;", true, charset_to_string),
    e!("Ljava/nio/charset/Charset;", "displayName", "()Ljava/lang/String;", true, charset_to_string),
    e!("Ljava/nio/charset/Charset;", "toString", "()Ljava/lang/String;", true, charset_to_string),
    e!("Ljava/nio/charset/Charset;", "defaultCharset", "()Ljava/nio/charset/Charset;", false, charset_for_name),
    // java.io.ByteArrayOutputStream.toString(String)
    e!("Ljava/io/ByteArrayOutputStream;", "toString", "(Ljava/lang/String;)Ljava/lang/String;", true, baos_to_string),
    // java.lang.String(byte[], charset) —— dexvm 的 decode_bytes 只认小写 charset 名，
    // spider 常传 "UTF-8"，直接宽松解成 UTF-8
    e!("Ljava/lang/String;", "<init>", "([BLjava/lang/String;)V", true, str_init_bytes_charset),
    e!("Ljava/lang/String;", "<init>", "([B)V", true, str_init_bytes),
    e!("Ljava/lang/String;", "<init>", "([III)V", true, str_init_cp),
    e!("Ljava/lang/String;", "<init>", "([C)V", true, str_init_chars),
    e!("Ljava/lang/String;", "<init>", "([CII)V", true, str_init_chars),
    e!("Ljava/lang/String;", "toCharArray", "()[C", true, str_to_char_array),
    e!("Ljava/lang/String;", "substring", "(I)Ljava/lang/String;", true, str_substring),
    e!("Ljava/lang/String;", "substring", "(II)Ljava/lang/String;", true, str_substring),
    e!("Ljava/lang/String;", "indexOf", "(Ljava/lang/String;)I", true, str_index_of),
    e!("Ljava/lang/String;", "indexOf", "(Ljava/lang/String;I)I", true, str_index_of),
    e!("Ljava/lang/String;", "contains", "(Ljava/lang/CharSequence;)Z", true, str_contains),
    e!("Ljava/lang/String;", "startsWith", "(Ljava/lang/String;)Z", true, str_starts_with),
    e!("Ljava/lang/String;", "endsWith", "(Ljava/lang/String;)Z", true, str_ends_with),
    e!("Ljava/lang/String;", "trim", "()Ljava/lang/String;", true, str_trim),
    e!("Ljava/lang/String;", "replace", "(CC)Ljava/lang/String;", true, str_replace),
    e!("Ljava/lang/String;", "replace", "(Ljava/lang/CharSequence;Ljava/lang/CharSequence;)Ljava/lang/String;", true, str_replace),
    e!("Ljava/lang/String;", "split", "(Ljava/lang/String;)[Ljava/lang/String;", true, str_split),
    e!("Ljava/lang/String;", "concat", "(Ljava/lang/String;)Ljava/lang/String;", true, str_concat),
    e!("Ljava/lang/String;", "isEmpty", "()Z", true, str_is_empty),
    e!("Ljava/lang/String;", "regionMatches", "(ZILjava/lang/String;II)Z", true, str_region_matches),
    e!("Ljava/lang/String;", "regionMatches", "(ILjava/lang/String;II)Z", true, str_region_matches4),
    e!("Ljava/lang/String;", "equals", "(Ljava/lang/Object;)Z", true, str_equals),
    e!("Ljava/lang/String;", "equalsIgnoreCase", "(Ljava/lang/String;)Z", true, str_equals_ignore_case),
    e!("Ljava/lang/String;", "compareTo", "(Ljava/lang/String;)I", true, str_compare_to),
    e!("Ljava/lang/String;", "hashCode", "()I", true, str_hash_code),
    e!("Ljava/lang/String;", "charAt", "(I)C", true, str_char_at),
    e!("Ljava/lang/String;", "toLowerCase", "()Ljava/lang/String;", true, str_to_lower),
    e!("Ljava/lang/String;", "toUpperCase", "()Ljava/lang/String;", true, str_to_upper),
    e!("Ljava/lang/String;", "valueOf", "(Ljava/lang/Object;)Ljava/lang/String;", true, str_value_of_obj),
    e!("Ljava/lang/String;", "valueOf", "(I)Ljava/lang/String;", true, str_value_of_obj),
    e!("Ljava/lang/String;", "<init>", "([BLjava/nio/charset/Charset;)V", true, str_init_bytes),
    // javax.net.ssl.SSLSocket
    e!("Ljavax/net/ssl/SSLSocket;", "getSession", "()Ljavax/net/ssl/SSLSession;", true, null_ret),
    e!("Ljavax/net/ssl/SSLSocket;", "startHandshake", "()V", true, void_ret2),
    e!("Ljavax/net/ssl/SSLSocket;", "setEnabledProtocols", "([Ljava/lang/String;)V", true, void_ret2),
    e!("Ljavax/net/ssl/SSLSocket;", "getSupportedProtocols", "()[Ljava/lang/String;", true, null_ret),
    e!("Ljavax/net/ssl/SSLSocket;", "close", "()V", true, void_ret2),
    e!("Ljavax/net/ssl/SSLServerSocketFactory;", "getDefault", "()Ljavax/net/ServerSocketFactory;", false, socket_factory),
    // javax.net / javax.net.ssl
    e!("Ljavax/net/SocketFactory;", "getDefault", "()Ljavax/net/SocketFactory;", false, socket_factory),
    e!("Ljavax/net/SocketFactory;", "createSocket", "(Ljava/lang/String;I)Ljava/net/Socket;", true, null_ret),
    e!("Ljavax/net/ssl/SSLSocketFactory;", "createSocket", "()Ljava/net/Socket;", true, null_ret),
    e!("Ljavax/net/ssl/SSLSocketFactory;", "getDefault", "()Ljavax/net/SocketFactory;", false, ssl_factory),
    e!("Ljavax/net/ssl/SSLSocketFactory;", "createSocket", "(Ljava/net/Socket;Ljava/lang/String;IZ)Ljava/net/Socket;", true, null_ret),
    e!("Ljavax/net/ssl/SSLContext;", "getInstance", "(Ljava/lang/String;)Ljavax/net/ssl/SSLContext;", false, ssl_context),
    e!("Ljavax/net/ssl/SSLContext;", "getDefault", "()Ljavax/net/ssl/SSLContext;", false, ssl_context),
    e!("Ljavax/net/ssl/SSLContext;", "init", "([Ljavax/net/ssl/KeyManager;[Ljavax/net/ssl/TrustManager;Ljava/security/SecureRandom;)V", true, void_ret2),
    e!("Ljavax/net/ssl/SSLContext;", "getSocketFactory", "()Ljavax/net/ssl/SSLSocketFactory;", true, ssl_factory),
    e!("Ljavax/net/ssl/X509TrustManager;", "checkClientTrusted", "([Ljava/security/cert/X509Certificate;Ljava/lang/String;)V", true, void_ret2),
    e!("Ljavax/net/ssl/X509TrustManager;", "checkServerTrusted", "([Ljava/security/cert/X509Certificate;Ljava/lang/String;)V", true, void_ret2),
    e!("Ljavax/net/ssl/X509TrustManager;", "getAcceptedIssuers", "()[Ljava/security/cert/X509Certificate;", true, null_ret),
    e!("Ljavax/net/ssl/TrustManager;", "getAcceptedIssuers", "()[Ljava/security/cert/X509Certificate;", true, null_ret),
    e!("Ljava/security/SecureRandom;", "<init>", "()V", true, void_ret2),
    e!("Ljavax/net/ssl/SSLSession;", "getPeerHost", "()Ljava/lang/String;", true, null_ret),
    // android.content.Context
    e!("Landroid/content/Context;", "getApplicationContext", "()Landroid/content/Context;", true, this_ret),
    e!("Landroid/content/Context;", "getCacheDir", "()Ljava/io/File;", true, ctx_get_dir),
    e!("Landroid/content/Context;", "getFilesDir", "()Ljava/io/File;", true, ctx_get_dir),
    e!("Landroid/content/Context;", "getExternalFilesDir", "(Ljava/lang/String;)Ljava/io/File;", true, ctx_get_dir),
    e!("Landroid/content/Context;", "getExternalCacheDir", "()Ljava/io/File;", true, ctx_get_dir),
    e!("Landroid/content/Context;", "getPackageName", "()Ljava/lang/String;", true, ctx_get_str),
    e!("Landroid/content/Context;", "getBaseContext", "()Landroid/content/Context;", true, this_ret),
    e!("Landroid/content/Context;", "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;", true, null_ret),
    // FileInputStream / StringBuilder / Character 补丁
    e!("Ljava/io/FileInputStream;", "available", "()I", true, fis_available),
    e!("Ljava/io/FileInputStream;", "read", "()I", true, zero_ret),
    e!("Ljava/io/FileInputStream;", "read", "([BII)I", true, zero_ret),
    e!("Ljava/lang/StringBuilder;", "lastIndexOf", "(Ljava/lang/String;)I", true, sb_last_index_of),
    e!("Ljava/lang/StringBuilder;", "indexOf", "(Ljava/lang/String;)I", true, sb_last_index_of),
    e!("Ljava/lang/Character;", "isSpaceChar", "(I)Z", false, char_is_space_char),
    // java.lang.Character
    e!("Ljava/lang/Character;", "isWhitespace", "(C)Z", false, char_is_whitespace),
    e!("Ljava/lang/Character;", "isWhitespace", "(I)Z", false, char_is_whitespace_int),
    // javax.net.ssl.HttpsURLConnection
    e!("Ljavax/net/ssl/HttpsURLConnection;", "setSSLSocketFactory", "(Ljavax/net/ssl/SSLSocketFactory;)V", true, void_ret2),
    e!("Ljavax/net/ssl/HttpsURLConnection;", "setHostnameVerifier", "(Ljavax/net/ssl/HostnameVerifier;)V", true, void_ret2),
    e!("Ljavax/net/ssl/HttpsURLConnection;", "getHostnameVerifier", "()Ljavax/net/ssl/HostnameVerifier;", true, null_ret),
    e!("Ljavax/net/ssl/HttpsURLConnection;", "setDefaultHostnameVerifier", "(Ljavax/net/ssl/HostnameVerifier;)V", false, void_ret2),
    e!("Ljavax/net/ssl/HttpsURLConnection;", "setDefaultSSLSocketFactory", "(Ljavax/net/ssl/SSLSocketFactory;)V", false, void_ret2),
    e!("Ljava/lang/Character;", "isDigit", "(C)Z", false, char_is_digit),
    e!("Ljava/lang/Character;", "isLetterOrDigit", "(C)Z", false, char_is_letter_or_digit),
    e!("Ljava/lang/Character;", "isLetter", "(C)Z", false, char_is_letter),
    // java.lang.reflect.Method
    e!("Ljava/lang/reflect/Method;", "invoke", "(Ljava/lang/Object;[Ljava/lang/Object;)Ljava/lang/Object;", true, method_invoke),
    e!("Ljava/lang/reflect/Method;", "getName", "()Ljava/lang/String;", true, method_name),
    e!("Ljava/lang/reflect/Method;", "setAccessible", "(Z)V", true, void_ret2),
    // javax.net.ssl.HostnameVerifier / java.util.concurrent.ThreadLocalRandom / okhttp CookieJar
    e!("Ljavax/net/ssl/HostnameVerifier;", "verify", "(Ljava/lang/String;Ljavax/net/ssl/SSLSession;)Z", true, one_ret),
    e!("Ljava/util/concurrent/ThreadLocalRandom;", "current", "()Ljava/util/concurrent/ThreadLocalRandom;", false, null_ret),
    e!("Ljava/util/concurrent/ThreadLocalRandom;", "nextInt", "(I)I", true, zero_ret),
    e!("Lokhttp3/CookieJar;", "saveFromResponse", "(Lokhttp3/HttpUrl;Ljava/util/List;)V", true, void_ret2),
    e!("Lokhttp3/CookieJar;", "loadForRequest", "(Lokhttp3/HttpUrl;)Ljava/util/List;", true, null_ret),
    e!("Ljava/io/FileInputStream;", "<init>", "(Ljava/io/File;)V", true, void_ret2),
    e!("Ljava/io/FileInputStream;", "<init>", "(Ljava/lang/String;)V", true, void_ret2),
    e!("Ljava/io/FileInputStream;", "close", "()V", true, void_ret2),
    e!("Ljava/io/StringReader;", "<init>", "(Ljava/lang/String;)V", true, sr_init),
    e!("Ljava/io/StringReader;", "markSupported", "()Z", true, one_ret),
    e!("Ljava/io/StringReader;", "ready", "()Z", true, one_ret),
    e!("Ljava/io/StringReader;", "read", "()I", true, sr_read),
    e!("Ljava/io/StringReader;", "read", "([C)I", true, sr_read_buf2),
    e!("Ljava/io/StringReader;", "read", "([CII)I", true, sr_read_buf3),
    e!("Ljava/io/StringReader;", "skip", "(J)J", true, sr_skip2),
    e!("Ljava/io/StringReader;", "close", "()V", true, void_ret_ignore),
    e!("Ljava/io/StringReader;", "mark", "(I)V", true, void_ret_ignore),
    e!("Ljava/io/StringReader;", "reset", "()V", true, void_ret_ignore),
    e!("Ljava/io/StringReader;", "read", "([CII)I", true, sr_read_buf),
    e!("Ljava/io/StringReader;", "close", "()V", true, void_ret2),
    // CatVod 内部：SpiderDebug
    e!("Lcom/github/catvod/crawler/SpiderDebug;", "log", "(Ljava/lang/String;)V", false, debug_log),
    e!("Lcom/github/catvod/crawler/SpiderDebug;", "log", "(Ljava/lang/String;Ljava/lang/String;)V", false, debug_log),
    e!("Lcom/github/catvod/crawler/SpiderDebug;", "log", "(Ljava/lang/Object;)V", false, debug_log),
    e!("Lcom/github/catvod/crawler/SpiderDebug;", "log", "(Ljava/lang/Throwable;)V", false, debug_log),
    e!("Lcom/github/catvod/crawler/SpiderDebug;", "log", "(Ljava/lang/String;Ljava/lang/Throwable;)V", false, debug_log),
    // CatVod Net/OkHttp
    e!("Lcom/github/catvod/net/OkHttp;", "client", "()Lokhttp3/OkHttpClient;", false, net_client),
    e!("Lcom/github/catvod/net/OkHttp;", "client", "()Ljava/lang/Object;", false, net_client),
    e!("Lcom/github/catvod/net/Net;", "client", "()Lokhttp3/OkHttpClient;", false, net_client),
    // Android ActivityThread
    e!("Landroid/app/ActivityThread;", "currentApplication", "()Landroid/app/Application;", false, null_ret),
    e!("Landroid/app/ActivityThread;", "currentActivityThread", "()Landroid/app/ActivityThread;", false, null_ret),
    // java.lang.Class 反射方法
    e!("Ljava/lang/Class;", "getMethod", "(Ljava/lang/String;[Ljava/lang/Class;)Ljava/lang/reflect/Method;", false, class_get_method),
    e!("Ljava/lang/Class;", "getDeclaredMethod", "(Ljava/lang/String;[Ljava/lang/Class;)Ljava/lang/reflect/Method;", false, class_get_method),
    e!("Ljava/lang/Class;", "getMethods", "()[Ljava/lang/reflect/Method;", true, empty_array_obj),
    e!("Ljava/lang/Class;", "getDeclaredMethods", "()[Ljava/lang/reflect/Method;", true, empty_array_obj),
    e!("Ljava/lang/Class;", "isAnonymousClass", "()Z", true, zero_ret),
    e!("Ljava/lang/Class;", "isLocalClass", "()Z", true, zero_ret),
    e!("Ljava/lang/Class;", "isMemberClass", "()Z", true, zero_ret),
    e!("Ljava/lang/Class;", "isSynthetic", "()Z", true, zero_ret),
    e!("Ljava/lang/Class;", "isEnum", "()Z", true, zero_ret),
    e!("Ljava/lang/Class;", "isAnnotation", "()Z", true, zero_ret),
    e!("Ljava/lang/Class;", "isPrimitive", "()Z", true, zero_ret),
    e!("Ljava/lang/Class;", "isArray", "()Z", true, zero_ret),
    e!("Ljava/lang/Class;", "isInterface", "()Z", true, zero_ret),
    e!("Ljava/lang/Class;", "isInstance", "()Z", true, zero_ret),
    e!("Ljava/lang/Class;", "getName", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/lang/Class;", "getSimpleName", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/lang/Class;", "getCanonicalName", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/lang/Class;", "getTypeName", "()Ljava/lang/String;", true, empty_str),
    e!("Ljava/lang/Class;", "getComponentType", "()Ljava/lang/Class;", true, null_ret),
    // getSuperclass 必须委托 vendor 真实现（有 fallback Object.class），
    // 之前误注册 null_ret 导致 Gson 反射链 nullrecv（DuanJuAiQiMiao 等 NPE）
    e!("Ljava/lang/Class;", "getDeclaringClass", "()Ljava/lang/Class;", true, declaring_class),
    e!("Ljava/lang/Class;", "getEnclosingClass", "()Ljava/lang/Class;", true, null_ret),
    e!("Ljava/lang/Class;", "getModifiers", "()I", true, zero_ret),
    e!("Ljava/lang/Class;", "getAnnotation", "(Ljava/lang/Class;)Ljava/lang/annotation/Annotation;", true, null_ret),
    e!("Ljava/lang/Class;", "getDeclaredAnnotation", "(Ljava/lang/Class;)Ljava/lang/annotation/Annotation;", true, null_ret),
    e!("Ljava/lang/Class;", "getAnnotations", "()[Ljava/lang/annotation/Annotation;", true, empty_array_obj),
    e!("Ljava/lang/Class;", "getDeclaredAnnotations", "()[Ljava/lang/annotation/Annotation;", true, empty_array_obj),
    e!("Ljava/lang/reflect/AccessibleObject;", "getAnnotation", "(Ljava/lang/Class;)Ljava/lang/annotation/Annotation;", true, null_ret),
    e!("Ljava/lang/reflect/AccessibleObject;", "getDeclaredAnnotation", "(Ljava/lang/Class;)Ljava/lang/annotation/Annotation;", true, null_ret),
    e!("Ljava/lang/reflect/AccessibleObject;", "getAnnotations", "()[Ljava/lang/annotation/Annotation;", true, empty_array_obj),
    e!("Ljava/lang/reflect/AccessibleObject;", "getDeclaredAnnotations", "()[Ljava/lang/annotation/Annotation;", true, empty_array_obj),
    e!("Ljava/lang/reflect/Field;", "getAnnotation", "(Ljava/lang/Class;)Ljava/lang/annotation/Annotation;", true, null_ret),
    e!("Ljava/lang/reflect/Method;", "getAnnotation", "(Ljava/lang/Class;)Ljava/lang/annotation/Annotation;", true, null_ret),
    e!("Ljava/lang/Class;", "getDeclaredConstructor", "([Ljava/lang/Class;)Ljava/lang/reflect/Constructor;", true, ctor_shell),
    e!("Ljava/lang/Class;", "getConstructor", "([Ljava/lang/Class;)Ljava/lang/reflect/Constructor;", true, ctor_shell),
    e!("Ljava/lang/Class;", "getConstructors", "()[Ljava/lang/reflect/Constructor;", true, empty_array_obj),
    e!("Ljava/lang/Class;", "getDeclaredConstructors", "()[Ljava/lang/reflect/Constructor;", true, empty_array_obj),
    e!("Ljava/lang/Class;", "getField", "(Ljava/lang/String;)Ljava/lang/reflect/Field;", true, null_ret),
    e!("Ljava/lang/Class;", "getDeclaredField", "(Ljava/lang/String;)Ljava/lang/reflect/Field;", true, null_ret),
    e!("Ljava/lang/Class;", "getFields", "()[Ljava/lang/reflect/Field;", true, empty_array_obj),
    e!("Ljava/lang/Class;", "getDeclaredFields", "()[Ljava/lang/reflect/Field;", true, empty_array_obj),
    e!("Ljava/lang/reflect/Constructor;", "newInstance", "([Ljava/lang/Object;)Ljava/lang/Object;", true, null_ret),
    e!("Ljava/lang/reflect/Constructor;", "getParameterTypes", "()[Ljava/lang/Class;", true, empty_array_obj),
    e!("Ljava/lang/reflect/Constructor;", "setAccessible", "(Z)V", true, void_ret2),
    e!("Ljava/lang/reflect/Field;", "get", "(Ljava/lang/Object;)Ljava/lang/Object;", true, null_ret),
    e!("Ljava/lang/reflect/Field;", "set", "(Ljava/lang/Object;Ljava/lang/Object;)V", true, void_ret2),
    e!("Ljava/lang/reflect/Field;", "getType", "()Ljava/lang/Class;", true, null_ret),
    e!("Ljava/lang/reflect/Field;", "setAccessible", "(Z)V", true, void_ret2),
    e!("Ljava/lang/reflect/Field;", "getGenericType", "()Ljava/lang/reflect/Type;", true, null_ret),
    e!("Ljava/lang/Class;", "forName", "(Ljava/lang/String;)Ljava/lang/Class;", false, class_for_name2),
    e!("Ljava/lang/Class;", "isInstance", "(Ljava/lang/Object;)Z", true, zero_ret),
    // android.os.SystemClock / java.lang.Runnable
    e!("Ljava/math/BigInteger;", "<init>", "(I[B)V", true, biginteger_ctor),
    e!("Ljava/math/BigInteger;", "<init>", "([B)V", true, biginteger_ctor),
    e!("Lcom/tencent/smtt/sdk/QbSdk;", "isTbsCoreInited", "()Z", false, qbsdk_is_inited),
    e!("Landroid/database/sqlite/SQLiteOpenHelper;", "<init>", "(Landroid/content/Context;Ljava/lang/String;Landroid/database/sqlite/SQLiteDatabase$CursorFactory;I)V", true, sqlite_ctor),
    e!("Landroid/database/sqlite/SQLiteOpenHelper;", "getReadableDatabase", "()Landroid/database/sqlite/SQLiteDatabase;", true, null_ret),
    e!("Landroid/database/sqlite/SQLiteOpenHelper;", "getWritableDatabase", "()Landroid/database/sqlite/SQLiteDatabase;", true, null_ret),
    e!("Lcom/tencent/smtt/sdk/QbSdk;", "<init>", "()V", true, qbsdk_ctor),
    e!("Landroid/os/SystemClock;", "sleep", "(J)V", false, void_ret2),
    e!("Landroid/os/SystemClock;", "elapsedRealtime", "()J", false, clock_long),
    e!("Landroid/os/SystemClock;", "uptimeMillis", "()J", false, clock_long),
    e!("Landroid/os/SystemClock;", "currentThreadTimeMillis", "()J", false, clock_long),
    e!("Ljava/lang/Runnable;", "<init>", "()V", true, runnable_ctor),
    e!("Ljava/lang/Runnable;", "run", "()V", true, runnable_run),
    // android.util.LruCache
    e!("Landroid/util/LruCache;", "<init>", "(I)V", true, lru_ctor),
    e!("Landroid/util/LruCache;", "get", "(Ljava/lang/Object;)Ljava/lang/Object;", true, lru_get),
    e!("Landroid/util/LruCache;", "put", "(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;", true, lru_put),
    e!("Landroid/util/LruCache;", "remove", "(Ljava/lang/Object;)Ljava/lang/Object;", true, lru_remove),
    e!("Landroid/util/LruCache;", "size", "()I", true, lru_size),
    e!("Landroid/util/LruCache;", "clear", "()V", true, lru_clear),
    e!("Landroid/util/LruCache;", "evictionCount", "()I", true, lru_eviction_count),
    e!("Landroid/util/LruCache;", "hitCount", "()I", true, lru_hit_count),
    e!("Landroid/util/LruCache;", "missCount", "()I", true, lru_miss_count),
    e!("Landroid/util/LruCache;", "maxSize", "()I", true, lru_max_size),
    // java.net.URLEncoder / URLDecoder
    e!("Ljava/net/URLEncoder;", "encode", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;", false, url_encode),
    e!("Ljava/net/URLEncoder;", "encode", "(Ljava/lang/String;)Ljava/lang/String;", false, url_encode),
    e!("Ljava/net/URLDecoder;", "decode", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;", false, url_decode),
    e!("Ljava/net/URLDecoder;", "decode", "(Ljava/lang/String;)Ljava/lang/String;", false, url_decode),
    // java.util.concurrent.TimeUnit
    e!("Ljava/util/concurrent/TimeUnit;", "toMillis", "(J)J", true, this_ret),
    e!("Ljava/util/concurrent/TimeUnit;", "toSeconds", "(J)J", true, this_ret),
    e!("Ljava/util/concurrent/TimeUnit;", "sleep", "(J)V", false, void_ret),
    e!("Ljava/util/concurrent/TimeUnit;", "values", "()[Ljava/util/concurrent/TimeUnit;", false, null_ret),
    e!("Ljava/util/concurrent/TimeUnit;", "valueOf", "(Ljava/lang/String;)Ljava/util/concurrent/TimeUnit;", false, null_ret),
    // java.lang.Class 反射补充
    e!("Ljava/lang/Class;", "getType", "()Ljava/lang/reflect/Type;", true, this_ret),
    e!("Ljava/lang/Class;", "getGenericSuperclass", "()Ljava/lang/reflect/Type;", true, class_generic_superclass),
    e!("Ljava/lang/Class;", "getGenericInterfaces", "()[Ljava/lang/reflect/Type;", true, null_ret),
    e!("Ljava/lang/Class;", "getComponentType", "()Ljava/lang/Class;", true, null_ret),
    e!("Ljava/lang/Class;", "getSimpleName", "()Ljava/lang/String;", true, empty_str),
    // android.os.Handler
    e!("Landroid/os/Handler;", "<init>", "()V", true, handler_init),
    e!("Landroid/os/Handler;", "<init>", "(Landroid/os/Looper;)V", true, handler_init),
    e!("Landroid/os/Handler;", "post", "(Ljava/lang/Runnable;)Z", true, handler_post),
    e!("Landroid/os/Handler;", "postDelayed", "(Ljava/lang/Runnable;J)Z", true, handler_post),
    e!("Landroid/os/Handler;", "removeCallbacks", "(Ljava/lang/Runnable;)V", true, void_ret),
    e!("Landroid/os/Handler;", "removeCallbacksAndMessages", "(Ljava/lang/Object;)V", true, void_ret),
    e!("Landroid/os/Handler;", "sendEmptyMessage", "(I)Z", true, one_ret),
    e!("Landroid/os/Handler;", "obtainMessage", "()Landroid/os/Message;", true, null_ret),
];
