#!/usr/bin/env node
/**
 * verify-guard-layers.js — Guard 内置规则 5 层验证（自包含，不依赖 /tmp 临时路径）
 *
 * 借鉴 FusionTV-KitKat 分层口径：
 *   L1 规则匹配：api/key 能对上订阅源
 *   L2 首页：home 能抽到影片列表（真机同款 HtmlDom+GuardRule 解析器）
 *   L3 详情：detail.url 能抽到标题/图片/简介/播放列表
 *   L4 起播：播放地址格式（LIKELY_OK / NEED_PARSE）
 *   L5 长播：NEED_DEVICE（工具不宣称真机能播）
 *
 * 用项目自己的 ArkTS 解析器（HtmlDom.ets + GuardRule.ets）tsc 转译后运行，
 * 不用 cheerio（连续两次假阳性）。转译产物写到系统临时目录，不污染项目。
 *
 * 用法: node scripts/guard_tests/verify-layers.js [--only KEY] [--skip-network]
 */
const fs = require('fs');
const os = require('os');
const path = require('path');
const cp = require('child_process');
const https = require('https');
const http = require('http');

const ROOT = path.join(__dirname, '../..');
const ETS = path.join(ROOT, 'entry/src/main/ets/api');
const TSC = '/home/admin/.hermes/hermes-agent/node_modules/.bin/tsc';
const UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/140 Safari/537.36';
const TIMEOUT = 20000;

/** 转译真机同款解析器到临时目录 */
function prepareParser() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'guard-layers-'));
  const sources = {
    'HtmlDom.ts': path.join(ROOT, 'entry/src/main/ets/utils/HtmlDom.ets'),
    'GuardRule.ts': path.join(ETS, 'GuardRule.ets'),
  };
  for (const dst of Object.keys(sources)) {
    let src = fs.readFileSync(sources[dst], 'utf8');
    src = src.replace(/from ['"][^'"]*HtmlDom['"]/g, "from './HtmlDom'");
    fs.writeFileSync(path.join(tmp, dst), src);
  }
  cp.execFileSync(TSC, ['HtmlDom.ts', 'GuardRule.ts', '--module', 'commonjs', '--target', 'es2020',
    '--outDir', 'out', '--skipLibCheck', '--noEmitOnError', 'false'], { cwd: tmp, stdio: 'pipe' });
  return {
    HtmlDom: require(path.join(tmp, 'out/HtmlDom.js')),
    GuardRule: require(path.join(tmp, 'out/GuardRule.js')),
  };
}

function loadRules() {
  const src = fs.readFileSync(path.join(ETS, 'GuardRulesData.ets'), 'utf8');
  const m = /GUARD_RULES_JSON: string = "((?:[^"\\]|\\.)*)"/.exec(src);
  if (!m) throw new Error('GUARD_RULES_JSON 未找到');
  return JSON.parse(JSON.parse('"' + m[1] + '"'));
}

function httpGet(url) {
  return new Promise((resolve) => {
    let u;
    try { u = new URL(url); } catch (_) { return resolve({ ok: false, status: 0, body: '' }); }
    const lib = u.protocol === 'https:' ? https : http;
    const req = lib.get(u.href, { headers: { 'User-Agent': UA, 'Accept': 'text/html,application/json,*/*' } }, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        res.resume();
        return httpGet(new URL(res.headers.location, u.href).href).then(resolve);
      }
      let body = '';
      res.setEncoding('utf8');
      res.on('data', (c) => { body += c; if (body.length > 3e6) req.destroy(); });
      res.on('end', () => resolve({ ok: res.statusCode === 200, status: res.statusCode, body }));
    });
    req.on('error', () => resolve({ ok: false, status: 0, body: '' }));
    req.setTimeout(TIMEOUT, () => { req.destroy(); resolve({ ok: false, status: 0, body: '' }); });
  });
}

function fillUrl(tpl, base, id, pg, wd) {
  if (!tpl) return '';
  let u = tpl.replace(/\{id\}/g, String(id)).replace(/\{pg\}/g, String(pg || 1)).replace(/\{wd\}/g, encodeURIComponent(wd || ''));
  if (u.startsWith('http')) return u;
  if (u.startsWith('//')) return 'https:' + u;
  return base.replace(/\/+$/, '') + (u.startsWith('/') ? u : '/' + u);
}

