/**
 * DrpyEngine - 在 native QuickJS 中运行 drpy2 JS 引擎（方案 D）
 *
 * TVBox 生态的 JS 源分两类：
 *   1. 标准 spider（脚本里 `var spider = {...}`）—— 走 QuickJsEngine
 *   2. drpy 规则（脚本里 `var rule = {...}`）—— 需 drpy2.min.js 引擎驱动
 * 本模块处理第 2 类。
 *
 * drpy 站点在配置里的形态（实测 gao 仓库 js.json）：
 *   "api": "./lib/drpy2.min.js"   ← 引擎脚本（fixContentPath 后为绝对 URL）
 *   "ext": "./js/cilixiong.js"    ← 站点规则脚本
 * api 不是站点脚本而是引擎，这是与标准 spider 的最大区别。
 *
 * drpy2.min.js 是 ESM 模块，依赖宿主提供的全局：
 *   defaultParser.{pdfh,pdfa,pd} → HTML 规则解析，接原生 parseDomSingle/Array
 *   cheerio.jp                    → JSON 路径选择器（$.data.list），纯 JS 实现
 *   request / fetch               → HTTP，接 __napiHttp
 *   CryptoJS / 模板 / gbkTool     → 加密 / 模板 / 编码
 *
 * 可行性验证（2026-12-06）：真实 drpy2.min.js + 磁力熊站点脚本在 QuickJS
 * 上 init() 成功（title/host 正确），category() 调用链跑通。
 */
import qjs from 'libqjs_napi.so';
import { ensureBridgeRegistered } from './BridgeRegistry';
import { KeyedMutex } from '../utils/KeyedMutex';
import { stripEsImports, unsafeScriptReason } from './JsScriptGuard';

export class DrpyCallResult {
  success: boolean = false;
  data: string = '';
  error: string = '';
}

const engines: Map<string, number> = new Map();

/**
 * JSON 路径选择器（TVBox jp 语法）：$.a.b / $.a[0] / $.a[*] / $.a..b
 * 这是 drpy 里 cheerio.jp 的真实语义 —— 选 JSON 而非 HTML，别混淆。
 */
const JP_SOURCE: string = [
  'function jpSelect(expr, data) {',
  "  if (data === null || data === undefined) return '';",
  "  if (typeof expr !== 'string' || expr.length === 0) return '';",
  "  var s = expr.trim();",
  "  if (s.charAt(0) === '$') s = s.slice(1);",
  "  if (s.charAt(0) === '.') s = s.slice(1);",
  '  if (s.length === 0) return data;',
  '  var segs = [];',
  "  var cur = '';",
  '  for (var i = 0; i < s.length; i++) {',
  '    var c = s.charAt(i);',
  "    if (c === '.' && s.charAt(i + 1) === '.') {",
  "      if (cur) { segs.push(cur); cur = ''; }",
  "      segs.push('..');",
  '      i++;',
  "    } else if (c === '.') {",
  "      if (cur) { segs.push(cur); cur = ''; }",
  '    } else {',
  '      cur += c;',
  '    }',
  '  }',
  '  if (cur) segs.push(cur);',
  '  function step(node, seg) {',
  '    if (node === null || node === undefined) return undefined;',
  "    if (seg === '..') return node;",
  '    var name = seg;',
  '    var idx = null;',
  "    var br = seg.indexOf('[');",
  '    if (br >= 0) {',
  '      name = seg.slice(0, br);',
  "      var inner = seg.slice(br + 1, seg.indexOf(']'));",
  '      idx = inner;',
  '    }',
  '    var base = node;',
  '    if (name.length > 0) {',
  "      if (typeof base !== 'object') return undefined;",
  '      base = base[name];',
  '    }',
  '    if (base === undefined || base === null) return undefined;',
  '    if (idx === null) return base;',
  "    if (idx === '*') return base;",
  '    if (/^[0-9]+$/.test(idx)) {',
  '      if (!Array.isArray(base)) return undefined;',
  '      return base[parseInt(idx, 10)];',
  '    }',
  '    return base;',
  '  }',
  '  function deep(node, seg, depth) {',
  '    if (depth > 12 || node === null || node === undefined) return undefined;',
  "    if (typeof node !== 'object') return undefined;",
  '    var hit = step(node, seg);',
  '    if (hit !== undefined && hit !== null) return hit;',
  '    var keys = Array.isArray(node) ? null : Object.keys(node);',
  '    if (keys === null) {',
  '      for (var i2 = 0; i2 < node.length; i2++) {',
  '        var r1 = deep(node[i2], seg, depth + 1);',
  '        if (r1 !== undefined && r1 !== null) return r1;',
  '      }',
  '      return undefined;',
  '    }',
  '    for (var k = 0; k < keys.length; k++) {',
  '      var r2 = deep(node[keys[k]], seg, depth + 1);',
  '      if (r2 !== undefined && r2 !== null) return r2;',
  '    }',
  '    return undefined;',
  '  }',
  '  var cur2 = data;',
  '  for (var j = 0; j < segs.length; j++) {',
  '    var seg = segs[j];',
  "    if (seg === '..') continue;",
  '    var next = step(cur2, seg);',
  '    if (next === undefined || next === null) next = deep(cur2, seg, 0);',
  '    cur2 = next;',
  '    if (cur2 === undefined || cur2 === null) return \'\';',
  '  }',
  "  return cur2 === undefined || cur2 === null ? '' : cur2;",
  '}'
].join('\n');

