#!/usr/bin/env node
/**
 * verify-direct-sources.js — Type 0/1 直连采集接口 5 层验证工具
 *
 * 借鉴 FusionTV-KitKat 的接口分层评测方法论：
 *   L1 导入：配置 URL 能拉取并解析出 sites
 *   L2 首页：每个 type 0/1 站 ?ac=detail 能出影片列表（type0 用 ?ac=videolist XML）
 *   L3 详情：取首页第一条 id，?ac=detail&ids={id} 能抽出名称/播放列表
 *   L4 起播：播放地址是可识别的媒体格式或需要解析的页面（标记，不保证真机能播）
 *   L5 长播：无法自动化，需真机验证（永远标记 NEED_DEVICE）
 *
 * 严格口径：只看 HTTP 200 不算通过，必须复现 App 的 JSON 解析链。
 * 用法：
 *   node scripts/verify-direct-sources.js <配置URL> [配置URL...]
 *   node scripts/verify-direct-sources.js --file urls.txt
 * 输出：docs/direct-sources-result.json + 控制台分层报告
 */
const fs = require('fs');
const https = require('https');
const http = require('http');
const path = require('path');

const CONCURRENCY = 5;
const TIMEOUT = 20000;
const UA = 'Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36';

function httpGet(url, timeout = TIMEOUT) {
  return new Promise((resolve) => {
    let u;
    try { u = new URL(url); } catch (_) { return resolve({ ok: false, status: 0, body: '', err: 'bad URL' }); }
    const lib = u.protocol === 'https:' ? https : http;
    const req = lib.get(u.href, { headers: { 'User-Agent': UA, 'Accept': '*/*' } }, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        res.resume();
        return httpGet(new URL(res.headers.location, u.href).href, timeout).then(resolve);
      }
      let body = '';
      res.setEncoding('utf8');
      res.on('data', (c) => { body += c; if (body.length > 4e6) req.destroy(); });
      res.on('end', () => resolve({ ok: res.statusCode === 200, status: res.statusCode, body }));
    });
    req.on('error', (e) => resolve({ ok: false, status: 0, body: '', err: e.message }));
    req.setTimeout(timeout, () => { req.destroy(); resolve({ ok: false, status: 0, body: '', err: 'timeout' }); });
  });
}

/** 复现 App 的 trimJsonObject + JSON.parse（严格，跟真机一致） */
function parseConfig(raw) {
  try {
    let s = raw.slice(raw.indexOf('{'), raw.lastIndexOf('}') + 1);
    s = s.replace(/^\s*\/\/.*$/gm, '');
    return JSON.parse(s);
  } catch (_) { return null; }
}
/** 容错版：修复字符串字面量里的真实控制字符（换行/tab），用于诊断配置质量问题 */
function parseConfigLoose(raw) {
  try {
    let s = raw.slice(raw.indexOf('{'), raw.lastIndexOf('}') + 1);
    s = s.replace(/^\s*\/\/.*$/gm, '');
    // 只把字符串内部未转义的 \n \r \t 转成转义序列
    s = s.replace(/"((?:[^"\\]|\\.)*)"/g, (m, inner) => '"' + inner.replace(/[\n\r\t]/g, (c) => c === '\n' ? '\\n' : c === '\r' ? '\\r' : '\\t') + '"');
    return { cfg: JSON.parse(s), repaired: true };
  } catch (_) { return null; }
}
/** 解析 CMS JSON（App 期望 {list:[...], total}） */
function parseCmsJson(raw) {
  try {
    return JSON.parse(raw.slice(raw.indexOf('{'), raw.lastIndexOf('}') + 1));
  } catch (_) { return null; }
}
/** cmsBase：去掉查询串（复现 App cmsBase()） */
function cmsBase(api) {
  const i = api.indexOf('?');
  return i >= 0 ? api.slice(0, i) : api;
}

