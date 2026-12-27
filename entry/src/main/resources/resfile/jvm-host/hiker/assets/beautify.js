/**
 * 宿主内置 beautify.js（对应 hiker://assets/beautify.js）。
 *
 * 部分规则（如磁力君.简的 configs 页）在首次初始化时会执行：
 *   $.hiker.window = {};
 *   eval.call(null, fetch('hiker://assets/beautify.js'));
 *   window.js_beautify(fnBody)
 * 用于把函数体重新格式化后落盘。宿主只需要一个等价的字符串返回实现，
 * 保证不抛 ReferenceError 且代码文本语义不变。
 */
(function (root) {
  var fn = function js_beautify(source, options) {
    return source == null ? '' : String(source);
  };
  if (root) root.js_beautify = fn;
  try {
    var g = (function () { return this; })();
    if (g) g.js_beautify = fn;
  } catch (e) {}
})(typeof window !== 'undefined' ? window : this);
