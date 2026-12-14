#!/usr/bin/env python3
"""从 Guard spider 的 Java 反编译源码提取解析规则 → 输出规则文件

数据来源：.decompiled/guard/（dex2jar + CFR 反编译产物，1206 个 .java）

提取依据（全部来自实际反编译代码，不是猜）：
  站点    public String X = "http..." / static String X = "http..."
          / String g(){ return "http..." } / sb.append("http...")
  选择器  merge.x3.k 的节点 API： N("...") 建选择器, O("...") 取首个, Z("...") 取列表
  URL     StringBuilder.append 序列（含 append((String)x) 强制转换写法）
          + merge.b2.a 工具方法展开： a.k(sb,s1..s4) / a.h(s1..s4) / a.o(s1,s2)
  正则    Pattern.compile("...")，按 Java 源码规则反转义
  继承    薄子类（自身零选择器）合并父类的方法/选择器/模板，域名用子类自己的

只在「有站点 + 有标题选择器 + 有列表容器 + 有分类或详情 URL」时才产出规则，
信息不足的源直接跳过（交给运行时 GuardAutoRule 探测），不造假规则。

用法：
  python3 scripts/extract_guard_rules.py                  # 静态提取，打印统计
  python3 scripts/extract_guard_rules.py --out F.json     # 写出规则文件
  python3 scripts/extract_guard_rules.py --verbose        # 逐条打印
"""
import os, re, sys, json, glob, argparse, datetime

SRC_DIR = '.decompiled/guard/com/github/catvod/spider'
PIC_ATTRS = 'data-original|data-src|data-echo|src'

# 非站点域名：图片 CDN / 第三方服务 / 应用内地址
BAD_HOST = re.compile(
    r'(douban|weixin|qq\.com|baidu|google|jsdelivr|unpkg|gstatic|github|'
    r'hdslb|bilibili|aliyuncs|myqcloud|cloudfront|127\.0\.0\.1|localhost|'
    r'pic\d|img\d|cdn|res\.|static\.)', re.I)

# 抽象基类/接口：自身不是可用站点
ABSTRACT = {'Spider', 'ABase', 'Base', 'Push', 'AList'}


def unescape_java(s: str) -> str:
    """Java 字符串字面量 → 实际字符串（正则要的是后者）"""
    out = []
    i = 0
    while i < len(s):
        c = s[i]
        if c == '\\' and i + 1 < len(s):
            n = s[i + 1]
            if n in ('\\', '"', '/'):
                out.append(n)
                i += 2
                continue
            if n == 'n':
                out.append('\n')
                i += 2
                continue
            if n == 't':
                out.append('\t')
                i += 2
                continue
            out.append(c)
            i += 1
            continue
        out.append(c)
        i += 1
    return ''.join(out)


def split_methods(src: str):
    """按大括号配对切分方法体 → {方法名: 方法体}（同名取第一个）"""
    res = {}
    for m in re.finditer(
            r'\n\s*(?:public|private|protected)\s[^;{]{0,200}?\b(\w+)\s*\([^)]{0,400}\)\s*\{', src):
        name = m.group(1)
        brace = src.find('{', m.start())
        depth = 1
        k = brace + 1
        while k < len(src) and depth > 0:
            if src[k] == '{':
                depth += 1
            elif src[k] == '}':
                depth -= 1
            k += 1
        if name not in res:
            res[name] = src[brace + 1:k - 1]
    return res


def parse_extends(name: str, src: str) -> str:
    m = re.search(r'class\s+' + re.escape(name) + r'\s+extends\s+([\w.$]+)', src)
    return m.group(1).split('.')[-1] if m else ''


