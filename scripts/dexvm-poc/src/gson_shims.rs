//! gson / org.json 宿主 shim —— 用 dexvm 原生 Map/List 承载 JSON 树
//!
//! JsonObject ↔ Native::Map(Vec<(JValue,JValue)>)  键为 String 对象
//! JsonArray  ↔ Native::List(Vec<JValue>)
//! 标量       ↔ Native::Str / IntBox / BoolBox
//!
//! 不依赖外部 crate：JSON 解析与序列化都在本文件内实现。
use dexvm::vm::native::{NativeEntry, NatErr};
use dexvm::vm::object::{IterKind, Native};
use dexvm::vm::value::JValue;
use dexvm::vm::Vm;
use crate::dex_annots;

// ---------------- JSON 值 ----------------

#[derive(Clone, Debug)]
pub enum J {
    Null,
    Bool(bool),
    Num(String),
    Str(String),
    Arr(Vec<J>),
    Obj(Vec<(String, J)>),
}

pub fn parse(s: &str) -> J {
    let b: Vec<char> = s.chars().collect();
    let mut i = 0usize;
    let v = parse_val(&b, &mut i);
    v.unwrap_or(J::Null)
}

fn skip_ws(b: &[char], i: &mut usize) {
    while *i < b.len() && (b[*i] == ' ' || b[*i] == '\t' || b[*i] == '\n' || b[*i] == '\r') {
        *i += 1;
    }
}

fn parse_val(b: &[char], i: &mut usize) -> Option<J> {
    skip_ws(b, i);
    if *i >= b.len() { return None; }
    match b[*i] {
        '{' => {
            *i += 1;
            let mut out: Vec<(String, J)> = Vec::new();
            loop {
                skip_ws(b, i);
                if *i >= b.len() { break; }
                if b[*i] == '}' { *i += 1; break; }
                if b[*i] == ',' { *i += 1; continue; }
                let k = match parse_val(b, i) { Some(J::Str(s)) => s, _ => break };
                skip_ws(b, i);
                if *i < b.len() && b[*i] == ':' { *i += 1; }
                let v = parse_val(b, i).unwrap_or(J::Null);
                out.push((k, v));
            }
            Some(J::Obj(out))
        }
        '[' => {
            *i += 1;
            let mut out: Vec<J> = Vec::new();
            loop {
                skip_ws(b, i);
                if *i >= b.len() { break; }
                if b[*i] == ']' { *i += 1; break; }
                if b[*i] == ',' { *i += 1; continue; }
                match parse_val(b, i) { Some(v) => out.push(v), None => break }
            }
            Some(J::Arr(out))
        }
        '"' => {
            *i += 1;
            let mut s = String::new();
            while *i < b.len() && b[*i] != '"' {
                if b[*i] == '\\' && *i + 1 < b.len() {
                    *i += 1;
                    match b[*i] {
                        'n' => s.push('\n'),
                        't' => s.push('\t'),
                        'r' => s.push('\r'),
                        'b' => s.push('\u{8}'),
                        'f' => s.push('\u{c}'),
                        'u' => {
                            let mut code = 0u32;
                            for _ in 0..4 {
                                *i += 1;
                                if *i < b.len() {
                                    code = code * 16 + b[*i].to_digit(16).unwrap_or(0);
                                }
                            }
                            if let Some(c) = char::from_u32(code) { s.push(c); }
                        }
                        c => s.push(c),
                    }
                    *i += 1;
                } else {
                    s.push(b[*i]);
                    *i += 1;
                }
            }
            *i += 1;
            Some(J::Str(s))
        }
        't' => { *i += 4; Some(J::Bool(true)) }
        'f' => { *i += 5; Some(J::Bool(false)) }
        'n' => { *i += 4; Some(J::Null) }
        _ => {
            let start = *i;
            while *i < b.len() && (b[*i].is_ascii_digit() || b[*i] == '-' || b[*i] == '+'
                || b[*i] == '.' || b[*i] == 'e' || b[*i] == 'E') { *i += 1; }
            if start == *i { *i += 1; return None; }
            Some(J::Num(b[start..*i].iter().collect()))
        }
    }
}

pub fn to_string(v: &J) -> String {
    let mut out = String::new();
    ser(v, &mut out);
    out
}

fn ser(v: &J, out: &mut String) {
    match v {
        J::Null => out.push_str("null"),
        J::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        J::Num(n) => out.push_str(n),
        J::Str(s) => {
            out.push('"');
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
            out.push('"');
        }
        J::Arr(a) => {
            out.push('[');
            for (i, x) in a.iter().enumerate() {
                if i > 0 { out.push(','); }
                ser(x, out);
            }
            out.push(']');
        }
        J::Obj(o) => {
            out.push('{');
            for (i, (k, x)) in o.iter().enumerate() {
                if i > 0 { out.push(','); }
                ser(&J::Str(k.clone()), out);
                out.push(':');
                ser(x, out);
            }
            out.push('}');
        }
    }
}

// ---------------- dexvm 对象桥 ----------------

fn native_of<'a>(vm: &'a mut Vm, v: JValue) -> Option<&'a mut Native> {
    match v {
        JValue::Obj(id) => vm.arena.objects.get_mut(id as usize).and_then(|o| o.native.as_mut()),
        _ => None,
    }
}

fn ensure_payload(vm: &mut Vm, v: JValue, make: fn() -> Native) {
    if let JValue::Obj(id) = v {
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            if o.native.is_none() { o.native = Some(make()); }
        }
    }
}

