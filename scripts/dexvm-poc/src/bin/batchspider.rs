#[path = "../android_shims.rs"]
mod android_shims;
#[path = "../catvod_shims.rs"]
mod catvod_shims;
#[path = "../gson_shims.rs"]
mod gson_shims;
#[path = "../net_shims.rs"]
mod net_shims;
#[path = "../jdk_shims.rs"]
mod jdk_shims;
#[path = "../okhttp_shims.rs"]
mod okhttp_shims;
#[path = "../dex_annots.rs"]
mod dex_annots;
#[path = "../jsoup_shims.rs"]
mod jsoup_shims;

use dexvm::vm::value::JValue;
use dexvm::{Context, SandboxOptions};


/// dexvm 的 java.util.Collections shim 只有类壳、没有静态字段。
/// 真实 spider 会 sget-object Collections.EMPTY_LIST，这里补上。
fn patch_collections(vm: &mut dexvm::vm::Vm) {
    use dexvm::vm::object::Native;
    let coll = match vm.ensure_class_by_desc("Ljava/util/Collections;") { Ok(c) => c, Err(_) => return };
    // 关键：payload 必须是真正的 Native::List/Map/Set，
    // 只 alloc_instance 会得到 payload=none 的空壳，读元素时报 "not a collection"。
    let mk = |vm: &mut dexvm::vm::Vm, desc: &str, n: Native| -> JValue {
        match vm.ensure_class_by_desc(desc).ok().and_then(|c| vm.alloc_instance(c).ok()) {
            Some(oid) => {
                if let Some(o) = vm.arena.objects.get_mut(oid as usize) { o.native = Some(n); }
                JValue::Obj(oid)
            }
            None => JValue::Null,
        }
    };
    // TimeUnit 的 7 个枚举常量：用 IntBox(单位编号) 承载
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
            // dexvm 自带 TimeUnit 字段定义但值是 Null，必须强制覆盖而不是跳过
            match cl.static_fields.get(&(name, tyid)).copied() {
                Some((owner, off)) => {
                    if owner == tu {
                        cl.statics[off as usize] = obj;
                        cl.statics_lazy[off as usize] = None;
                    }
                }
                None => {
                    let off = cl.statics.len() as u32;
                    cl.statics.push(obj);
                    cl.statics_lazy.push(None);
                    cl.static_fields.insert((name, tyid), (tu, off));
                }
            }
        }
        eprintln!("[patch] TimeUnit 7 个枚举常量已注入");
    }
    // Void.TYPE + OkHttp Protocol 枚举（与 spidertest 同步）
    if let Ok(void_cls) = vm.ensure_class_by_desc("Ljava/lang/Void;") {
        if let Ok(vobj) = vm.class_obj(void_cls) {
            let (name, tyid) = (vm.intern("TYPE"), vm.intern("Ljava/lang/Class;"));
            let cl = &mut vm.classes[void_cls as usize];
            if !cl.static_fields.contains_key(&(name, tyid)) {
                let off = cl.statics.len() as u32;
                cl.statics.push(vobj); cl.statics_lazy.push(None);
                cl.static_fields.insert((name, tyid), (void_cls, off));
            }
        }
    }
    if let Ok(pcls) = vm.ensure_class_by_desc("Lokhttp3/Protocol;") {
        let protobj = vm.class_obj(pcls).unwrap_or(JValue::Null);
        for nm in ["HTTP_1_0", "HTTP_1_1", "HTTP_2", "SPDY_3", "QUIC", "H2_PRIOR_KNOWLEDGE"] {
            let (name, tyid) = (vm.intern(nm), vm.intern("Lokhttp3/Protocol;"));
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
        cl.statics.push(val);
        cl.statics_lazy.push(None);
        cl.static_fields.insert((name, tyid), (coll, off));
        eprintln!("[patch] Collections.{} = Native 容器 slot {}", nm, off);
    }
}

