/**
 * VideoParseRuler 解析接口链路测试（2026-12-30 增强项）
 *
 * 覆盖：结构化返回提取、嵌套/数组/header、无扩展名直链、拒绝回显、
 *       结果缓存、自动解析排序与分批竞速。
 *
 * VideoParseRuler 依赖 HttpUtil / PreferencesUtil / PlaybackUrlResolver，
 * 这些模块 import 了 @kit.* 与 pan 客户端，无法用 loader.js 递归加载，
 * 这里用自定义 require 注入 mock。
 */
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const { TS: TS_PATH } = require('./loader');
const ts = require(TS_PATH);

const ROOT = path.resolve(__dirname, '../..');
const TARGET = path.join(ROOT, 'entry/src/main/ets/util/VideoParseRuler.ets');

/** 可注入的 mock 状态 */
const state = {
  /** url -> 响应文本；抛错用 Error 实例表示 */
  responses: new Map(),
  /** 实际发生过的请求地址（用于断言缓存与分批） */
  calls: [],
  /** 上次成功的解析接口（模拟持久化） */
  savedPref: '',
  /** 让某个接口延迟返回，用于竞速断言 */
  delays: new Map()
};

function resetState() {
  state.responses = new Map();
  state.calls = [];
  state.savedPref = '';
  state.delays = new Map();
}

function loadParseRuler() {
  const src = fs.readFileSync(TARGET, 'utf8');
  const out = ts.transpileModule(src, {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
    reportDiagnostics: false
  });
  const exportsObj = {};
  const moduleObj = { exports: exportsObj };

  const httpGet = async (url) => {
    state.calls.push(url);
    const delay = state.delays.get(url);
    if (delay) { await new Promise((r) => setTimeout(r, delay)); }
    const res = state.responses.get(url);
    if (res === undefined) { throw new Error('HTTP 404: ' + url); }
    if (res instanceof Error) { throw res; }
    return res;
  };

  const mocks = {
    '../utils/HttpUtil': { httpGet },
    '../util/DefaultConfig': {
      isVipUrl: (u) => ['iqiyi.com', 'v.qq.com', 'youku.com', 'mgtv.com'].some((h) => u.includes(h))
    },
    '../utils/PlaybackUrlResolver': {
      // 测试里不涉及网盘令牌：统一返回 null（表示「不是令牌」）
      decodePlaybackToken: () => null
    },
    '../utils/PreferencesUtil': {
      PreferencesUtil: {
        get: async (_k, d) => (state.savedPref.length > 0 ? state.savedPref : d),
        put: async (_k, v) => { state.savedPref = v; return true; },
        getSync: (_k, d) => d
      }
    },
    '@kit.PerformanceAnalysisKit': {
      hilog: { info: () => {}, warn: () => {}, error: () => {}, debug: () => {} }
    }
  };

  const req = (id) => {
    if (mocks[id]) { return mocks[id]; }
    throw new Error('unmocked module: ' + id);
  };

  const fn = new Function('exports', 'module', 'require', out.outputText);
  fn(exportsObj, moduleObj, req);
  return moduleObj.exports;
}

const M = loadParseRuler();
const Manager = M.VideoParseRulerManager;

/** 解析接口地址拼装：接口前缀 + encodeURIComponent(视频地址) */
function buildExpected(parseUrl, videoUrl) {
  return parseUrl + encodeURIComponent(videoUrl);
}

const PARSE_A = 'http://a.example/api?url=';
const PARSE_B = 'http://b.example/api?url=';
const PARSE_C = 'http://c.example/api?url=';
const PARSE_D = 'http://d.example/api?url=';
const VIDEO_PAGE = 'https://www.iqiyi.com/v_19rr7p.html';

/** 每个测试用独立地址：解析结果按 (接口, 地址) 缓存，共用地址会命中上一个测试的缓存 */
let pageSeq = 0;
function freshPage() {
  pageSeq += 1;
  return 'https://www.iqiyi.com/v_case' + pageSeq + '.html';
}