fn set_map(vm: &mut Vm, v: JValue, entries: Vec<(JValue, JValue)>) {
    if let JValue::Obj(id) = v {
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            o.native = Some(Native::Map(entries));
        }
    }
}

fn set_list(vm: &mut Vm, v: JValue, items: Vec<JValue>) {
    if let JValue::Obj(id) = v {
        if let Some(o) = vm.arena.objects.get_mut(id as usize) {
            o.native = Some(Native::List(items));
        }
    }
}

fn read_str(vm: &Vm, v: JValue) -> String {
    match v {
        JValue::Obj(id) => match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::Str(s)) => s.clone(),
            Some(Native::StringBuilder(s)) => s.clone(),
            Some(Native::IntBox(i)) => i.to_string(),
            Some(Native::LongBox(i)) => i.to_string(),
            Some(Native::BoolBox(b)) => b.to_string(),
            _ => String::new(),
        },
        JValue::Int(i) => i.to_string(),
        _ => String::new(),
    }
}

fn read_int(vm: &Vm, v: JValue) -> i32 {
    match v {
        JValue::Int(i) => i,
        JValue::Obj(id) => match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::Str(s)) => s.trim().parse::<f64>().map(|f| f as i32).unwrap_or(0),
            Some(Native::IntBox(i)) => *i,
            Some(Native::LongBox(i)) => *i as i32,
            _ => 0,
        },
        _ => 0,
    }
}

fn read_long(vm: &Vm, v: JValue) -> i64 {
    match v {
        JValue::Int(i) => i as i64,
        JValue::Obj(id) => match vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref()) {
            Some(Native::Str(s)) => s.trim().parse::<f64>().map(|f| f as i64).unwrap_or(0),
            Some(Native::IntBox(i)) => *i as i64,
            Some(Native::LongBox(i)) => *i,
            _ => 0,
        },
        _ => 0,
    }
}

/// 把 J 树转成 dexvm 对象（JsonObject/JsonArray/JsonPrimitive 统一用通用类表示）
fn to_obj(vm: &mut Vm, v: &J) -> JValue {
    match v {
        J::Null => JValue::Null,
        // 标量统一包成 JsonPrimitive（payload 存实际值），
        // 否则调用方在裸 String 上调 isJsonPrimitive() 会解析失败
        J::Bool(b) => alloc_prim(vm, Native::BoolBox(*b)),
        J::Num(n) => {
            if let Ok(i) = n.parse::<i32>() {
                alloc_prim(vm, Native::IntBox(i))
            } else if let Ok(l) = n.parse::<i64>() {
                alloc_prim(vm, Native::LongBox(l))
            } else {
                alloc_prim(vm, Native::Str(n.clone()))
            }
        }
        J::Str(s) => alloc_prim(vm, Native::Str(s.clone())),
        J::Arr(a) => {
            let items: Vec<JValue> = a.iter().map(|x| to_obj(vm, x)).collect();
            let cid = match vm.ensure_class_by_desc("Lcom/google/gson/JsonArray;") { Ok(c) => c, Err(_) => return JValue::Null };
            match vm.alloc_instance(cid) {
                Ok(oid) => {
                    if let Some(o) = vm.arena.objects.get_mut(oid as usize) { o.native = Some(Native::List(items)); }
                    JValue::Obj(oid)
                }
                Err(_) => JValue::Null,
            }
        }
        J::Obj(m) => {
            let entries: Vec<(JValue, JValue)> = m.iter()
                .map(|(k, x)| { let kv = vm.alloc_string(k); let vv = to_obj(vm, x); (kv, vv) })
                .collect();
            let cid = match vm.ensure_class_by_desc("Lcom/google/gson/JsonObject;") { Ok(c) => c, Err(_) => return JValue::Null };
            match vm.alloc_instance(cid) {
                Ok(oid) => {
                    if let Some(o) = vm.arena.objects.get_mut(oid as usize) { o.native = Some(Native::Map(entries)); }
                    JValue::Obj(oid)
                }
                Err(_) => JValue::Null,
            }
        }
    }
}

/// 从 dexvm 对象还原 J 树
///
/// 三类对象：
/// 1. shim 对象（有 native payload）→ 按 payload 类型还原
/// 2. 真实 DEX 对象（无 native，有 fields）→ 反射读字段（Gson 行为）
/// 3. 数组 → 逐元素
fn from_obj(vm: &Vm, v: JValue) -> J {
    match v {
        JValue::Null => J::Null,
        JValue::Int(i) => J::Num(i.to_string()),
        JValue::Obj(id) => {
            let native_kind = vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref());
            match native_kind {
                Some(Native::Str(s)) => J::Str(s.clone()),
                Some(Native::StringBuilder(s)) => J::Str(s.clone()),
                Some(Native::IntBox(i)) => J::Num(i.to_string()),
                Some(Native::LongBox(i)) => J::Num(i.to_string()),
                Some(Native::BoolBox(b)) => J::Bool(*b),
                Some(Native::List(items)) => {
                    let items = items.clone();
                    J::Arr(items.iter().map(|x| from_obj(vm, *x)).collect())
                }
                Some(Native::Map(entries)) => {
                    let entries = entries.clone();
                    J::Obj(entries.iter()
                        .map(|(k, val)| (read_str(vm, *k), from_obj(vm, *val))).collect())
                }
                _ => reflect(vm, id),
            }
        }
        _ => J::Null,
    }
}