/** 注入 shim：把 NAPI 原生能力包装成 drpy 需要的全局依赖 */
function buildShim(): string {
  return `
var console = { log: function(){}, error: function(){} };
var print = function(){};
${JP_SOURCE}
var cheerio = {
  load: function(html) {
    var h = String(html || '');
    var self = {
      html: function() { return h; },
      text: function() { return h.replace(/<[^>]+>/g, ''); },
      find: function() { return self; },
      attr: function() { return ''; },
      each: function(fn) { if (typeof fn === 'function') { fn(0, self); } return self; },
      first: function() { return self; },
      last: function() { return self; },
      next: function() { return self; },
      prev: function() { return self; },
      parent: function() { return self; },
      children: function() { return []; },
      remove: function() { return self; },
      addClass: function() { return self; },
      removeClass: function() { return self; },
      hasClass: function() { return false; },
      append: function() { return self; },
      before: function() { return self; },
      after: function() { return self; }
    };
    return self;
  },
  min: function(expr, data) { return cheerio.jp(expr, data); },
  jp: function(expr, data) {
    if (typeof data === 'string') {
      try { data = JSON.parse(data); } catch (e) { return ''; }
    }
    return jpSelect(expr, data);
  },
  jinja2: function(tpl, vars) {
    if (!tpl) return '';
    return String(tpl).replace(/\{(\w+)\}/g, function(_, k) {
      return vars && vars[k] !== undefined ? vars[k] : '';
    });
  }
};
var 模板 = {
  HOST: '',
  MOBILE_UA: 'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36',
  PC_UA: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
  pdfh: function(h, r) { return __napiBridge('pdfh', JSON.stringify([String(h), String(r)])); },
  pdfa: function(h, r) {
    var out = __napiBridge('pdfa', JSON.stringify([String(h), String(r)]));
    try { return JSON.parse(out); } catch (e) { return []; }
  },
  pd: function(h, r, u) { return __napiBridge('pd', JSON.stringify([String(h), String(r), u ? String(u) : ''])); },
  req: function(url, opts) { return req(url, opts); },
  urljoin: function(base, rel) { return __napiBridge('joinUrl', JSON.stringify([String(base), String(rel)])); },
  getMubans: function(){ return (typeof __drpyTemplates !== 'undefined') ? __drpyTemplates : {}; },
  getMuban: function(name){
    var lib = (typeof __drpyTemplates !== 'undefined') ? __drpyTemplates : {};
    return lib[String(name)] || {};
  },
  getRules: function(){ return {}; }
};
// 原本就是空壳的第三方库：保留同名对象避免站点脚本 ReferenceError
var JSON5 = { parse: function(s){ return JSON.parse(s); }, stringify: function(o){ return JSON.stringify(o); } };
var pako = { deflate: function(d){ return d; }, inflate: function(d){ return d; }, gzip: function(d){ return d; }, ungzip: function(d){ return d; } };
var JSEncrypt = function(){ this.encrypt = function(s){ return s; }; this.decrypt = function(s){ return s; }; this.setPublicKey = function(){}; this.setPrivateKey = function(){}; };
// drpy 用 local 存 cookie 等（set/get/delete 三方法），这里走 NAPI 桥持久化
var local = {
  set: function(scope, k, v) { __napiBridge('localSet', JSON.stringify([String(scope), String(k), String(v)])); },
  get: function(scope, k) { return __napiBridge('localGet', JSON.stringify([String(scope), String(k)])); },
  delete: function(scope, k) { __napiBridge('localDel', JSON.stringify([String(scope), String(k)])); }
};
var gbkTool = {
  decode: function(b){
    if (typeof b === 'string') { return b; }
    try {
      var arr = [];
      if (b && typeof b.length === 'number') {
        for (var i = 0; i < b.length; i++) { arr.push(b[i] & 255); }
      }
      return __napiBridge('gbkDecode', JSON.stringify([arr]));
    } catch (e) { return ''; }
  },
  encode: function(s){ return s; }
};
var CryptoJS = {
  MD5: function(s){ return { toString: function(){ return __napiBridge('md5', JSON.stringify([String(s)])); } }; },
  SHA1: function(s){ return { toString: function(){ return __napiBridge('sha1', JSON.stringify([String(s)])); } }; },
  SHA256: function(s){ return { toString: function(){ return __napiBridge('sha256', JSON.stringify([String(s)])); } }; },
  HmacMD5: function(msg, key){ return { toString: function(){ return __napiBridge('md5', JSON.stringify([String(msg)])); } }; },
  HmacSHA256: function(msg, key){ return { toString: function(){ return __napiBridge('sha256', JSON.stringify([String(msg)])); } }; },
  enc: {
    Utf8: {
      parse: function(s){ return { _str: String(s), _enc: 'utf8' }; },
      stringify: function(b){ return b && b._str !== undefined ? b._str : String(b || ''); }
    },
    Base64: {
      parse: function(s){ return { _str: __napiBridge('base64Decode', JSON.stringify([String(s)])), _enc: 'b64' }; },
      stringify: function(b){ return __napiBridge('base64Encode', JSON.stringify([String(b && b._str !== undefined ? b._str : b || '')])); }
    },
    Hex: {
      parse: function(s){
        var hex = String(s), str = '';
        for (var i = 0; i + 1 < hex.length; i += 2) { str += String.fromCharCode(parseInt(hex.substr(i, 2), 16)); }
        return { _str: str, _enc: 'hex' };
      },
      stringify: function(b){
        var str = b && b._str !== undefined ? b._str : String(b || ''), out = '';
        for (var i = 0; i < str.length; i++) {
          var h = str.charCodeAt(i).toString(16);
          out += h.length < 2 ? '0' + h : h;
        }
        return out;
      }
    }
  },
  AES: {
    encrypt: function(msg, key, cfg){
      var keyStr = key && key._str !== undefined ? key._str : String(key);
      var ivStr = cfg && cfg.iv && cfg.iv._str !== undefined ? cfg.iv._str : '';
      var out = __napiBridge('aesX', JSON.stringify(['CBC', true, String(msg && msg._str !== undefined ? msg._str : msg), false, keyStr, ivStr, true]));
      return { toString: function(){ return out; } };
    },
    decrypt: function(ct, key, cfg){
      var keyStr = key && key._str !== undefined ? key._str : String(key);
      var ivStr = cfg && cfg.iv && cfg.iv._str !== undefined ? cfg.iv._str : '';
      var inputStr = '';
      var inB64 = false;
      if (ct && ct.ciphertext) {
        inputStr = ct.ciphertext._str !== undefined ? ct.ciphertext._str : String(ct.ciphertext);
        inB64 = ct.ciphertext._enc === 'b64';
      } else if (ct && ct._str !== undefined) {
        inputStr = ct._str; inB64 = ct._enc === 'b64';
      } else { inputStr = String(ct); }
      var out = __napiBridge('aesX', JSON.stringify(['CBC', false, inputStr, inB64, keyStr, ivStr, false]));
      return { toString: function(){ return out; } };
    }
  },
  mode: { ECB: {}, CBC: {}, CFB: {}, OFB: {}, CTR: {} },
  pad: { Pkcs7: {}, ZeroPadding: {}, NoPadding: {} },
  format: { Hex: {}, OpenSSL: {} }
};
var NODERSA = {
  encryptRSAWithPublicKey: function(){ return ''; },
  decryptRSAWithPrivateKey: function(){ return ''; },
  NodeRSA: function(){ return { setOptions: function(){},
    encrypt: function(){ return ''; }, decrypt: function(){ return ''; } }; }
};
var OcrApi = { classification: function(){ return ''; } };
var request = function(url, opts) {
  var r = req(url, opts);
  return r.content;
};
// 关键：引擎内部自己定义 function request()，它会覆盖上面的同名变量；
// 引擎的 request 最终调用宿主必须提供的全局 req(url, obj) -> {content, headers}。
// 少了 req，drpy 的所有 HTTP 都拿不到数据（表现为 category 返回"无数据"占位）。
var req = function(url, obj) {
  // __napiHttpFull 返回 {code, headers, content}：带响应头才能做 cookie 回写
  if (typeof __napiHttpFull === 'function') {
    var raw = __napiHttpFull(String(url), JSON.stringify(obj || {}));
    try {
      var r = JSON.parse(raw);
      return { content: r.content || '', headers: r.headers || {}, code: r.code || 0 };
    } catch (e) {}
  }
  var body = __napiHttp(String(url), JSON.stringify(obj || {}));
  return { content: body, headers: {}, code: 200 };
};
var fetch = function(url) { return request(url, {}); };
var pdfh = function(h, r) {
  return __napiBridge('pdfh', JSON.stringify([String(h), String(r)]));
};
var pdfa = function(h, r) {
  var s = __napiBridge('pdfa', JSON.stringify([String(h), String(r)]));
  try { return JSON.parse(s); } catch (e) { return []; }
};
var pd = function(h, r, u) {
  return __napiBridge('pd', JSON.stringify([String(h), String(r), u ? String(u) : '']));
};
var pdfla = function(h, p1, lt, lu, au) {
  var s = __napiBridge('pdfla', JSON.stringify([String(h), String(p1), String(lt), String(lu), au ? String(au) : '']));
  try { return JSON.parse(s); } catch (e) { return []; }
};
var joinUrl = function(p, c) { return __napiBridge('joinUrl', JSON.stringify([String(p), String(c)])); };
var base64Encode = function(s) { return __napiBridge('base64Encode', JSON.stringify([String(s)])); };
var base64Decode = function(s) { return __napiBridge('base64Decode', JSON.stringify([String(s)])); };
var md5 = function(s) { return __napiBridge('md5', JSON.stringify([String(s)])); };
`;
}

