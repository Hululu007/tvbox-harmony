/**
 * JS 脚本护栏 —— 防止脚本源把 App 带崩。
 *
 * 背景：clun.top/box.json 这类订阅里有 drpy 引擎脚本和 jsjiami.com.v6
 * 深度混淆脚本，直接丢进 libqjs_napi.so 的 QuickJS 会在 native 层崩溃
 * （SIGSEGV，ArkTS try/catch 拦不住）。这里在把脚本交给 qjs 之前做两件事：
 *   1. 去掉 ESM import（QuickJS 是 JS_EVAL_TYPE_GLOBAL，不认 import）
 *   2. 拒绝已知高风险脚本（混淆 / 超过阈值）
 *
 * 纯字符串逻辑，不 import 任何 ArkUI / native 模块，可在 Node 里单测。
 */

const MAX_SCRIPT_CHARS: number = 524288;

/**
 * 去掉 ESM import 语句，保留动态 import('x') 调用。
 * 必须覆盖 `import x from"y"`（`from` 后无空格）和 `import"y"` 两种写法：
 * clun.top 的 drpy2.min.js 把 8 条 import 拼在同一行，按行锚定的正则漏掉 2 条。
 */
export function stripEsImports(code: string): string {
  let s: string = code;
  // import x from"y" / import{foo}from"y" / import * as x from"y"
  s = s.replace(/import\s*[^;]{0,120}?\s*from\s*['"][^'"]+['"]\s*;?/g, '');
  // import"y" / import 'y'
  s = s.replace(/import\s*['"][^'"]+['"]\s*;?/g, '');
  return s;
}

/** 返回拒绝原因；空串表示脚本可以交给 QuickJS */
export function unsafeScriptReason(code: string): string {
  if (code.length > MAX_SCRIPT_CHARS) {
    return '脚本过大(' + String(code.length) + '字符)';
  }
  if (code.toLowerCase().indexOf('jsjiami') >= 0) {
    return 'jsjiami 深度混淆脚本';
  }
  return '';
}