/// 反射读字段（等价 Gson 的字段序列化）
fn reflect(vm: &Vm, id: u32) -> J {
    let Some(obj) = vm.arena.objects.get(id as usize) else { return J::Null };
    let Some(cls) = vm.classes.get(obj.class as usize) else { return J::Null };
    // 数组类
    if let Some((_d, elem)) = cls.array_elem {
        let _ = elem;
        let items = obj.fields.clone();
        return J::Arr(items.iter().map(|x| from_obj(vm, *x)).collect());
    }
    let fields = obj.fields.clone();
    let cls_desc = vm.str_of(cls.descriptor).to_string();
    let defs: Vec<(String, u32)> = cls.instance_fields.iter()
        .map(|(name_idx, _ty, _acc)| (vm.str_of(*name_idx).to_string(), *name_idx))
        .collect();
    if defs.is_empty() { return J::Null; }
    let mut out: Vec<(String, J)> = Vec::new();
    for (i, (fname, _)) in defs.iter().enumerate() {
        if let Some(fv) = fields.get(i).copied() {
            // transient / synthetic 跳过
            if fname.starts_with('$') { continue; }
            // @SerializedName 优先
            let key = crate::dex_annots::serialized_name(&cls_desc, fname)
                .unwrap_or_else(|| fname.clone());
            out.push((key, from_obj(vm, fv)));
        }
    }
    J::Obj(out)
}

fn ok_null() -> Result<JValue, NatErr> { Ok(JValue::Null) }

/// 给 shim 类补继承链：JsonObject/JsonArray/JsonPrimitive → JsonElement
///
/// dexvm 的 shim 类默认没有 superclass，导致 check-cast 到 JsonElement 失败，
/// 且方法解析不会走父类。注册完 shim 后调用一次。
/// 给 shim 类补静态字段（如 TimeUnit.SECONDS）—— dexvm 的 shim 类默认没有
pub fn setup_statics(vm: &mut Vm) {
    let cases: [(&str, &[&str]); 2] = [
        ("Ljava/util/concurrent/TimeUnit;",
         &["SECONDS", "MILLISECONDS", "MINUTES", "HOURS", "DAYS", "MICROSECONDS", "NANOSECONDS"]),
        ("Ljava/util/concurrent/TimeUnit$1;", &[]),
    ];
    for (desc, names) in cases {
        let Ok(cid) = vm.ensure_class_by_desc(desc) else { continue };
        let ty = vm.intern(desc);
        for name in names {
            let n = vm.intern(name);
            let need = match vm.classes.get(cid as usize) {
                Some(c) => !c.static_fields.contains_key(&(n, ty)),
                None => false,
            };
            if !need { continue }
            if let Some(cls) = vm.classes.get_mut(cid as usize) {
                let off = cls.statics.len() as u32;
                cls.static_fields.insert((n, ty), (cid, off));
                cls.statics.push(JValue::Null);
                cls.statics_lazy.push(None);   // 必须同步，否则 static_field_get 越界
            }
        }
    }
    // java.io.File 的静态字段（spider 用 File.separator 拼路径）
    for (name, val) in [("separator", "/"), ("pathSeparator", ":")] {
        let Ok(cid) = vm.ensure_class_by_desc("Ljava/io/File;") else { continue };
        let ty = vm.intern("Ljava/lang/String;");
        let n = vm.intern(name);
        let need = match vm.classes.get(cid as usize) {
            Some(c) => !c.static_fields.contains_key(&(n, ty)),
            None => false,
        };
        if !need { continue }
        let sval = vm.alloc_string(val);
        if let Some(cls) = vm.classes.get_mut(cid as usize) {
            let off = cls.statics.len() as u32;
            cls.static_fields.insert((n, ty), (cid, off));
            cls.statics.push(sval);
            cls.statics_lazy.push(None);
        }
    }
}

pub fn setup_inheritance(vm: &mut Vm) {
    let elem = match vm.ensure_class_by_desc("Lcom/google/gson/JsonElement;") {
        Ok(c) => c,
        Err(_) => return,
    };
    for sub in [
        "Lcom/google/gson/JsonObject;",
        "Lcom/google/gson/JsonArray;",
        "Lcom/google/gson/JsonPrimitive;",
    ] {
        if let Ok(c) = vm.ensure_class_by_desc(sub) {
            if let Some(cls) = vm.classes.get_mut(c as usize) {
                // 默认 superclass 是 java.lang.Object，需强制改为 JsonElement
                cls.superclass = Some(elem);
            }
        }
    }
    setup_statics(vm);
    // CatVod 代码会把 JsonArray 直接当 java.util.List 用、JsonObject 当 Map 用，
    // 补上接口声明才能通过 check-cast
    for (sub, iface) in [
        ("Lcom/google/gson/JsonArray;", "Ljava/util/List;"),
        ("Ljava/util/LinkedList;", "Ljava/util/List;"),
        ("Ljava/util/LinkedHashMap;", "Ljava/util/Map;"),
        ("Lcom/google/gson/JsonArray;", "Ljava/lang/Iterable;"),
        ("Lcom/google/gson/JsonObject;", "Ljava/util/Map;"),
        // Gson 泛型反射：这些 Type 子接口必须声明 implements Type，
        // 否则 payload 里 checkcast Type 抛 ClassCastException。
        ("Ljava/lang/reflect/ParameterizedType;", "Ljava/lang/reflect/Type;"),
        ("Ljava/lang/reflect/GenericArrayType;", "Ljava/lang/reflect/Type;"),
        ("Ljava/lang/reflect/WildcardType;", "Ljava/lang/reflect/Type;"),
        ("Ljava/lang/reflect/TypeVariable;", "Ljava/lang/reflect/Type;"),
    ] {
        let (Ok(c), Ok(i)) = (vm.ensure_class_by_desc(sub), vm.ensure_class_by_desc(iface)) else { continue };
        if let Some(cls) = vm.classes.get_mut(c as usize) {
            if !cls.interfaces.contains(&i) { cls.interfaces.push(i); }
        }
    }
}

