/**
 * @fellow99/node-runtime 与 node-bridge 的 HAR 只声明 tablet / 2in1。
 * 本项目还要发布到 phone，安装后把两个 HAR 的 deviceTypes 补上 phone。
 * 由根 oh-package.json5 的 hooks.postInstall 自动调用，可重复执行。
 */
const fs = require('fs');
const path = require('path');

const root = process.cwd();
const targets = [
  'oh_modules/@fellow99/node-runtime/src/main/module.json',
  'oh_modules/@fellow99/node-bridge/src/main/module.json',
];

let changed = 0;
for (const rel of targets) {
  const file = path.join(root, rel);
  if (!fs.existsSync(file)) {
    console.log('[patch-device-types] skip (not installed): ' + rel);
    continue;
  }
  const raw = fs.readFileSync(file, 'utf8');
  const json = JSON.parse(raw);
  const types = json.module && json.module.deviceTypes;
  if (!Array.isArray(types)) {
    console.log('[patch-device-types] skip (no deviceTypes): ' + rel);
    continue;
  }
  if (!types.includes('phone')) {
    types.push('phone');
    fs.writeFileSync(file, JSON.stringify(json, null, 2) + '\n');
    changed++;
    console.log('[patch-device-types] phone added: ' + rel);
  } else {
    console.log('[patch-device-types] already ok: ' + rel);
  }
}
console.log('[patch-device-types] done, changed=' + changed);