fn main() {
    let dex_path = std::env::var("DEXVM_DEX").unwrap_or_else(|_| "fixtures/classes.dex".to_string());
    let data = std::fs::read(&dex_path).expect("read dex");
    if let Ok(df) = dexvm::dex::DexFile::parse(&data) {
        let m = dex_annots::parse(&df);
        dex_annots::install(m);
    }
    use std::io::BufRead;
    let stdin = std::io::stdin();
    for line in stdin.lock().lines() {
        let cls = match line { Ok(l) => l.trim().to_string(), Err(_) => break };
        if cls.is_empty() { continue; }
        // 每个类独立 Context（避免 STATIC 状态互相污染），但保留 dex_annots 全局
        jdk_shims::reset_type_token_nth();
        let mut ctx = match Context::new_with(&data, SandboxOptions::allow_all()) {
            Ok(c) => c, Err(e) => { println!("{}\tCTX_ERR\t{:?}", cls, e); continue; }
        };
        // 死循环源（如 AiQwMkv）靠 budget 快速失败，避免整轮卡死
        if let Ok(b) = std::env::var("DEXVM_BUDGET") {
            if let Ok(b) = b.parse::<i64>() { ctx.vm().budget = b; }
        }
        let _ = ctx.vm().ensure_class_by_desc("Lcom/github/catvod/spider/merge/e0/j;");
        let _ = ctx.vm().ensure_class_by_desc("Lcom/github/catvod/spider/InitOrigin;");
        ctx.register_natives(&[android_shims::ANDROID_SHIMS,
            jdk_shims::JDK_SHIMS, okhttp_shims::OKHTTP_SHIMS, catvod_shims::CATVOD_SHIMS,
            gson_shims::JSON_SHIMS, net_shims::NET_SHIMS, jsoup_shims::JSOUP_SHIMS])
            .expect("shims");
        jdk_shims::preload_classes(ctx.vm());
        gson_shims::setup_inheritance(ctx.vm());
        patch_collections(ctx.vm());
        let cid = match ctx.vm().ensure_class_by_desc(&cls) {
            Ok(c) => c, Err(e) => { println!("{}\tCLASS_ERR\t{:?}", cls, e); continue; }
        };
        let oid = match ctx.vm().alloc_instance(cid) {
            Ok(o) => o, Err(e) => { println!("{}\tALLOC_ERR\t{:?}", cls, e); continue; }
        };
        let this = JValue::Obj(oid);
        if let Err(e) = ctx.call(&cls, "<init>", &[this]) {
            println!("{}\tINIT_ERR\t{}", cls, short_err(&e)); continue;
        }
        match ctx.call(&cls, "homeContent", &[this, JValue::Int(1)]) {
            Ok(JValue::Obj(o)) => {
                let s = match ctx.vm().arena.objects.get(o as usize).and_then(|x| x.native.as_ref()) {
                    Some(dexvm::vm::object::Native::Str(s)) => s.clone(),
                    _ => String::new(),
                };
                let kind = if s.contains("\"list\"") && s.len() > 200 { "OK" } else { "EMPTY" };
                println!("{}\t{}\t{}", cls, kind, s.len());
            }
            Ok(v) => println!("{}\tOK_OTHER\t{:?}", cls, v),
            Err(e) => println!("{}\tHOME_ERR\t{}", cls, err_detail(&mut ctx, &e)),
        }
    }
}
fn short_err(e: &dexvm::vm::error::JvmError) -> String {
    match e {
        dexvm::vm::error::JvmError::Uncaught(tid) => format!("Uncaught#{}", tid),
        other => format!("{:?}", other),
    }
}
fn err_detail(ctx: &mut dexvm::Context, e: &dexvm::vm::error::JvmError) -> String {
    match e {
        dexvm::vm::error::JvmError::Uncaught(tid) => {
            let info: Option<(u32, Option<String>)> = ctx.vm().arena.objects.get(*tid as usize).map(|obj| {
                let cid = obj.class;
                let msg = match &obj.native {
                    Some(dexvm::vm::object::Native::Throwable { message, .. }) => message.clone(),
                    _ => None,
                };
                (cid, msg)
            });
            match info {
                Some((cid, msg)) => format!("{}:{}", ctx.vm().class_desc_str(cid), msg.unwrap_or_default()),
                None => format!("Uncaught#{}", tid),
            }
        }
        other => format!("{:?}", other),
    }
}
