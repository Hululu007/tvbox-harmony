#!/usr/bin/env python3
"""本地复现 GuardAutoRule.inferRuleHints + isSiteSpider，统计可生成规则的 spider 数。"""
import re, collections

# --- 照抄 ArkTS 的 isSelectorLike / normalizeSite / isSiteSpider ---
def isSelectorLike(s):
    if len(s) == 0 or len(s) > 200: return False
    if s.startswith('Lcom/') or s.startswith('Ljava/'): return False
    if '(' in s and ')' in s and '.' not in s: return False
    has = s.startswith('.') or s.startswith('#') or '[href' in s or '[data-' in s or '[class' in s or '[src' in s
    if not has: return False
    if '\\d' in s or '\\s' in s or '\\w' in s: return False
    return True

def normalizeSite(s):
    if len(s) < 12 or len(s) > 200: return ''
    if not (s.startswith('http://') or s.startswith('https://')): return ''
    for m in ['\\', '[', ']', '(', ')', '{', '}', '*', '+']:
        if m in s: return ''
    low = s.lower()
    for ext in ['.jpg','.jpeg','.png','.gif','.webp','.svg','.ico','.css','.js','.m3u8','.mp4']:
        if ext in low: return ''
    for m in ['/v2/','/api/','.action','dns-query','/filemanager/','/getuserbriefinfo','www.bilibili.com','github.com']:
        if m in low: return ''
    rest = s.split('://',1)[1]
    end = len(rest)
    for i,c in enumerate(rest):
        if c in '/?#;': end = i; break
    scheme = s.split('://',1)[0]
    site = scheme + '://' + rest[:end]
    host = rest[:end].split(':')[0]
    if '.' not in host or len(host) < 5: return ''
    return site

def short_name(cls):
    s = cls.replace('L','').replace(';','')
    return s.split('/')[-1]

def is_site_spider(cls):
    if '/merge/' in cls: return False
    if '$' in cls: return False
    n = short_name(cls)
    return n not in ('Spider','BaseSpider','Init','DexNative','ProxyOrigin','SpiderDebug')

entries = []
for line in open('/tmp/allstrs2.tsv', encoding='utf-8'):
    parts = line.rstrip('\n').split('\t')
    if len(parts) < 3: continue
    cls, sup, strs = parts[0], parts[1], parts[2].split('\x01')
    entries.append((cls, sup, strs))

hints = []
for cls, sup, strs in entries:
    hosts, siteCount, tpls, sels = [], collections.Counter(), [], []
    for s in strs:
        site = normalizeSite(s)
        if site:
            if site not in hosts: hosts.append(site)
            siteCount[site] += 1
        elif '{' in s and '}' in s and '/' in s:
            if s not in tpls: tpls.append(s)
        elif '/' in s and ('vod' in s or 'index.php' in s or 'api' in s):
            if s not in tpls: tpls.append(s)
        elif isSelectorLike(s):
            if s not in sels: sels.append(s)
    hints.append(dict(cls=cls, sup=sup, hosts=hosts, tpls=tpls, sels=sels))

# 父类继承（简化版）
bycls = {h['cls']: h for h in hints}
for h in hints:
    if len(h['sels']) + len(h['tpls']) >= 4: continue
    sup = h['sup']; guard = 0
    while sup and guard < 6:
        guard += 1
        p = bycls.get(sup)
        if not p: break
        if len(p['sels']) + len(p['tpls']) == 0:
            sup = p['sup']; continue
        h['tpls'] = p['tpls'][:]; h['sels'] = p['sels'][:]; break

site_spiders = [h for h in hints if is_site_spider(h['cls'])]
with_host = [h for h in site_spiders if h['hosts']]
with_any = [h for h in site_spiders if h['hosts'] or h['tpls'] or h['sels']]
with_sel = [h for h in site_spiders if h['sels']]
with_json = [h for h in site_spiders if any('?' in t or '/api/' in t or '/x/' in t for t in h['tpls'])]

print(f'总类数: {len(entries)}')
print(f'site spider 类: {len(site_spiders)}')
print(f'  有域名(hosts): {len(with_host)}')
print(f'  有任意线索: {len(with_any)}  ← inferRuleHints 输出')
print(f'  有 CSS 选择器: {len(with_sel)}')
print(f'  有 JSON API 模板: {len(with_json)}')
print(f'\n有域名的 site spider 前 30:')
for h in with_host[:30]:
    print(f"  {short_name(h['cls']):28} hosts={h['hosts'][:2]} sels={len(h['sels'])} tpls={len(h['tpls'])}")