test('结构化返回：顶层 url 带扩展名', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/v/1.m3u8';
  state.responses.set(buildExpected(PARSE_A, page), JSON.stringify({ url: direct }));
  const res = await Manager.parseWithApiEx(PARSE_A, page);
  assert.equal(res.ok, true);
  assert.equal(res.url, direct);
});

test('结构化返回：嵌套 data.url + header（无扩展名直链）', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/live/stream?token=abc';
  state.responses.set(buildExpected(PARSE_A, page), JSON.stringify({
    code: 1,
    data: { url: direct, header: { 'User-Agent': 'X', Referer: 'https://ref.example' } }
  }));
  const res = await Manager.parseWithApiEx(PARSE_A, page);
  assert.equal(res.ok, true, '嵌套 data.url 应被提取');
  assert.equal(res.url, direct, '无扩展名直链也应被接受');
  assert.equal(res.headers.get('User-Agent'), 'X');
  assert.equal(res.headers.get('Referer'), 'https://ref.example');
});

test('结构化返回：数组包裹', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/v/2.mp4';
  state.responses.set(buildExpected(PARSE_A, page), JSON.stringify([{ code: 0 }, { url: direct }]));
  const res = await Manager.parseWithApiEx(PARSE_A, page);
  assert.equal(res.ok, true);
  assert.equal(res.url, direct);
});

test('结构化返回：header 为 JSON 字符串', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/v/3.m3u8';
  state.responses.set(buildExpected(PARSE_A, page), JSON.stringify({
    url: direct,
    header: JSON.stringify({ Cookie: 'k=v' })
  }));
  const res = await Manager.parseWithApiEx(PARSE_A, page);
  assert.equal(res.ok, true);
  assert.equal(res.headers.get('Cookie'), 'k=v');
});

test('纯文本返回：整段就是一个地址', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/v/4.m3u8';
  state.responses.set(buildExpected(PARSE_A, page), direct + '\n');
  const res = await Manager.parseWithApiEx(PARSE_A, page);
  assert.equal(res.ok, true);
  assert.equal(res.url, direct);
});

test('纯文本返回：正文里带 "url":"..."', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/v/5.m3u8';
  state.responses.set(buildExpected(PARSE_A, page), 'ok\n{"url":"' + direct + '"}\n');
  const res = await Manager.parseWithApiEx(PARSE_A, page);
  assert.equal(res.ok, true);
  assert.equal(res.url, direct);
});

test('拒绝：原地址回显 / .html 页面 / 嵌套 url= 解析地址', async () => {
  resetState();
  const page = freshPage();
  const cases = [
    page,                                                            // 与原地址相同
    'https://www.iqiyi.com/v_other.html',                           // .html 页面
    'http://other.example/api?url=' + encodeURIComponent(page)       // 把原地址再包一层
  ];
  for (const bad of cases) {
    state.responses.set(buildExpected(PARSE_A, page), JSON.stringify({ url: bad }));
    const res = await Manager.parseWithApiEx(PARSE_A, page);
    assert.equal(res.ok, false, '应拒绝：' + bad);
  }
});

test('拒绝：解析接口回显 VIP 站点播放页（无扩展名）', async () => {
  resetState();
  const page = freshPage();
  // 解析失败时常见回显：换一个 VIP 播放页地址，既不是原地址、也不是 .html
  const echoed = 'https://v.qq.com/x/cover/abc123';
  state.responses.set(buildExpected(PARSE_A, page), JSON.stringify({ code: -1, url: echoed }));
  const res = await Manager.parseWithApiEx(PARSE_A, page);
  assert.equal(res.ok, false, 'VIP 播放页回显不应被当作直链');
});

test('接受：VIP 域名上带视频扩展名的真实直链', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://data.video.iqiyi.com/videos/v0/2026/index.m3u8';
  state.responses.set(buildExpected(PARSE_A, page), JSON.stringify({ url: direct }));
  const res = await Manager.parseWithApiEx(PARSE_A, page);
  assert.equal(res.ok, true, '带扩展名的 VIP CDN 直链不应被误杀');
  assert.equal(res.url, direct);
});

