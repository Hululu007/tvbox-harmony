//! 找调用指定方法 (ClassName.method) 的所有方法
use dexvm::dex::{insn::decode_all, insn::Insn, DexFile};
fn main() {
    let a: Vec<String> = std::env::args().collect();
    let needle = &a[2]; // 如 "y0/e.q"
    let data = std::fs::read(&a[1]).unwrap();
    let dex = DexFile::parse(&data).unwrap();
    let td = |idx: u32| -> String { if (idx as usize) < dex.types.len() { dex.type_descriptor(idx).to_string() } else { format!("?{}", idx) } };
    let mstr = |mi: u32| -> String {
        let m = &dex.methods[mi as usize];
        let cls = td(m.class);
        let name = dex.strings.get(m.name as usize).cloned().unwrap_or_default();
        format!("{}.{}", cls, name)
    };
    for cd in &dex.classes {
        let owner = td(cd.class_idx);
        let Some(d) = &cd.class_data else { continue };
        for m in d.direct_methods.iter().chain(d.virtual_methods.iter()) {
            let Some(code) = m.code.as_ref() else { continue };
            let Ok(dec) = decode_all(&code.insns) else { continue };
            let mut hit = false;
            for ins in dec.insns.iter() {
                if let Insn::Invoke(_, mi, _) = ins {
                    if mstr(*mi).contains(needle) { hit = true; break; }
                }
            }
            if hit {
                let mname = dex.strings.get(dex.methods[m.method_idx as usize].name as usize).cloned().unwrap_or_default();
                println!("{}|{}", owner, mname);
            }
        }
    }
}
