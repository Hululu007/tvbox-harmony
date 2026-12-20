/**
 * 收藏/历史封面补全服务
 * 老记录可能没有保存 pic，或只有相对路径/无效地址；进入列表页时按需拉取详情补一次，
 * 详情拿不到再按名称搜索列表兜底（很多 XBPQ / Guard 网站详情页不返回封面），并写回数据库。
 */
import { HistoryRecord, HistoryRepository, CollectRecord, CollectRepository } from '../data/Database';
import { SourceViewModel } from '../viewmodel/SourceViewModel';
import { getApiConfig } from '../api/ApiConfig';

const MAX_REPAIR_PER_RUN: number = 24;
const MAX_CONCURRENCY: number = 4;
const TIMEOUT_MS: number = 8000;
const RETRY_COOLDOWN_MS: number = 5 * 60 * 1000;

/** 失败也记录尝试时间，冷却期内跳过：避免前 N 条失败记录把后面的空封面饿死 */
const attemptedAt: Map<string, number> = new Map<string, number>();

function recordKey(sourceKey: string, vodId: string): string {
  return sourceKey + '|' + vodId;
}

function isUsablePic(pic: string): boolean {
  const p: string = pic.trim();
  return /^https?:\/\//i.test(p) || p.startsWith('data:image/');
}

function normalizePic(raw: string, sourceKey: string): string {
  let s: string = raw.trim();
  if (s.length === 0) return '';
  let suffix: string = '';
  const at: number = s.indexOf('@');
  if (at > 8) {
    suffix = s.substring(at);
    s = s.substring(0, at);
  }
  if (s.startsWith('//')) {
    s = 'https:' + s;
  } else if (s.startsWith('/')) {
    try {
      const bean = getApiConfig().getSource(sourceKey);
      if (bean !== null) {
        const apiUrl: string = bean.api.trim();
        const m: RegExpExecArray | null = /^https?:\/\/[^\/]+/.exec(apiUrl);
        if (m !== null) {
          s = m[0] + s;
        } else {
          const om: RegExpExecArray | null = /https?:\/\/[^\/\s"']+/.exec(bean.ext);
          if (om !== null) s = om[0] + s;
        }
      }
    } catch (_e) {}
  }
  if (!isUsablePic(s)) return '';
  return s + suffix;
}

function canAttempt(key: string, now: number): boolean {
  const prev: number | undefined = attemptedAt.get(key);
  if (prev === undefined) return true;
  return now - prev >= RETRY_COOLDOWN_MS;
}

function pruneAttempted(now: number): void {
  if (attemptedAt.size <= 600) return;
  for (const key of Array.from(attemptedAt.keys())) {
    const t: number = attemptedAt.get(key) ?? 0;
    if (now - t >= RETRY_COOLDOWN_MS) attemptedAt.delete(key);
  }
  if (attemptedAt.size > 600) attemptedAt.clear();
}

async function fetchPic(sourceKey: string, vodId: string, name: string): Promise<string> {
  const key: string = recordKey(sourceKey, vodId);
  const now: number = Date.now();
  if (!canAttempt(key, now)) return '';
  attemptedAt.set(key, now);
  pruneAttempted(now);
  try {
    const info = await SourceViewModel.getDetailContent(sourceKey, [vodId], TIMEOUT_MS);
    if (info !== null) {
      const fixed: string = normalizePic(info.pic, sourceKey);
      if (fixed.length > 0) return fixed;
    }
  } catch (_e) {}
  const kw: string = name.trim();
  if (kw.length === 0) return '';
  try {
    const res = await SourceViewModel.searchContent(sourceKey, kw, false, 1, TIMEOUT_MS, 0);
    let fallback: string = '';
    for (const item of res.videoList) {
      if (item.pic.length === 0) continue;
      const fixed: string = normalizePic(item.pic, sourceKey);
      if (fixed.length === 0) continue;
      if (item.id === vodId) return fixed;
      if (fallback.length === 0 && item.name === name) fallback = fixed;
    }
    return fallback;
  } catch (_e2) {
    return '';
  }
}

export class CoverRepairService {
  static needsRepair(pic: string): boolean {
    return !isUsablePic(pic);
  }

  static async repairHistory(records: HistoryRecord[], onUpdate: (rec: HistoryRecord) => void): Promise<void> {
    const now: number = Date.now();
    const targets: HistoryRecord[] = records
      .filter((r: HistoryRecord): boolean => CoverRepairService.needsRepair(r.pic) && canAttempt(recordKey(r.sourceKey, r.vodId), now))
      .slice(0, MAX_REPAIR_PER_RUN);
    if (targets.length === 0) return;
    let cursor: number = 0;
    const workers: Promise<void>[] = [];
    const count: number = Math.min(MAX_CONCURRENCY, targets.length);
    for (let w: number = 0; w < count; w++) {
      workers.push((async (): Promise<void> => {
        while (true) {
          const index: number = cursor;
          cursor++;
          if (index >= targets.length) break;
          const rec: HistoryRecord = targets[index];
          const pic: string = await fetchPic(rec.sourceKey, rec.vodId, rec.name);
          if (pic.length === 0) continue;
          await HistoryRepository.updatePic(rec.vodId, rec.sourceKey, pic);
          rec.pic = pic;
          onUpdate(rec);
        }
      })());
    }
    await Promise.all(workers);
  }

  static async repairCollect(records: CollectRecord[], onUpdate: (rec: CollectRecord) => void): Promise<void> {
    const now: number = Date.now();
    const targets: CollectRecord[] = records
      .filter((r: CollectRecord): boolean => CoverRepairService.needsRepair(r.pic) && canAttempt(recordKey(r.sourceKey, r.vodId), now))
      .slice(0, MAX_REPAIR_PER_RUN);
    if (targets.length === 0) return;
    let cursor: number = 0;
    const workers: Promise<void>[] = [];
    const count: number = Math.min(MAX_CONCURRENCY, targets.length);
    for (let w: number = 0; w < count; w++) {
      workers.push((async (): Promise<void> => {
        while (true) {
          const i: number = cursor;
          cursor++;
          if (i >= targets.length) break;
          const rec: CollectRecord = targets[i];
          const pic: string = await fetchPic(rec.sourceKey, rec.vodId, rec.name);
          if (pic.length === 0) continue;
          await CollectRepository.updatePic(rec.vodId, rec.sourceKey, pic);
          rec.pic = pic;
          onUpdate(rec);
        }
      })());
    }
    await Promise.all(workers);
  }
}