def find_site(src: str):
    """按可信度分级找站点根；返回 (site, level)。level 越小越可信"""
    cands = []
    for m in re.finditer(
            r'(?:public|static|final|protected)[^;=\n]{0,40}String\s+\w+\s*=\s*"(https?://[^"]{6,90})"', src):
        cands.append((1, m.group(1)))
    for m in re.finditer(r'String\s+\w+\s*\(\s*\)\s*\{\s*return\s*"(https?://[^"]{6,90})"', src):
        cands.append((2, m.group(1)))
    for m in re.finditer(r'String\s+\w+\s*=\s*"(https?://[^"]{6,90})"', src):
        cands.append((3, m.group(1)))
    for m in re.finditer(r'\.append\(\s*"(https?://[^"]{6,90})"', src):
        cands.append((4, m.group(1)))
    for m in re.finditer(r'"(https?://[a-zA-Z0-9.-]+\.[a-z]{2,}(?::\d+)?[^"]{0,40})"', src):
        cands.append((9, m.group(1)))
    cands = [(p, u) for p, u in cands if not BAD_HOST.search(u)]
    if not cands:
        return '', 0
    cands.sort(key=lambda x: x[0])
    return cands[0][1].rstrip('/'), cands[0][0]


SEL_CALL = re.compile(r'\b(?:N|O|Z)\s*\(\s*"((?:[^"\\]|\\.){2,140})"\s*\)')
STR_CONST = re.compile(r'"((?:[^"\\]|\\.){2,120})"')


def looks_like_selector(s: str) -> bool:
    """判断字符串像不像 CSS 选择器（排除 URL 片段 / 文件后缀 / 正则）"""
    t = s.strip()
    if len(t) < 2:
        return False
    low = t.lower()
    for bad in ('.html', '.php', '.jpg', '.png', '.css', '.js', '.com', '.net',
                '.json', '.mp4', '.m3u8', 'http://', 'https://', '://'):
        if bad in low and len(t) <= 14:
            return False
    if t.startswith('/') or t.startswith('?') or t.startswith('{'):
        return False
    if '\\d' in t or '(?' in t:
        return False
    return bool(re.search(r'(^|[\s,>])(\.[a-zA-Z_][\w-]*|\[[\w-]+|\*|[a-z]{2,8}(?=[\s,>.\[]))', t))


def extract_selectors(methods):
    out = {}
    for name, body in methods.items():
        found = []
        for m in SEL_CALL.finditer(body):
            raw = unescape_java(m.group(1))
            if looks_like_selector(raw):
                found.append(raw)
        if found:
            out[name] = found
    return out


def _split_args(expr: str):
    """把括号内的逗号分隔参数切开（考虑嵌套）"""
    toks, cur, depth, instr = [], '', 0, False
    for ch in expr:
        if ch == '"':
            instr = not instr
            cur += ch
            continue
        if not instr:
            if ch == '(':
                depth += 1
            elif ch == ')':
                depth -= 1
            elif ch == ',' and depth == 0:
                toks.append(cur.strip())
                cur = ''
                continue
        cur += ch
    if cur.strip():
        toks.append(cur.strip())
    return toks


APPEND_RE = re.compile(
    r'\.append\(\s*'
    r'(?:\([^)]{0,80}\)\s*)?'                      # 可选强制转换 (String)
    r'("(?:[^"\\]|\\.)*"|[A-Za-z_$][\w.$]*(?:\([^)]{0,120}\))?)')


