/**
 * QuickJsEngine - 基于 native QuickJS 的 spider 执行引擎（完全替代 ArkWeb V8 版）
 *
 * 与旧 JsEngine 的差异：
 *   - 同步执行、无隐藏 Web 组件、无轮询
 *   - 原生函数（pd/pdfh/pdfa/pdfla/aesX/base64/md5/joinUrl）经 C++ 回调 ArkTS JsBridge
 *   - http/https 经 C++ socket + mbedtls 同步实现，无需 WebView 或预取
 *   - prefetchHttps 保留为兜底（TLS 握手失败的自签站点可预取后走缓存）
 *
 * Apache-2.0 修改标注：本文件为 2026-12-06 新增。
 */
import qjs from 'libqjs_napi.so';
import * as JsBridge from './JsBridge';
import * as BridgeRegistry from './BridgeRegistry';
import { httpGetWithMirrorRace } from '../utils/HttpUtil';
import { KeyedMutex } from '../utils/KeyedMutex';
import { stripEsImports, unsafeScriptReason } from './JsScriptGuard';

interface SpiderResult {
  success: boolean;
  result: string;
  error: string;
}

const contexts: Map<string, number> = new Map();

/**
 * spider 脚本环境：把 NAPI 注入的 __napiBridge / __napiHttp 包装成
 * TVBox spider 期望的原生函数接口。__napiBridge/__napiHttp 由 C++ 在 create() 时注册。
 */
function buildShim(): string {
  return `
var NativeBridge = {
  __call: function(name, args) { return __napiBridge(name, JSON.stringify(args)); },
  joinUrl: function(p, c) { return this.__call('joinUrl', [p, c]); },
  pdfh: function(h, r) { return this.__call('pdfh', [h, r]); },
  pd: function(h, r, u) { return this.__call('pd', [h, r, u || '']); },
  pdfa: function(h, r) { return this.__call('pdfa', [h, r]); },
  pdfla: function(h, p, t, u, a) { return this.__call('pdfla', [h, p, t, u, a]); },
  aesX: function(m, e, i, ib, k, iv, ob) {
    return this.__call('aesX', [m, e, i, ib, k, iv, ob]);
  },
  base64Encode: function(s) { return this.__call('base64Encode', [s]); },
  base64Decode: function(s) { return this.__call('base64Decode', [s]); },
  md5: function(s) { return this.__call('md5', [s]); },
  http: function(url, options) { return __napiHttp(url, JSON.stringify(options || {})); },
  get: function(url) { return __napiHttp(url, '{}'); },
  post: function(url, body) { return __napiHttp(url, JSON.stringify({method:'POST', body:body})); }
};
var __httpsCache = {};
function httpsPrefetch(url, body) { __httpsCache[url] = body; }
var pdfh = function(h, r) { return NativeBridge.pdfh(h, r); };
var pd = function(h, r, u) { return NativeBridge.pd(h, r, u || ''); };
var pdfa = function(h, r) { return NativeBridge.pdfa(h, r); };
var joinUrl = function(p, c) { return NativeBridge.joinUrl(p, c); };
var md5 = function(s) { return NativeBridge.md5(s); };
var base64Encode = function(s) { return NativeBridge.base64Encode(s); };
var base64Decode = function(s) { return NativeBridge.base64Decode(s); };
// TVBox JS0 源约定：req(url, options) 同步返回 {content, headers, code}；request/fetch 为别名
var req = function(url, obj) {
  // 必须用 __napiHttpFull：__napiHttp 只返回响应体，会把业务 JSON 当成包装对象解析后 content 丢失
  var raw = __napiHttpFull(String(url), JSON.stringify(obj || {}));
  try {
    var r = JSON.parse(raw);
    if (r && (r.content !== undefined || r.code !== undefined)) {
      return { content: r.content || '', headers: r.headers || {}, code: r.code || 0 };
    }
    return { content: raw || '', headers: {}, code: 200 };
  } catch (e) {
    return { content: raw || '', headers: {}, code: 200 };
  }
};
var request = function(url, opts) { var r = req(url, opts); return r.content; };
var fetch = function(url, opts) { return req(url, opts); };
var Http = req;
var console = { log: function(){}, error: function(){}, warn: function(){} };
var JSON5 = { parse: function(s){ return JSON.parse(s); }, stringify: function(o){ return JSON.stringify(o); } };
var pako = { deflate: function(d){ return d; }, inflate: function(d){ return d; }, gzip: function(d){ return d; }, ungzip: function(d){ return d; } };
var CryptoJS = {
  MD5: function(s){ return { toString: function(){ return __napiBridge('md5', JSON.stringify([String(s)])); } }; },
  SHA1: function(s){ return { toString: function(){ return __napiBridge('sha1', JSON.stringify([String(s)])); } }; },
  SHA256: function(s){ return { toString: function(){ return __napiBridge('sha256', JSON.stringify([String(s)])); } }; },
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
      var inputStr = '', inB64 = false;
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
`;
}

