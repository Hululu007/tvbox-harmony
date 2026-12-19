/** 片头片尾跳过决策结果（时间单位：秒）。 */
export class SkipSeekDecision {
  targetSec: number = -1;
  kind: string = 'none';
  markIntroDone: boolean = false;
}

/**
 * 统一双播放器的片头片尾跳过判定。
 * 返回 targetSec >= 0 表示需要 seek；markIntroDone 表示无需跳片头、直接标记完成。
 */
export function decideSkipSeek(
  timeSec: number,
  durationSec: number,
  enabled: boolean,
  introSec: number,
  outroSec: number,
  skipIntroDone: boolean,
  skipOutroDone: boolean,
  lastSeekAt: number,
  now: number
): SkipSeekDecision {
  const decision: SkipSeekDecision = new SkipSeekDecision();
  if (!enabled || durationSec <= 0) { return decision; }
  if (now - lastSeekAt < 800) { return decision; }
  if (!skipIntroDone) {
    if (introSec > 0 && introSec < durationSec - 1 && timeSec < introSec) {
      decision.targetSec = introSec;
      decision.kind = 'intro';
      return decision;
    }
    decision.markIntroDone = true;
  }
  if (!skipOutroDone && outroSec > 0 && durationSec > outroSec + 1) {
    const start: number = durationSec - outroSec;
    if (timeSec >= start) {
      decision.targetSec = Math.max(0, durationSec - 0.5);
      decision.kind = 'outro';
    }
  }
  return decision;
}
