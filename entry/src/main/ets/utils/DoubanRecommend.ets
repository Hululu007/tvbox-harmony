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
import { KEY_TMDB } from './RichMediaMeta';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VodItem } from '../model/Movie';

export const DOUBAN_SOURCE_KEY: string = '__DOUBAN__';
/** 首页推荐来源开关：关闭豆瓣后回退显示当前源自身的推荐内容 */
export const PREF_HOME_DOUBAN: string = 'home_douban_recommend';
/** 是否叠加 TMDB 热门推荐（需已配置 TMDB API Key） */
export const PREF_HOME_TMDB: string = 'home_tmdb_recommend';

export interface DoubanCategory {
  name: string;
  items: VodItem[];
}

const CACHE_KEY: string = 'douban_recommend_categories_v2_cache';
const CACHE_TS_KEY: string = 'douban_recommend_cache_ts';
const TMDB_CACHE_KEY: string = 'tmdb_recommend_categories_v1_cache';
const TMDB_CACHE_TS_KEY: string = 'tmdb_recommend_cache_ts';
const TTL_MS: number = 6 * 60 * 60 * 1000;
const TMDB_IMAGE_BASE: string = 'https://image.tmdb.org/t/p/w500';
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

interface TmdbSubject {
  id: number;
  title?: string;
  name?: string;
  vote_average?: number;
  poster_path?: string;
}

interface TmdbResp {
  results: TmdbSubject[];
}

interface TmdbCategoryDef {
  name: string;
  path: string;
  isMovie: boolean;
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
  // 内存缓存 + in-flight 去重：HomePage 的 JVM 就绪重试/切源/onPageShow 可能并发调用，
  // 之前会各自串行拉取 6 个豆瓣接口，既慢又浪费流量。
  private static memoryCache: DoubanCategory[] | null = null;
  private static inflight: Promise<DoubanCategory[]> | null = null;

  /** 推荐页分组：热门电影 / 热门剧集 / 高分电影 / 高分剧集，每组 10 条。6 小时缓存。 */
  static async getCategories(): Promise<DoubanCategory[]> {
    if (DoubanRecommend.inflight !== null) return await DoubanRecommend.inflight;
    if (DoubanRecommend.memoryCache !== null) return DoubanRecommend.memoryCache;
    const task: Promise<DoubanCategory[]> = DoubanRecommend.fetchCategories();
    DoubanRecommend.inflight = task;
    try {
      const cats: DoubanCategory[] = await task;
      if (DoubanRecommend.memoryCache === null && cats.length > 0) DoubanRecommend.memoryCache = cats;
      return cats;
    } finally {
      DoubanRecommend.inflight = null;
    }
  }

