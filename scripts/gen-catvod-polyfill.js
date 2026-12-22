#!/usr/bin/env node
/**
 * 从 entry/src/main/cpp/catvod_fetch_polyfill.js 生成 catvod_fetch_polyfill.inc。
 * native 通过 #include 把该 C 字符串写入沙箱，再由 Node --require 预加载。
 * 修改 polyfill js 后必须执行本脚本，否则真机仍运行旧版本。
 */
const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '..');
const src = path.join(root, 'entry/src/main/cpp/catvod_fetch_polyfill.js');
const dst = path.join(root, 'entry/src/main/cpp/catvod_fetch_polyfill.inc');

const js = fs.readFileSync(src, 'utf8');
const esc = js
  .replace(/\\/g, '\\\\')
  .replace(/"/g, '\\"')
  .replace(/\r/g, '')
  .replace(/\n/g, '\\n');

fs.writeFileSync(dst, '#pragma once\nstatic const char kCatvodFetchPolyfill[] = "' + esc + '";\n');
console.log('generated', path.relative(root, dst));
