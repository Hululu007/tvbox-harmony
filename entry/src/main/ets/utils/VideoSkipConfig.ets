/**
 * 片头片尾跳过配置。
 * 以「剧名」或「影片/剧集 ID」任一匹配即可复用配置，忽略播放源。
 * 同一个 ID 或同一个剧名的所有集共用；旧版本按源落盘的配置会自动迁移。
 */
import { PreferencesUtil } from './PreferencesUtil';

export interface VideoSkipConfig {
  enabled: boolean;
  introSec: number;
  outroSec: number;
}

const PREFIX: string = 'video_skip_cfg:';

/** 支持纯秒数或 mm:ss / hh:mm:ss，解析失败返回 -1 */
export function parseSkipTimeInput(raw: string): number {
  const s: string = raw.trim();
  if (s.length === 0) return 0;
  if (/^\d+$/.test(s)) return Number.parseInt(s, 10);
  const parts: string[] = s.split(':');
  if (parts.length === 2 || parts.length === 3) {
    let total: number = 0;
    for (let i: number = 0; i < parts.length; i++) {
      if (!/^\d+$/.test(parts[i])) return -1;
      total = total * 60 + Number.parseInt(parts[i], 10);
    }
    return total;
  }
  return -1;
}

function idKey(vodId: string): string {
  return PREFIX + 'id:' + vodId;
}

function nameKey(title: string): string {
  return PREFIX + 'name:' + title;
}

function legacySeriesKey(sourceKey: string, vodId: string): string {
  return PREFIX + sourceKey + '|' + vodId;
}

function legacyUrlKey(sourceKey: string, vodId: string, url: string): string {
  return PREFIX + sourceKey + '|' + vodId + '|' + url;
}

function normalizeTitle(title: string): string {
  const parts: string[] = title.split(' · ');
  const result: string = (parts.length > 1 ? parts[0] : title).trim();
  return result;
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

async function migrate(cfg: VideoSkipConfig, vodId: string, title: string): Promise<void> {
  const raw: string = JSON.stringify(cfg);
  if (vodId.length > 0) { await PreferencesUtil.putFresh(idKey(vodId), raw); }
  if (title.length > 0) { await PreferencesUtil.putFresh(nameKey(title), raw); }
}

export async function loadVideoSkipConfig(sourceKey: string, vodId: string, url: string, title: string): Promise<VideoSkipConfig> {
  const fallback: VideoSkipConfig = { enabled: false, introSec: 0, outroSec: 0 };
  const cleanTitle: string = normalizeTitle(title);

  // ID 优先，其次剧名；两者都不依赖播放源。
  if (vodId.length > 0) {
    const byId: VideoSkipConfig | null = parseConfig(await PreferencesUtil.getFresh(idKey(vodId), ''));
    if (byId !== null) { return byId; }
  }
  if (cleanTitle.length > 0) {
    const byName: VideoSkipConfig | null = parseConfig(await PreferencesUtil.getFresh(nameKey(cleanTitle), ''));
    if (byName !== null) { return byName; }
  }

  // 兼容旧版按源落盘的配置，读到后迁移为 ID/剧名通用配置。
  if (vodId.length > 0) {
    const oldSeries: VideoSkipConfig | null = parseConfig(await PreferencesUtil.getFresh(legacySeriesKey(sourceKey, vodId), ''));
    if (oldSeries !== null) {
      await migrate(oldSeries, vodId, cleanTitle);
      return oldSeries;
    }
    if (url.length > 0) {
      const oldUrl: VideoSkipConfig | null = parseConfig(await PreferencesUtil.getFresh(legacyUrlKey(sourceKey, vodId, url), ''));
      if (oldUrl !== null) {
        await migrate(oldUrl, vodId, cleanTitle);
        return oldUrl;
      }
    }
  }
  return fallback;
}

export async function saveVideoSkipConfig(sourceKey: string, vodId: string, url: string, title: string, cfg: VideoSkipConfig): Promise<boolean> {
  const cleanTitle: string = normalizeTitle(title);
  const raw: string = JSON.stringify(cfg);
  let ok: boolean = false;
  if (vodId.length > 0) { ok = await PreferencesUtil.putFresh(idKey(vodId), raw) || ok; }
  if (cleanTitle.length > 0) { ok = await PreferencesUtil.putFresh(nameKey(cleanTitle), raw) || ok; }
  return ok;
}