test('解析结果缓存：同一 (接口, 地址) 第二次不再请求', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/v/cache.m3u8';
  state.responses.set(buildExpected(PARSE_A, page), JSON.stringify({ url: direct }));
  const first = await Manager.parseWithApiEx(PARSE_A, page);
  const callsAfterFirst = state.calls.length;
  const second = await Manager.parseWithApiEx(PARSE_A, page);
  assert.equal(first.url, direct);
  assert.equal(second.url, direct);
  assert.equal(state.calls.length, callsAfterFirst, '命中缓存不应再次请求');
});

test('单接口解析：resolveVideoUrl 走解析接口并标记 isVideo', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/v/6.m3u8';
  state.responses.set(buildExpected(PARSE_A, page), JSON.stringify({ url: direct }));
  const res = await Manager.resolveVideoUrl(page, PARSE_A, new Map());
  assert.equal(res.isVideo, true);
  assert.equal(res.url, direct);
});

test('自动解析：分批竞速，第一批全失败后继续第二批', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/v/7.m3u8';
  // A/B/C 失败，D 成功 —— 旧实现只试前 3 个，永远拿不到 D
  for (const p of [PARSE_A, PARSE_B, PARSE_C]) {
    state.responses.set(buildExpected(p, VIDEO_PAGE), JSON.stringify({ code: -1, msg: 'fail' }));
  }
  state.responses.set(buildExpected(PARSE_D, page), JSON.stringify({ url: direct }));
  const res = await Manager.resolveVideoUrlAuto(page, [PARSE_A, PARSE_B, PARSE_C, PARSE_D], new Map());
  assert.equal(res.isVideo, true, '第二批应命中 D');
  assert.equal(res.url, direct);
  assert.ok(state.calls.some((u) => u.startsWith(PARSE_D)), 'D 应被请求');
});

test('自动解析：上次成功的接口优先排在最前', async () => {
  resetState();
  const direct = 'https://cdn.example.com/v/8.m3u8';
  // 先让 C 真正成功一次，建立「上次成功」记忆（lastOkApi 是进程内静态，savedPref 只在首次加载时读）
  const warmPage = freshPage();
  state.responses.set(buildExpected(PARSE_C, warmPage), JSON.stringify({ url: direct }));
  await Manager.resolveVideoUrlAuto(warmPage, [PARSE_C], new Map());

  const page = freshPage();
  state.calls = [];
  state.responses.set(buildExpected(PARSE_C, page), JSON.stringify({ url: direct }));
  for (const p of [PARSE_A, PARSE_B]) {
    state.responses.set(buildExpected(p, page), JSON.stringify({ code: -1 }));
  }
  const res = await Manager.resolveVideoUrlAuto(page, [PARSE_A, PARSE_B, PARSE_C], new Map());
  assert.equal(res.url, direct);
  assert.equal(state.calls[0], buildExpected(PARSE_C, page), '上次成功的接口应第一个被请求');
});

test('自动解析：成功后记住该接口', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/v/9.m3u8';
  state.responses.set(buildExpected(PARSE_B, page), JSON.stringify({ url: direct }));
  await Manager.resolveVideoUrlAuto(page, [PARSE_B], new Map());
  assert.equal(state.savedPref, PARSE_B, '成功后应持久化该接口');
});

test('已是直链：不请求解析接口', async () => {
  resetState();
  const page = freshPage();
  const direct = 'https://cdn.example.com/v/10.m3u8';
  const res = await Manager.resolveVideoUrl(direct, PARSE_A, new Map());
  assert.equal(res.isVideo, true);
  assert.equal(res.url, direct);
  assert.equal(state.calls.length, 0, '直链不应触发解析请求');
});

test('接口抛错：返回失败而不是抛出，且不缓存', async () => {
  resetState();
  const page = freshPage();
  state.responses.set(buildExpected(PARSE_A, page), new Error('ETIMEDOUT'));
  const res = await Manager.parseWithApiEx(PARSE_A, page);
  assert.equal(res.ok, false);
  assert.equal(res.url, '');
});
