/**
 * EPG 电子节目单
 * 根据频道名称查找 EPG 信息并获取节目表
 */
import { httpGet } from '../utils/HttpUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { EpgInfo } from '../model/LiveChannel';

/** EPG 频道定义 */
interface EpgChannel {
  name: string;
  logo: string;
  epgId: string;
}

const EPG_API_BASE: string = 'https://epg.51zmt.top:8001';
/** 免费 DIYP 接口额度用尽后的兜底：整包 XMLTV（含两天央视/卫视节目单），每日仅拉取一次 */
const EPG_XMLTV_URL: string = 'https://dl.51zmt.top/dl/e.xml';
const EPG_TAG: string = 'EpgUtil';

export class EpgUtil {
  private static channelMap: Map<string, EpgChannel> = new Map();
  private static epgCache: Map<string, EpgInfo[]> = new Map();
  /** 服务返回「免费额度已用完」后的静默期，避免继续无效请求 */
  private static quotaBlockedUntil: number = 0;
  /** XMLTV 整包兜底缓存：key=归一化频道名 */
  private static xmltvPrograms: Map<string, EpgInfo[]> | null = null;
  private static xmltvDate: string = '';
  private static xmltvLoading: Promise<void> | null = null;
  private static xmltvFailedAt: number = 0;

  static isQuotaBlocked(): boolean {
    return Date.now() < EpgUtil.quotaBlockedUntil;
  }

  /** 频道名归一化（去清晰度后缀、空格，CCTV 统一大写） */
  static normKey(name: string): string {
    let s: string = name.replace(/高清|超清|蓝光|标清|原画|HD|FHD|UHD|4K|8K/gi, '').replace(/\s+/g, '').trim();
    const cctv: RegExpMatchArray | null = s.match(/^CCTV[-_]?(\d+\+?)/i);
    if (cctv !== null) { return 'CCTV' + cctv[1]; }
    return s.replace(/[（(].*?[)）]/g, '').replace(/[-_·]/g, '');
  }

  /** 额度用尽/请求失败时，从整包 XMLTV 里取该频道的节目单 */
  private static async fetchFromXmltv(epgId: string, date: string): Promise<EpgInfo[]> {
    await EpgUtil.ensureXmltv(date);
    const map: Map<string, EpgInfo[]> | null = EpgUtil.xmltvPrograms;
    if (map === null) { return []; }
    const key: string = EpgUtil.normKey(epgId);
    if (key.length === 0) { return []; }
    const exact: EpgInfo[] | undefined = map.get(key);
    if (exact !== undefined) { return exact; }
    // 包含匹配兜底（如「CCTV1综合」↔「CCTV1」）
    let partial: EpgInfo[] = [];
    map.forEach((list: EpgInfo[], k: string): void => {
      if (partial.length === 0 && k.length > 0 && (k.includes(key) || key.includes(k))) {
        partial = list;
      }
    });
    return partial;
  }

  private static async ensureXmltv(date: string): Promise<void> {
    if (EpgUtil.xmltvPrograms !== null && EpgUtil.xmltvDate === date) { return; }
    if (EpgUtil.xmltvPrograms !== null && EpgUtil.xmltvDate !== date) {
      EpgUtil.xmltvPrograms = null;
      EpgUtil.xmltvDate = '';
    }
    if (Date.now() - EpgUtil.xmltvFailedAt < 60 * 1000) { return; }
    if (EpgUtil.xmltvLoading !== null) {
      await EpgUtil.xmltvLoading;
      return;
    }
    EpgUtil.xmltvLoading = EpgUtil.loadXmltv(date);
    await EpgUtil.xmltvLoading;
  }

  private static async loadXmltv(date: string): Promise<void> {
    try {
      const xml: string = await httpGet(EPG_XMLTV_URL, undefined, 30000, 0);
      const map: Map<string, EpgInfo[]> = EpgUtil.parseXmltv(xml, date);
      EpgUtil.xmltvPrograms = map;
      EpgUtil.xmltvDate = date;
      hilog.info(0x0001, EPG_TAG, 'xmltv loaded: %{public}d bytes, %{public}d channels', xml.length, map.size);
    } catch (e) {
      EpgUtil.xmltvFailedAt = Date.now();
      hilog.warn(0x0001, EPG_TAG, 'xmltv load failed: %{public}s', JSON.stringify(e));
    } finally {
      EpgUtil.xmltvLoading = null;
    }
  }

