#!/usr/bin/env python3
"""生成 entry/src/main/ets/api/GuardRulesData.ets

规则来源两条：
  1) RULES 里的手工校验规则（已用真实站点 HTML 验证过选择器）
  2) 可从反编译产物推断的规则（selectors 命中 .module-item 系 + 有站点域名）

站点会换：每条规则都带 altDomains，运行时依次探测。
"""
import json, os, sys

OUT = 'entry/src/main/ets/api/GuardRulesData.ets'


def f(sel='', attr='', pattern='', group=1):
    return {'sel': sel, 'attr': attr, 'pattern': pattern, 'group': group,
            'replace': '', 'prefix': ''}


def list_rule(url, item, id_f, name_f, pic_f, rem_f):
    return {'url': url, 'item': item, 'id': id_f, 'name': name_f, 'pic': pic_f, 'remarks': rem_f}


def rule(key, api, site, alt, home_url, cat_item, cat_id, cat_name,
         item, id_f, name_f, pic_f, rem_f, cat_url, search_url, detail_url,
         d_name, d_pic, d_desc, d_remarks=f(), d_year=f(), d_area=f(), d_director=f(), d_actor=f(),
         play_from_item='', play_url_item='',
         play_name_sel='', play_href_sel='', play_from_attr='', mode='css'):
    return {
        'key': key, 'api': api, 'site': site, 'altDomains': alt, 'mode': mode,
        'ua': '', 'referer': '',
        'home': {
            'url': home_url, 'catItem': cat_item, 'catId': cat_id, 'catName': cat_name,
            'item': item, 'id': id_f, 'name': name_f, 'pic': pic_f, 'remarks': rem_f,
        },
        'category': list_rule(cat_url, item, id_f, name_f, pic_f, rem_f),
        'search': list_rule(search_url, item + '||.module-search-item||.module-card-item',
                            id_f, name_f, pic_f, rem_f),
        'detail': {
            'url': detail_url,
            'name': d_name, 'pic': d_pic, 'desc': d_desc, 'remarks': d_remarks,
            'year': d_year, 'area': d_area, 'director': d_director, 'actor': d_actor,
        },
        'play': {
            'fromItem': play_from_item, 'fromName': f('', play_from_attr),
            'urlItem': play_url_item,
            'urlName': f(play_name_sel), 'urlHref': f(play_href_sel, 'href'),
        },
    }


PIC = 'data-original|data-src|src'

RULES = []

# ── 1. 花卷 / 珍彩（hjzhencai.top）—— 已用真实 HTML 25/25 验证 ──
RULES.append(rule(
    key='花卷', api='csp_AiNewHuaJuanGuard', site='https://www.hjzhencai.top', alt=[],
    home_url='/',
    cat_item='.navbar-item a[href*=/index.php/vod/type/id/]',
    cat_id=f('', 'href', r'/id/(\d+)', 1), cat_name=f('', 'title'),
    item='.module-poster-item',
    id_f=f('', 'href', r'/id/(\d+)', 1),
    name_f=f('.module-poster-item-title'),
    pic_f=f('.module-item-pic img', PIC),
    rem_f=f('.module-item-note'),
    cat_url='/index.php/vod/show/id/{id}/page/{pg}.html',
    search_url='/index.php/vod/search.html?wd={wd}&page={pg}',
    detail_url='/index.php/vod/detail/id/{id}.html',
    d_name=f('h1'), d_pic=f('.module-item-pic img||.module-info-poster img', PIC),
    d_desc=f('.module-info-introduction-content||.module-info-introduction'),
    d_remarks=f('.module-info-item-content'),
    play_from_item='.down-src',
    play_url_item='.down-card',
    play_name_sel='.down-card-name',
    play_href_sel='.down-card-url',
))

# ── 2. 玩偶（wogg.net）—— 已用真实 HTML 核对结构 ──
RULES.append(rule(
    key='玩偶', api='csp_AiNewWoggGuard', site='https://www.wogg.net', alt=[],
    home_url='/',
    cat_item='.module-tab-item',
    cat_id=f('', 'data-id'), cat_name=f('', 'data-name'),
    item='.module-item',
    id_f=f('.module-item-pic a', 'href', r'/(\d+)\.html', 1),
    name_f=f('.module-item-title||.module-item-titlebox .module-item-title'),
    pic_f=f('.module-item-pic img', PIC),
    rem_f=f('.module-item-text'),
    cat_url='/index.php/vodshow/{id}--------{pg}---.html',
    search_url='/index.php/vodsearch/{wd}----------{pg}---.html',
    detail_url='/voddetail/{id}.html',
    d_name=f('h1||.video-info-header h1'),
    d_pic=f('.module-item-pic img||.video-info-aux img', PIC),
    d_desc=f('.module-info-introduction-content||.video-info-content'),
    d_remarks=f('.module-item-text||.video-info-aux .module-item-text'),
    play_from_item='.downtab-item',
    play_from_attr='data-dropdown-value',
    play_url_item='.module-row-one',
    play_name_sel='.module-row-title h4',
    play_href_sel='.btn-down',
))


