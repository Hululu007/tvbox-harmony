#!/usr/bin/env python3
"""全源解析缺口诊断：基于聚合配置 + 内置 JVM 类 + Guard 规则 + 站点兜底规则。

输出：
  docs/source-gap-report.json   机器可读的缺类清单与分类统计
  docs/source-gap-report.md     人类可读的诊断报告

用法：
  python3 scripts/analyze_source_gap.py [--config D:/tmp/sync_all.json]
"""
import argparse
import base64
import collections
import json
import os
import re
import zipfile

JVM_JAR = 'entry/src/main/resources/resfile/jvm-host/lib/lmw-classes.jar'
# 注：真机 classpath 用的是 resfile 下的 12M 完整包（8147 类）；
# tools/jvm-host/lib/lmw-classes.jar 是 5.3M 旧包（4011 类），不可用于缺口统计。
GUARD_DATA = 'entry/src/main/ets/api/GuardRulesData.ets'
PUBLIC_JAR_POOL = 'entry/src/main/ets/api/PublicJarPool.ets'
OUT_JSON = 'docs/source-gap-report.json'
OUT_MD = 'docs/source-gap-report.md'


def classify_api(api: str, ext: str) -> str:
    api = (api or '').strip()
    if not api:
        return 'EMPTY_API'
    if api.startswith('park:'):
        return 'park'
    if api.startswith('hgx:'):
        return 'hgx'
    if api.startswith('py_') or re.search(r'\.py(\?|#|$)', api, re.I) \
            or re.search(r'\.py(\?|#|$)', ext or '', re.I):
        return 'python'
    if api.endswith('.js') or '.js?' in api:
        return 'js_url'
    if api.startswith('js:') or api.startswith('hiker://'):
        return 'hiker_inline'
    if api.startswith('http://') or api.startswith('https://'):
        return 'cms_http'
    if api.startswith('csp_'):
        if api.upper().startswith('CSP_XBPQ'):
            return 'csp_xbpq'
        if 'guard' in api.lower():
            return 'csp_guard'
        return 'csp_java'
    return 'other'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--config', default='D:/tmp/sync_all.json')
    a = ap.parse_args()
    cfg = json.load(open(a.config, encoding='utf-8'))
    sites = cfg.get('sites') or []

    z = zipfile.ZipFile(JVM_JAR)
    classes = {n.replace('/', '.')[:-6] for n in z.namelist() if n.endswith('.class')}
    # 宿主自编译类（tools/jvm-host/src → resfile/jvm-host/*.class）：
    # 如 HikerRule、XBiubiu。它们与 lmw-classes.jar 同在 classpath 中。
    host_dir = os.path.dirname(os.path.dirname(JVM_JAR))
    host_classes = set()
    for root, _dirs, files in os.walk(host_dir):
        if os.path.abspath(root).startswith(os.path.abspath(host_dir + '/lib')):
            continue
        for fn in files:
            if fn.endswith('.class'):
                rel = os.path.relpath(os.path.join(root, fn), host_dir).replace('\\', '/')
                host_classes.add(rel[:-6].replace('/', '.'))
    classes |= host_classes

    s = open(GUARD_DATA, encoding='utf-8').read()
    guard_apis = set(r['api'] for r in json.loads(json.loads(
        re.search(r'GUARD_RULES_JSON: string = ("[^\n]*");', s).group(1))))

    # 公共 jar 池（单一事实源：PublicJarPool.ets 的 CLASS_JAR 键）
    pool_src = open(PUBLIC_JAR_POOL, encoding='utf-8').read()
    pool_block = pool_src.split('const CLASS_JAR', 1)[1].split('};', 1)[0]
    pool_lines = [ln for ln in pool_block.splitlines() if not ln.lstrip().startswith('//')]
    pool_classes = set(k.lower() for k in re.findall(
        r"'([A-Za-z0-9_]+)':\s*(?:[A-Z_]+|'https?://)", '\n'.join(pool_lines)))

    # 与 GuardSiteFallback.extractCleanSiteRoot 同口径（用于离线统计）
    NON_HOST = re.compile(
        r'^(?:(?:gh-proxy|api|img|pic|cdn|static|res|assets|download|dl|dns|open|oauth|auth|account|'
        r'www\.bilibili|bilibili|api\.bilibili|frodo\.douban|api\.douban|douban|www\.baidu|baidu|'
        r'www\.qq|qq\.com|weixin|servicewechat|github|raw\.github|jsdelivr|unpkg|aliyuncs|myqcloud|'
        r'bcebos|cloudfront|hdslb|xhscdn|meitudata|115\.com|pan\.quark\.cn|drive-pc\.quark\.cn|'
        r'www\.aliyundrive|www\.115|www\.123pan|www\.lanzou|www\.weiyun|www\.mgtv|www\.douyu|'
        r'www\.huya|www\.kuaishou|www\.iqiyi|www\.youku|www\.tencent|www\.netease|www\.gelonghui|'
        r'ghproxy)\.)', re.I)
    NON_TOK = re.compile(
        r'(gh-proxy|aliyuncs|myqcloud|bcebos|qcloud|jsdelivr|unpkg|cloudfront|hdslb|xhscdn|'
        r'meitudata|gelonghui|netease\.com|bilibili|douban|servicewechat|127\.0\.0\.1|localhost|'
        r'0\.0\.0\.0|192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.|/spider/|/api/|/v1/|/v2/|'
        r'dns-query|filemanager|getuserbriefinfo)', re.I)
    FILE_EXT = re.compile(
        r'\.(json|txt|js|css|xml|jpg|jpeg|png|gif|webp|svg|ico|mp4|m3u8|zip|jar|apk|exe|html?)(?:[?#/]|$)',
        re.I)

    def clean_root(u: str) -> str:
        if '?' in u or '#' in u:
            return ''
        u = u.rstrip('\\,]').rstrip('/')
        if len(u) < 12 or len(u) > 140 or NON_TOK.search(u) or FILE_EXT.search(u):
            return ''
        after = u.split('://', 1)[1]
        hp = after.split('/')[0]
        if len(hp) < 4:
            return ''
        host = hp.split(':')[0].lower()
        if NON_HOST.search(host):
            return ''
        is_ip = bool(re.match(r'^\d{1,3}(\.\d{1,3}){3}$', host))
        if is_ip and ':' not in hp:
            return ''
        if not is_ip and host.count('.') < 1:
            return ''
        path = after[len(hp):]
        if path and len([p for p in path.split('/') if p]) > 1:
            return ''
        return u

    def decode_b64_text(seg: str) -> str:
        s = seg.strip()
        if len(s) < 16 or len(s) > 1024 or not re.fullmatch(r'[A-Za-z0-9+/=_-]+', s):
            return ''
        try:
            std = s.replace('-', '+').replace('_', '/')
            raw = base64.b64decode(std + '=' * ((-len(std)) % 4))
            if len(raw) < 8 or len(raw) > 4096:
                return ''
            return raw.decode('utf-8', 'replace')
        except Exception:
            return ''

    def encoded_candidates(text: str) -> list:
        out = []
        # gh-proxy.com/https://<真实站点>
        for m in re.finditer(r'gh-proxy(?:\.com)?/(https?://[^\s\'"<>,\]|]+)', text, re.I):
            out.append(m.group(1).split('$$$')[0])
        # dict 里 base64 编码的 site/siteUrl 字段
        for m in re.finditer(r'[\'"](?:site_urls|siteUrl|site)[\'"]\s*:\s*[\'"]([A-Za-z0-9+/=_-]{16,})[\'"]', text):
            dec = decode_b64_text(m.group(1))
            out += re.findall(r'https?://[^\s\'"<>,\]|]+', dec, re.I)
        # 裸 ext：1~2 个标记字符 + base64(URL)
        trimmed = text.strip()
        if 20 <= len(trimmed) <= 600 and re.fullmatch(r'[A-Za-z0-9+/=_-]+', trimmed):
            for skip in range(3):
                dec = decode_b64_text(trimmed[skip:])
                found = re.findall(r'https?://[^\s\'"<>,\]|]+', dec, re.I)
                if found:
                    out += found
                    break
        return out

    def site_root(ext: str) -> str:
        if not ext:
            return ''
        text = ext.split('$$$')[0]
        cands = []
        for m in re.finditer(r'[\'"](?:site_urls|siteUrl|site)[\'"]\s*:\s*(\[[^\]]*\]|[\'"][^\'"]+[\'"])', text):
            cands += re.findall(r'https?://[^\s\'"<>,\]|]+', m.group(1), re.I)
        cands += re.findall(r'https?://[^\s\'"<>,\]|]+', text, re.I)
        cands += encoded_candidates(text)
        for u in cands:
            v = clean_root(u)
            if v:
                return v
        return ''

    engines = collections.Counter()
    csp_stats = collections.Counter()
    missing_classes = collections.Counter()
    fallback_hits = []
    missing_examples = {}

    for x in sites:
        api = str(x.get('api') or '')
        ext = str(x.get('ext') or '')
        eng = classify_api(api, ext)
        engines[eng] += 1
        if eng != 'csp_java':
            continue
        cls = api[4:].split(';')[0]
        fq = 'com.github.catvod.spider.' + cls
        if fq in classes:
            csp_stats['jvm_builtin'] += 1
            continue
        if api in guard_apis:
            csp_stats['guard_builtin_rule'] += 1
            continue
        if cls.lower() in pool_classes:
            csp_stats['public_jar_pool'] += 1
            continue
        root = site_root(ext)
        if root:
            csp_stats['site_fallback'] += 1
            fallback_hits.append({'name': x.get('name', ''), 'api': api, 'site': root})
            continue
        csp_stats['hard_missing'] += 1
        if str(x.get('jar') or '').strip():
            csp_stats['hard_missing_with_jar'] += 1
        missing_classes[cls] += 1
        missing_examples.setdefault(cls, {
            'api': api, 'name': x.get('name', ''), 'jar': str(x.get('jar') or '')[:120],
            'ext': ext[:160],
        })

    report = {
        'config': a.config,
        'total_sites': len(sites),
        'engine_counts': dict(engines),
        'csp_java_counts': dict(csp_stats),
        'missing_class_count': len(missing_classes),
        'top_missing_classes': missing_classes.most_common(60),
        'fallback_hits': fallback_hits,
        'missing_examples': missing_examples,
    }
    os.makedirs('docs', exist_ok=True)
    with open(OUT_JSON, 'w', encoding='utf-8') as fp:
        json.dump(report, fp, ensure_ascii=False, indent=2)
        fp.write('\n')

    lines = [
        '# 全源解析缺口诊断（2026-12-29）',
        '',
        '数据来源：`%s`（%d 站）+ `%s` + `%s`。'
        % (a.config, len(sites), JVM_JAR, GUARD_DATA),
        '',
        '## 1. 引擎分布',
        '',
        '| 引擎 | 站点数 |',
        '|---|---:|',
    ]
    for k, v in engines.most_common():
        lines.append('| %s | %d |' % (k, v))
    lines += [
        '',
        '## 2. csp_Java 类覆盖',
        '',
        '| 覆盖方式 | 站点数 |',
        '|---|---:|',
        '| 内置 JVM 类（lmw-classes.jar + 宿主自编译类） | %d |' % csp_stats['jvm_builtin'],
        '| 内置 Guard 规则兜底（含本轮合并 P2） | %d |' % csp_stats['guard_builtin_rule'],
        '| 公共共享 jar 池（缺类时按类名下载 dex2jar） | %d |' % csp_stats['public_jar_pool'],
        '| 站点根 URL 通用 MacCMS 兜底 | %d |' % csp_stats['site_fallback'],
        '| 仍缺内置类（无内置类/规则/明确站点根） | %d |' % csp_stats['hard_missing'],
        '',
        '其中 **%d 站自带 `jar`**，由 `JvmSpider` 下载 + dex2jar 转换后按 TVBox 原生方式执行；'
        '其余 **%d 站**既无内置类、也无站点 jar，属于真正无法运行的缺类。'
        % (csp_stats['hard_missing_with_jar'],
           csp_stats['hard_missing'] - csp_stats['hard_missing_with_jar']),
        '',
        '缺类总数 **%d 个不同类名**。'
        % len(missing_classes),
        '',
        '### 高频缺类 Top 20',
        '',
        '| 类名 | 站点数 | 示例 |',
        '|---|---:|---|',
    ]
    for cls, cnt in missing_classes.most_common(20):
        ex = missing_examples[cls]
        lines.append('| `%s` | %d | %s |' % (cls, cnt, ex['name'][:30].replace('|', '｜')))
    lines += [
        '',
        '## 3. 已后置的低收益高难度项',
        '',
        '- **Park 协议（`park:`）**：meow-sources-hub 85 个脚本均为成人/小众站，'
        '以 `Park.register({...})` 注册插件并携带自定义 async 方法，依赖 `Park.html.parse` / '
        'DOM `querySelector` / `this.http.get` / `Park.createDomainResolver` / `Park.error` 等完整运行时；'
        '当前 `ApiConfig` 只保存 `parkSources` 而 `isSupportedSource` 返回 `PARK_UNSUPPORTED`，'
        'QuickJS 侧已有 `JS_ExecutePendingJob` 驱动 Promise 与同步 `__napiHttpFull`，'
        '但缺少 Park 运行时与 DOM 解析层，改造成本高、收益低。',
        '- **HGX inline quickjs（`hgx:`）**：实际生态仅 18no 子仓 1 个成人站清单，'
        '主聚合配置 1814 站中为 0；`ApiConfig` 已读取 `hgxSources`，inline 代码为纯同步 JS，'
        '仅依赖 `host.fetch` / `host.storage` / `module.exports`，技术上单点可补。',
        '',
        '## 4. 诊断与后续',
        '',
        '1. 新增的 `GuardSiteFallback` 只在 JVM 明确报 `ClassNotFoundException` 时启用，'
        '且 `ext` 必须是干净的公开站点根，避免误伤网盘/API/代理类源。',
        '2. 自带 jar 的 `csp_*` 源由 `JvmSpider` 下载 + dex2jar 转换执行；'
        '站点根 URL 兜底仅在 JVM 明确缺类后接管，不会抢走正常 JVM 执行链。',
        '3. 完整缺类明细见 `docs/source-gap-report.json`，可按类名评估是否补入内置类库。',
        '4. 本轮在 `tools/jvm-host/src/com/github/catvod/spider/XBiubiu.java` 补齐头号高频缺类'
        ' `XBiubiu`（14 站，明文 JSONC 规则 URL），覆盖率 557 → 571 站、硬缺类 311 → 297 站；'
        '同时修正了统计口径：此前误用 4011 类的旧 `tools/jvm-host/lib/lmw-classes.jar`，'
        '实际运行 classpath 为 8147 类的 `resfile/jvm-host/lib/lmw-classes.jar`（`XYQHiker`/'
        '`XPath`/`XPathFilter` 等早已内置）。',
        '5. `PublicJarPool.ets` 从 13 个公开共享 dex jar（含 PNG 伪装的 Amns jar）的 '
        '`class_defs` 实测提取 72 个缺类名（大小写不敏感），覆盖 121 站；'
        '同时打通 `JvmSpider.fallback()` → `findGuardRule()`，让内置/外部 Guard 规则先于'
        '站点根通用 MacCMS 模板接管缺类源，且站点根提取已支持 base64 `site` 字段、'
        '裸 base64 URL 与 gh-proxy 解包。',
        '6. 剩余高频缺类以加密 `ext`（`App88`/`NiuLai`/`AppV7Amns` 等 base64 或 '
        '`publicKey` 字典）和依赖本地 token 文件/失效外部 jar 的 App 类为主，难度高、收益分散。',
        '',
    ]
    with open(OUT_MD, 'w', encoding='utf-8') as fp:
        fp.write('\n'.join(lines))
    print('总站点 %d；引擎 %s' % (len(sites), dict(engines)))
    print('csp_Java %s；缺类 %d 个' % (dict(csp_stats), len(missing_classes)))
    print('写出 %s 与 %s' % (OUT_JSON, OUT_MD))


if __name__ == '__main__':
    main()
