//! jsoup 的宿主实现（Rust + scraper/html5ever）
//!
//! 背景：这份 payload 把 jsoup 整个内联进来并混淆成 `merge.*` 包
//! （x3.k=Element、x3.p=Node、y3.c0=Elements、x3.h=Document、z3.o=QueryParser、
//!  r1.b=TokenQueue、y3.a=CharacterReader、e0.j.t=Jsoup.parse）。
//!
//! 如果照常执行它的字节码，CharacterReader 会逐字符扫描 HTML —— 实测单次
//! homeContent 里 y3.a 被调用 36152 次，连带把 String/Character 的 shim 长尾
//! 拖到不可控。jsoup 是开源库，直接用宿主语言实现它被用到的对外 API 更划算
//! （同类做法：okhttp→ureq、gson→serde_json 已经这么做了）。
//!
//! 只实现 86 个 spider 类静态扫描得出的 12 个方法。
//!
//! 句柄：Document/Element/Elements 都是 Native::Map，只放
//! `__jsoup_kind` / `__doc` / `__node` / `__nodes`，对 VM 侧是不透明对象。
//! 节点用文档内 DFS 序号（usize）标识，跨调用稳定。

use dexvm::vm::native::{NatErr, NativeEntry};
use dexvm::vm::object::Native;
use dexvm::vm::value::JValue;
use dexvm::vm::Vm;
use scraper::{ElementRef, Html, Selector};
use std::cell::RefCell;

thread_local! {
    /// 文档池：doc_id -> Html。dexvm 单线程执行，thread_local 最省事，
    /// 也避开 Html 内部 Rc 影响 Send。
    static DOCS: RefCell<Vec<Html>> = const { RefCell::new(Vec::new()) };
}

// ---------------- 基础读写 ----------------

fn read_str_vm(vm: &Vm, v: JValue) -> String {
    match v {
        JValue::Obj(id) => vm
            .arena
            .objects
            .get(id as usize)
            .and_then(|o| o.native.as_ref())
            .and_then(|n| match n {
                Native::Str(s) => Some(s.clone()),
                _ => None,
            })
            .unwrap_or_default(),
        _ => String::new(),
    }
}

fn map_int(vm: &Vm, v: JValue, key: &str) -> Option<i64> {
    let JValue::Obj(id) = v else { return None };
    let Native::Map(entries) = vm.arena.objects.get(id as usize)?.native.as_ref()? else {
        return None;
    };
    for (k, val) in entries {
        if read_str_vm(vm, *k) == key {
            if let JValue::Int(i) = val {
                return Some(*i as i64);
            }
        }
    }
    None
}

fn put_str(vm: &mut Vm, id: u32, key: &str, val: &str) {
    let ks = vm.alloc_string(key);
    let vs = vm.alloc_string(val);
    if let Some(Native::Map(entries)) = vm
        .arena
        .objects
        .get_mut(id as usize)
        .and_then(|o| o.native.as_mut())
    {
        entries.push((ks, vs));
    }
}

fn put_int(vm: &mut Vm, id: u32, key: &str, val: i64) {
    let ks = vm.alloc_string(key);
    if let Some(Native::Map(entries)) = vm
        .arena
        .objects
        .get_mut(id as usize)
        .and_then(|o| o.native.as_mut())
    {
        entries.push((ks, JValue::Int(val as i32)));
    }
}

fn alloc_handle(vm: &mut Vm, desc: &str, kind: &str, doc: usize) -> u32 {
    let cid = vm.ensure_class_by_desc(desc).unwrap_or(0);
    let id = vm.arena.alloc(cid, Vec::new(), Some(Native::Map(Vec::new())));
    put_str(vm, id, "__jsoup_kind", kind);
    put_int(vm, id, "__doc", doc as i64);
    id
}

fn alloc_element_handle(vm: &mut Vm, desc: &str, doc: usize, node: usize) -> JValue {
    let id = alloc_handle(vm, desc, "elem", doc);
    put_int(vm, id, "__node", node as i64);
    JValue::Obj(id)
}