  /** 解析 XMLTV（仅保留目标日期的节目） */
  static parseXmltv(xml: string, date: string): Map<string, EpgInfo[]> {
    const idToKey: Map<string, string> = new Map();
    const chRe: RegExp = /<channel\s+id="([^"]+)"[^>]*>([\s\S]*?)<\/channel>/g;
    let m: RegExpExecArray | null = chRe.exec(xml);
    while (m !== null) {
      const nameMatch: RegExpMatchArray | null = m[2].match(/<display-name[^>]*>([^<]+)<\/display-name>/);
      if (nameMatch !== null) {
        idToKey.set(m[1], EpgUtil.normKey(nameMatch[1]));
      }
      m = chRe.exec(xml);
    }
    const result: Map<string, EpgInfo[]> = new Map();
    const dateCompact: string = date.replace(/-/g, '');
    const progRe: RegExp = /<programme\s+([^>]*)>([\s\S]*?)<\/programme>/g;
    let p: RegExpExecArray | null = progRe.exec(xml);
    while (p !== null) {
      const attrs: string = p[1];
      const startM: RegExpMatchArray | null = attrs.match(/start="(\d{12,14})/);
      const stopM: RegExpMatchArray | null = attrs.match(/stop="(\d{12,14})/);
      const chM: RegExpMatchArray | null = attrs.match(/channel="([^"]+)"/);
      if (startM !== null && stopM !== null && chM !== null) {
        const s: string = startM[1];
        const e: string = stopM[1];
        const sDay: string = s.substring(0, 8);
        const eDay: string = e.substring(0, 8);
        if (sDay === dateCompact || eDay === dateCompact) {
          const titleM: RegExpMatchArray | null = p[2].match(/<title[^>]*>([\s\S]*?)<\/title>/);
          if (titleM !== null) {
            const title: string = titleM[1]
              .replace(/<!\[CDATA\[|\]\]>/g, '')
              .replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"')
              .replace(/\s*-{1,2}\s*免费使用\s*$/g, '').trim();
            if (title.length > 0 && !title.includes('暂未提供节目预告信息')) {
              const key: string = idToKey.get(chM[1]) ?? EpgUtil.normKey(chM[1]);
              const startStr: string = s.substring(8, 10) + ':' + s.substring(10, 12);
              const endStr: string = e.substring(8, 10) + ':' + e.substring(10, 12);
              let list: EpgInfo[] | undefined = result.get(key);
              if (list === undefined) {
                list = [];
                result.set(key, list);
              }
              list.push({
                title: title,
                start: EpgUtil.parseTimeStr(startStr),
                end: EpgUtil.parseTimeStr(endStr),
                startStr: startStr,
                endStr: endStr
              });
            }
          }
        }
      }
      p = progRe.exec(xml);
    }
    return result;
  }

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

    if (EpgUtil.isQuotaBlocked()) {
      const fallback: EpgInfo[] = await EpgUtil.fetchFromXmltv(epgId, date);
      if (fallback.length > 0) { EpgUtil.putCache(cacheKey, fallback); }
      return fallback;
    }
    const url: string = `${EPG_API_BASE}/api/diyp/?ch=${encodeURIComponent(epgId)}&date=${encodeURIComponent(date)}`;
    try {
      const body: string = await httpGet(url, undefined, 10000, 1);
      // 免费服务有每日请求额度：额度用完后会整段返回占位节目，检测后切 XMLTV 整包兜底并静默半小时
      if (body.includes('免费额度已用完')) {
        EpgUtil.quotaBlockedUntil = Date.now() + 30 * 60 * 1000;
        hilog.warn(0x0001, EPG_TAG, 'fetchEpg quota exhausted, fallback to xmltv');
        const fallback: EpgInfo[] = await EpgUtil.fetchFromXmltv(epgId, date);
        if (fallback.length > 0) { EpgUtil.putCache(cacheKey, fallback); }
        return fallback;
      }
      const epgList: EpgInfo[] = EpgUtil.parseEpgJson(body);
      EpgUtil.putCache(cacheKey, epgList);
      return epgList;
    } catch (e) {
      hilog.warn(0x0001, EPG_TAG, 'fetchEpg failed %{public}s: %{public}s', url, JSON.stringify(e));
      const fallback: EpgInfo[] = await EpgUtil.fetchFromXmltv(epgId, date);
      if (fallback.length > 0) { EpgUtil.putCache(cacheKey, fallback); }
      return fallback;
    }
  }

  private static putCache(cacheKey: string, list: EpgInfo[]): void {
    // 容量上限：超过 64 个日期缓存就淘汰最早的（Map 保序），避免长期运行无限增长
    const MAX: number = 64;
    if (EpgUtil.epgCache.size >= MAX) {
      const first: string | undefined = EpgUtil.epgCache.keys().next().value;
      if (first !== undefined) { EpgUtil.epgCache.delete(first); }
    }
    EpgUtil.epgCache.set(cacheKey, list);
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
        // 服务返回的标题常带「 --免费使用」等标记后缀，展示前清理掉
        const title: string = (epgObj['title'] !== undefined ? String(epgObj['title']) : '')
          .replace(/\s*-{1,2}\s*免费使用\s*$/g, '').trim();
        // 未收录频道服务端会返回整点占位节目（「精彩节目-暂未提供节目预告信息」），过滤掉以免误当成真实节目单
        if (title.includes('暂未提供节目预告信息')) {
          continue;
        }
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
      if (epg.end < epg.start) {
        // 跨天节目（如 23:29-01:08）：当前时间落在任一段都算在播
        if (now >= epg.start || now < epg.end) {
          return epg;
        }
      } else if (now >= epg.start && now < epg.end) {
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
