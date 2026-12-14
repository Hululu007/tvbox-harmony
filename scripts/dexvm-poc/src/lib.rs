//! dexvm C ABI —— 供 C++ NAPI 层调用
//! 接口全部用 JSON 字符串传递，避免跨语言对象布局依赖。
use dexvm::vm::object::Native;
use dexvm::vm::value::JValue;
use dexvm::{Context, SandboxOptions};
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};

mod android_shims;
mod jdk_shims;
mod okhttp_shims;
mod catvod_shims;
mod gson_shims;
mod net_shims;
mod dex_annots;
mod jsoup_shims;

/// 宿主侧补齐 JDK 静态字段：Collections.EMPTY_* / TimeUnit 枚举。
/// payload 的 spider 大量读这些静态字段，dexvm 的类壳字段为 Null 会触发 NPE。
fn patch_jdk_statics(vm: &mut dexvm::vm::Vm) {
    use dexvm::vm::object::Native;
    let coll = match vm.ensure_class_by_desc("Ljava/util/Collections;") { Ok(c) => c, Err(_) => return };
    let mk = |vm: &mut dexvm::vm::Vm, desc: &str, n: Native| -> JValue {
        match vm.ensure_class_by_desc(desc).ok().and_then(|c| vm.alloc_instance(c).ok()) {
            Some(oid) => {
                if let Some(o) = vm.arena.objects.get_mut(oid as usize) { o.native = Some(n); }
                JValue::Obj(oid)
            }
            None => JValue::Null,
        }
    };
    if let Ok(tu) = vm.ensure_class_by_desc("Ljava/util/concurrent/TimeUnit;") {
        let units = ["NANOSECONDS", "MICROSECONDS", "MILLISECONDS", "SECONDS", "MINUTES", "HOURS", "DAYS"];
        for (i, un) in units.iter().enumerate() {
            let name = vm.intern(un);
            let tyid = vm.intern("Ljava/util/concurrent/TimeUnit;");
            let obj = match vm.alloc_instance(tu).ok() {
                Some(oid) => {
                    if let Some(o) = vm.arena.objects.get_mut(oid as usize) { o.native = Some(Native::IntBox(i as i32)); }
                    JValue::Obj(oid)
                }
                None => JValue::Null,
            };
            let cl = &mut vm.classes[tu as usize];
            match cl.static_fields.get(&(name, tyid)).copied() {
                Some((owner, off)) if owner == tu => { cl.statics[off as usize] = obj; cl.statics_lazy[off as usize] = None; }
                _ => {
                    let off = cl.statics.len() as u32;
                    cl.statics.push(obj); cl.statics_lazy.push(None);
                    cl.static_fields.insert((name, tyid), (tu, off));
                }
            }
        }
    }
    // Void.TYPE = void.class（Gson 反射探测用）
    if let Ok(void_cls) = vm.ensure_class_by_desc("Ljava/lang/Void;") {
        if let Ok(void_class_obj) = vm.class_obj(void_cls) {
            let name = vm.intern("TYPE");
            let tyid = vm.intern("Ljava/lang/Class;");
            let cl = &mut vm.classes[void_cls as usize];
            if !cl.static_fields.contains_key(&(name, tyid)) {
                let off = cl.statics.len() as u32;
                cl.statics.push(void_class_obj); cl.statics_lazy.push(None);
                cl.static_fields.insert((name, tyid), (void_cls, off));
            }
        }
    }
    // OkHttp Protocol 枚举常量（WexAiWenCai 等用）
    if let Ok(pcls) = vm.ensure_class_by_desc("Lokhttp3/Protocol;") {
        let protobj = vm.class_obj(pcls).unwrap_or(JValue::Null);
        for nm in ["HTTP_1_0", "HTTP_1_1", "HTTP_2", "SPDY_3", "QUIC", "H2_PRIOR_KNOWLEDGE"] {
            let name = vm.intern(nm);
            let tyid = vm.intern("Lokhttp3/Protocol;");
            let cl = &mut vm.classes[pcls as usize];
            if !cl.static_fields.contains_key(&(name, tyid)) {
                let off = cl.statics.len() as u32;
                cl.statics.push(protobj); cl.statics_lazy.push(None);
                cl.static_fields.insert((name, tyid), (pcls, off));
            }
        }
    }
    let list_obj = mk(vm, "Ljava/util/ArrayList;", Native::List(Vec::new()));
    let map_obj = mk(vm, "Ljava/util/HashMap;", Native::Map(Vec::new()));
    let set_obj = mk(vm, "Ljava/util/HashSet;", Native::Set(Vec::new()));
    for (nm, ty, val) in [
        ("EMPTY_LIST", "Ljava/util/List;", list_obj),
        ("EMPTY_MAP", "Ljava/util/Map;", map_obj),
        ("EMPTY_SET", "Ljava/util/Set;", set_obj),
    ] {
        let name = vm.intern(nm);
        let tyid = vm.intern(ty);
        let cl = &mut vm.classes[coll as usize];
        if cl.static_fields.contains_key(&(name, tyid)) { continue; }
        let off = cl.statics.len() as u32;
        cl.statics.push(val); cl.statics_lazy.push(None);
        cl.static_fields.insert((name, tyid), (coll, off));
    }
}

