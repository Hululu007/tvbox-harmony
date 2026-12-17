/**
 * 每个影片独立的片头片尾跳过配置。
 * key 由 源 key + 影片 id + 播放地址 组成，不同影片/剧集互不影响。
 */
import { PreferencesUtil } from './PreferencesUtil';

export interface VideoSkipConfig {
  enabled: boolean;
  introSec: number;
  outroSec: number;
}

const PREFIX: string = 'video_skip_cfg:';

export function videoSkipKey(sourceKey: string, vodId: string, url: string): string {
  return PREFIX + sourceKey + '|' + vodId + '|' + url;
}

export async function loadVideoSkipConfig(sourceKey: string, vodId: string, url: string): Promise<VideoSkipConfig> {
  const fallback: VideoSkipConfig = { enabled: false, introSec: 0, outroSec: 0 };
  if (url.length === 0) { return fallback; }
  try {
    const raw: string = await PreferencesUtil.get(videoSkipKey(sourceKey, vodId, url), '');
    if (raw.length === 0) { return fallback; }
    const obj: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
    return {
      enabled: obj['enabled'] === true,
      introSec: Number(obj['introSec'] ?? 0),
      outroSec: Number(obj['outroSec'] ?? 0)
    };
  } catch (_e) {
    return fallback;
  }
}

export async function saveVideoSkipConfig(sourceKey: string, vodId: string, url: string, cfg: VideoSkipConfig): Promise<void> {
  if (url.length === 0) { return; }
  await PreferencesUtil.put(videoSkipKey(sourceKey, vodId, url), JSON.stringify(cfg));
}