async function pool(items, n, fn) {
  let idx = 0;
  const results = new Array(items.length);
  await Promise.all(Array.from({ length: Math.min(n, items.length) }, async () => {
    while (idx < items.length) {
      const i = idx++;
      try { results[i] = await fn(items[i], i); }
      catch (e) { results[i] = { error: String(e) }; }
    }
  }));
  return results;
}

/** 验证单个直连站：L2 首页 / L3 详情 / L4 起播格式 */
async function verifySite(site) {
  const r = { key: site.key, name: site.name, api: site.api, type: site.type, L2: 'FAIL', L3: 'FAIL', L4: 'NEED_DEVICE', L5: 'NEED_DEVICE', detail: {} };
  const base = cmsBase(site.api);
  const isXml = String(site.type) === '0';

  // L2 首页
  const homeUrl = isXml ? base + '?ac=videolist' : base + '?ac=detail';
  const home = await httpGet(homeUrl);
  if (!home.ok) { r.detail.L2 = `HTTP ${home.status || home.err}`; return r; }
  let firstId = '';
  if (isXml) {
    const m = /<id>(\d+)<\/id>/.exec(home.body);
    if (m) { firstId = m[1]; r.L2 = 'OK'; r.detail.L2 = `${(home.body.match(/<video>/g) || []).length} 条 XML`; }
    else r.detail.L2 = 'XML 无 <id>';
  } else {
    const d = parseCmsJson(home.body);
    const list = d && Array.isArray(d.list) ? d.list : [];
    if (list.length > 0 && list[0].vod_id) { firstId = String(list[0].vod_id); r.L2 = 'OK'; r.detail.L2 = `${list.length} 条 / total=${d.total || '?'}`; }
    else r.detail.L2 = 'JSON list 空';
  }
  if (!firstId) return r;

  // L3 详情
  const detailUrl = isXml
    ? base + '?ac=videolist&ids=' + firstId
    : base + '?ac=detail&ids=' + firstId;
  const det = await httpGet(detailUrl);
  if (!det.ok) { r.detail.L3 = `HTTP ${det.status || det.err}`; return r; }
  if (isXml) {
    const hasName = /<name>([^<]+)<\/name>/.test(det.body);
    const hasPlay = /<play_from>/.test(det.body) || /<play_url>/.test(det.body);
    if (hasName && hasPlay) { r.L3 = 'OK'; r.detail.L3 = 'XML 详情含 name+play'; }
    else r.detail.L3 = 'XML 详情缺字段';
  } else {
    const d = parseCmsJson(det.body);
    const v = d && Array.isArray(d.list) ? d.list[0] : null;
    if (v && v.vod_name) {
      const from = v.vod_play_from || '';
      const url = v.vod_play_url || '';
      r.detail.name = v.vod_name;
      r.detail.episodes = (url.match(/\$/g) || []).length || (url.match(/#/g) || []).length || 0;
      if (from && url) {
        r.L3 = 'OK';
        r.detail.L3 = `${v.vod_name} / ${from} / ${r.detail.episodes}+ 集`;
        // L4 起播：检查第一条播放地址格式
        const first = (url.split('#')[0].split('$')[1] || url.split('#')[0]).trim();
        r.detail.firstPlay = first.slice(0, 100);
        r.L4 = /\.(m3u8|mp4|mkv|avi|flv|ts)(\?|$)/i.test(first) ? 'LIKELY_OK'
          : /^https?:\/\//.test(first) ? 'NEED_PARSE' : 'NEED_DEVICE';
      } else r.detail.L3 = '详情缺 play_from/play_url';
    } else r.detail.L3 = '详情 list 空';
  }
  return r;
}

async function main() {
  const args = process.argv.slice(2);
  let urls = [];
  if (args[0] === '--file' && args[1]) {
    urls = fs.readFileSync(args[1], 'utf8').split(/\r?\n/).map((s) => s.trim()).filter((s) => s && !s.startsWith('#'));
  } else urls = args.filter((s) => s && !s.startsWith('--'));
  if (!urls.length) {
    console.error('用法: node verify-direct-sources.js <配置URL...> | --file urls.txt');
    process.exit(1);
  }

  console.log(`=== L1 导入：${urls.length} 个配置 ===`);
  const configs = await pool(urls, CONCURRENCY, async (url) => {
    const res = await httpGet(url);
    if (!res.ok) return { url, ok: false, err: `HTTP ${res.status || res.err}`, sites: [], direct: [] };
    let cfg = parseConfig(res.body);
    let qualityIssue = '';
    if (!cfg) {
      const loose = parseConfigLoose(res.body);
      if (loose) { cfg = loose.cfg; qualityIssue = '配置含未转义控制字符(真机JSON.parse会失败)'; }
    }
    if (!cfg || !Array.isArray(cfg.sites)) return { url, ok: false, err: '无 sites 数组', sites: [], direct: [], qualityIssue };
    const direct = cfg.sites.filter((s) => String(s.type) === '0' || String(s.type) === '1');
    return { url, ok: true, total: cfg.sites.length, direct, sites: direct, qualityIssue, strictOk: qualityIssue === '' };
  });
  configs.forEach((c) => console.log(`  ${c.ok ? (c.strictOk ? 'OK  ' : 'WARN') : 'FAIL'} ${String(c.total || 0).padStart(3)}站(直连${c.direct.length}) ${c.url}${c.err ? ' — ' + c.err : ''}${c.qualityIssue ? ' ⚠ ' + c.qualityIssue : ''}`));

  const allSites = [];
  for (const c of configs) for (const s of c.sites) allSites.push({ ...s, _cfg: c.url });

  console.log(`\n=== L2/L3/L4：${allSites.length} 个直连站（并发 ${CONCURRENCY}）===`);
  const results = await pool(allSites, CONCURRENCY, verifySite);
  results.forEach((r) => {
    const tag = r.L2 === 'OK' && r.L3 === 'OK' ? '✓✓' : r.L2 === 'OK' ? '✓ ' : '  ';
    console.log(`  ${tag} L2=${r.L2.padEnd(4)} L3=${r.L3.padEnd(4)} L4=${r.L4.padEnd(11)} ${String(r.name).slice(0, 14).padEnd(14)} ${r.detail.L3 || r.detail.L2 || ''}`);
  });

  const l2ok = results.filter((r) => r.L2 === 'OK').length;
  const l3ok = results.filter((r) => r.L3 === 'OK').length;
  console.log(`\n汇总: L1 ${configs.filter((c) => c.ok).length}/${configs.length} 配置 | L2 ${l2ok}/${results.length} 首页 | L3 ${l3ok}/${results.length} 详情`);
  console.log(`L4 起播格式: LIKELY_OK=${results.filter((r) => r.L4 === 'LIKELY_OK').length} NEED_PARSE=${results.filter((r) => r.L4 === 'NEED_PARSE').length}`);
  console.log('L5 长播: 全部 NEED_DEVICE（需真机验证，工具不宣称）');

  const out = {
    generatedAt: new Date().toISOString(),
    methodology: 'FusionTV-KitKat 五层验证 (L1导入/L2首页/L3详情/L4起播/L5长播)',
    configs: configs.map(({ direct, sites, ...rest }) => rest),
    sites: results,
    summary: {
      configs: configs.length, configsOk: configs.filter((c) => c.ok).length,
      directSites: results.length, l2ok, l3ok,
      l4Likely: results.filter((r) => r.L4 === 'LIKELY_OK').length,
      l4NeedParse: results.filter((r) => r.L4 === 'NEED_PARSE').length,
    },
  };
  const outPath = path.join(__dirname, '../docs/direct-sources-result.json');
  fs.writeFileSync(outPath, JSON.stringify(out, null, 2));
  console.log(`\n结果已写入 ${outPath}`);
}
main();
