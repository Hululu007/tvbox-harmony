// GuardSiteFallback 选择器与多模板 URL 离线回归：锁定三套 MacCMS 主题与分类/搜索模板
// 用法：node --test scripts/parse-tests/guard-site-fallback.test.js
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '../..');
const read = (rel) => fs.readFileSync(path.join(root, rel), 'utf8');

const fallback = read('entry/src/main/ets/api/GuardSiteFallback.ets');
const spider = read('entry/src/main/ets/api/GuardRuleSpider.ets');
const rule = read('entry/src/main/ets/api/GuardRule.ets');

test('覆盖 module / stui / video-card 三套 MacCMS 主题条目与名称选择器', () => {
  assert.match(fallback, /const ITEM_SEL: string = '[^']*\.module-poster-item[^']*\.stui-vodlist__box[^']*\.stui-vodlist__item[^']*\.video-card'/);
  assert.match(fallback, /const NAME_SEL: string = '[^']*\.stui-vodlist__detail h4 a[^']*\.stui-vodlist__title[^']*\.video-title'/);
  assert.match(fallback, /const REM_SEL: string = '[^']*\.pic-text[^']*\.video-episode'/);
});

test('分类链接与分类名兼容 stui / vodshow / module 导航', () => {
  assert.ok(fallback.includes('a[href*=/vodtype/]'));
  assert.ok(fallback.includes('a[href*=/vodshow/]'));
  assert.ok(fallback.includes('vodtype|vodshow'));
  assert.ok(fallback.includes('const catIdF: GuardField'));
  assert.ok(fallback.includes("const catNameF: GuardField = f('', '');"));
});

test('分类与搜索支持多模板尝试（|| 分隔）', () => {
  assert.ok(fallback.includes('/vodtype/{id}.html'));
  assert.ok(fallback.includes('/vodsearch/{wd}-------------.html'));
  assert.ok(spider.includes('private async fetchListWithTemplates'));
  assert.ok(spider.includes("tpl.split('||')"));
  assert.ok(spider.includes("url.indexOf('||') >= 0"));
  assert.ok(rule.includes("s.split('{wd}').join(encodeURIComponent(wd))"));
});