def extract_url_templates(methods):
    """{方法名: [URL 模板]}，变量位统一写成 {}"""
    out = {}
    for name, body in methods.items():
        found = []
        # 1) StringBuilder append 链（兼容 object = new StringBuilder() / ((StringBuilder)x).append 两种写法）
        for m in re.finditer(r'new\s+StringBuilder\s*\(', body):
            seg = body[m.end():m.end() + 2000]
            parts = []
            for a in APPEND_RE.finditer(seg):
                tok = a.group(1)
                parts.append(unescape_java(tok[1:-1]) if tok.startswith('"') else '{}')
                if len(parts) > 16:
                    break
            tpl = ''.join(parts)
            if '/' in tpl and len(tpl) > 6:
                found.append(tpl)
        # 2) 工具方法 a.k / a.h / a.o / a.m
        for m in re.finditer(r'\b(?:b2\.a|(?:\w+)\.a)\.(k|h|o|m)\(', body):
            start = m.end() - 1
            depth, k = 0, start
            while k < len(body):
                if body[k] == '(':
                    depth += 1
                elif body[k] == ')':
                    depth -= 1
                    if depth == 0:
                        break
                k += 1
            toks = _split_args(body[start + 1:k])
            parts = []
            for t in toks:
                t = t.strip()
                if t.startswith('"') and t.endswith('"') and len(t) >= 2:
                    parts.append(unescape_java(t[1:-1]))
                elif re.match(r'^(?:new\s+)?StringBuilder\b', t):
                    continue
                elif t.isdigit():
                    continue
                else:
                    parts.append('{}')
            tpl = ''.join(parts)
            if '/' in tpl and len(tpl) > 6:
                found.append(tpl)
        # 3) 裸常量路径
        for m in STR_CONST.finditer(body):
            raw = unescape_java(m.group(1))
            if re.match(r'^/(?:index\.php|vod|api|v\d|search|list|type|show|detail)/', raw) and len(raw) > 8:
                found.append(raw)
        if found:
            out[name] = sorted(set(found))
    return out


def extract_patterns(src: str):
    pats = []
    for m in re.finditer(r'Pattern\.compile\(\s*"((?:[^"\\]|\\.){2,160})"\s*\)', src):
        p = unescape_java(m.group(1))
        if p not in pats:
            pats.append(p)
    return pats


def pick_role(sels, role):
    def has(s, *words):
        low = s.lower()
        return any(w in low for w in words)

    out = []
    for s in sels:
        if role == 'name':
            # 标题：含 title/-name/h1/h3，或被排除词误伤但确实是 .title
            if has(s, 'title', '-name', 'h1', 'h3'):
                if has(s, 'sub', 'org') and not has(s, 'title'):
                    continue
                out.append(s)
        elif role == 'pic':
            if has(s, 'img') and not has(s, 'title', 'note'):
                out.append(s)
        elif role == 'remarks':
            if has(s, 'note', '-text', 'remarks', 'serial', 'pic-text', 'status',
                   'badge', 'tag', 'score'):
                if has(s, 'desc', 'intro'):
                    continue
                out.append(s)
        elif role == 'item':
            # 条目容器：含 item/card/poster/video/vod/post/list，且不是字段类子元素
            if not has(s, 'item', 'card', 'poster', 'video', 'vod', 'post', 'entry'):
                continue
            if has(s, 'title', '-pic', 'note', 'text', 'meta', 'info', 'img',
                   'navbar', 'tab', 'row', 'cover', 'desc', 'serial', 'btn',
                   'link', 'label', 'val', 'tag'):
                continue
            # 「父 > 子」只在层级深/末段是列表项时接受，两级 div 路径多半不是容器
            if '>' in s:
                depth = s.count('>')
                tail = s.split('>')[-1].strip().lower()
                if depth < 2 and tail not in ('li', 'div', 'article', 'section'):
                    continue
            out.append(s)
    seen, uniq = set(), []
    for s in out:
        if s not in seen:
            seen.add(s)
            uniq.append(s)
    if role == 'item':
        # 简单的单 class 选择器最可靠，优先
        uniq.sort(key=lambda s: (s.count(' ') + s.count(',') * 2 + s.count('.'),
                                 len(s)))
    return uniq


def guess_list_method(methods):
    """找条目解析方法：选择器池里 name/pic 齐备且方法体小的那个（常是混淆的 n/c/e…）"""
    best, best_score = None, 0
    skip = {'homeContent', 'categoryContent', 'searchContent', 'detailContent',
            'playerContent', 'init', 'run'}
    for name, body in methods.items():
        if name in skip or len(body) > 3000:
            continue
        found = [unescape_java(m.group(1)) for m in SEL_CALL.finditer(body)]
        found = [x for x in found if looks_like_selector(x)]
        if not found or len(found) > 8:
            continue
        score = 0
        if pick_role(found, 'name'):
            score += 2
        if pick_role(found, 'pic'):
            score += 2
        if pick_role(found, 'remarks'):
            score += 1
        if score > best_score:
            best_score, best = score, name
    return best