/// 造任意类的实例并设 payload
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

/// JsonArray 当 List 用时的方法
fn arr_get_obj(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() < 2 { return Ok(JValue::Null); }
    let idx = read_int(vm, args[1]) as usize;
    match native_of(vm, args[0]) {
        Some(Native::List(l)) => Ok(l.get(idx).copied().unwrap_or(JValue::Null)),
        _ => Ok(JValue::Null),
    }
}

fn arr_index_of(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() < 2 { return Ok(JValue::Int(-1)); }
    let target = args[1];
    let tstr = read_str(vm, target);
    let items = match native_of(vm, args[0]) {
        Some(Native::List(l)) => l.clone(),
        _ => return Ok(JValue::Int(-1)),
    };
    for (i, it) in items.iter().enumerate() {
        let same = *it == target || (!tstr.is_empty() && read_str(vm, *it) == tstr);
        if same { return Ok(JValue::Int(i as i32)); }
    }
    Ok(JValue::Int(-1))
}

fn arr_contains(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let r = arr_index_of(vm, args)?;
    Ok(JValue::Int(if let JValue::Int(i) = r { (i >= 0) as i32 } else { 0 }))
}

fn arr_add_obj(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() < 2 { return Ok(JValue::Int(0)); }
    let mut items = match native_of(vm, args[0]) {
        Some(Native::List(l)) => l.clone(),
        _ => Vec::new(),
    };
    items.push(args[1]);
    set_list(vm, args[0], items);
    Ok(JValue::Int(1))
}

fn arr_to_array(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let items = match native_of(vm, args[0]) {
        Some(Native::List(l)) => l.clone(),
        _ => Vec::new(),
    };
    Ok(alloc_with(vm, "[Ljava/lang/Object;",
        Native::Array(dexvm::vm::object::ArrayData::Obj(items))))
}

/// JsonArray.iterator() —— 复用 dexvm 的 IterKind::List
fn json_array_iterator(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let list = match args.first().copied() {
        Some(JValue::Obj(id)) => id,
        _ => return Ok(JValue::Null),
    };
    // 确保 payload 是 List
    if let Some(o) = vm.arena.objects.get_mut(list as usize) {
        if !matches!(o.native, Some(Native::List(_))) {
            o.native = Some(Native::List(Vec::new()));
        }
    }
    Ok(alloc_with(vm, "Ljava/util/Iterator;", Native::Iter(IterKind::List { list, idx: 0 })))
}

/// 造一个 JsonPrimitive 实例，payload 存实际值
fn alloc_prim(vm: &mut Vm, n: Native) -> JValue {
    match vm.ensure_class_by_desc("Lcom/google/gson/JsonPrimitive;") {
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

// ---------------- gson ----------------

fn json_object_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if std::env::var("DEXVM_DEBUG_JSON").is_ok() { eprintln!("[JsonObject.<init>] args={}", args.len()); }
    if !args.is_empty() { ensure_payload(vm, args[0], || Native::Map(Vec::new())); }
    ok_null()
}

fn json_array_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if !args.is_empty() { ensure_payload(vm, args[0], || Native::List(Vec::new())); }
    ok_null()
}

fn json_object_add_property(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if std::env::var("DEXVM_DEBUG_JSON").is_ok() { eprintln!("[addProperty] args={} k={}", args.len(), if args.len()>1 { read_str(vm, args[1]) } else { String::new() }); }
    if args.len() < 3 { return ok_null(); }
    let k = read_str(vm, args[1]);
    let val = from_obj(vm, args[2]);
    let key = vm.alloc_string(&k);
    let mut entries = match native_of(vm, args[0]) {
        Some(Native::Map(e)) => e.clone(),
        _ => Vec::new(),
    };
    entries.push((key, to_obj(vm, &val)));
    set_map(vm, args[0], entries);
    ok_null()
}

fn json_object_add(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() < 3 { return ok_null(); }
    let k = read_str(vm, args[1]);
    let key = vm.alloc_string(&k);
    let mut entries = match native_of(vm, args[0]) {
        Some(Native::Map(e)) => e.clone(),
        _ => Vec::new(),
    };
    entries.push((key, args[2]));
    set_map(vm, args[0], entries);
    ok_null()
}

fn json_object_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() < 2 { return Ok(JValue::Null); }
    let k = read_str(vm, args[1]);
    let entries = match native_of(vm, args[0]) {
        Some(Native::Map(e)) => e.clone(),
        _ => return Ok(JValue::Null),
    };
    for (kk, vv) in entries {
        if read_str(vm, kk) == k { return Ok(vv); }
    }
    Ok(JValue::Null)
}

fn json_object_has(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let v = json_object_get(vm, args)?;
    Ok(JValue::Int(if v.is_null() { 0 } else { 1 }))
}

fn json_object_remove(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() < 2 { return Ok(JValue::Null); }
    let k = read_str(vm, args[1]);
    let mut entries = match native_of(vm, args[0]) {
        Some(Native::Map(e)) => e.clone(),
        _ => return Ok(JValue::Null),
    };
    let mut removed = JValue::Null;
    entries.retain(|(kk, vv)| {
        if read_str(vm, *kk) == k { removed = *vv; false } else { true }
    });
    set_map(vm, args[0], entries);
    Ok(removed)
}

