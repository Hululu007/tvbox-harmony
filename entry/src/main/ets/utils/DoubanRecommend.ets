/**
 * DoubanRecommend - 首页「推荐」统一数据源。
 *
 * 不依赖用户配置的具体影视源：所有源显示同一份豆瓣热门电影/电视剧，
 * 避免某些源 home() 无数据导致推荐页空白。点击这类条目时进入搜索页按片名跨源搜索。
 *
 * 使用 6 小时本地缓存，网络失败时回退到旧缓存。
 */
import { httpGet } from './HttpUtil';
import { PreferencesUtil } from './PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VodItem } from '../model/Movie';

export const DOUBAN_SOURCE_KEY: string = '__DOUBAN__';

const CACHE_KEY: string = 'douban_recommend_cache';
const CACHE_TS_KEY: string = 'douban_recommend_cache_ts';
const TTL_MS: number = 6 * 60 * 60 * 1000;
const DOMAIN: number = 0x0001;
const TAG: string = 'DoubanRecommend';

interface DoubanSubject {
  id: string;
  title: string;
  rate: string;
  cover: string;
}

interface DoubanResp {
  subjects: DoubanSubject[];
}

function toVodItem(s: DoubanSubject, isMovie: boolean): VodItem | null {
  const title: string = (s.title ?? '').trim();
  if (title.length === 0) return null;
  return {
    id: 'db_' + (s.id ?? title),
    tid: isMovie ? 1 : 2,
    name: title,
    type: isMovie ? '电影' : '电视剧',
    pic: (s.cover ?? '').replace(/\\\//g, '/'),
    lang: '',
    area: '',
    year: 0,
    state: '',
    note: (s.rate && s.rate.length > 0 ? '豆瓣 ' + s.rate : '豆瓣热门'),
    actor: '',
    director: '',
    des: '',
    sourceKey: DOUBAN_SOURCE_KEY,
    tag: '',
    action: '',
    last: ''
  };
}

function parseSubjects(body: string, isMovie: boolean): VodItem[] {
  const obj: DoubanResp = JSON.parse(body) as DoubanResp;
  const list: VodItem[] = [];
  if (obj && obj.subjects) {
    for (const s of obj.subjects) {
      const item: VodItem | null = toVodItem(s, isMovie);
      if (item !== null) list.push(item);
    }
  }
  return list;
}

export class DoubanRecommend {
  /** 优先读缓存（6 小时），缓存无效则联网拉取电影+电视剧热门并写回 */
  static async getRecommend(): Promise<VodItem[]> {
    try {
      const raw: string = await PreferencesUtil.get(CACHE_KEY, '');
      const tsStr: string = await PreferencesUtil.get(CACHE_TS_KEY, '');
      const ts: number = parseInt(tsStr, 10);
      if (raw.length > 0 && !isNaN(ts) && Date.now() - ts < TTL_MS) {
        const cached: VodItem[] = JSON.parse(raw) as VodItem[];
        if (cached.length > 0) return cached;
      }
    } catch (_e) {}

    const merged: VodItem[] = [];
    const seen: Set<string> = new Set<string>();
    const targets: Array<[string, boolean]> = [
      ['https://movie.douban.com/j/search_subjects?type=movie&tag=%E7%83%AD%E9%97%A8&sort=recommend&page_limit=20&page_start=0', true],
      ['https://movie.douban.com/j/search_subjects?type=tv&tag=%E7%83%AD%E9%97%A8&sort=recommend&page_limit=20&page_start=0', false]
    ];
    for (const t of targets) {
      try {
        const headers: Map<string, string> = new Map();
        headers.set('User-Agent', 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15');
        headers.set('Referer', 'https://movie.douban.com/');
        const body: string = await httpGet(t[0], headers);
        for (const item of parseSubjects(body, t[1])) {
          if (seen.has(item.name)) continue;
          seen.add(item.name);
          merged.push(item);
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'fetch failed: %{public}s', JSON.stringify(e) ?? '');
      }
    }
    if (merged.length > 0) {
      try {
        await PreferencesUtil.put(CACHE_KEY, JSON.stringify(merged));
        await PreferencesUtil.put(CACHE_TS_KEY, String(Date.now()));
      } catch (_e) {}
      return merged;
    }
    // 网络失败：回退到过期缓存
    try {
      const raw: string = await PreferencesUtil.get(CACHE_KEY, '');
      if (raw.length > 0) {
        const old: VodItem[] = JSON.parse(raw) as VodItem[];
        if (old.length > 0) return old;
      }
    } catch (_e) {}
    return [];
  }
}