  private static async fetchCategories(): Promise<DoubanCategory[]> {
    try {
      const raw: string = await PreferencesUtil.get(CACHE_KEY, '');
      const tsStr: string = await PreferencesUtil.get(CACHE_TS_KEY, '');
      const ts: number = parseInt(tsStr, 10);
      if (raw.length > 0 && !isNaN(ts) && Date.now() - ts < TTL_MS) {
        const cached: DoubanCategory[] = JSON.parse(raw) as DoubanCategory[];
        if (cached.length > 0) return cached;
      }
    } catch (_e) {}

    // 豆瓣 tv 没有「豆瓣高分」标签（返回 0 条），用有数据的综艺/纪录片/动画电影替代。
    // 每组 10 条，全部实测有数据。
    const catDefs: Array<[string, string, boolean]> = [
      ['热门电影', 'https://movie.douban.com/j/search_subjects?type=movie&tag=%E7%83%AD%E9%97%A8&sort=recommend&page_limit=10&page_start=0', true],
      ['热门电视剧', 'https://movie.douban.com/j/search_subjects?type=tv&tag=%E7%83%AD%E9%97%A8&sort=recommend&page_limit=10&page_start=0', false],
      ['高分电影', 'https://movie.douban.com/j/search_subjects?type=movie&tag=%E8%B1%86%E7%93%A3%E9%AB%98%E5%88%86&sort=recommend&page_limit=10&page_start=0', true],
      ['综艺', 'https://movie.douban.com/j/search_subjects?type=tv&tag=%E7%BB%BC%E8%89%BA&sort=recommend&page_limit=10&page_start=0', false],
      ['动画电影', 'https://movie.douban.com/j/search_subjects?type=movie&tag=%E5%8A%A8%E7%94%BB&sort=recommend&page_limit=10&page_start=0', true],
      ['纪录片', 'https://movie.douban.com/j/search_subjects?type=tv&tag=%E7%BA%AA%E5%BD%95%E7%89%87&sort=recommend&page_limit=10&page_start=0', false]
    ];
    // 6 组并发拉取：原来串行 await，任一超时会成倍拖慢首页推荐区
    const fetched: Array<DoubanCategory | null> = await Promise.all(
      catDefs.map(async (def: [string, string, boolean]): Promise<DoubanCategory | null> => {
        try {
          const headers: Map<string, string> = new Map();
          headers.set('User-Agent', 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15');
          headers.set('Referer', 'https://movie.douban.com/');
          const body: string = await httpGet(def[1], headers, 8000, 0);
          return { name: def[0], items: parseSubjects(body, def[2]) };
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'fetch %{public}s failed: %{public}s', def[0], JSON.stringify(e) ?? '');
          return null;
        }
      }));
    const cats: DoubanCategory[] = [];
    for (const c of fetched) { if (c !== null) cats.push(c); }
    if (cats.length > 0) {
      try {
        await PreferencesUtil.put(CACHE_KEY, JSON.stringify(cats));
        await PreferencesUtil.put(CACHE_TS_KEY, String(Date.now()));
      } catch (_e) {}
      return cats;
    }
    try {
      const raw: string = await PreferencesUtil.get(CACHE_KEY, '');
      if (raw.length > 0) {
        const old: DoubanCategory[] = JSON.parse(raw) as DoubanCategory[];
        if (old.length > 0) return old;
      }
    } catch (_e) {}
    return [];
  }

  /** 同步判断豆瓣推荐缓存是否新鲜（供首页跳过无效的源 homeVideoContent 请求） */
  static hasFreshCache(): boolean {
    if (DoubanRecommend.memoryCache !== null && DoubanRecommend.memoryCache.length > 0) return true;
    try {
      const raw: string = PreferencesUtil.getSync(CACHE_KEY, '');
      const ts: number = parseInt(PreferencesUtil.getSync(CACHE_TS_KEY, ''), 10);
      return raw.length > 0 && !isNaN(ts) && Date.now() - ts < TTL_MS;
    } catch (_e) {
      return false;
    }
  }

  /** 是否已在「设置-拓展」配置 TMDB API Key（TMDB 推荐复用该 Key） */
  static isTmdbConfigured(): boolean {
    try {
      return PreferencesUtil.getSync(KEY_TMDB, '').trim().length > 0;
    } catch (_e) {
      return false;
    }
  }

  /** TMDB 推荐缓存是否新鲜（供首页跳过无效的源 homeVideoContent 请求） */
  static hasFreshTmdbCache(): boolean {
    try {
      const raw: string = PreferencesUtil.getSync(TMDB_CACHE_KEY, '');
      const ts: number = parseInt(PreferencesUtil.getSync(TMDB_CACHE_TS_KEY, ''), 10);
      return raw.length > 0 && !isNaN(ts) && Date.now() - ts < TTL_MS;
    } catch (_e) {
      return false;
    }
  }

