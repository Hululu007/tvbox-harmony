//! 打印指定类的 generic_signature（Ldalvik/annotation/Signature）
use dexvm::{Context, SandboxOptions};
fn main() {
    let a: Vec<String> = std::env::args().collect();
    let data = std::fs::read(&a[1]).unwrap();
    let mut ctx = Context::new_with(&data, SandboxOptions::allow_all()).unwrap();
    for cls in &a[2..] {
        match ctx.vm().ensure_class_by_desc(cls) {
            Ok(c) => {
                let sig = ctx.vm().generic_signature(c);
                println!("{} => {:?}", cls, sig);
            }
            Err(e) => println!("{} => ERR {:?}", cls, e),
        }
    }
}