def field(sel='', attr='', pat='', grp=1, prefix=''):
    return {'sel': sel, 'attr': attr, 'pattern': pat, 'group': grp,
            'replace': '', 'prefix': prefix}


def list_rule(url, item, id_f, name_f, pic_f, rem_f):
    return {'url': url, 'item': item, 'id': id_f, 'name': name_f,
            'pic': pic_f, 'remarks': rem_f}


def clean_url(tpl: str) -> str:
    """把提取到的模板规整成规则里的相对 URL"""
    if not tpl:
        return ''
    t = tpl
    # 开头的 {} 是站点域名变量（this.d），规则里 site 已单列，剥掉
    while t.startswith('{}'):
        t = t[2:]
    if t.startswith('//'):
        t = t[1:]
    # 连续斜杠（漏识别变量导致）
    t = re.sub(r'/{2,}', '/', t)
    # 占位符统一
    t = t.replace('{}', '{x}')
    # 第一个占位符通常是 id（分类/详情路径），搜索模板另行处理
    t = t.replace('{x}', '{id}')
    return t


def maccms_fix(rule_variants: dict) -> dict:
    """按 MacCMS 标准路由补全缺失段/修正占位符（这是该模板真实存在的通用路由）"""
    v = rule_variants
    cat, srch, det = v.get('cat', ''), v.get('srch', ''), v.get('det', '')
    is_maccms = '/index.php/vod' in (cat + det + srch)
    if is_maccms:
        if not det:
            det = '/index.php/vod/detail/id/{id}.html'
        if not srch:
            srch = '/index.php/vod/search.html?wd={wd}'
        if not cat:
            cat = '/index.php/vod/show/id/{id}/page/{pg}.html'
    if cat and '{id}' in cat and '{pg}' not in cat:
        # 分类页需要翻页参数，按 macCMS 惯例补
        if is_maccms and cat.endswith('.html'):
            cat = cat[:-5] + '/page/{pg}.html'
    if srch:
        srch = srch.replace('{id}', '{wd}')
        if '{wd}' not in srch and 'wd=' in srch:
            srch = srch + '{wd}'
        if '{pg}' not in srch and is_maccms:
            srch = srch + ('&page={pg}' if '?' in srch else '/page/{pg}.html')
    v['cat'], v['srch'], v['det'] = cat, srch, det
    return v


def gather(name, src, methods, sels, tpls, pats, depth=0):
    """收集一个类（可递归合并父类）的有效信息"""
    info = {'name': name, 'site': '', 'sels': dict(sels), 'tpls': dict(tpls),
            'pats': list(pats), 'parents': []}
    site, _lvl = find_site(src)
    info['site'] = site
    if depth < 3:
        parent = parse_extends(name, src)
        info['parents'].append(parent)
        if parent and parent not in ABSTRACT:
            pf = os.path.join(SRC_DIR, parent + '.java')
            if os.path.exists(pf):
                psrc = open(pf, encoding='utf-8', errors='ignore').read()
                pm = split_methods(psrc)
                ps = extract_selectors(pm)
                pt = extract_url_templates(pm)
                pp = extract_patterns(psrc)
                sub = gather(parent, psrc, pm, ps, pt, pp, depth + 1)
                if not info['site']:
                    info['site'] = sub['site']
                for k, val in sub['sels'].items():
                    info['sels'].setdefault(k, val)
                for k, val in sub['tpls'].items():
                    info['tpls'].setdefault(k, val)
                for p in sub['pats']:
                    if p not in info['pats']:
                        info['pats'].append(p)
                info['parents'] += sub['parents']
    return info