static mut CTXS: Option<HashMap<u64, Context>> = None;
static mut NEXT_HANDLE: u64 = 1;

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

fn ret_str(s: String) -> *mut c_char {
    CString::new(s).unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"nul\"}").unwrap())
        .into_raw()
}

/// 载入 DEX/APK bytes，返回 handle（0 = 失败）
#[no_mangle]
#[allow(static_mut_refs)]
pub unsafe extern "C" fn dexvm_load(ptr: *const u8, len: usize) -> u64 {
    if ptr.is_null() || len == 0 { return 0; }
    let data = std::slice::from_raw_parts(ptr, len);
    match Context::new_with(data, SandboxOptions::allow_all()) {
        Ok(mut ctx) => {
            let _ = ctx.register_natives(&[
                android_shims::ANDROID_SHIMS,
                catvod_shims::CATVOD_SHIMS,
                gson_shims::JSON_SHIMS,
                net_shims::NET_SHIMS,
                jdk_shims::JDK_SHIMS,
                okhttp_shims::OKHTTP_SHIMS,
                jsoup_shims::JSOUP_SHIMS,
            ]);
            patch_jdk_statics(ctx.vm());
            // shim 类补继承链（JsonObject/JsonArray/JsonPrimitive → JsonElement），
            // 否则 check-cast 到 JsonElement 会失败
            jdk_shims::preload_classes(ctx.vm());
        gson_shims::setup_inheritance(ctx.vm());
            // 解析 field 级 @SerializedName，供 gson 反射序列化替换 key
            if let Ok(df) = dexvm::dex::DexFile::parse(data) {
                dex_annots::install(dex_annots::parse(&df));
            }
            let h = NEXT_HANDLE;
            NEXT_HANDLE += 1;
            CTXS.get_or_insert_with(HashMap::new).insert(h, ctx);
            h
        }
        Err(_) => 0,
    }
}