  /**
   * TMDB 热门推荐：趋势电影 / 趋势剧集 / 高分电影，各 10 条，6 小时缓存。
   * 复用设置页已有的 TMDB API Key，不额外申请资质；条目 sourceKey 仍标记为
   * DOUBAN_SOURCE_KEY，点击时与豆瓣推荐一样走「按片名跨源搜索」，避免进入无播放源的详情页。
   */
  static async getTmdbCategories(): Promise<DoubanCategory[]> {
    const key: string = PreferencesUtil.getSync(KEY_TMDB, '').trim();
    if (key.length === 0) return [];
    try {
      const raw: string = PreferencesUtil.getSync(TMDB_CACHE_KEY, '');
      const ts: number = parseInt(PreferencesUtil.getSync(TMDB_CACHE_TS_KEY, ''), 10);
      if (raw.length > 0 && !isNaN(ts) && Date.now() - ts < TTL_MS) {
        const cached: DoubanCategory[] = JSON.parse(raw) as DoubanCategory[];
        if (cached.length > 0) return cached;
      }
    } catch (_e) {}

    // api.tmdb.org 国内可达（实测 ~1s），api.themoviedb.org 常超时，作为兜底
    const tmdbHosts: string[] = ['https://api.tmdb.org/3/', 'https://api.themoviedb.org/3/'];
    const defs: TmdbCategoryDef[] = [
      { name: 'TMDB 热门电影', path: 'trending/movie/week?language=zh-CN', isMovie: true },
      { name: 'TMDB 热门剧集', path: 'trending/tv/week?language=zh-CN', isMovie: false },
      { name: 'TMDB 高分电影', path: 'movie/top_rated?language=zh-CN&page=1', isMovie: true }
    ];
    const fetched: Array<DoubanCategory | null> = await Promise.all(
      defs.map(async (def: TmdbCategoryDef): Promise<DoubanCategory | null> => {
        let body: string = '';
        for (const host of tmdbHosts) {
          try {
            const sep: string = def.path.includes('?') ? '&' : '?';
            body = await httpGet(host + def.path + sep + 'api_key=' + encodeURIComponent(key),
              new Map<string, string>(), 8000, 0);
            if (body.length > 0) break;
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'fetch TMDB %{public}s via %{public}s failed: %{public}s',
              def.name, host, JSON.stringify(e) ?? '');
          }
        }
        if (body.length === 0) return null;
        try {
          const obj: TmdbResp = JSON.parse(body) as TmdbResp;
          const items: VodItem[] = [];
          for (const s of obj.results ?? []) {
            const title: string = ((def.isMovie ? s.title : s.name) ?? '').trim();
            if (title.length === 0) continue;
            const score: number = Number(s.vote_average ?? 0);
            const rate: string = score > 0 ? score.toFixed(1) : '';
            items.push({
              id: 'tmdb_' + String(s.id ?? title),
              tid: def.isMovie ? 1 : 2,
              name: title,
              type: def.isMovie ? '电影' : '电视剧',
              pic: (s.poster_path ?? '').length > 0 ? TMDB_IMAGE_BASE + s.poster_path : '',
              lang: '',
              area: '',
              year: 0,
              state: '',
              note: rate.length > 0 ? 'TMDB ' + rate : 'TMDB 热门',
              actor: '',
              director: '',
              des: '',
              sourceKey: DOUBAN_SOURCE_KEY,
              tag: '',
              action: '',
              last: ''
            });
            if (items.length >= 10) break;
          }
          return items.length > 0 ? { name: def.name, items: items } : null;
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'fetch TMDB %{public}s failed: %{public}s', def.name, JSON.stringify(e) ?? '');
          return null;
        }
      }));
    const cats: DoubanCategory[] = [];
    for (const c of fetched) { if (c !== null) cats.push(c); }
    if (cats.length > 0) {
      try {
        await PreferencesUtil.put(TMDB_CACHE_KEY, JSON.stringify(cats));
        await PreferencesUtil.put(TMDB_CACHE_TS_KEY, String(Date.now()));
      } catch (_e) {}
    }
    return cats;
  }

  /** 按开关聚合首页推荐来源：豆瓣 + 可选 TMDB，任一启用且有数据即返回 */
  static async getHomeCategories(doubanOn: boolean, tmdbOn: boolean): Promise<DoubanCategory[]> {
    const wantTmdb: boolean = tmdbOn && DoubanRecommend.isTmdbConfigured();
    if (!doubanOn && !wantTmdb) return [];
    const jobs: Array<Promise<DoubanCategory[]>> = [];
    if (doubanOn) jobs.push(DoubanRecommend.getCategories());
    if (wantTmdb) jobs.push(DoubanRecommend.getTmdbCategories());
    const parts: DoubanCategory[][] = await Promise.all(jobs);
    const out: DoubanCategory[] = [];
    for (const part of parts) { for (const c of part) out.push(c); }
    return out;
  }

  /** 扁平化接口（兼容旧调用方） */
  static async getRecommend(): Promise<VodItem[]> {
    const cats: DoubanCategory[] = await DoubanRecommend.getCategories();
    const all: VodItem[] = [];
    for (const cat of cats) {
      for (const item of cat.items) all.push(item);
    }
    return all;
  }
}