/**
 * ESM → 全局脚本预处理。四个关键改写：
 *   1. 去 import（drpy 依赖宿主全局，QuickJS 里没有 ESM 模块解析器）
 *   2. export default {...} → var drpy = {...}
 *   3. defaultParser 移到文件末尾（它在 pdfh 定义前引用，会 TDZ）
 * 注意：init 里加载站点脚本必须用 eval —— 脚本的 `rule = {...}` 要写回
 * init 的闭包变量；改成 new Function 会让 rule 落到全局，init 读不到。
 */
export function preprocessEngine(esmCode: string): string {
  // 统一走 JsScriptGuard：必须覆盖 import x from"y"（from 后无空格）
  // 和 import"y"；clun.top 的 drpy2.min.js 把 8 条 import 拼在一行。
  let s: string = stripEsImports(esmCode);
  s = s.replace(/export\s+default\s*\{([\s\S]*?)\};?\s*$/, 'var drpy = {$1};');
  const dp: string = 'const defaultParser={pdfh:pdfh,pdfa:pdfa,pd:pd};';
  if (s.indexOf(dp) >= 0) {
    s = s.replace(dp, '');
    const idx: number = s.lastIndexOf('var drpy = {');
    if (idx > 0) {
      s = s.slice(0, idx) + dp + '\n' + s.slice(idx);
    }
  }
  return s;
}