async function verifyRule(rule, P, skipNetwork) {
  const r = { key: rule.key, api: rule.api, mode: rule.mode || 'css', site: rule.site,
    L1: 'NO_SOURCE', L2: 'SKIP', L3: 'SKIP', L4: 'SKIP', L5: 'NEED_DEVICE', detail: {} };
  if (skipNetwork) return r;
  const base = rule.site;
  const F = (f) => f ? { sel: f.sel || '', attr: f.attr || '', pattern: f.pattern || '', group: f.group || 1, replace: '', prefix: '' }
    : { sel: '', attr: '', pattern: '', group: 1, replace: '', prefix: '' };
  const H = P.HtmlDom, G = P.GuardRule;
  let vids = [];
  if (r.mode === 'json') {
    const res = await httpGet(fillUrl(rule.home.url, base, '', 1, ''));
    if (!res.ok) { r.L2 = 'HTTP_' + res.status; return r; }
    try {
      const data = JSON.parse(res.body.slice(res.body.indexOf('{'), res.body.lastIndexOf('}') + 1));
      const list = data[rule.home.item] || data.list || [];
      vids = list.slice(0, 3).map((x) => String(x[rule.home.id.sel] || ''));
    } catch (_) { r.L2 = 'JSON_PARSE_ERR'; return r; }
  } else {
    const res = await httpGet(fillUrl(rule.home.url, base, '', 1, ''));
    if (!res.ok) { r.L2 = 'HTTP_' + res.status; return r; }
    try {
      vids = G.parseCssList(res.body, rule.home.item, F(rule.home.id), F(rule.home.name), F(rule.home.pic), F(rule.home.remarks)).map((v) => v.id);
    } catch (_) { r.L2 = 'PARSE_ERR'; return r; }
  }
  vids = vids.filter((v) => v && v.length > 0);
  r.L2 = vids.length > 0 ? ('OK(' + vids.length + ')') : 'EMPTY';
  if (vids.length === 0) return r;

  // L3 详情
  const detailUrl = fillUrl(rule.detail.url, base, vids[0], 1, '');
  if (!detailUrl) { r.L3 = 'NO_URL'; return r; }
  const dres = await httpGet(detailUrl);
  if (!dres.ok) { r.L3 = 'HTTP_' + dres.status; return r; }
  try {
    if (r.mode === 'json') {
      const data = JSON.parse(dres.body.slice(dres.body.indexOf('{'), dres.body.lastIndexOf('}') + 1));
      r.detail.name = String(data[rule.detail.name.sel] || '');
      r.detail.pic = String(data[rule.detail.pic.sel] || '');
    } else {
      const root = H.parseHtml(dres.body);
      r.detail.name = G.pickField(root, F(rule.detail.name));
      r.detail.pic = G.pickField(root, F(rule.detail.pic));
      r.detail.desc = G.pickField(root, F(rule.detail.desc));
      const play = G.parsePlayList(dres.body, rule.play, base);
      r.detail.playFrom = play[0] || '';
      r.detail.episodes = (play[1] || '').split('#').filter((x) => x.length > 0).length;
    }
    r.L3 = r.detail.name.length > 0 ? 'OK' : 'NO_NAME';
  } catch (_) { r.L3 = 'DETAIL_PARSE_ERR'; return r; }

  // L4 起播格式
  if (r.detail.episodes > 0) {
    const first = (G.parsePlayList(dres.body, rule.play, base)[1] || '').split('#')[0];
    const href = first.slice(first.indexOf('$') + 1);
    r.L4 = /\.(m3u8|mp4|mkv|flv|ts)(\?|$)/i.test(href) ? 'LIKELY_OK' : 'NEED_PARSE';
  } else if (r.mode === 'json') {
    r.L4 = 'NEED_PARSE';
  } else {
    r.L4 = 'NO_EPISODES';
  }
  return r;
}

async function main() {
  const args = process.argv.slice(2);
  const only = args.includes('--only') ? args[args.indexOf('--only') + 1] : '';
  const skipNetwork = args.includes('--skip-network');
  const P = prepareParser();
  const rules = loadRules().filter((r) => !only || r.key === only);
  console.log(`=== Guard 规则 5 层验证：${rules.length} 条（解析器=项目 ArkTS 同款）===\n`);

  const results = [];
  for (const rule of rules) {
    const r = await verifyRule(rule, P, skipNetwork);
    r.L1 = 'BUILTIN'; // 内置规则天然匹配（订阅匹配由 verify-direct-sources 覆盖）
    results.push(r);
    console.log(`  ${r.key.padEnd(20)} L1=${r.L1.padEnd(8)} L2=${String(r.L2).padEnd(9)} L3=${String(r.L3).padEnd(9)} L4=${String(r.L4).padEnd(11)} L5=${r.L5}${r.detail.name ? ' | ' + r.detail.name.slice(0, 16) : ''}${r.detail.episodes ? ' 集=' + r.detail.episodes : ''}`);
  }
  const cnt = (key, prefix) => results.filter((r) => String(r[key]).startsWith(prefix)).length;
  console.log(`\n汇总: L2首页OK=${cnt('L2', 'OK')}/${results.length}  L3详情OK=${cnt('L3', 'OK')}/${results.length}  L4很可能可播=${cnt('L4', 'LIKELY_OK')}  需解析=${cnt('L4', 'NEED_PARSE')}`);
  console.log('L5 长播: 全部 NEED_DEVICE（需真机验证，工具不宣称）');

  const out = { generatedAt: new Date().toISOString(),
    methodology: 'FusionTV-KitKat 5层 (L1匹配/L2首页/L3详情/L4起播/L5长播) + 项目ArkTS解析器',
    results, summary: { rules: results.length, l2ok: cnt('L2', 'OK'), l3ok: cnt('L3', 'OK'),
      l4Likely: cnt('L4', 'LIKELY_OK'), l4NeedParse: cnt('L4', 'NEED_PARSE') } };
  const outPath = path.join(ROOT, 'docs/guard-layers-result.json');
  fs.writeFileSync(outPath, JSON.stringify(out, null, 2));
  console.log(`\n结果写入 ${outPath}`);
}
main();
