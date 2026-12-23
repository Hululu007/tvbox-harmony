/**
 * 全源检测耗时持久化
 *
 * 全源检测（SettingsPage.scanKeys）在内存中记录每个源 home 解析耗时，
 * 但进程重启后丢失。这里把「源 key -> 耗时 ms」落盘，供首页源选择列表
 * 显示耗时并按从快到慢排序，帮助用户直接挑最快的源。
 */
import { PreferencesUtil } from './PreferencesUtil';
import { SourceBean } from '../model/SourceBean';

const KEY_SCAN_COST: string = 'source_scan_cost_ms_v1';

/** 格式化耗时：毫秒级显示 ms，秒级显示 s，避免菜单里出现 75000ms 这种长串 */
export function formatScanCost(ms: number): string {
  if (!Number.isFinite(ms) || ms <= 0) return '';
  if (ms < 1000) return Math.round(ms) + 'ms';
  return (ms / 1000).toFixed(1) + 's';
}

/** 读取已持久化的耗时表（异常时返回空表，不影响首页） */
export function getSourceScanCosts(): Map<string, number> {
  const out: Map<string, number> = new Map<string, number>();
  try {
    const raw: string = PreferencesUtil.getSync(KEY_SCAN_COST, '');
    if (raw.length === 0) return out;
    const obj: Record<string, number> = JSON.parse(raw) as Record<string, number>;
    for (const k of Object.keys(obj)) {
      const v: number = Number(obj[k]);
      if (Number.isFinite(v) && v > 0) out.set(k, v);
    }
  } catch (_e) {}
  return out;
}

/**
 * 合并写入本轮检测耗时：本轮成功的源覆盖旧值，本轮未跑到/失败的源保留旧值。
 * 全源检测分批（supplement）时只在最终轮调用，这里仍用合并避免误删历史记录。
 */
export async function saveSourceScanCosts(costs: Map<string, number>): Promise<void> {
  const merged: Map<string, number> = getSourceScanCosts();
  costs.forEach((v: number, k: string): void => { merged.set(k, v); });
  const obj: Record<string, number> = {};
  merged.forEach((v: number, k: string): void => { obj[k] = v; });
  try { await PreferencesUtil.put(KEY_SCAN_COST, JSON.stringify(obj)); } catch (_e) {}
}

/**
 * 整表覆盖写入：切换线路并回放该线路历史检测结果时，用保存的耗时表替换当前线路数据。
 */
export async function replaceSourceScanCosts(costs: Record<string, number>): Promise<void> {
  const obj: Record<string, number> = {};
  for (const k of Object.keys(costs)) {
    const v: number = Number(costs[k]);
    if (Number.isFinite(v) && v > 0) { obj[k] = v; }
  }
  try { await PreferencesUtil.put(KEY_SCAN_COST, JSON.stringify(obj)); } catch (_e) {}
}

/**
 * 按耗时从快到慢排序源列表；无耗时记录的源排在末尾并保持原顺序。
 * 使用传入的 costMap，避免每次刷新菜单都重新解析 JSON。
 */
export function sortSourcesByScanCost(sources: SourceBean[], costMap: Map<string, number>): SourceBean[] {
  const out: SourceBean[] = sources.slice();
  out.sort((a: SourceBean, b: SourceBean): number => {
    const ca: number = costMap.get(a.key) ?? Number.MAX_SAFE_INTEGER;
    const cb: number = costMap.get(b.key) ?? Number.MAX_SAFE_INTEGER;
    if (ca !== cb) return ca - cb;
    return 0;
  });
  return out;
}
