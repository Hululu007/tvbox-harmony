/**
 * 收藏/历史封面补全服务
 * 老记录可能没有保存 pic；进入列表页时按需拉取详情补一次，并写回数据库。
 */
import { HistoryRecord, HistoryRepository, CollectRecord, CollectRepository } from '../data/Database';
import { SourceViewModel } from '../viewmodel/SourceViewModel';

const MAX_REPAIR_PER_RUN: number = 12;
const MAX_CONCURRENCY: number = 3;
const TIMEOUT_MS: number = 8000;
const attempted: Set<string> = new Set<string>();

function recordKey(sourceKey: string, vodId: string): string {
  return sourceKey + '|' + vodId;
}

async function fetchPic(sourceKey: string, vodId: string): Promise<string> {
  const key: string = recordKey(sourceKey, vodId);
  if (attempted.has(key)) return '';
  attempted.add(key);
  try {
    const info = await SourceViewModel.getDetailContent(sourceKey, [vodId], TIMEOUT_MS);
    if (info !== null && info.pic.length > 0) return info.pic;
  } catch (_e) {
  }
  return '';
}

export class CoverRepairService {
  static async repairHistory(records: HistoryRecord[], onUpdate: (rec: HistoryRecord) => void): Promise<void> {
    const targets: HistoryRecord[] = records.filter((r: HistoryRecord): boolean => r.pic.length === 0).slice(0, MAX_REPAIR_PER_RUN);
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
          const pic: string = await fetchPic(rec.sourceKey, rec.vodId);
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
    const targets: CollectRecord[] = records.filter((r: CollectRecord): boolean => r.pic.length === 0).slice(0, MAX_REPAIR_PER_RUN);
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
          const pic: string = await fetchPic(rec.sourceKey, rec.vodId);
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