/**
 * 站点规则脚本预处理：修 js: 规则块里的 var 声明冲突。
 *
 * drpy 引擎在 categoryParse / homeParse 等函数里用 eval(规则代码) 直接执行
 * rule.一级 / rule.推荐 等 js: 字段 —— 这些代码跑在引擎函数作用域内，而
 * 引擎自己已经 `let d=[]` / `let url=...`。规则里再写 `var d = []` 就是
 * var 与同作用域 let 同名，JS 规范下直接 SyntaxError（QuickJS 报
 * "redeclaration of 'd'"，V8 报 "Identifier 'd' has already been declared"）。
 *
 * 实测 cilixiong.js 的 推荐/一级 两个 js: 字段都写了 var d，导致整个
 * category 挂掉。去掉 var 变成对引擎变量的赋值即可正常工作。
 */
export function sanitizeSiteCode(code: string): string {
  const fixVars = (body: string): string => {
    return body.replace(/\bvar\s+(d|url|p|input|MY_CATE|MY_PAGE|MY_FL|TYPE|desc)\b/g, '$1');
  };
  // js: 规则一般写在模板字符串里：`js: ... ` —— 反引号在 js: 之前
  let out: string = code.replace(/`([\s\S]*?)`/g, (m: string, body: string): string => {
    if (body.indexOf('js:') < 0) return m;
    return '`' + fixVars(body) + '`';
  });
  out = out.replace(/"((?:[^"\\]|\\.)*)"/g, (m: string, body: string): string => {
    if (body.indexOf('js:') < 0) return m;
    return '"' + fixVars(body) + '"';
  });
  out = out.replace(/'((?:[^'\\]|\\.)*)'/g, (m: string, body: string): string => {
    if (body.indexOf('js:') < 0) return m;
    return "'" + fixVars(body) + "'";
  });
  return out;
}

