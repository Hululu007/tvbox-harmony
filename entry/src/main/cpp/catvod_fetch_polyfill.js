'use strict';
// 读取 App 设置里同步过来的环境变量（B 站 Cookie 等）
try {
  const fs = require('node:fs');
  const path = require('node:path');
  const envFile = path.join(process.cwd(), 'catvod_env.json');
  const envObj = JSON.parse(fs.readFileSync(envFile, 'utf8'));
  for (const k of Object.keys(envObj)) process.env[k] = String(envObj[k]);
} catch (_e) {}

// 关停通道：App 切换到 TVBox/JVM 源时，native 连这个端口让 Node 主动关掉监听。
// 必须在 patch net.createServer 之前创建，避免把自己收进待关列表。
const net = require('node:net');
const shutdownServer = net.createServer((sock) => {
  sock.once('data', () => {
    for (const srv of globalThis.__catvodServers || []) {
      try { srv.close(); } catch (_e) {}
    }
    sock.end('ok');
    setTimeout(() => { try { shutdownServer.close(); } catch (_e) {} }, 30);
  });
});
shutdownServer.listen(18989, '127.0.0.1', () => {
  console.log('[catvod_fetch_polyfill] shutdown channel ready');
});
const catvodServers = [];
globalThis.__catvodServers = catvodServers;
for (const mod of [require('node:http'), require('node:https'), net]) {
  if (typeof mod.createServer === 'function') {
    const orig = mod.createServer;
    mod.createServer = function () {
      const srv = orig.apply(this, arguments);
      catvodServers.push(srv);
      return srv;
    };
  }
}

// phone 上 --jitless 会禁用 WebAssembly，Node 24 的全局 fetch(undici) 需要 WebAssembly，
// 因此在 Node 启动前替换成基于 node:http/https 的轻量实现。仅用于 CatVod 源。
delete globalThis.fetch;
delete globalThis.Headers;
delete globalThis.Request;
delete globalThis.Response;
delete globalThis.FormData;

const http = require('node:http');
const https = require('node:https');
const { URL } = require('node:url');

class Headers {
  constructor(init) {
    this._m = new Map();
    if (init) {
      if (typeof init.forEach === 'function') {
        init.forEach((v, k) => this._m.set(String(k).toLowerCase(), String(v)));
      } else if (typeof init === 'object') {
        for (const k of Object.keys(init)) this._m.set(k.toLowerCase(), String(init[k]));
      }
    }
  }
  get(k) { const v = this._m.get(String(k).toLowerCase()); return v === undefined ? null : v; }
  set(k, v) { this._m.set(String(k).toLowerCase(), String(v)); }
  has(k) { return this._m.has(String(k).toLowerCase()); }
  forEach(cb) { this._m.forEach((v, k) => cb(v, k)); }
  keys() { return this._m.keys(); }
  values() { return this._m.values(); }
  [Symbol.iterator]() { return this._m[Symbol.iterator](); }
}

class Response {
  constructor(body, init) {
    init = init || {};
    this._body = body === undefined || body === null ? Buffer.alloc(0) : Buffer.isBuffer(body) ? body : Buffer.from(String(body));
    this.status = init.status || 200;
    this.statusText = init.statusText || '';
    this.ok = this.status >= 200 && this.status < 300;
    this.headers = new Headers(init.headers);
    this.url = init.url || '';
    this.redirected = false;
  }
  async text() { return this._body.toString('utf8'); }
  async json() { return JSON.parse(this._body.toString('utf8')); }
  async arrayBuffer() { return this._body.buffer.slice(this._body.byteOffset, this._body.byteOffset + this._body.byteLength); }
  get body() { return null; }
}

function normalizeHeaders(h) {
  const out = {};
  if (!h) return out;
  if (h instanceof Headers) h.forEach((v, k) => { out[k] = v; });
  else if (Array.isArray(h)) h.forEach((p) => { out[p[0]] = p[1]; });
  else for (const k of Object.keys(h)) out[k] = h[k];
  return out;
}

globalThis.fetch = function fetch(input, init) {
  init = init || {};
  const url = new URL(typeof input === 'string' ? input : String(input));
  const mod = url.protocol === 'https:' ? https : http;
  const method = (init.method || 'GET').toUpperCase();
  const headers = normalizeHeaders(init.headers);
  let body = init.body;
  if (body && typeof body !== 'string' && !Buffer.isBuffer(body)) body = JSON.stringify(body);
  if (body !== undefined && body !== null && !('content-length' in Object.fromEntries(Object.entries(headers).map(([k, v]) => [k.toLowerCase(), v])))) {
    headers['Content-Length'] = Buffer.byteLength(String(body));
  }
  const doRequest = (u, redirects) => new Promise((resolve, reject) => {
    const req = mod.request(u, { method, headers, timeout: init.timeout || 30000 }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        const buf = Buffer.concat(chunks);
        const loc = res.headers.location;
        if (loc && [301, 302, 303, 307, 308].includes(res.statusCode) && redirects < 5) {
          const next = new URL(loc, u);
          resolve(doRequest(next, redirects + 1));
          return;
        }
        resolve(new Response(buf, { status: res.statusCode, statusText: res.statusMessage, headers: res.headers, url: u.toString() }));
      });
    });
    req.on('error', reject);
    if (init.signal && init.signal.aborted) { req.destroy(); reject(new Error('aborted')); return; }
    if (init.signal) init.signal.addEventListener('abort', () => req.destroy());
    if (body !== undefined && body !== null) req.write(body);
    req.end();
  });
  return doRequest(url, 0);
};

// Node 内部 fetch 是 lazy getter，普通赋值可能被后续引导阶段重新定义；用不可配置属性钉死。
Object.defineProperty(globalThis, 'fetch', { value: globalThis.fetch, writable: false, configurable: false, enumerable: true });
Object.defineProperty(globalThis, 'Headers', { value: Headers, writable: false, configurable: false, enumerable: true });
Object.defineProperty(globalThis, 'Response', { value: Response, writable: false, configurable: false, enumerable: true });
Object.defineProperty(globalThis, 'Request', { value: function Request(url, init) { return { url, init: init || {} }; }, writable: false, configurable: false, enumerable: true });
// 兜底：任何内部 undici 请求直接返回本 polyfill，绝不触发 WebAssembly。
const Module = require('node:module');
const _load = Module._load;
Module._load = function (request, parent, isMain) {
  if (request === 'undici' || request === 'node:undici' ||
      request === 'node:internal/deps/undici/undici') {
    return { fetch: globalThis.fetch, Headers, Response,
             Request: globalThis.Request, FormData: class FormData {} };
  }
  return _load.apply(this, arguments);
};
// Node 内部 undici 即使被拦截仍可能在某个异步路径被拉起并因 --jitless 无 WebAssembly 抛错。
// 该错误不影响猫源自身的 http/axios 请求，吞掉它避免整个 App 被 Node 的 exit(1) 带崩。
process.on('uncaughtException', (e) => {
  const msg = e && e.message ? String(e.message) : String(e);
  if (msg.indexOf('WebAssembly is not defined') >= 0) {
    console.error('[catvod_fetch_polyfill] suppressed undici WASM error');
    return;
  }
  console.error('[catvod_fetch_polyfill] uncaught: ' + (e && e.stack ? e.stack : msg));
});
process.on('unhandledRejection', (e) => {
  console.error('[catvod_fetch_polyfill] unhandled rejection: ' + (e && e.stack ? e.stack : String(e)));
});
console.log('[catvod_fetch_polyfill] loaded');