def load_p2_rules():
    """读取经 verify_css 联网验证的 P2 非 Guard csp_ 规则，补全 MacCMS 标准段。

    这些规则来自 docs/guard-rules-p2.json（site 由配置 ext 提取、选择器由真实 HTML
    反推并通过 verify_css 闸门）。原始文件只校验了 home/category，这里按已确认的
    MacCMS 路由补齐 search/detail/play，作为 JVM 缺类时的兜底。
    """
    try:
        d = json.load(open('docs/guard-rules-p2.json', encoding='utf-8'))
    except Exception:
        return []
    out = []
    for r in d.get('rules') or []:
        cat_url = ((r.get('category') or {}).get('url') or '')
        if '/index.php/vod' not in cat_url:
            continue
        item = (r.get('home') or {}).get('item') or ''
        if not item:
            continue
        id_f = (r.get('home') or {}).get('id') or f()
        name_f = (r.get('home') or {}).get('name') or f()
        pic_f = (r.get('home') or {}).get('pic') or f('img', PIC)
        rem_f = (r.get('home') or {}).get('remarks') or f()
        if not (r.get('search') or {}).get('url'):
            r['search'] = list_rule('/index.php/vod/search.html?wd={wd}&page={pg}',
                                    item + '||.module-search-item', id_f, name_f, pic_f, rem_f)
        det = r.get('detail') or {}
        if not det.get('url'):
            det.update({
                'url': '/index.php/vod/detail/id/{id}.html',
                'name': f('h1'),
                'pic': f('.module-item-pic img||.module-info-poster img', PIC),
                'desc': f('.module-info-introduction-content||.module-info-introduction'),
                'remarks': rem_f, 'year': f(), 'area': f(),
                'director': f(), 'actor': f(),
            })
            r['detail'] = det
        if not (r.get('play') or {}).get('fromItem'):
            r['play'] = {
                'fromItem': '.down-src||.downtab-item||.module-tab-item',
                'fromName': f('', 'data-dropdown-value'),
                'urlItem': '.down-card||.module-row-one',
                'urlName': f('.down-card-name||.module-row-title h4'),
                'urlHref': f('.down-card-url||.btn-down', 'href'),
            }
        out.append(r)
    return out


EXTRACTED = 'docs/guard-rules-extracted.json'


def load_extracted():
    """读取经真实站点验证过的提取规则（scripts/probe_from_sites.py 产出）。

    这些规则每条都通过了联网验证：列表页里条目数、链接数、封面数、片名数、
    详情链接数全部达标。手工核对过的 RULES 优先级更高（按 api 去重）。
    """
    try:
        d = json.load(open(EXTRACTED, encoding='utf-8'))
    except Exception:
        return []
    rules = d.get('rules') if isinstance(d, dict) else d
    return rules or []


def build(out_path):
    manual_apis = {r['api'] for r in RULES}
    extra = [r for r in load_extracted() if r.get('api') not in manual_apis]
    p2 = [r for r in load_p2_rules() if r.get('api') not in manual_apis
          and r.get('api') not in {x.get('api') for x in extra}]
    all_rules = list(RULES) + extra + p2
    payload = json.dumps(all_rules, ensure_ascii=False, indent=1)
    content = (
        '/**\n'
        ' * GuardRulesData —— 自动生成，勿手改（改生成器 scripts/gen_guard_rules.py）\n'
        ' *\n'
        ' * csp_*Guard 源的数据规则：站点 + URL 模板 + CSS 选择器。\n'
        ' * 站点换域名时改 site/altDomains 即可，不需要改代码。\n'
        f' * 规则条数：{len(all_rules)}（手工核对 {len(RULES)} + 提取验证 {len(extra)} + P2验证 {len(p2)}）\n'
        ' *\n'
        ' * 提取验证的规则来自 docs/guard-rules-extracted.json，由\n'
        ' * scripts/probe_from_sites.py 从反编译源码 + 真实站点生成并逐条联网验证。\n'
        ' * P2 规则来自 docs/guard-rules-p2.json（配置 ext 站点 + HTML 反推 + verify_css 验证）。\n'
        ' * 想改规则不用改这里：把外部规则文件放进 filesDir/guard_rules.json\n'
        ' * 或在设置页「导入规则文件」即可覆盖，详见 docs/guard-rule-file-format.md\n'
        ' */\n\n'
        'export const GUARD_RULES_JSON: string = '
        + json.dumps(payload, ensure_ascii=False) +
        ';\n'
    )
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, 'w', encoding='utf-8') as fp:
        fp.write(content)
    print(f'写入 {out_path}，规则 {len(all_rules)} 条'
          f'（手工 {len(RULES)} + 提取 {len(extra)} + P2 {len(p2)}），{os.path.getsize(out_path)} 字节')
    for r in all_rules:
        tag = '手工' if r in RULES else ('P2' if r in p2 else '提取')
        print(f"  [{tag}] {r['key']:20s} [{r.get('mode') or 'css':4s}] "
              f"{r['api']:32s} {r['site'][:40]}")


if __name__ == '__main__':
    build(sys.argv[1] if len(sys.argv) > 1 else OUT)