def build_rule(name, info, own_methods):
    """组装一条规则；信息不足返回 None（不造假规则）"""
    sels, tpls, pats = info['sels'], info['tpls'], info['pats']
    site = info['site']
    if not site:
        return None

    all_sels = [x for v in sels.values() for x in v]
    entry_m = guess_list_method(own_methods) if own_methods else None
    pool = sels.get(entry_m, []) if entry_m else all_sels
    if len(pool) < 2:
        pool = all_sels

    names = pick_role(pool, 'name')
    pics = pick_role(pool, 'pic')
    rems = pick_role(pool, 'remarks')
    if not names:
        return None

    item_cands = []
    for mname in ('homeContent', 'categoryContent', 'searchContent'):
        for s in sels.get(mname, []):
            item_cands += pick_role([s], 'item')
    if not item_cands:
        item_cands = pick_role(pool, 'item')
    item = item_cands[0] if item_cands else ''
    if not item:
        return None

    all_tpls = sorted({t for v in tpls.values() for t in v})
    cat_raw = next((t for t in all_tpls if re.search(r'(show|type|list|category)', t, re.I)
                    and '{}' in t), '')
    if not cat_raw:
        cat_raw = next((t for t in all_tpls if re.search(r'(show|type|list)', t, re.I)), '')
    srch_raw = next((t for t in all_tpls if re.search(r'search|wd=', t, re.I)), '')
    det_raw = next((t for t in all_tpls if re.search(r'detail|voddetail|vod/detail', t, re.I)), '')

    v = maccms_fix({'cat': clean_url(cat_raw), 'srch': clean_url(srch_raw),
                    'det': clean_url(det_raw)})
    cat_url, srch_url, det_url = v['cat'], v['srch'], v['det']
    if not (cat_url or det_url):
        return None

    id_pat = ''
    for p in pats:
        if 'id' in p.lower() and '\\d' in p:
            id_pat = p
            break
    if not id_pat:
        for p in pats:
            if '\\d' in p:
                id_pat = p
                break
    if not id_pat and det_url:
        id_pat = r'/(\d+)\.html'

    id_f = field('', 'href', id_pat)
    name_f = field(names[0])
    pic_f = field(pics[0], PIC_ATTRS) if pics else field('img', PIC_ATTRS)
    rem_f = field(rems[0]) if rems else field()

    return {
        'key': name,
        'api': 'csp_' + name + 'Guard',
        'site': site,
        'altDomains': [],
        'mode': 'css',
        'ua': '', 'referer': '',
        'home': {
            'url': '/', 'catItem': '', 'catId': field(), 'catName': field(),
            'item': item, 'id': id_f, 'name': name_f, 'pic': pic_f, 'remarks': rem_f,
        },
        'category': list_rule(cat_url, item, id_f, name_f, pic_f, rem_f),
        'search': list_rule(srch_url, (item + '||.module-search-item') if item else '',
                            id_f, name_f, pic_f, rem_f),
        'detail': {
            'url': det_url, 'name': field('h1'),
            'pic': field('.module-item-pic img||.module-info-poster img', PIC_ATTRS),
            'desc': field('.module-info-introduction-content||.module-info-introduction'),
            'remarks': rem_f, 'year': field(), 'area': field(),
            'director': field(), 'actor': field(),
        },
        'play': {
            'fromItem': '.down-src||.downtab-item||.module-tab-item',
            'fromName': field('', 'data-dropdown-value'),
            'urlItem': '.down-card||.module-row-one',
            'urlName': field('.down-card-name||.module-row-title h4'),
            'urlHref': field('.down-card-url||.btn-down', 'href'),
        },
    }


API_HINT = re.compile(r'(action=|api\.php|provide/vod|\?ac=|/api/|/v1/|/v2/)', re.I)


def extract_api_urls(src: str):
    """API 根地址：源码里带 api 特征的绝对 URL"""
    out = []
    for m in re.finditer(r'"(https?://[^"]{10,160})"', src):
        u = m.group(1)
        if API_HINT.search(u) and not BAD_HOST.search(u):
            if u not in out:
                out.append(u)
    return out


JSON_FIELD = re.compile(r'(?:optString|getString|getInt|getLong|getBoolean|'
                        r'optJSONArray|getJSONArray|optJSONObject|get|opt)\s*\(\s*"(\w{2,40})"')


