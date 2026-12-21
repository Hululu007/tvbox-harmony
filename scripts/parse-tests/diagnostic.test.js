const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('path');
const { loadEts } = require('./loader');

const ROOT = path.resolve(__dirname, '../..');
const D = loadEts(path.join(ROOT, 'entry/src/main/ets/api/ParseDiagnostic.ets'));

test('classifyError 覆盖六类', () => {
  assert.equal(D.classifyError('ETIMEDOUT', 0), 'timeout');
  assert.equal(D.classifyError('', 403), 'http');
  assert.equal(D.classifyError('JSON parse error', 200), 'format');
  assert.equal(D.classifyError('ReferenceError: x is not defined', 0), 'script');
  assert.equal(D.classifyError('empty list', 200), 'empty');
  assert.equal(D.classifyError('whatever', 200), 'unknown');
});

test('记录失败后汇总与列表正确', () => {
  D.clearRecords('t1');
  const t0 = Date.now() - 100;
  D.recordFail('t1', 'home', 'timeout', t0, 0);
  D.recordOk('t1', 'category', t0);
  const sum = D.summarize('t1');
  assert.match(sum, /成功 1/);
  assert.match(sum, /失败 1/);
  assert.match(sum, /最近：超时/);
  const recs = D.getSourceRecords('t1', 10);
  assert.equal(recs.length, 2);
  assert.equal(recs[0].method, 'category'); // 新的在前
  assert.equal(recs[1].kind, 'timeout');
});

test('清空只影响指定源，上限 2000 条（攒够 2200 触发裁剪）', () => {
  D.clearRecords('t1');
  D.clearRecords('t2');
  D.clearRecords('t3');
  D.recordFail('t1', 'home', 'timeout', Date.now(), 0);
  D.recordFail('t2', 'home', 'timeout', Date.now(), 0);
  D.clearRecords('t1');
  assert.equal(D.summarize('t1'), '未检测');
  assert.match(D.summarize('t2'), /失败 1/);
  for (let i = 0; i < 2200; i++) { D.recordOk('t3', 'home', Date.now()); }
  // 实现用 MAX_RECORDS(2000) + TRIM_SLACK(200) 攒批裁剪，裁剪后停在 2000~2001 之间，
  // 避免把内部精确数额写死导致实现小幅调整就红测。
  const recs = D.getSourceRecords('t3', 9999);
  assert.ok(recs.length >= 2000 && recs.length <= 2001, '记录数应被裁剪到上限附近，实际 ' + recs.length);
});
