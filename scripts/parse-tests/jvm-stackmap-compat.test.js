// 公共池 jar stackmap 兼容策略回归：锁定真机 JVM 启动参数与 dex2jar 修复链路，防止后续改动误删
// 用法：node --test scripts/parse-tests/jvm-stackmap-compat.test.js
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '../..');
const read = (rel) => fs.readFileSync(path.join(root, rel), 'utf8');

const napi = read('entry/src/main/cpp/jvm_napi.cpp');
const jvmSpider = read('entry/src/main/ets/api/JvmSpider.ets');
const runner = read('tools/jvm-host/src/SpiderRunner.java');

test('真机 JVM 硬编码 -Xverify:none 兼容 dex2jar stackmap 缺陷', () => {
  // dex2jar(FailureRecover) 产出的 ctyl/fish/cfgspider 等第三方 jar 存在 stackmap 帧缺失；
  // 桌面 JDK17 严格校验会报 VerifyError: Expecting a stackmap frame，
  // 真机运行时必须保持 -Xverify:none，且不可用用户配置覆盖关闭。
  assert.match(napi, /std::string\s+noVerify\s*=\s*"\-Xverify:none"/);
  assert.match(napi, /addOpt\([^)]*noVerify\s*\)/);
  assert.ok(!/Xverify\s*:\s*none[\s\S]{0,80}Xverify\s*:\s*all/.test(napi));
});

test('JVM 代际与 JNIEnv 防护存在（防 DestroyJavaVM 后悬空访问）', () => {
  assert.match(napi, /g_jvmGen/);
  assert.match(napi, /t_jniEnv\.owner\s*==\s*vm\s*&&\s*t_jniEnv\.gen\s*==\s*gen/);
  assert.match(napi, /g_methodCache\.clear\(\)/);
});

test('两条 dex2jar 链路均接入 FixJarUtf8 常量池错位修复', () => {
  assert.match(runner, /FixJarUtf8\.repair\(outJarPath\)/);
  assert.match(jvmSpider, /jvm\.fixJarUtf8\(output\)/);
  assert.match(napi, /"fixJarUtf8"/);
});