// 桥对象统一由 BridgeRegistry 注册（它覆盖 gbkDecode/localSet/localGet/localDel/sha1/sha256，
// 比这里的旧版本多 6 个能力）。两处各自持一个 registered 标志会让后注册方整体覆盖前一方，
// 导致先加载 drpy 再加载 JS 源时，drpy 的 cookie 持久化与签名静默返回空串。

/** https 预取：ArkTS 异步 HTTP 完成后写入 QuickJS 缓存 */
export async function prefetchHttps(key: string, urls: string[]): Promise<void> {
  const h: number | undefined = contexts.get(key);
  if (h === undefined) return;
  for (const u of urls) {
    let body: string = '';
    try {
      body = await httpGetWithMirrorRace(u, undefined, 8000);
    } catch (_e) {
      body = '';
    }
    try {
      await qjs.evalAsync(h, 'httpsPrefetch(' + JSON.stringify(u) + ', ' + JSON.stringify(body) + ');');
    } catch (e) {
      console.warn('[QuickJsEngine] prefetch 异常: ' + String(e));
    }
  }
}

/**
 * 把 TVBox JS0 的 ESM 写法转成 QuickJS 全局脚本：
 * - 去掉 import（依赖宿主全局，QuickJS 无模块解析器）
 * - export default {...} → globalThis.__defaultExport = {...}
 * - export function/const/let/var/class → 去掉 export
 * - 末尾挂一个收尾脚本，把导出的 spider 对象方法绑定到 globalThis
 */
function preprocessSpiderCode(raw: string): string {
  let s: string = stripEsImports(raw);
  s = s.replace(/export\s+default\s+/g, 'globalThis.__defaultExport = ');
  s = s.replace(/export\s+(async\s+function|function|const|let|var|class)\b/g, '$1');
  s = s.replace(/^\s*export\s*\{[^}]*\}?\s*;?\s*$/gm, '');
  const tail: string = `
;(function(){
  var s = null;
  // dual.js 在新式 5.9.3 与旧 3.3.2 双模式下都会设置 __JS_SPIDER__（旧式对象带 home 方法），优先用它
  if (typeof globalThis.__JS_SPIDER__ !== 'undefined' && globalThis.__JS_SPIDER__ &&
      typeof globalThis.__JS_SPIDER__.home === 'function') {
    s = globalThis.__JS_SPIDER__;
  } else if (typeof globalThis.__defaultExport !== 'undefined') {
    s = globalThis.__defaultExport;
  } else if (typeof __jsEvalReturn === 'function') { s = __jsEvalReturn(); }
  if (typeof s === 'function') {
    try { var inst = new s(); if (inst && typeof inst === 'object') s = inst; }
    catch (e) { try { s = s(); } catch (e2) {} }
  }
  if (s && typeof s === 'object') {
    globalThis.__JS_SPIDER__ = s;
    var names = ['init','home','homeVod','category','detail','search','play','live','proxy','action','sniffer','isVideo','destroy','homeContent','homeVideoContent','categoryContent','detailContent','searchContent','playerContent','manualVideoCheck'];
    for (var i = 0; i < names.length; i++) {
      var n = names[i];
      if (typeof s[n] === 'function') { globalThis[n] = s[n].bind(s); }
    }
    // 新式 spider 类（export default class，方法名为 *Content）补齐旧式方法名适配
    if (typeof globalThis.home !== 'function' && typeof s.homeContent === 'function') {
      globalThis.home = function(f) { return s.homeContent(f); };
      globalThis.homeVod = typeof s.homeVideoContent === 'function'
        ? function() { return s.homeVideoContent(); }
        : function() { return { list: [] }; };
      globalThis.category = function(tid, pg, filter, extend) { return s.categoryContent(tid, pg, filter, extend); };
      globalThis.detail = function(id) { return s.detailContent([id]); };
      globalThis.search = function(wd, quick, pg) { return s.searchContent(wd, quick, pg || '1'); };
      globalThis.play = function(flag, id, flags) { return s.playerContent(flag, id, flags); };
    }
  }
})();`;
  return s + tail;
}