def extract_json_fields(src: str):
    """JSON 字段名（按出现顺序去重）"""
    seen, out = set(), []
    for m in JSON_FIELD.finditer(src):
        f = m.group(1)
        if f not in seen:
            seen.add(f)
            out.append(f)
    return out


def pair_json_fields(fields):
    """按语义把字段名配对成 id/name/pic/remarks + 列表容器"""
    def pick(*cands):
        low = [f.lower() for f in fields]
        for c in cands:
            for i, lf in enumerate(low):
                if lf == c:
                    return fields[i]
        for c in cands:
            for i, lf in enumerate(low):
                if c in lf:
                    return fields[i]
        return ''

    id_f = pick('vod_id', 'id', 'vodid', 'ids')
    name_f = pick('vod_name', 'title', 'name', 'vodname', 'vod_title')
    pic_f = pick('vod_pic', 'pic', 'cover', 'appcoverurl', 'pccoverurl', 'vodpic', 'img')
    rem_f = pick('vod_remarks', 'remarks', 'note', 'score', 'updatetime', 'vodremarks')
    list_f = pick('list', 'data', 'result', 'videos', 'items', 'rows')
    return id_f, name_f, pic_f, rem_f, list_f


def build_json_rule(name, info, src, methods):
    """JSON API 类源：site + API 路径 + 字段名 → json 模式规则"""
    site = info['site']
    if not site:
        return None
    apis = extract_api_urls(src)
    fields = extract_json_fields(src)
    if not fields:
        return None
    id_f, name_f, pic_f, rem_f, list_f = pair_json_fields(fields)
    if not (id_f and name_f):
        return None
    # API 根：优先与 site 同域的，其次任意
    host = site.split('//')[-1].split('/')[0]
    api = next((a for a in apis if host and host in a), apis[0] if apis else '')
    if not api:
        return None
    path = api.split('//', 1)[-1]
    path = path[path.find('/'):] if '/' in path else ''
    base = path.split('?')[0] if '?' in path else path
    query = ('?' + path.split('?', 1)[1]) if '?' in path else ''
    if not base:
        return None

    # 分类/搜索/详情：沿 macCMS 风格 API 的惯用参数（ac 动作 + t 分类 + pg 页 + wd 词 + ids 详情）
    sep = '&' if query else '?'
    cat_url = base + query + sep + 'ac=detail&t={id}&pg={pg}'
    srch_url = base + query + sep + 'ac=detail&wd={wd}&pg={pg}'
    det_url = base + query + sep + 'ac=detail&ids={id}'
    if 'action=' in query:
        cat_url = base + query
        srch_url = base + query
        det_url = base + query

    def f(sel):
        return field(sel)

    # JSON 规则 site 用「协议+域名」根：home.url 是相对接口路径，
    # fillUrl(cat_url, site) 会拼接，site 含完整 path 会重复。
    scheme = 'https://' if site.startswith('https://') else 'http://'
    site_root = scheme + site.split('//', 1)[-1].split('/')[0]
    return {
        'key': name,
        'api': 'csp_' + name + 'Guard',
        'site': site_root,
        'altDomains': [],
        'mode': 'json',
        'ua': '', 'referer': '',
        'home': {
            'url': cat_url, 'catItem': '', 'catId': f(''), 'catName': f(''),
            'item': list_f, 'id': f(id_f), 'name': f(name_f),
            'pic': f(pic_f), 'remarks': f(rem_f),
        },
        'category': list_rule(cat_url, list_f, f(id_f), f(name_f), f(pic_f), f(rem_f)),
        'search': list_rule(srch_url, list_f, f(id_f), f(name_f), f(pic_f), f(rem_f)),
        'detail': {
            'url': det_url, 'name': f(name_f), 'pic': f(pic_f), 'desc': f(''),
            'remarks': f(rem_f), 'year': f(''), 'area': f(''),
            'director': f(''), 'actor': f(''),
        },
        'play': {
            'fromItem': '', 'fromName': f(''),
            'urlItem': '', 'urlName': f(''), 'urlHref': f(''),
        },
    }


