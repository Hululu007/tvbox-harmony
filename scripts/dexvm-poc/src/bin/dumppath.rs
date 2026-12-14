//! 调 y0/e.M0() 和 N0("siteconfig")，dump File 对象的 path 字段
use dexvm::vm::{Vm, JValue, object::Native};
use dexvm::Context;
fn main() {
    let a: Vec<String> = std::env::args().collect();
    let data = std::fs::read(&a[1]).unwrap();
    let mut ctx = Context::new_with(&data, Default::default()).unwrap();
    // 注入必要 shim（简化：只注册 jdk/android）
    ctx.register_natives(&[jdk_shims::JDK_SHIMS, android_shims::ANDROID_SHIMS]).ok();
    let vm = ctx.vm();
    for (cls, method, args_desc) in [
        ("Lcom/github/catvod/spider/merge/y0/e;", "M0", "none"),
        ("Lcom/github/catvod/spider/merge/y0/e;", "N0", "siteconfig"),
    ] {
        let cid = match vm.ensure_class_by_desc(cls) { Ok(c)=>c, Err(e)=>{println!("{} class err {:?}",method,e);continue} };
        let args: Vec<JValue> = if args_desc == "none" { vec![] } else { vec![vm.alloc_string(args_desc)] };
        match ctx.call(cls, method, &args) {
            Ok(JValue::Obj(oid)) => {
                let path = vm.arena.objects.get(oid as usize).and_then(|o| o.native.as_ref())
                    .and_then(|n| match n { Native::Str(s)=>Some(s.clone()), Native::Map(m)=>m.iter().find_map(|(k,v)| { Some(format!("{:?}",v)) }), _=>None });
                println!("{}() -> obj {} path={:?}", method, oid, path);
                // dump 所有 native 字段
                if let Some(o)=vm.arena.objects.get(oid as usize) { println!("  native={:?}", o.native); }
            }
            Ok(v) => println!("{}() -> {:?}", method, v),
            Err(e) => println!("{}() ERR {:?}", method, e),
        }
    }
}