/// 调用方法。argsJson 为 JSON 数组 [n, "s", true]，结果 JSON 字符串。
#[no_mangle]
#[allow(static_mut_refs)]
pub unsafe extern "C" fn dexvm_call(
    handle: u64,
    class_json: *const c_char,
    method_json: *const c_char,
    args_json: *const c_char,
) -> *mut c_char {
    if class_json.is_null() || method_json.is_null() { return ret_str("{\"ok\":false,\"error\":\"null class/method\"}".into()); }
    let cls = match CStr::from_ptr(class_json).to_str() { Ok(s) => s, Err(_) => return ret_str("{\"ok\":false,\"error\":\"bad class utf8\"}".into()) };
    let mth = match CStr::from_ptr(method_json).to_str() { Ok(s) => s, Err(_) => return ret_str("{\"ok\":false,\"error\":\"bad method utf8\"}".into()) };
    let args_raw = if args_json.is_null() { "[]" } else {
        match CStr::from_ptr(args_json).to_str() { Ok(s) => s, Err(_) => "[]" }
    };

    let Some(ctx) = CTXS.as_mut().and_then(|m| m.get_mut(&handle)) else {
        return ret_str("{\"ok\":false,\"error\":\"bad handle\"}".into());
    };

    // 极简 JSON 数组解析：只取顶层字符串/数字/true/false
    let mut args: Vec<JValue> = Vec::new();
    parse_args(ctx, args_raw, &mut args);

    match ctx.call(cls, mth, &args) {
        Ok(JValue::Int(v)) => ret_str(format!("{{\"ok\":true,\"value\":{}}}", v)),
        Ok(JValue::Obj(o)) => {
            let s = match &ctx.vm().arena.objects.get(o as usize).and_then(|x| x.native.as_ref()) {
                Some(Native::Str(s)) => json_escape(s),
                Some(Native::BoolBox(b)) => b.to_string(),
                _ => format!("<obj {}>", o),
            };
            ret_str(format!("{{\"ok\":true,\"value\":\"{}\"}}", s))
        }
        Ok(JValue::Null) => ret_str("{\"ok\":true,\"value\":null}".into()),
        Ok(v) => ret_str(format!("{{\"ok\":true,\"value\":\"{:?}\"}}", v)),
        Err(e) => ret_str(format!("{{\"ok\":false,\"error\":\"{}\"}}", json_escape(&format!("{:?}", e)))),
    }
}

fn parse_args(ctx: &mut Context, raw: &str, out: &mut Vec<JValue>) {
    let bytes = raw.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'[' | b',' | b' ' | b'\t' | b'\r' | b'\n' => i += 1,
            b'"' => {
                i += 1;
                let start = i;
                while i < bytes.len() && bytes[i] != b'"' {
                    if bytes[i] == b'\\' { i += 1; }
                    i += 1;
                }
                let s = &raw[start..i.min(raw.len())];
                out.push(ctx.vm().alloc_string(s));
                i += 1;
            }
            b't' | b'f' => {
                let b = bytes[i] == b't';
                out.push(JValue::Int(if b { 1 } else { 0 }));
                while i < bytes.len() && bytes[i] != b',' && bytes[i] != b']' { i += 1; }
            }
            b'n' => {
                // null -> JValue::Null（init(Context, String) 的 Context 占位）
                out.push(JValue::Null);
                while i < bytes.len() && bytes[i] != b',' && bytes[i] != b']' { i += 1; }
            }
            _ => {
                let start = i;
                while i < bytes.len() && bytes[i] != b',' && bytes[i] != b']' && bytes[i].is_ascii_whitespace() == false { i += 1; }
                if let Ok(v) = raw[start..i].parse::<i64>() { out.push(JValue::Int(v as i32)); }
            }
        }
    }
}

/// 销毁上下文
#[no_mangle]
#[allow(static_mut_refs)]
pub unsafe extern "C" fn dexvm_destroy(handle: u64) -> c_int {
    if CTXS.as_mut().and_then(|m| m.remove(&handle)).is_some() { 0 } else { -1 }
}

/// 释放 dexvm_call 返回的字符串
#[no_mangle]
pub unsafe extern "C" fn dexvm_free_str(ptr: *mut c_char) {
    if !ptr.is_null() { let _ = CString::from_raw(ptr); }
}

/// 注册 host native（第 4 步 TVBox shim 用），当前预留
#[no_mangle]
pub extern "C" fn dexvm_register_native() -> c_int { 0 }

#[no_mangle]
pub extern "C" fn dexvm_version() -> *const c_char {
    b"dexvm-0.2.1\0".as_ptr() as *const c_char
}