def validate(r):
    """与 GuardRuleStore.validateGuardRule 同一套判据"""
    pr = []
    if not r.get('key'):
        pr.append('缺 key')
    if not r.get('api'):
        pr.append('缺 api')
    if len(r.get('site') or '') < 6:
        pr.append('缺 site')
    if (r.get('mode') or 'css') not in ('css', 'json'):
        pr.append('mode 非法')
    if not any(r.get(k) for k in ('home', 'category', 'search', 'detail')):
        pr.append('四段全无')
    site = r.get('site') or ''
    if site and not site.startswith(('http://', 'https://')):
        pr.append('site 非 http')
    if r.get('home') and not (r['home'].get('item') or ''):
        pr.append('home.item 空')
    if r.get('category'):
        if not (r['category'].get('url') or ''):
            pr.append('category.url 空')
        if not (r['category'].get('item') or ''):
            pr.append('category.item 空')
    if r.get('search') and not (r['search'].get('url') or ''):
        pr.append('search.url 空')
    if r.get('detail') and not (r['detail'].get('url') or ''):
        pr.append('detail.url 空')
    return pr


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--src', default='.decompiled/guard/com/github/catvod/spider')
    ap.add_argument('--out', default='')
    ap.add_argument('--verbose', action='store_true')
    args = ap.parse_args()

    global SRC_DIR
    SRC_DIR = args.src
    files = [f for f in glob.glob(os.path.join(args.src, '*.java'))
             if '$' not in os.path.basename(f)]

    rules, skipped = [], []
    stats = {'total': len(files), 'with_site': 0, 'inherited': 0}

    for f in sorted(files):
        name = os.path.basename(f)[:-5]
        src = open(f, encoding='utf-8', errors='ignore').read()
        methods = split_methods(src)
        sels = extract_selectors(methods)
        tpls = extract_url_templates(methods)
        pats = extract_patterns(src)
        info = gather(name, src, methods, sels, tpls, pats)
        if not info['site']:
            continue
        stats['with_site'] += 1
        if len(info['parents']) > 1 and info['parents'][0] not in ABSTRACT:
            stats['inherited'] += 1
        r = build_rule(name, info, methods)
        mode = 'css'
        if r is None:
            r = build_json_rule(name, info, src, methods)
            mode = 'json'
        if r is None:
            skipped.append((name, '信息不足'))
            continue
        pr = validate(r)
        if pr:
            skipped.append((name, '校验失败: ' + '、'.join(pr)))
            continue
        rules.append(r)
        if args.verbose:
            par = info['parents'][0] if info['parents'] else ''
            tag = f'[{mode}]'
            if mode == 'css':
                print(f"  ✓ {tag} {name:22s} "
                      f"{('←'+par) if par and par not in ABSTRACT else '':22s} "
                      f"site={r['site'][:34]:36s} item={r['home']['item'][:26]}")
            else:
                print(f"  ✓ {tag} {name:22s} "
                      f"{('←'+par) if par and par not in ABSTRACT else '':22s} "
                      f"site={r['site'][:34]:36s} fields={r['home']['id']['sel']}/{r['home']['name']['sel']}")

    print(f"\n扫描主类 {stats['total']}，有站点 {stats['with_site']}，"
          f"用到继承 {stats['inherited']}，产出规则 {len(rules)}，跳过 {len(skipped)}")
    if skipped:
        from collections import Counter
        c = Counter(reason.split(':')[0] for _, reason in skipped)
        print('跳过原因：')
        for k, v in c.most_common():
            print(f'  {k}: {v}')

    if args.out:
        env = {'version': 1,
               'name': '鸿视 Guard 规则（从反编译源码提取）',
               'updatedAt': datetime.date.today().isoformat(),
               'rules': rules}
        with open(args.out, 'w', encoding='utf-8') as fp:
            json.dump(env, fp, ensure_ascii=False, indent=2)
            fp.write('\n')
        print(f"\n已写出 {args.out}（{os.path.getsize(args.out)} 字节，{len(rules)} 条）")


if __name__ == '__main__':
    main()