/** 创建上下文并加载 spider 源码（同步） */
export async function loadSpider(key: string, jsCode: string): Promise<boolean> {
  // 与 call/destroy 共用同一把 per-key 锁：避免异步 destroy 排队期间
  // load 已创建新 context，destroy 拿到锁后误删新 handle（多轮搜索越搜越慢的根因）
  const unlock: () => void = await KeyedMutex.acquire('qjs:' + key);
  try {
    return await loadSpiderInner(key, jsCode);
  } finally {
    unlock();
  }
}

async function loadSpiderInner(key: string, jsCode: string): Promise<boolean> {
  const unsafe: string = unsafeScriptReason(jsCode);
  if (unsafe.length > 0) {
    console.error('[QuickJsEngine] 跳过高风险脚本 ' + key + ': ' + unsafe);
    return false;
  }
  BridgeRegistry.ensureBridgeRegistered();
  const old = contexts.get(key);
  if (old !== undefined) {
    qjs.destroy(old);
    contexts.delete(key);
  }
  // QuickJS 是 global eval，不认 ESM import；先把 import 去掉再交给 native。
  const safeCode: string = preprocessSpiderCode(jsCode);
  let h: number = -1;
  try {
    h = qjs.create();
    if (h <= 0) return false;
    const res: string = await qjs.evalAsync(h, buildShim() + '\n' + safeCode + '\n;globalThis.__ready = true;');
    if (res.indexOf('{"error"') >= 0) {
      qjs.destroy(h);
      console.error('[QuickJsEngine] 脚本加载失败: ' + res.substring(0, 200));
      return false;
    }
  } catch (e) {
    // native 抛错时上下文可能已损坏，销毁后不再复用，避免后续 qjs.call 二次崩溃
    if (h > 0) {
      try { qjs.destroy(h); } catch (_e2) {}
    }
    console.error('[QuickJsEngine] 脚本加载异常 ' + key + ': ' + String(e));
    return false;
  }
  contexts.set(key, h);
  return true;
}

/** 同步调用 spider 方法 */
export async function callSpider(key: string, method: string, argsJson: string): Promise<SpiderResult> {
  // 同一 handle 串行化：避免一路 destroy 时另一路还在用旧 handle（P1-3）
  const unlock: () => void = await KeyedMutex.acquire('qjs:' + key);
  try {
    const h = contexts.get(key);
    if (h === undefined) {
      return { success: false, result: '', error: 'spider not loaded: ' + key };
    }
    let out: string = '';
    try {
      out = await qjs.callAsync(h, method, argsJson);
    } catch (e) {
      // native 调用异常：上下文可能已损坏，丢弃它，后续调用会重新加载
      try { qjs.destroy(h); } catch (_e2) {}
      contexts.delete(key);
      return { success: false, result: '', error: 'QuickJS 调用异常: ' + String(e) };
    }
    if (out.indexOf('{"error"') === 0) {
      return { success: false, result: '', error: out };
    }
    let result: string = out;
    try {
      const parsed: Object = JSON.parse(out) as Object;
      if (typeof parsed === 'string') result = parsed as string;
    } catch (_e) {}
    return { success: true, result: result, error: '' };
  } finally {
    unlock();
  }
}

export function isLoaded(key: string): boolean {
  return contexts.has(key);
}

export async function destroySpiderAsync(key: string): Promise<void> {
  const unlock: () => void = await KeyedMutex.acquire('qjs:' + key);
  try {
    // 先 delete 再 destroy：锁内先摘掉 map 项，后续 load 若要新建必须等本锁释放，
    // 杜绝"destroy 拿到锁时 map 里已是新 handle"把他误删的竞态。
    const h = contexts.get(key);
    contexts.delete(key);
    if (h !== undefined) {
      try { qjs.destroy(h); } catch (_e) {}
    }
  } finally {
    unlock();
  }
}

export function engineVersion(): string {
  return qjs.version();
}
