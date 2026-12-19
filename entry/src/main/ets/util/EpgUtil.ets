/**
 * EPG 电子节目单
 * 根据频道名称查找 EPG 信息并获取节目表
 */
import { httpGet } from '../utils/HttpUtil';
import { EpgInfo } from '../model/LiveChannel';

/** EPG 频道定义 */
interface EpgChannel {
  name: string;
  logo: string;
  epgId: string;
}

const EPG_API_BASE: string = 'https://epg.112114.xyz';

export class EpgUtil {
  private static channelMap: Map<string, EpgChannel> = new Map();
  private static epgCache: Map<string, EpgInfo[]> = new Map();

  /** 初始化 EPG 频道名称映射 */
  static initChannelMap(channels: EpgChannel[]): void {
    EpgUtil.channelMap.clear();
    for (const ch of channels) {
      const names: string[] = ch.name.split(',');
      for (const n of names) {
        EpgUtil.channelMap.set(n.trim().toLowerCase(), ch);
      }
    }
  }

  /** 根据频道名获取 EPG 信息 */
  static getChannelEpgInfo(channelName: string): EpgChannel | null {
    const key: string = channelName.trim().toLowerCase();
    if (EpgUtil.channelMap.has(key)) {
      return EpgUtil.channelMap.get(key) ?? null;
    }
    // 模糊匹配: 去掉常见后缀
    const cleanName: string = channelName
      .replace(/[高清]/g, '')
      .replace(/HD|hd|4K|8K/g, '')
      .trim()
      .toLowerCase();
    if (EpgUtil.channelMap.has(cleanName)) {
      return EpgUtil.channelMap.get(cleanName) ?? null;
    }
    // 包含匹配
    // cleanName 为空时 k.includes('') 恒为 true，会返回频道表里的任意一个 —— 必须先挡住
    if (cleanName.length === 0) return null;
    const keys: string[] = Array.from(EpgUtil.channelMap.keys());
    for (const k of keys) {
      if (k.length > 0 && (k.includes(cleanName) || cleanName.includes(k))) {
        return EpgUtil.channelMap.get(k) ?? null;
      }
    }
    return null;
  }

  /** 获取频道当日节目表 */
  static async fetchEpg(epgId: string, date: string): Promise<EpgInfo[]> {
    const cacheKey: string = epgId + '_' + date;
    if (EpgUtil.epgCache.has(cacheKey)) {
      return EpgUtil.epgCache.get(cacheKey) ?? [];
    }

    const url: string = `${EPG_API_BASE}/${date}/${epgId}.json`;
    try {
      const body: string = await httpGet(url);
      const epgList: EpgInfo[] = EpgUtil.parseEpgJson(body);
      // 容量上限：超过 64 个日期缓存就淘汰最早的（Map 保序），避免长期运行无限增长
    const MAX: number = 64;
    if (EpgUtil.epgCache.size >= MAX) {
      const first: string | undefined = EpgUtil.epgCache.keys().next().value;
      if (first !== undefined) EpgUtil.epgCache.delete(first);
    }
    EpgUtil.epgCache.set(cacheKey, epgList);
      return epgList;
    } catch (_e) {
      return [];
    }
  }

  /** 解析 EPG JSON */
  static parseEpgJson(body: string): EpgInfo[] {
    const result: EpgInfo[] = [];
    try {
      const obj: Record<string, Object> = JSON.parse(body) as Record<string, Object>;
      const epgList: Object[] | undefined = obj['epg_data'] as Object[];
      if (epgList === undefined) return result;

      for (const item of epgList) {
        const epgObj: Record<string, Object> = item as Record<string, Object>;
        const startStr: string = epgObj['start'] !== undefined ? String(epgObj['start']) : '';
        const endStr: string = epgObj['end'] !== undefined ? String(epgObj['end']) : '';
        const title: string = epgObj['title'] !== undefined ? String(epgObj['title']) : '';
        if (title.length > 0) {
          result.push({
            title: title,
            start: EpgUtil.parseTimeStr(startStr),
            end: EpgUtil.parseTimeStr(endStr),
            startStr: startStr,
            endStr: endStr
          });
        }
      }
    } catch (_e) {}
    return result;
  }

  /** 将 "12:30" 转为当日毫秒数 */
  static parseTimeStr(timeStr: string): number {
    const parts: string[] = timeStr.split(':');
    if (parts.length < 2) return 0;
    const h: number = parseInt(parts[0], 10) || 0;
    const m: number = parseInt(parts[1], 10) || 0;
    return h * 3600000 + m * 60000;
  }

  /** 获取当前时间正在播出的节目 */
  static getCurrentProgram(epgList: EpgInfo[], currentTimeMs: number): EpgInfo | null {
    // 必须按本地时区取当日时间：直接对 UTC 毫秒取模会差时区偏移，
    // 东八区实际错 8 小时，节目单整段对不上
    const d: Date = new Date(currentTimeMs);
    const now: number = d.getHours() * 3600000 + d.getMinutes() * 60000 + d.getSeconds() * 1000;
    for (const epg of epgList) {
      if (now >= epg.start && now < epg.end) {
        return epg;
      }
    }
    return null;
  }

  /** 获取今天的日期字符串 (YYYY-MM-DD) */
  static getTodayStr(): string {
    const d: Date = new Date();
    const year: number = d.getFullYear();
    const month: string = String(d.getMonth() + 1).padStart(2, '0');
    const day: string = String(d.getDate()).padStart(2, '0');
    return `${year}-${month}-${day}`;
  }
}