fn json_array_add(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if std::env::var("DEXVM_DEBUG_JSON").is_ok() { eprintln!("[JsonArray.add] args={}", args.len()); }
    if args.len() < 2 { return ok_null(); }
    let mut items = match native_of(vm, args[0]) {
        Some(Native::List(l)) => l.clone(),
        _ => Vec::new(),
    };
    items.push(args[1]);
    set_list(vm, args[0], items);
    ok_null()
}

fn json_array_get(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() < 2 { return Ok(JValue::Null); }
    let idx = read_int(vm, args[1]) as usize;
    match native_of(vm, args[0]) {
        Some(Native::List(l)) => Ok(l.get(idx).copied().unwrap_or(JValue::Null)),
        _ => Ok(JValue::Null),
    }
}

fn json_array_size(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    match native_of(vm, args[0]) {
        Some(Native::List(l)) => Ok(JValue::Int(l.len() as i32)),
        _ => Ok(JValue::Int(0)),
    }
}

fn json_array_is_empty(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    match native_of(vm, args[0]) {
        Some(Native::List(l)) => Ok(JValue::Int(if l.is_empty() { 1 } else { 0 })),
        _ => Ok(JValue::Int(1)),
    }
}

fn to_json_str(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let idx = if args.len() >= 2 { 1 } else { 0 };
    let target = args.get(idx).copied().unwrap_or(JValue::Null);
    if std::env::var("DEXVM_DEBUG_JSON").is_ok() {
        if let JValue::Obj(id) = target {
            let kind = vm.arena.objects.get(id as usize)
                .map(|o| match &o.native { Some(n) => format!("{:?}", std::mem::discriminant(n)), None => "NO_PAYLOAD".into() })
                .unwrap_or_else(|| "NO_OBJ".into());
            eprintln!("[to_json] obj={} payload={}", id, kind);
        } else {
            eprintln!("[to_json] non-obj {:?}", target);
        }
    }
    let j = from_obj(vm, target);
    let s = to_string(&j);
    Ok(vm.alloc_string(&s))
}

fn json_parser_parse_string(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let raw = if args.len() >= 2 { read_str(vm, args[1]) } else { read_str(vm, args[0]) };
    let j = parse(&raw);
    Ok(to_obj(vm, &j))
}

fn elem_get_as_string(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let s = match from_obj(vm, args[0]) {
        J::Str(s) => s,
        J::Num(n) => n,
        J::Bool(b) => b.to_string(),
        J::Null => String::new(),
        other => to_string(&other),
    };
    Ok(vm.alloc_string(&s))
}

fn elem_get_as_int(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Int(read_int(vm, args[0])))
}

fn elem_get_as_long(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let _ = args;
    Ok(JValue::Int(0))
}

fn elem_get_as_bool(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Int(match from_obj(vm, args[0]) {
        J::Bool(true) => 1,
        J::Num(n) => if n != "0" { 1 } else { 0 },
        J::Str(s) => if s == "true" || s == "1" { 1 } else { 0 },
        _ => 0,
    }))
}

fn elem_is_json_object(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Int(matches!(from_obj(vm, args[0]), J::Obj(_)) as i32))
}
fn elem_is_json_array(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Int(matches!(from_obj(vm, args[0]), J::Arr(_)) as i32))
}
fn elem_is_json_primitive(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Int(matches!(from_obj(vm, args[0]), J::Str(_) | J::Num(_) | J::Bool(_)) as i32))
}
fn elem_is_json_null(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Int(matches!(from_obj(vm, args[0]), J::Null) as i32))
}

fn obj_get_as_json_array(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    json_object_get(vm, args)
}
fn obj_get_as_json_object(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    json_object_get(vm, args)
}
fn obj_get_as_json_primitive(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    json_object_get(vm, args)
}

fn prim_is_number(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(JValue::Int(matches!(from_obj(vm, args[0]), J::Num(_)) as i32))
}

fn gson_builder_self(_vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(args.get(0).copied().unwrap_or(JValue::Null))
}

fn json_opt_bool(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // 取不到值时按 Java 语义返回默认值（spider 用它做开关判断）
    let dflt = matches!(args.get(2).copied(), Some(JValue::Int(1)));
    let key = args.get(1).copied().map(|k| read_str(vm, k)).unwrap_or_default();
    let entries = match native_of(vm, args[0]) {
        Some(Native::Map(e)) => e.clone(),
        _ => Vec::new(),
    };
    let got = entries.iter()
        .find(|(k, _)| read_str(vm, *k) == key)
        .map(|(_, v)| read_str(vm, *v));
    Ok(JValue::Int(match got.as_deref() {
        Some("true") | Some("1") => 1,
        Some("false") | Some("0") => 0,
        _ => dflt as i32,
    }))
}

fn gson_new_builder(vm: &mut Vm, _args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(alloc_with(vm, "Lcom/google/gson/GsonBuilder;", Native::Map(Vec::new())))
}

fn gson_create(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let _ = args;
    match vm.ensure_class_by_desc("Lcom/google/gson/Gson;") {
        Ok(cid) => match vm.alloc_instance(cid) {
            Ok(oid) => Ok(JValue::Obj(oid)),
            Err(_) => Ok(JValue::Null),
        },
        Err(_) => Ok(JValue::Null),
    }
}

