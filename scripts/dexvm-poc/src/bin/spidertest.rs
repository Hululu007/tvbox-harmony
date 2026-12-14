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
        cl.statics.push(val);
        cl.statics_lazy.push(None);
        cl.static_fields.insert((name, tyid), (coll, off));
        eprintln!("[patch] Collections.{} = Native 容器 slot {}", nm, off);
    }
}

fn main() {
    let dex_path = std::env::var("DEXVM_DEX").unwrap_or_else(|_| "fixtures/classes.dex".to_string());
    eprintln!("[spidertest] dex = {}", dex_path);
    let data = std::fs::read(&dex_path).expect("read dex");
    if let Ok(df) = dexvm::dex::DexFile::parse(&data) {
        let m = dex_annots::parse(&df);
        println!("@SerializedName 注解: {} 条", m.len());
        dex_annots::install(m);
    }
    jdk_shims::reset_type_token_nth();

    let mut ctx = Context::new_with(&data, SandboxOptions::allow_all()).expect("ctx");
    // e0.j 在 payload 里既有 HTTP 工具方法、又有 Jsoup.parse（t）。
    // 只覆盖 t 而不整类 shim：先 ensure 让 DEX 字节码加载，register_native
    // 才会走 already 分支去覆盖 dispatch 里的 (name,sig)。
    let _ = ctx.vm().ensure_class_by_desc("Lcom/github/catvod/spider/merge/e0/j;");
    // InitOrigin 同理：先加载字节码再覆盖 context()，绕开 native LoadNiMa.init()
    let _ = ctx.vm().ensure_class_by_desc("Lcom/github/catvod/spider/InitOrigin;");
    ctx.register_natives(&[android_shims::ANDROID_SHIMS,
        jdk_shims::JDK_SHIMS, okhttp_shims::OKHTTP_SHIMS, catvod_shims::CATVOD_SHIMS, gson_shims::JSON_SHIMS, net_shims::NET_SHIMS, jsoup_shims::JSOUP_SHIMS])
        .expect("shims");
    // f0/d.h(I,String,ZZ) 是日志/Toast 方法，binop 类型不匹配会抛异常中断
    // siteconfig 下载链（b0/f.p）。noop 掉让下载继续。
    let _ = ctx.vm().ensure_class_by_desc("Lcom/github/catvod/spider/merge/f0/d;");
    ctx.register_native(dexvm::vm::NativeEntry {
        class: "Lcom/github/catvod/spider/merge/f0/d;", name: "h",
        sig: "(ILjava/lang/String;ZZ)V", instance: false,
        f: |_vm, _args| Ok(dexvm::vm::value::JValue::Null),
    }).ok();
    jdk_shims::preload_classes(ctx.vm());
    gson_shims::setup_inheritance(ctx.vm());
    patch_collections(ctx.vm());

    let cls = std::env::args().nth(1).map(|s| s.to_string())
        .unwrap_or_else(|| "Lcom/github/catvod/spider/Demo;".to_string());
    let cls: &str = &cls;
    let cid = match ctx.vm().ensure_class_by_desc(cls) {
        Ok(c) => c,
        Err(e) => { println!("class err: {:?}", e); return; }
    };
    let oid = match ctx.vm().alloc_instance(cid) {
        Ok(o) => o,
        Err(e) => { println!("alloc err: {:?}", e); return; }
    };
    let this = JValue::Obj(oid);

    // dump 静态字段值：SPIDER_DUMP_STATIC=<field_id> 打印该类的静态字段
    if let Ok(fid) = std::env::var("SPIDER_DUMP_STATIC") {
        if let Ok(f) = fid.parse::<u32>() {
            let cid = ctx.vm().ensure_class_by_desc(cls).unwrap();
            let statics = ctx.vm().classes[cid as usize].statics.clone();
            println!("静态字段 {} 共 {} 个:", cls, statics.len());
            for i in 0..statics.len() {
                let v = statics[i];
                let sv = match v { dexvm::vm::value::JValue::Obj(o) => {
                    match ctx.vm().arena.objects.get(o as usize).and_then(|x| x.native.as_ref()) {
                        Some(dexvm::vm::object::Native::Str(s)) => format!("Str({:?})", s),
                        _ => format!("Obj({})", o),
                    }
                }, other => format!("{:?}", other) };
                eprintln!("  slot {} = {}", i, sv);
            }
        }
        return;
    }
    // 任意方法调用模式：SPIDER_METHOD=xxx 调无参方法（如 b0/f.p 下载 siteconfig）
    if let Ok(meth) = std::env::var("SPIDER_METHOD") {
        // 静态方法用类对象做 recv，实例方法用 this
        let recv = if std::env::var("SPIDER_STATIC").is_ok() {
            ctx.vm().class_obj(cid).unwrap_or(this)
        } else { this };
        match ctx.call(cls, &meth, &[recv]) {
            Ok(v) => println!("{}.{}() -> {:?}", cls, meth, v),
            Err(e) => println!("{}.{}() ERR {:?}", cls, meth, e),
        }
        return;
    }

    match ctx.call(cls, "<init>", &[this]) {
        Ok(_) => println!("<init> ok"),
        Err(e) => { println!("<init> err: {:?}", e); return; }
    }

    // TVBox spider 生命周期：init(Context, ext) 设置 API 地址/配置，必须先调
    // 否则 homeContent 因未初始化返回空 {}。Context 用 android.content.Context 空壳。
    if std::env::var("SPIDER_NO_INIT").is_err() {
        let ctx_obj = ctx.vm().ensure_class_by_desc("Landroid/content/Context;")
            .ok().and_then(|c| ctx.vm().alloc_instance(c).ok())
            .map(JValue::Obj).unwrap_or(JValue::Null);
        let ext = ctx.vm().alloc_string(std::env::var("SPIDER_EXT").unwrap_or_default().as_str());
        for init_name in ["init"] {
            match ctx.call(cls, init_name, &[this, ctx_obj, ext]) {
                Ok(_) => println!("init(Context,ext) ok"),
                Err(_) => {
                    // 尝试单参 init(Context)
                    let _ = ctx.call(cls, init_name, &[this, ctx_obj]);
                    println!("init(Context) ok");
                }
            }
        }
    }

    for (name, args) in [
        ("homeContent", vec![this, JValue::Int(1)]),
        ("homeVideoContent", vec![this]),
    ] {
        match ctx.call(cls, name, &args) {
            Ok(JValue::Obj(o)) => {
                let s = match ctx.vm().arena.objects.get(o as usize).and_then(|x| x.native.as_ref()) {
                    Some(dexvm::vm::object::Native::Str(s)) => s.clone(),
                    other => format!("{:?}", other.is_some()),
                };
                println!("{} -> {} bytes\n{}", name, s.len(),
                    if s.len() > 400 { format!("{}...", &s[..400]) } else { s });
            }
            Ok(v) => println!("{} -> {:?}", name, v),
            Err(e) => {
                // 展开 Java 异常：打印 throwable 的类名 + message，定位宿主 shim 缺口
                let detail: String = match &e {
                    dexvm::vm::error::JvmError::Uncaught(tid) => {
                        // 先克隆需要的信息，避免同时借用 ctx.vm() 两次
                        let info: Option<(u32, Option<String>)> = ctx.vm().arena.objects.get(*tid as usize).map(|obj| {
                            let cid = obj.class;
                            let msg = match &obj.native {
                                Some(dexvm::vm::object::Native::Throwable { message, .. }) => message.clone(),
                                _ => None,
                            };
                            (cid, msg)
                        });
                        match info {
                            Some((cid, msg)) => format!("{}: {}", ctx.vm().class_desc_str(cid), msg.unwrap_or_default()),
                            None => format!("throwable#{} (no obj)", tid),
                        }
                    }
                    other => format!("{:?}", other),
                };
                println!("{} ERR {:?} => {}", name, e, detail);
            },
        }
    }
}