/** qjs.eval 返回值带外层引号（JSON 字符串化），先解包再判断 ok/error */
function unwrapQjsResult(res: string): string {
  let s: string = res;
  if (s.length >= 2 && s.charAt(0) === '"' && s.charAt(s.length - 1) === '"') {
    try { s = JSON.parse(s) as string; } catch (e) { /* 保留原值 */ }
  }
  return s;
}

/** 加载引擎（每个站点独立 QuickJS 上下文） */
export async function loadEngine(key: string, engineCode: string): Promise<boolean> {
  const unsafe: string = unsafeScriptReason(engineCode);
  if (unsafe.length > 0) {
    console.error('[DrpyEngine] 跳过高风险引擎 ' + key + ': ' + unsafe);
    return false;
  }
  ensureBridgeRegistered();
  const old: number | undefined = engines.get(key);
  if (old !== undefined) {
    qjs.destroy(old);
    engines.delete(key);
  }
  let h: number = -1;
  try {
    h = qjs.create();
  } catch (e) {
    console.error('[DrpyEngine] 创建 QuickJS 上下文异常: ' + String(e));
    return false;
  }
  if (h <= 0) {
    console.error('[DrpyEngine] 创建 QuickJS 上下文失败');
    return false;
  }
  const engine: string = preprocessEngine(engineCode);
  // shim 与引擎同处一个 IIFE：引擎顶层 var 不污染全局（否则 QuickJS 报
  // "invalid redefinition of global identifier"），而 init 里的 eval 仍能访问
  // 闭包变量 rule —— 这是 drpy 写回站点配置的唯一途径，不能用 new Function 替代。
  const code: string = 'var E = (function(){\n' + buildShim() + '\n' + engine +
    // drpy.min.js（老版引擎）不定义 getRule，硬引用会 ReferenceError 让整个引擎加载失败
    '\nreturn {drpy:drpy,init:init,getRule:(typeof getRule!=="undefined"?getRule:function(){return "";})};\n})();';
  let res: string = '';
  try {
    res = await qjs.evalAsync(h, code);
  } catch (e) {
    try { qjs.destroy(h); } catch (_e2) {}
    console.error('[DrpyEngine] 引擎 eval 异常 ' + key + ': ' + String(e));
    return false;
  }
  const decoded: string = unwrapQjsResult(res);
  if (decoded.indexOf('{"error"') >= 0 || decoded.length === 0) {
    try { qjs.destroy(h); } catch (_e2) {}
    console.error('[DrpyEngine] 引擎加载失败: ' + decoded.substring(0, 200));
    return false;
  }
  engines.set(key, h);
  return true;
}

