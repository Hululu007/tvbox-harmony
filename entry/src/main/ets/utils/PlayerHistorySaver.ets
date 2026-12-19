import { HistoryRecord, HistoryRepository } from '../data/Database';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 播放历史保存器：统一双播放器的节流（同集进度变化≥2s 才写）与异常兜底。
 */
export class PlayerHistorySaver {
  private lastSavedPositionMs: number = -1;
  private lastSavedEpIndex: number = -1;

  reset(): void {
    this.lastSavedPositionMs = -1;
    this.lastSavedEpIndex = -1;
  }

  save(record: HistoryRecord, force: boolean = false): boolean {
    if (record.vodId.length === 0 || record.sourceKey.length === 0) { return false; }
    if (!force && this.lastSavedEpIndex === record.epIndex
      && Math.abs(record.position - this.lastSavedPositionMs) < 2000) {
      return false;
    }
    this.lastSavedEpIndex = record.epIndex;
    this.lastSavedPositionMs = record.position;
    HistoryRepository.save(record).catch((e: Error): void => {
      hilog.warn(0x0001, 'PLAYER_HISTORY', 'save failed: %{public}s', e.message);
    });
    return true;
  }
}
