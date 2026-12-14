//! 解析 field_idx 的字段名/所属类/类型
use dexvm::dex::DexFile;
fn main() {
    let a: Vec<String> = std::env::args().collect();
    let fidx: u32 = a[2].parse().unwrap();
    let data = std::fs::read(&a[1]).unwrap();
    let dex = DexFile::parse(&data).unwrap();
    let f = &dex.fields[fidx as usize];
    let name = dex.strings.get(f.name as usize).cloned().unwrap_or_default();
    let cls_idx = f.class;
    let cls = dex.type_descriptor(cls_idx).to_string();
    println!("field_idx {} = {} . {} ", fidx, cls, name);
}
