/**
 * 解析诊断 —— 按源记录每次解析的耗时与失败原因。
 *
 * 为什么需要：Spider / CspSpider / JsSpider 里大量 catch 直接吞掉异常返回空列表，
 * 用户只看到「0 条」，分不清是超时、403、格式不对还是脚本崩了。
 * 这里把失败原因、耗时、发生时间集中记录，设置页「源状态」与「源检测」共用。
 *
 * 纯逻辑模块，不 import 任何 ArkUI 模块，可在 Node 里直接单测。
 */

export type ParseFailKind = 'timeout' | 'http' | 'format' | 'script' | 'empty' | 'host_pending' | 'unknown';

export interface ParseRecord {
  sourceKey: string;
  method: string;
  ok: boolean;
  kind: ParseFailKind;
  message: string;
  costMs: number;
  at: number;
}

const records: ParseRecord[] = [];
const MAX_RECORDS: number = 2000;
const TRIM_SLACK: number = 200;
/** 每源最近一次记录：历史数组被截断后仍能给出该源结果，避免显示「未检测」 */
const latestBySource: Map<string, ParseRecord> = new Map();

/** 把异常文本归类，便于 UI 徽章显示 */
export function classifyError(err: string, status: number): ParseFailKind {
  const s: string = err.toLowerCase();
  // ETIMEDOUT 是 Node/HarmonyOS 网络层最常见的超时文本，不能漏
  if (status === 408 || status === 504 || s.indexOf('timeout') >= 0 ||
      s.indexOf('timed out') >= 0 || s.indexOf('etimedout') >= 0) {
    return 'timeout';
  }
  if (status > 0 && status !== 200 && status !== 206) {
    return 'http';
  }
  // status 恒为 0（所有 recordFail 调用点都没传真实 HTTP 码），
  // HttpUtil 抛的是 'HTTP 404: <url>' 文本。不按文本识别的话，
  // 404/403/500 全被归为 unknown → definiteDeadKeys 永远为空 → 死站过滤失效。
  if (s.indexOf('http ') >= 0 && /\b[1-5]\d{2}\b/.test(s)) {
    return 'http';
  }
  // DNS 失败 / 连接拒绝 = 确定性死站，不是网络抖动
  if (s.indexOf('enotfound') >= 0 || s.indexOf('econnrefused') >= 0 ||
      s.indexOf('name or service not known') >= 0 || s.indexOf('getaddrinfo') >= 0) {
    return 'http';
  }
  if (s.indexOf('json') >= 0 || s.indexOf('xml') >= 0 || s.indexOf('syntaxerror') >= 0) {
    return 'format';
  }
  if (s.indexOf('referenceerror') >= 0 || s.indexOf('typeerror') >= 0 || s.indexOf('not defined') >= 0) {
    return 'script';
  }
  // FishGuard 加固爬虫未获准入：返回的是占位 JSON，不是可用内容
  if (s.indexOf('hostadmission') >= 0 || s.indexOf('host_pending') >= 0 ||
      s.indexOf('加固爬虫组件未就绪') >= 0) {
    return 'host_pending';
  }
  if (s.indexOf('empty') >= 0 || s.indexOf('无数据') >= 0) {
    return 'empty';
  }
  return 'unknown';
}

export function recordFail(sourceKey: string, method: string, err: string, startMs: number, status: number): void {
  push({
    sourceKey: sourceKey,
    method: method,
    ok: false,
    kind: classifyError(err, status),
    message: err.length > 160 ? err.substring(0, 160) : err,
    costMs: Date.now() - startMs,
    at: Date.now()
  });
}

export function recordOk(sourceKey: string, method: string, startMs: number): void {
  push({
    sourceKey: sourceKey,
    method: method,
    ok: true,
    kind: 'unknown',
    message: '',
    costMs: Date.now() - startMs,
    at: Date.now()
  });
}

function push(r: ParseRecord): void {
  records.push(r);
  latestBySource.set(r.sourceKey, r);
  // 攒够一批再截断，避免每 push 一条就 splice 一次(整体前移 2000 项)
  if (records.length >= MAX_RECORDS + TRIM_SLACK) {
    records.splice(0, records.length - MAX_RECORDS);
  }
}

/** 某源最近的记录（最多 limit 条，新的在前） */
export function getSourceRecords(sourceKey: string, limit: number): ParseRecord[] {
  // 每源最新一条是最常用调用（全源状态/statusItems），直接走 O(1) 索引，
  // 不再倒序扫全 2000 条历史记录。
  if (limit === 1) {
    const latest: ParseRecord | undefined = latestBySource.get(sourceKey);
    return latest === undefined ? [] : [latest];
  }
  const out: ParseRecord[] = [];
  for (let i: number = records.length - 1; i >= 0 && out.length < limit; i--) {
    if (records[i].sourceKey === sourceKey) { out.push(records[i]); }
  }
  if (out.length === 0) {
    const latest: ParseRecord | undefined = latestBySource.get(sourceKey);
    if (latest !== undefined) out.push(latest);
  }
  return out;
}

/** 某源汇总：成功数、失败数、最近一次错误 */
export function summarize(sourceKey: string): string {
  let ok: number = 0;
  let fail: number = 0;
  let lastErr: ParseFailKind = 'unknown';
  let lastAt: number = 0;
  for (const r of records) {
    if (r.sourceKey !== sourceKey) { continue; }
    if (r.ok) { ok++; } else { fail++; }
    if (!r.ok && r.at >= lastAt) { lastAt = r.at; lastErr = r.kind; }
  }
  if (ok + fail === 0) { return '未检测'; }
  return '成功 ' + ok + ' / 失败 ' + fail + (fail > 0 ? '（最近：' + kindLabel(lastErr) + '）' : '');
}

export function kindLabel(k: ParseFailKind): string {
  switch (k) {
    case 'timeout': return '超时';
    case 'http': return 'HTTP 错误';
    case 'format': return '格式错误';
    case 'script': return '脚本异常';
    case 'empty': return '返回空';
    case 'host_pending': return '组件未就绪';
    default: return '未知错误';
  }
}

/**
 * 全源检测后决定要隐藏哪些源。
 *
 * 有可用源：隐藏所有失败源（含超时）——用户仍有内容可看，安全。
 * 无可用源：只隐藏「明确死站」（HTTP 4xx / 格式错误）——超时的保留，
 * 否则网络整体故障（飞机模式/临时断网）会把全部源隐藏，首页彻底空白。
 */
export function decideHiddenKeys(okKeys: string[], badKeys: string[], definiteDeadKeys: string[], keepKeys: string[] = []): string[] {
  if (okKeys.length > 0) {
    return badKeys.filter((k: string): boolean => keepKeys.indexOf(k) < 0);
  }
  return definiteDeadKeys.filter((k: string): boolean => keepKeys.indexOf(k) < 0);
}

export function clearRecords(sourceKey: string): void {
  for (let i: number = records.length - 1; i >= 0; i--) {
    if (records[i].sourceKey === sourceKey) { records.splice(i, 1); }
  }
  latestBySource.delete(sourceKey);
}

/** 用某线路保存的历史检测结果回填内存诊断记录（切换线路且选择「不检测」时调用） */
export function restoreRecords(items: ParseRecord[]): void {
  records.length = 0;
  latestBySource.clear();
  for (const r of items) { push(r); }
}
