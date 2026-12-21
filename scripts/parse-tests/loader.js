/**
 * .ets 纯逻辑模块加载器（Node 测试用）
 * 只加载不含 @Component struct 的模块；组件文件请用真机验证。
 */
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

const STUBS = {
  $r: (v) => ({ __res: v }),
  getContext: () => ({ cacheDir: '/tmp', filesDir: '/tmp' }),
  AppStorage: { get: () => undefined, setOrCreate: () => {} },
  promptAction: { showToast: () => {} },
  hilog: { info: () => {}, error: () => {} }
};

function loadEts(file, seen = new Set()) {
  const abs = path.resolve(file);
  if (seen.has(abs)) { return {}; }
  seen.add(abs);
  const src = fs.readFileSync(abs, 'utf8');
  const out = ts.transpileModule(src, {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
    reportDiagnostics: false
  });
  const exportsObj = {};
  const moduleObj = { exports: exportsObj };
  const req = (id) => {
    if (id.startsWith('.')) {
      const p = path.resolve(path.dirname(abs), id) + '.ets';
      if (fs.existsSync(p)) { return loadEts(p, seen); }
    }
    // HarmonyOS 系统模块：测试中不触达，返回空对象
    if (id.startsWith('@') || id.includes('libqjs')) { return {}; }
    throw new Error('unmocked module: ' + id + ' in ' + abs);
  };
  const names = Object.keys(STUBS);
  const fn = new Function('exports', 'module', 'require', ...names, out.outputText);
  fn(exportsObj, moduleObj, req, ...names.map((n) => STUBS[n]));
  return moduleObj.exports;
}

module.exports = { loadEts, TS };
