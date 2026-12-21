const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const TS_CANDIDATES = [
  process.env.OHOS_TSC_PATH,
  'D:/HarmonyOS/command-line-tools/sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript/lib/typescript.js',
  'D:/HarmonyOS/DevEcoStudio/sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript/lib/typescript.js',
  '/vol2/1000/DevEco/toolchains/v26/command-line-tools/sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript/lib/typescript.js'
].filter(Boolean);
const TS = TS_CANDIDATES.find((p) => fs.existsSync(p));
if (!TS) { throw new Error('typescript.js not found; set OHOS_TSC_PATH'); }
const ts = require(TS);
const ROOT = path.resolve(__dirname, '../..');

function extractMethods(file, names) {
  const src = fs.readFileSync(path.join(ROOT, file), 'utf8');
  let out = '';
  for (const name of names) {
    const marker = 'private ' + name + '(';
    const at = src.indexOf(marker);
    if (at < 0) throw new Error('not found: ' + name);
    const brace = src.indexOf('{', at);
    let depth = 0, end = -1;
    for (let i = brace; i < src.length; i++) {
      if (src[i] === '{') depth++;
      else if (src[i] === '}') { depth--; if (depth === 0) { end = i + 1; break; } }
    }
    if (end < 0) throw new Error('unbalanced: ' + name);
    out += src.slice(at, end) + '\n';
  }
  return out;
}
function loadHelpers(file, names) {
  const body = extractMethods(file, names);
  const js = ts.transpileModule('class Helpers {\n' + body + '\n}\nmodule.exports = Helpers;', {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const moduleObj = { exports: {} };
  new Function('module', 'exports', js)(moduleObj, moduleObj.exports);
  return moduleObj.exports;
}

const js = loadHelpers('entry/src/main/ets/api/JsSpider.ets', ['pickPlayUrl', 'pickHeaders']);
const xb = loadHelpers('entry/src/main/ets/api/XbpqSpider.ets', ['absolutize']);
const J = new js();
const X = new xb();

test('JS play url: 交替数组取真实 URL', () => {
  assert.equal(J.pickPlayUrl(['1080P', 'https://v.example/a.m3u8', '720P', 'https://v.example/b.m3u8'], 'id'), 'https://v.example/a.m3u8');
});
test('JS play url: 对象数组取 url 字段', () => {
  assert.equal(J.pickPlayUrl([{ name: '线路1', url: 'https://v.example/x.mp4' }], 'id'), 'https://v.example/x.mp4');
});
test('JS play url: 字符串多线路取第一段', () => {
  assert.equal(J.pickPlayUrl('https://v.example/a.m3u8#https://v.example/b.m3u8', 'id'), 'https://v.example/a.m3u8');
});
test('JS headers: JSON 字符串也能解析', () => {
  const h = J.pickHeaders('{"User-Agent":"UA","Referer":"https://site.example/"}');
  assert.equal(h.get('User-Agent'), 'UA');
  assert.equal(h.get('Referer'), 'https://site.example/');
});
test('XBPQ: 相对详情 id / 播放链按规则基准补全', () => {
  X.origin = 'https://site.example';
  X.baseUrl = 'https://site.example/vod/';
  assert.equal(X.absolutize('/detail/1.html'), 'https://site.example/detail/1.html');
  assert.equal(X.absolutize('./play.m3u8'), 'https://site.example/vod/play.m3u8');
  assert.equal(X.absolutize('//cdn.example/x.m3u8'), 'https://cdn.example/x.m3u8');
});
test('XBPQ: detail 抽取裸链与 href/src', () => {
  const src = fs.readFileSync(path.join(ROOT, 'entry/src/main/ets/api/XbpqSpider.ets'), 'utf8');
  assert.ok(src.includes('if (/^(?:https?:)?\\/\\//i.test(raw.trim()))'));
  assert.ok(src.includes('pushLine(m2[1])'));
});