fn gson_from_json(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    // fromJson(String, Class) / fromJson(JsonElement, Class) → 返回解析后的对象
    if args.len() >= 2 {
        if let JValue::Obj(_) = args[1] {
            let s = read_str(vm, args[1]);
            if !s.is_empty() {
                let j = parse(&s);
                return Ok(to_obj(vm, &j));
            }
            return Ok(args[1]);
        }
    }
    Ok(JValue::Null)
}

fn gson_to_json_tree(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let idx = if args.len() >= 2 { 1 } else { 0 };
    Ok(args.get(idx).copied().unwrap_or(JValue::Null))
}

fn type_token_passthrough(_vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    Ok(args.get(0).copied().unwrap_or(JValue::Null))
}

// ---------------- org.json ----------------

fn org_json_object_init(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.is_empty() { return ok_null(); }
    if args.len() >= 2 {
        let s = read_str(vm, args[1]);
        if !s.is_empty() {
            let j = parse(&s);
            if let J::Obj(m) = j {
                let entries: Vec<(JValue, JValue)> = m.iter().map(|(k, v)| {
                    let kv = vm.alloc_string(k);
                    let vv = to_obj(vm, v);
                    (kv, vv)
                }).collect();
                set_map(vm, args[0], entries);
                return ok_null();
            }
        }
    }
    ensure_payload(vm, args[0], || Native::Map(Vec::new()));
    ok_null()
}

fn org_json_put(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    if args.len() < 3 { return Ok(args.get(0).copied().unwrap_or(JValue::Null)); }
    let k = read_str(vm, args[1]);
    let key = vm.alloc_string(&k);
    let mut entries = match native_of(vm, args[0]) {
        Some(Native::Map(e)) => e.clone(),
        _ => Vec::new(),
    };
    entries.retain(|(kk, _)| read_str(vm, *kk) != k);
    entries.push((key, args[2]));
    set_map(vm, args[0], entries);
    Ok(args[0])
}

fn org_json_get_string(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let v = json_object_get(vm, args)?;
    let s = match from_obj(vm, v) {
        J::Str(s) => s,
        J::Num(n) => n,
        J::Bool(b) => b.to_string(),
        _ => String::new(),
    };
    Ok(vm.alloc_string(&s))
}

fn org_json_opt_string(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    org_json_get_string(vm, args)
}

fn org_json_get_int(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let v = json_object_get(vm, args)?;
    Ok(JValue::Int(read_int(vm, v)))
}

fn org_json_get_long(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let v = json_object_get(vm, args)?;
    Ok(JValue::Int(read_long(vm, v) as i32))
}

fn org_json_is_null(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let v = json_object_get(vm, args)?;
    Ok(JValue::Int(v.is_null() as i32))
}

// ---------------- 表 ----------------

macro_rules! e {
    ($cls:expr, $name:expr, $sig:expr, $inst:expr, $f:expr) => {
        NativeEntry { class: $cls, name: $name, sig: $sig, instance: $inst, f: $f }
    };
}

