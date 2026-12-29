/**
 * 按需下载 + 内容校验测试。
 * 验证 validateJsContent 能拦住 HTML 错误页 / Loading 页，放行正常 JS。
 */
const fs = require('fs');
const path = require('path');
const assert = require('assert');

// JsSpider 含 @Component 相关的 ArkUI import，不能直接 require；
// 用正则抠出纯函数 + 简单的类型剥离（这个函数只用了 string 注解）
const src = fs.readFileSync(path.join(__dirname, '../../entry/src/main/ets/api/JsSpider.ets'), 'utf8');
const start = src.indexOf('function validateJsContent');
const end = src.indexOf('/** 写缓存', start);
assert(start >= 0 && end > start, 'validateJsContent 未找到');
const fnSrc = src.slice(start, end)
  .replace(/: string/g, '')
  .replace(/export /g, '');
const validate = new Function('console', `${fnSrc}; return validateJsContent;`)(
  { warn: () => {} }
);

let pass = 0;
function check(name, actual, expected) {
  assert.strictEqual(actual, expected, name);
  console.log(`  ✓ ${name}`);
  pass++;
}

console.log('validateJsContent 测试:');
check('正常 JS 放行', validate('function home(){return "list"}', 'u'), 'function home(){return "list"}');
check('var 声明放行', validate('var rule = {host:"x"};', 'u'), 'var rule = {host:"x"};');
check('import 声明放行', validate('import cheerio from "assets://cheerio";', 'u'), 'import cheerio from "assets://cheerio";');
check('HTML 文档拦截', validate('<!DOCTYPE html><html><body>404</body></html>', 'u'), '');
check('Loading 反爬页拦截', validate('<html><head><title>Loading...</title></head></html>', 'u'), '');
check('纯文本拦截', validate('Not Found', 'u'), '');
check('空内容拦截', validate('', 'u'), '');

// 接线检查（JsSpider 已重构为统一 loadEngineScript 入口：磁盘/网络下载均过 validateJsContent）
check('统一加载入口校验', src.includes('const valid: string = validateJsContent(downloaded, url);'), true);
check('drpy 站点脚本调用校验', src.includes('siteCode = await this.loadEngineScript(extUrl, false)'), true);
check('引擎脚本入口校验', src.includes('let engineCode: string = await this.loadEngineScript(this.siteApi, true)'), true);

// 无打包脚本
const RAW = path.join(__dirname, '../../entry/src/main/resources/rawfile/js/scripts');
check('未打包第三方脚本', fs.existsSync(RAW), false);

console.log(`\n通过 ${pass}/${pass}`);
