//! 导出每个类引用的所有字符串常量为 TSV: class<TAB>super<TAB>strings(用\n分隔)
use dexvm::dex::{insn::decode_all, insn::Insn, DexFile};
fn main() {
    let a: Vec<String> = std::env::args().collect();
    let data = std::fs::read(&a[1]).unwrap();
    let dex = DexFile::parse(&data).unwrap();
    let td = |i: u32| -> String { if (i as usize) < dex.types.len() { dex.type_descriptor(i).to_string() } else { String::new() } };
    for cd in &dex.classes {
        let cls = td(cd.class_idx);
        if cls.is_empty() { continue; }
        let sup = if cd.superclass_idx == u32::MAX { String::new() } else { td(cd.superclass_idx) };
        let mut strs: Vec<String> = Vec::new();
        if let Some(d) = &cd.class_data {
            for m in d.direct_methods.iter().chain(d.virtual_methods.iter()) {
                if let Some(code) = &m.code {
                    if let Ok(dec) = decode_all(&code.insns) {
                        for ins in dec.insns.iter() {
                            let si = match ins { Insn::ConstString(_, s) | Insn::ConstStringJumbo(_, s) => *s, _ => continue };
                            if let Some(s) = dex.strings.get(si as usize) {
                                if !s.is_empty() && !strs.contains(&s.to_string()) { strs.push(s.to_string()); }
                            }
                        }
                    }
                }
            }
        }
        if strs.is_empty() { continue; }
        println!("{}\t{}\t{}", cls, sup, strs.join("\u{1}"));
    }
}