pub static JSON_SHIMS: &[NativeEntry] = &[
    // java.util.LinkedList —— 复用 JsonArray 的 List payload 实现
    e!("Ljava/util/LinkedList;", "<init>", "()V", true, json_array_init),
    e!("Ljava/util/LinkedList;", "add", "(Ljava/lang/Object;)Z", true, json_array_add),
    e!("Ljava/util/LinkedList;", "add", "(ILjava/lang/Object;)V", true, json_array_add),
    e!("Ljava/util/LinkedList;", "get", "(I)Ljava/lang/Object;", true, json_array_get),
    e!("Ljava/util/LinkedList;", "size", "()I", true, json_array_size),
    e!("Ljava/util/LinkedList;", "isEmpty", "()Z", true, json_array_is_empty),
    e!("Ljava/util/LinkedList;", "iterator", "()Ljava/util/Iterator;", true, json_array_iterator),
    e!("Ljava/util/LinkedList;", "clear", "()V", true, json_array_init),
    // java.util.LinkedHashMap —— 复用 JsonObject 的 Map payload
    e!("Ljava/util/LinkedHashMap;", "<init>", "()V", true, json_object_init),
    // gson: Gson / GsonBuilder
    e!("Lcom/google/gson/Gson;", "<init>", "()V", true, json_object_init),
    e!("Lcom/google/gson/Gson;", "toJson", "(Ljava/lang/Object;)Ljava/lang/String;", true, to_json_str),
    e!("Lcom/google/gson/Gson;", "toJson", "(Lcom/google/gson/JsonElement;)Ljava/lang/String;", true, to_json_str),
    e!("Lcom/google/gson/Gson;", "toJsonTree", "(Ljava/lang/Object;)Lcom/google/gson/JsonElement;", true, gson_to_json_tree),
    e!("Lcom/google/gson/Gson;", "fromJson", "(Ljava/lang/String;Ljava/lang/Class;)Ljava/lang/Object;", true, gson_from_json),
    e!("Lcom/google/gson/Gson;", "fromJson", "(Lcom/google/gson/JsonElement;Ljava/lang/Class;)Ljava/lang/Object;", true, gson_from_json),
    e!("Lcom/google/gson/Gson;", "fromJson", "(Ljava/lang/String;Ljava/lang/reflect/Type;)Ljava/lang/Object;", true, gson_from_json),
    e!("Lcom/google/gson/Gson;", "newBuilder", "()Lcom/google/gson/GsonBuilder;", true, gson_new_builder),
    e!("Lcom/google/gson/Gson;", "serializeNulls", "()Lcom/google/gson/Gson;", true, type_token_passthrough),
    e!("Lcom/google/gson/GsonBuilder;", "<init>", "()V", true, json_object_init),
    e!("Lcom/google/gson/GsonBuilder;", "create", "()Lcom/google/gson/Gson;", true, gson_create),
    e!("Lcom/google/gson/GsonBuilder;", "serializeNulls", "()Lcom/google/gson/GsonBuilder;", true, gson_builder_self),
    e!("Lcom/google/gson/GsonBuilder;", "disableHtmlEscaping", "()Lcom/google/gson/GsonBuilder;", true, gson_builder_self),
    // gson: JsonObject
    e!("Lcom/google/gson/JsonObject;", "<init>", "()V", true, json_object_init),
    e!("Lcom/google/gson/JsonObject;", "addProperty", "(Ljava/lang/String;Ljava/lang/String;)V", true, json_object_add_property),
    e!("Lcom/google/gson/JsonObject;", "addProperty", "(Ljava/lang/String;Ljava/lang/Number;)V", true, json_object_add_property),
    e!("Lcom/google/gson/JsonObject;", "add", "(Ljava/lang/String;Lcom/google/gson/JsonElement;)V", true, json_object_add),
    e!("Lcom/google/gson/JsonObject;", "get", "(Ljava/lang/String;)Lcom/google/gson/JsonElement;", true, json_object_get),
    e!("Lcom/google/gson/JsonObject;", "has", "(Ljava/lang/String;)Z", true, json_object_has),
    e!("Lcom/google/gson/JsonObject;", "remove", "(Ljava/lang/String;)Lcom/google/gson/JsonElement;", true, json_object_remove),
    e!("Lcom/google/gson/JsonObject;", "getAsJsonArray", "(Ljava/lang/String;)Lcom/google/gson/JsonArray;", true, obj_get_as_json_array),
    e!("Lcom/google/gson/JsonObject;", "getAsJsonObject", "(Ljava/lang/String;)Lcom/google/gson/JsonObject;", true, obj_get_as_json_object),
    e!("Lcom/google/gson/JsonObject;", "getAsJsonPrimitive", "(Ljava/lang/String;)Lcom/google/gson/JsonPrimitive;", true, obj_get_as_json_primitive),
    e!("Lcom/google/gson/JsonObject;", "toString", "()Ljava/lang/String;", true, to_json_str),
    // gson: JsonArray
    e!("Lcom/google/gson/JsonArray;", "<init>", "()V", true, json_array_init),
    e!("Lcom/google/gson/JsonArray;", "add", "(Lcom/google/gson/JsonElement;)V", true, json_array_add),
    e!("Lcom/google/gson/JsonArray;", "get", "(I)Lcom/google/gson/JsonElement;", true, json_array_get),
    e!("Lcom/google/gson/JsonArray;", "size", "()I", true, json_array_size),
    e!("Lcom/google/gson/JsonArray;", "isEmpty", "()Z", true, json_array_is_empty),
    e!("Lorg/json/JSONObject;", "optBoolean", "(Ljava/lang/String;Z)Z", true, json_opt_bool),
    e!("Lcom/google/gson/JsonArray;", "iterator", "()Ljava/util/Iterator;", true, json_array_iterator),
    // JsonArray 当 java.util.List 用的方法（CatVod 会直接 cast）
    e!("Lcom/google/gson/JsonArray;", "get", "(I)Ljava/lang/Object;", true, arr_get_obj),
    e!("Lcom/google/gson/JsonArray;", "indexOf", "(Ljava/lang/Object;)I", true, arr_index_of),
    e!("Lcom/google/gson/JsonArray;", "contains", "(Ljava/lang/Object;)Z", true, arr_contains),
    e!("Lcom/google/gson/JsonArray;", "add", "(Ljava/lang/Object;)Z", true, arr_add_obj),
    e!("Lcom/google/gson/JsonArray;", "toArray", "()[Ljava/lang/Object;", true, arr_to_array),
    e!("Lcom/google/gson/JsonArray;", "toString", "()Ljava/lang/String;", true, to_json_str),
    // gson: JsonElement / JsonPrimitive
    e!("Lcom/google/gson/JsonElement;", "getAsString", "()Ljava/lang/String;", true, elem_get_as_string),
    e!("Lcom/google/gson/JsonElement;", "getAsInt", "()I", true, elem_get_as_int),
    e!("Lcom/google/gson/JsonElement;", "getAsLong", "()J", true, elem_get_as_long),
    e!("Lcom/google/gson/JsonElement;", "getAsBoolean", "()Z", true, elem_get_as_bool),
    e!("Lcom/google/gson/JsonElement;", "isJsonObject", "()Z", true, elem_is_json_object),
    e!("Lcom/google/gson/JsonElement;", "isJsonArray", "()Z", true, elem_is_json_array),
    e!("Lcom/google/gson/JsonElement;", "isJsonPrimitive", "()Z", true, elem_is_json_primitive),
    e!("Lcom/google/gson/JsonElement;", "isJsonNull", "()Z", true, elem_is_json_null),
    e!("Lcom/google/gson/JsonElement;", "toString", "()Ljava/lang/String;", true, to_json_str),
    e!("Lcom/google/gson/JsonElement;", "getAsJsonArray", "()Lcom/google/gson/JsonArray;", true, type_token_passthrough),
    e!("Lcom/google/gson/JsonElement;", "getAsJsonObject", "()Lcom/google/gson/JsonObject;", true, type_token_passthrough),
    e!("Lcom/google/gson/JsonElement;", "getAsJsonPrimitive", "()Lcom/google/gson/JsonPrimitive;", true, type_token_passthrough),
    e!("Lcom/google/gson/JsonPrimitive;", "getAsString", "()Ljava/lang/String;", true, elem_get_as_string),
    e!("Lcom/google/gson/JsonPrimitive;", "isNumber", "()Z", true, prim_is_number),
    e!("Lcom/google/gson/JsonParser;", "parseString", "(Ljava/lang/String;)Lcom/google/gson/JsonElement;", false, json_parser_parse_string),
    e!("Lcom/google/gson/reflect/TypeToken;", "getParameterized", "(Ljava/lang/reflect/Type;[Ljava/lang/reflect/Type;)Lcom/google/gson/reflect/TypeToken;", false, type_token_passthrough),
    e!("Lcom/google/gson/reflect/TypeToken;", "getType", "()Ljava/lang/reflect/Type;", true, type_token_passthrough),
    // org.json
    e!("Lorg/json/JSONObject;", "<init>", "()V", true, org_json_object_init),
    e!("Lorg/json/JSONObject;", "<init>", "(Ljava/lang/String;)V", true, org_json_object_init),
    e!("Lorg/json/JSONObject;", "<init>", "(Ljava/util/Map;)V", true, json_object_init),
    e!("Lorg/json/JSONObject;", "put", "(Ljava/lang/String;Ljava/lang/Object;)Lorg/json/JSONObject;", true, org_json_put),
    e!("Lorg/json/JSONObject;", "put", "(Ljava/lang/String;Z)Lorg/json/JSONObject;", true, org_json_put),
    e!("Lorg/json/JSONObject;", "getString", "(Ljava/lang/String;)Ljava/lang/String;", true, org_json_get_string),
    e!("Lorg/json/JSONObject;", "optString", "(Ljava/lang/String;)Ljava/lang/String;", true, org_json_opt_string),
    e!("Lorg/json/JSONObject;", "getInt", "(Ljava/lang/String;)I", true, org_json_get_int),
    e!("Lorg/json/JSONObject;", "getLong", "(Ljava/lang/String;)J", true, org_json_get_long),
    e!("Lorg/json/JSONObject;", "getJSONObject", "(Ljava/lang/String;)Lorg/json/JSONObject;", true, obj_get_as_json_object),
    e!("Lorg/json/JSONObject;", "getJSONArray", "(Ljava/lang/String;)Lorg/json/JSONArray;", true, obj_get_as_json_array),
    e!("Lorg/json/JSONObject;", "has", "(Ljava/lang/String;)Z", true, json_object_has),
    e!("Lorg/json/JSONObject;", "isNull", "(Ljava/lang/String;)Z", true, org_json_is_null),
    e!("Lorg/json/JSONObject;", "toString", "()Ljava/lang/String;", true, to_json_str),
    e!("Lorg/json/JSONArray;", "getJSONObject", "(I)Lorg/json/JSONObject;", true, json_array_get),
    e!("Lorg/json/JSONArray;", "toString", "()Ljava/lang/String;", true, to_json_str),
    // JsonObject/JsonArray/JsonPrimitive 上补 JsonElement 的无参方法
    // （shim 类没有真实继承链，方法解析不会走父类，需逐类注册）
    e!("Lcom/google/gson/JsonObject;", "getAsJsonObject", "()Lcom/google/gson/JsonObject;", true, type_token_passthrough),
    e!("Lcom/google/gson/JsonObject;", "getAsJsonArray", "()Lcom/google/gson/JsonArray;", true, type_token_passthrough),
    e!("Lcom/google/gson/JsonObject;", "getAsJsonPrimitive", "()Lcom/google/gson/JsonPrimitive;", true, type_token_passthrough),
    e!("Lcom/google/gson/JsonObject;", "getAsString", "()Ljava/lang/String;", true, elem_get_as_string),
    e!("Lcom/google/gson/JsonObject;", "getAsInt", "()I", true, elem_get_as_int),
    e!("Lcom/google/gson/JsonObject;", "getAsLong", "()J", true, elem_get_as_long),
    e!("Lcom/google/gson/JsonObject;", "getAsBoolean", "()Z", true, elem_get_as_bool),
    e!("Lcom/google/gson/JsonObject;", "isJsonObject", "()Z", true, elem_is_json_object),
    e!("Lcom/google/gson/JsonObject;", "isJsonArray", "()Z", true, elem_is_json_array),
    e!("Lcom/google/gson/JsonObject;", "isJsonNull", "()Z", true, elem_is_json_null),
    e!("Lcom/google/gson/JsonArray;", "getAsJsonArray", "()Lcom/google/gson/JsonArray;", true, type_token_passthrough),
    e!("Lcom/google/gson/JsonArray;", "getAsJsonObject", "()Lcom/google/gson/JsonObject;", true, type_token_passthrough),
    e!("Lcom/google/gson/JsonArray;", "getAsString", "()Ljava/lang/String;", true, elem_get_as_string),
    e!("Lcom/google/gson/JsonArray;", "isJsonArray", "()Z", true, elem_is_json_array),
    e!("Lcom/google/gson/JsonArray;", "isJsonObject", "()Z", true, elem_is_json_object),
    e!("Lcom/google/gson/JsonPrimitive;", "getAsString", "()Ljava/lang/String;", true, elem_get_as_string),
    e!("Lcom/google/gson/JsonPrimitive;", "getAsInt", "()I", true, elem_get_as_int),
    e!("Lcom/google/gson/JsonPrimitive;", "getAsBoolean", "()Z", true, elem_get_as_bool),
    e!("Lcom/google/gson/JsonPrimitive;", "isJsonPrimitive", "()Z", true, elem_is_json_primitive),
];