/// Elements = Native::List<Element 句柄>。
/// 因为 y3.c0 的 ShimDef 继承 Ljava/util/ArrayList;，size()/iterator()/get()
/// 这些集合方法由 VM 直接作用在 List 上，不需要我们再实现。
fn alloc_elements_handle(vm: &mut Vm, doc: usize, nodes: &[usize]) -> JValue {
    let items: Vec<JValue> = nodes
        .iter()
        .map(|n| alloc_element_handle(vm, "Lcom/github/catvod/spider/merge/x3/k;", doc, *n))
        .collect();
    let cid = vm
        .ensure_class_by_desc("Lcom/github/catvod/spider/merge/y3/c0;")
        .unwrap_or(0);
    JValue::Obj(vm.arena.alloc(cid, Vec::new(), Some(Native::List(items))))
}

/// 从任意 jsoup 句柄取 (doc, node 列表)：
/// - Document/Element：自身带 __doc/__node
/// - Elements：List 里每个元素自带 __doc/__node，取第一个的 __doc
fn handle_doc(vm: &Vm, v: JValue) -> Option<i64> {
    if let Some(d) = map_int(vm, v, "__doc") {
        return Some(d);
    }
    let JValue::Obj(id) = v else { return None };
    let Some(Native::List(items)) = vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref())
    else {
        return None;
    };
    items.first().and_then(|e| map_int(vm, *e, "__doc"))
}

fn list_nodes(vm: &Vm, v: JValue) -> Vec<usize> {
    let JValue::Obj(id) = v else { return vec![] };
    let Some(Native::List(items)) = vm.arena.objects.get(id as usize).and_then(|o| o.native.as_ref())
    else {
        return vec![];
    };
    items
        .iter()
        .filter_map(|e| map_int(vm, *e, "__node").map(|n| n as usize))
        .collect()
}

// ---------------- 树操作 ----------------

