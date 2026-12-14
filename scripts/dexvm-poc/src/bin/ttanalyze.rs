//! 静态分析：找每个 TypeToken 子类（extends g1/a）被 new 的方法，
//! 列出该方法里的 checkcast/const-class 目标 → 推断真实泛型类型 POJO
use dexvm::dex::{insn::decode_all, insn::Insn, DexFile};

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let data = std::fs::read(&a[1]).unwrap();
    let dex = DexFile::parse(&data).unwrap();
    let td = |idx: u32| -> String {
        if (idx as usize) < dex.types.len() { dex.type_descriptor(idx).to_string() }
        else { format!("?{}", idx) }
    };
    // 1. 找所有 extends g1/a 的类（TypeToken 匿名子类）
    let g1a = "Lcom/github/catvod/spider/merge/g1/a;";
    let tt_subclasses: std::collections::HashSet<String> = dex.classes.iter()
        .filter(|c| td(c.superclass_idx) == g1a)
        .map(|c| td(c.class_idx)).collect();
    eprintln!("TypeToken 子类 {} 个", tt_subclasses.len());

    // 2. 扫所有方法：找 new-instance TypeToken子类 + 该方法内的 checkcast/const-class
    for cd in &dex.classes {
        let owner = td(cd.class_idx);
        let Some(d) = &cd.class_data else { continue };
        for m in d.direct_methods.iter().chain(d.virtual_methods.iter()) {
            let Some(code) = m.code.as_ref() else { continue };
            let Ok(dec) = decode_all(&code.insns) else { continue };
            let mut new_tt: Vec<String> = vec![];
            let mut casts: Vec<String> = vec![];
            for ins in dec.insns.iter() {
                match ins {
                    Insn::NewInstance(_reg, t) => { let s = td(*t); if tt_subclasses.contains(&s) { new_tt.push(s); } }
                    Insn::CheckCast(_, t) | Insn::ConstClass(_, t) => { let s = td(*t); if !casts.contains(&s) { casts.push(s); } }
                    _ => {}
                }
            }
            if !new_tt.is_empty() {
                let mname = dex.strings.get(dex.methods[m.method_idx as usize].name as usize).cloned().unwrap_or_default();
                println!("{}|{}|{}|{}", owner, mname, new_tt.join(","), casts.join(","));
            }
        }
    }
}