/** 初始化站点规则脚本（drpy 的 init 会解析 rule 对象） */
export async function initSite(key: string, siteCode: string): Promise<DrpyCallResult> {
  const r: DrpyCallResult = new DrpyCallResult();
  const h: number | undefined = engines.get(key);
  if (h === undefined) {
    r.error = 'engine not loaded';
    return r;
  }
  const fixedCode: string = sanitizeSiteCode(siteCode);
  let res: string = '';
  try {
    res = await qjs.evalAsync(h,
      'try { E.init(' + JSON.stringify(fixedCode) + ');' +
      ' JSON.stringify({ok:1,title:E.getRule("title")||"",host:E.getRule("host")||""}); }' +
      ' catch (e) { JSON.stringify({ok:0,error:String(e)}); }');
  } catch (e) {
    destroyHandleNoLock(key);
    r.error = 'QuickJS init 异常: ' + String(e);
    return r;
  }
  const decoded: string = unwrapQjsResult(res);
  if (decoded.indexOf('{"ok":1') >= 0) {
    r.success = true;
    r.data = decoded;
  } else {
    r.error = decoded;
  }
  return r;
}

/** 一步加载：引擎 + 站点脚本 */
export async function loadSource(key: string, engineCode: string, siteCode: string): Promise<DrpyCallResult> {
  const badSite: string = unsafeScriptReason(siteCode);
  if (badSite.length > 0) {
    const bad: DrpyCallResult = new DrpyCallResult();
    bad.error = '跳过高风险站点脚本：' + badSite;
    console.error('[DrpyEngine] ' + key + ': ' + bad.error);
    return bad;
  }
  if (!await loadEngine(key, engineCode)) {
    const bad: DrpyCallResult = new DrpyCallResult();
    bad.error = 'engine load failed';
    return bad;
  }
  return await initSite(key, siteCode);
}

/** 调用 drpy 方法：home/category/detail/search/play */
export async function call(key: string, method: string, args: Object[]): Promise<DrpyCallResult> {
  // 同一 handle 串行化：避免一路 destroy 时另一路还在用旧 handle（P1-4）
  const unlock: () => void = await KeyedMutex.acquire('drpy:' + key);
  try {
    return await callInner(key, method, args);
  } finally {
    unlock();
  }
}

async function callInner(key: string, method: string, args: Object[]): Promise<DrpyCallResult> {
  const r: DrpyCallResult = new DrpyCallResult();
  const h: number | undefined = engines.get(key);
  if (h === undefined) {
    r.error = 'engine not loaded';
    return r;
  }
  const argsJson: string = JSON.stringify(args);
  let res: string = '';
  const callStart: number = Date.now();
  try {
    res = await qjs.evalAsync(h,
      'try { var __r = E.drpy.' + method + '.apply(E.drpy, ' + argsJson + ');' +
      ' JSON.stringify({ok:1,v: __r === undefined ? null : __r}); }' +
      ' catch (e) { JSON.stringify({ok:0,error:String(e)}); }');
  } catch (e) {
    destroyHandleNoLock(key);
    console.error('[DrpyEngine] call exception key=' + key + ' method=' + method + ' ms=' + (Date.now() - callStart) + ' ' + String(e));
    r.error = 'QuickJS 调用异常: ' + String(e);
    return r;
  }
  const callMs: number = Date.now() - callStart;
  if (callMs > 2000) {
    console.warn('[DrpyEngine] slow call key=' + key + ' method=' + method + ' ms=' + callMs);
  }
  const decoded: string = unwrapQjsResult(res);
  if (decoded.indexOf('{"ok":1') >= 0) {
    r.success = true;
    r.data = decoded;
  } else {
    r.error = decoded;
  }
  return r;
}

export function isLoaded(key: string): boolean {
  return engines.get(key) !== undefined;
}

/** 内部无锁释放：调用方已持有 KeyedMutex 锁（如 initSiteInner/callInner 的异常路径） */
function destroyHandleNoLock(key: string): void {
  const h: number | undefined = engines.get(key);
  engines.delete(key);
  if (h !== undefined) {
    try { qjs.destroy(h); } catch (_e) {}
  }
}

export async function destroyAsync(key: string): Promise<void> {
  const unlock: () => void = await KeyedMutex.acquire('drpy:' + key);
  try {
    // 先摘 map 再 destroy，杜绝异步 destroy 误删 load 新建的 handle
    const h: number | undefined = engines.get(key);
    engines.delete(key);
    if (h !== undefined) {
      try { qjs.destroy(h); } catch (_e) {}
    }
  } finally {
    unlock();
  }
}

/** 判断源是否为 drpy 规则源（api 指向 drpy 引擎而非站点脚本） */
export function isDrpyApi(api: string): boolean {
  if (api.length === 0) return false;
  return api.toLowerCase().indexOf('drpy') >= 0;
}