/// 递归收集所有后代文本并规范化空白 —— jsoup 的 text() 语义
fn deep_text(html: &Html, idx: usize) -> String {
    fn walk(h: &Html, i: usize, out: &mut String) {
        let Some(n) = h.tree.nodes().nth(i) else { return };
        if let Some(t) = n.value().as_text() {
            out.push_str(t);
            out.push(' ');
        }
        let cnt = n.children().count();
        for j in i + 1..i + 1 + cnt {
            walk(h, j, out);
        }
    }
    let mut out = String::new();
    walk(html, idx, &mut out);
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// 在子树（或整文档）里跑 CSS 选择器，返回命中节点的 DFS 序号
/// Jsoup 允许 [href*=/path/] 这种未加引号的属性值（含 /），scraper 不允许。
/// 预处理：给 *= ^= $= 后面裸值自动加引号。
fn normalize_css(css: &str) -> String {
    let bytes = css.as_bytes();
    let mut out = String::with_capacity(css.len() + 8);
    let mut i = 0;
    while i < bytes.len() {
        out.push(bytes[i] as char);
        if bytes[i] == b'*' || bytes[i] == b'^' || bytes[i] == b'$' {
            if i + 1 < bytes.len() && bytes[i + 1] == b'=' {
                out.push('=');
                i += 2;
                if i < bytes.len() && bytes[i] != b'"' && bytes[i] != b'\'' {
                    out.push('"');
                    while i < bytes.len() && bytes[i] != b']' && bytes[i] != b',' && bytes[i] != b' ' {
                        out.push(bytes[i] as char);
                        i += 1;
                    }
                    out.push('"');
                    continue;
                }
                continue;
            }
        }
        i += 1;
    }
    out
}

fn run_select(html: &Html, root: Option<usize>, css: &str) -> Vec<usize> {
    let normalized = normalize_css(css);
    let sel = match Selector::parse(&normalized) {
        Ok(s) => s,
        Err(e) => {
            if std::env::var("DEXVM_TRACE_CSS").is_ok() { eprintln!("[css] PARSE ERR {:?}: {:?}", css, e); }
            return vec![];
        }
    };
    let ids: Vec<_> = match root {
        Some(i) => match html.tree.nodes().nth(i).and_then(ElementRef::wrap) {
            Some(e) => e.select(&sel).map(|x| x.id()).collect(),
            None => vec![],
        },
        None => html.select(&sel).map(|x| x.id()).collect(),
    };
    ids.into_iter()
        .filter_map(|t| html.tree.nodes().position(|n| n.id() == t))
        .collect()
}

fn node_child_indices(html: &Html, idx: usize) -> Vec<usize> {
    let Some(n) = html.tree.nodes().nth(idx) else { return vec![] };
    let cnt = n.children().count();
    (idx + 1..idx + 1 + cnt).collect()
}

/// 父节点：DFS 序列里 idx 的父，是「子树范围覆盖 idx」的最近前驱。
fn node_parent_index(html: &Html, idx: usize) -> Option<usize> {
    let nodes: Vec<_> = html.tree.nodes().collect();
    for i in (0..idx).rev() {
        let cnt = nodes[i].children().count();
        if i + cnt >= idx {
            return Some(i);
        }
    }
    None
}

// ---------------- native 实现 ----------------

/// Jsoup.parse(html, baseUri) -> Document。static，参数从 args[1] 开始
fn jsoup_parse(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let mut html_s = args.get(1).copied().map(|v| read_str_vm(vm, v)).unwrap_or_default();
    // e0/j.t(url, headers) 实际是 HTTP GET 工具，不是 Jsoup.parse(html)！
    // 混淆后 t() 与 Jsoup.parse  SIG 都是 (String,String)->Doc，之前误注册成 parse，
    // 把 URL 当 HTML 解析导致空文档 → 所有 spider 返回 {}。
    // 这里检测「看起来是 URL」就先 GET 拿真实响应体。
    let looks_url = html_s.starts_with("http://") || html_s.starts_with("https://")
        || (html_s.contains('.') && !html_s.contains('<') && html_s.len() < 2048 && html_s.split_whitespace().count() == 1);
    if looks_url {
        #[cfg(feature = "host-http")]
        {
            let u = if html_s.starts_with("http") { html_s.clone() } else { format!("https://{}", html_s) };
            // 30s 超时：避免批量测试里个别站点挂起卡死整轮
            let cfg = ureq::Agent::config_builder()
                .timeout_global(Some(std::time::Duration::from_secs(30))).build();
            let agent = cfg.new_agent();
            if let Ok(mut resp) = agent.get(&u).header("User-Agent", "Mozilla/5.0").call() {
                html_s = resp.body_mut().read_to_string().unwrap_or_default();
                if std::env::var("DEXVM_TRACE_HTTP").is_ok() {
                    eprintln!("[jsoup.fetch] {} -> {}B", u, html_s.len());
                }
            }
        }
    }
    let doc = Html::parse_document(&html_s);
    let doc_id = DOCS.with(|d| {
        let mut docs = d.borrow_mut();
        docs.push(doc);
        docs.len() - 1
    });
    let id = alloc_handle(vm, "Lcom/github/catvod/spider/merge/x3/h;", "doc", doc_id);
    Ok(JValue::Obj(id))
}

fn jsoup_select(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let css = args.get(1).copied().map(|v| read_str_vm(vm, v)).unwrap_or_default();
    let Some(doc) = handle_doc(vm, this) else {
        return Ok(alloc_elements_handle(vm, 0, &[]));
    };
    // Document/Element 在自身子树里选；Elements 在各自元素的子树里选（并集）
    let roots: Vec<usize> = match map_int(vm, this, "__node") {
        Some(n) => vec![n as usize],
        None => list_nodes(vm, this),
    };
    let hits = DOCS.with(|d| {
        let docs = d.borrow();
        let Some(h) = docs.get(doc as usize) else { return vec![] };
        if roots.is_empty() {
            run_select(h, None, &css)
        } else {
            roots.iter().flat_map(|r| run_select(h, Some(*r), &css)).collect()
        }
    });
    Ok(alloc_elements_handle(vm, doc as usize, &hits))
}

fn jsoup_select_first(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let css = args.get(1).copied().map(|v| read_str_vm(vm, v)).unwrap_or_default();
    let Some(doc) = handle_doc(vm, this) else {
        return Ok(JValue::Null);
    };
    let roots: Vec<usize> = match map_int(vm, this, "__node") {
        Some(n) => vec![n as usize],
        None => list_nodes(vm, this),
    };
    let hit = DOCS.with(|d| {
        let docs = d.borrow();
        let Some(h) = docs.get(doc as usize) else { return None };
        if roots.is_empty() {
            run_select(h, None, &css).first().copied()
        } else {
            roots.iter().find_map(|r| run_select(h, Some(*r), &css).first().copied())
        }
    });
    match hit {
        Some(n) => Ok(alloc_element_handle(
            vm,
            "Lcom/github/catvod/spider/merge/x3/k;",
            doc as usize,
            n,
        )),
        None => Ok(JValue::Null),
    }
}

fn jsoup_html(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let s = (|| {
        let doc = map_int(vm, this, "__doc")?;
        let node = map_int(vm, this, "__node")?;
        DOCS.with(|d| {
            let docs = d.borrow();
            let h = docs.get(doc as usize)?;
            ElementRef::wrap(h.tree.nodes().nth(node as usize)?).map(|e| e.inner_html())
        })
    })()
    .unwrap_or_default();
    Ok(vm.alloc_string(&s))
}

fn jsoup_text(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let s = (|| {
        let doc = map_int(vm, this, "__doc")?;
        let node = map_int(vm, this, "__node")?;
        DOCS.with(|d| {
            let docs = d.borrow();
            let h = docs.get(doc as usize)?;
            Some(deep_text(h, node as usize))
        })
    })()
    .unwrap_or_default();
    Ok(vm.alloc_string(&s))
}

/// Node.attr / Elements.attr —— Elements 取第一个（jsoup 语义）
fn jsoup_attr(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let key = args.get(1).copied().map(|v| read_str_vm(vm, v)).unwrap_or_default();
    let s = (|| {
        let doc = handle_doc(vm, this)?;
        let node = match map_int(vm, this, "__node") {
            Some(n) => n as usize,
            None => *list_nodes(vm, this).first()?,
        };
        DOCS.with(|d| {
            let docs = d.borrow();
            let h = docs.get(doc as usize)?;
            let e = ElementRef::wrap(h.tree.nodes().nth(node)?)?;
            e.value().attr(&key).map(|x| x.to_string())
        })
    })()
    .unwrap_or_default();
    Ok(vm.alloc_string(&s))
}

fn jsoup_has_attr(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let key = args.get(1).copied().map(|v| read_str_vm(vm, v)).unwrap_or_default();
    let has = (|| {
        let doc = handle_doc(vm, this)?;
        let node = match map_int(vm, this, "__node") {
            Some(n) => n as usize,
            None => *list_nodes(vm, this).first()?,
        };
        DOCS.with(|d| {
            let docs = d.borrow();
            let h = docs.get(doc as usize)?;
            let e = ElementRef::wrap(h.tree.nodes().nth(node)?)?;
            Some(e.value().attr(&key).is_some())
        })
    })()
    .unwrap_or(false);
    Ok(JValue::Int(if has { 1 } else { 0 }))
}

fn jsoup_parent(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let Some(doc) = map_int(vm, this, "__doc") else {
        return Ok(JValue::Null);
    };
    let Some(node) = map_int(vm, this, "__node") else {
        return Ok(JValue::Null);
    };
    let hit = DOCS.with(|d| {
        let docs = d.borrow();
        docs.get(doc as usize)
            .and_then(|h| node_parent_index(h, node as usize))
    });
    match hit {
        Some(n) => Ok(alloc_element_handle(
            vm,
            "Lcom/github/catvod/spider/merge/x3/k;",
            doc as usize,
            n,
        )),
        None => Ok(JValue::Null),
    }
}

fn jsoup_child_nodes(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let (doc, kids) = match (map_int(vm, this, "__doc"), map_int(vm, this, "__node")) {
        (Some(d), Some(n)) => {
            let ks = DOCS.with(|x| {
                let docs = x.borrow();
                docs.get(d as usize)
                    .map(|h| node_child_indices(h, n as usize))
                    .unwrap_or_default()
            });
            (d, ks)
        }
        _ => (0, vec![]),
    };
    let items: Vec<JValue> = kids
        .iter()
        .map(|n| alloc_element_handle(vm, "Lcom/github/catvod/spider/merge/x3/k;", doc as usize, *n))
        .collect();
    let cid = vm.ensure_class_by_desc("Ljava/util/ArrayList;").unwrap_or(0);
    let lid = vm.arena.alloc(cid, Vec::new(), Some(Native::List(items)));
    Ok(JValue::Obj(lid))
}

fn jsoup_first(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let doc = handle_doc(vm, this).unwrap_or(0);
    let nodes = list_nodes(vm, this);
    match nodes.first().copied() {
        Some(n) => Ok(alloc_element_handle(
            vm,
            "Lcom/github/catvod/spider/merge/x3/k;",
            doc as usize,
            n as usize,
        )),
        None => Ok(JValue::Null),
    }
}

fn jsoup_elements_text(vm: &mut Vm, args: &[JValue]) -> Result<JValue, NatErr> {
    let this = args.first().copied().unwrap_or(JValue::Null);
    let s = (|| {
        let doc = handle_doc(vm, this)?;
        let nodes = list_nodes(vm, this);
        DOCS.with(|d| {
            let docs = d.borrow();
            let h = docs.get(doc as usize)?;
            let mut out = String::new();
            for n in nodes {
                out.push_str(&deep_text(h, n as usize));
                out.push(' ');
            }
            Some(out.split_whitespace().collect::<Vec<_>>().join(" "))
        })
    })()
    .unwrap_or_default();
    Ok(vm.alloc_string(&s))
}

macro_rules! e {
    ($cls:expr, $name:expr, $sig:expr, $inst:expr, $f:expr) => {
        NativeEntry {
            class: $cls,
            name: $name,
            sig: $sig,
            instance: $inst,
            f: $f,
        }
    };
}

const EL: &str = "Lcom/github/catvod/spider/merge/x3/k;";
const ND: &str = "Lcom/github/catvod/spider/merge/x3/p;";
const ELS: &str = "Lcom/github/catvod/spider/merge/y3/c0;";
const DOC: &str = "Lcom/github/catvod/spider/merge/x3/h;";
const JSOUP: &str = "Lcom/github/catvod/spider/merge/e0/j;";

pub static JSOUP_SHIMS: &[NativeEntry] = &[
    e!(JSOUP, "t", "(Ljava/lang/String;Ljava/lang/String;)Lcom/github/catvod/spider/merge/x3/h;", false, jsoup_parse),
    e!(DOC, "N", "(Ljava/lang/String;)Lcom/github/catvod/spider/merge/y3/c0;", true, jsoup_select),
    e!(DOC, "O", "(Ljava/lang/String;)Lcom/github/catvod/spider/merge/x3/k;", true, jsoup_select_first),
    e!(EL, "N", "(Ljava/lang/String;)Lcom/github/catvod/spider/merge/y3/c0;", true, jsoup_select),
    e!(EL, "O", "(Ljava/lang/String;)Lcom/github/catvod/spider/merge/x3/k;", true, jsoup_select_first),
    e!(EL, "Q", "()Ljava/lang/String;", true, jsoup_html),
    e!(EL, "I", "()Ljava/lang/String;", true, jsoup_text),
    e!(EL, "B", "()Ljava/util/List;", true, jsoup_child_nodes),
    e!(EL, "M", "()Lcom/github/catvod/spider/merge/x3/k;", true, jsoup_parent),
    e!(EL, "c", "(Ljava/lang/String;)Ljava/lang/String;", true, jsoup_attr),
    e!(EL, "k", "(Ljava/lang/String;)Z", true, jsoup_has_attr),
    e!(ND, "c", "(Ljava/lang/String;)Ljava/lang/String;", true, jsoup_attr),
    e!(ND, "k", "(Ljava/lang/String;)Z", true, jsoup_has_attr),
    e!(ND, "I", "()Ljava/lang/String;", true, jsoup_text),
    e!(ELS, "f", "(Ljava/lang/String;)Lcom/github/catvod/spider/merge/y3/c0;", true, jsoup_select),
    e!(ELS, "a", "(Ljava/lang/String;)Ljava/lang/String;", true, jsoup_attr),
    e!(ELS, "g", "()Ljava/lang/String;", true, jsoup_elements_text),
    e!(ELS, "e", "()Lcom/github/catvod/spider/merge/x3/k;", true, jsoup_first),
];
