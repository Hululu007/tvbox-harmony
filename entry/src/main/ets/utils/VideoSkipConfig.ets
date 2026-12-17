/**
 * 片头片尾跳过配置。
 * 以「源 + 影片/剧集 ID」为唯一键：同一部剧的所有集共享配置；
 * 不同影片互不影响。旧版本按播放地址落盘的配置会自动读取一次并迁移。
 */
import { PreferencesUtil } from './PreferencesUtil';

export interface VideoSkipConfig {
  enabled: boolean;
  introSec: number;
  outroSec: number;
}

const PREFIX: string = 'video_skip_cfg:';

export function videoSkipKey(sourceKey: string, vodId: string): string {
  return PREFIX + sourceKey + '|' + vodId;
}

function legacyKey(sourceKey: string, vodId: string, url: string): string {
  return PREFIX + sourceKey + '|' + vodId + '|' + url;
}

function parseConfig(raw: string): VideoSkipConfig | null {
  if (raw.length === 0) { return null; }
  try {
    const obj: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
    return {
      enabled: obj['enabled'] === true,
      introSec: Number(obj['introSec'] ?? 0),
      outroSec: Number(obj['outroSec'] ?? 0)
    };
  } catch (_e) {
    return null;
  }
}

export async function loadVideoSkipConfig(sourceKey: string, vodId: string, url: string): Promise<VideoSkipConfig> {
  const fallback: VideoSkipConfig = { enabled: false, introSec: 0, outroSec: 0 };
  if (vodId.length === 0) { return fallback; }
  try {
    const raw: string = await PreferencesUtil.get(videoSkipKey(sourceKey, vodId), '');
    const cfg: VideoSkipConfig | null = parseConfig(raw);
    if (cfg !== null) { return cfg; }
    // 兼容旧版按播放地址存储的配置，读到后迁移到剧集级 key。
    if (url.length > 0) {
      const oldRaw: string = await PreferencesUtil.get(legacyKey(sourceKey, vodId, url), '');
      const oldCfg: VideoSkipConfig | null = parseConfig(oldRaw);
      if (oldCfg !== null) {
        await PreferencesUtil.put(videoSkipKey(sourceKey, vodId), JSON.stringify(oldCfg));
        return oldCfg;
      }
    }
    return fallback;
  } catch (_e) {
    return fallback;
  }
}

export async function saveVideoSkipConfig(sourceKey: string, vodId: string, _url: string, cfg: VideoSkipConfig): Promise<boolean> {
  if (vodId.length === 0) { return false; }
  return await PreferencesUtil.put(videoSkipKey(sourceKey, vodId), JSON.stringify(cfg));
}
