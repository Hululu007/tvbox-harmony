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
/** 首页推荐来源开关：关闭豆瓣后回退显示当前源自身的推荐内容（默认关闭） */
export const PREF_HOME_DOUBAN: string = 'home_reco_douban_v2';
/** 是否叠加 TMDB 热门推荐（需已配置 TMDB API Key，默认关闭） */
export const PREF_HOME_TMDB: string = 'home_reco_tmdb_v2';
/** 是否使用百度热搜电影 / 电视剧作为首页推荐（默认关闭） */
export const PREF_HOME_BAIDU: string = 'home_reco_baidu_v2';
/** 是否使用猫眼榜单（电影 / 电视剧）作为首页推荐（默认开启） */
export const PREF_HOME_MAOYAN: string = 'home_reco_maoyan_v2';
/** 设置页修改首页推荐开关后写入，首页 onPageShow 检测到即自动刷新推荐内容 */
export const PREF_HOME_RECO_DIRTY: string = 'home_recommend_dirty';

export interface DoubanCategory {
  name: string;
  items: VodItem[];
}

const CACHE_KEY: string = 'douban_recommend_categories_v2_cache';
const CACHE_TS_KEY: string = 'douban_recommend_cache_ts';
const TMDB_CACHE_KEY: string = 'tmdb_recommend_categories_v1_cache';
const TMDB_CACHE_TS_KEY: string = 'tmdb_recommend_cache_ts';
const BAIDU_CACHE_KEY: string = 'baidu_hot_recommend_categories_v1_cache';
const BAIDU_CACHE_TS_KEY: string = 'baidu_hot_recommend_cache_ts';
const BAIDU_BOARD_BASE: string = 'https://top.baidu.com/api/board?platform=wise&tab=';
const MAOYAN_CACHE_KEY: string = 'maoyan_recommend_categories_v1_cache';
const MAOYAN_CACHE_TS_KEY: string = 'maoyan_recommend_cache_ts';
const MAOYAN_DETAIL_BASE: string = 'https://m.maoyan.com/asgard/asgardapi/mmdb/movieboard/moviedetail/fixedboard/';
/** 猫眼固定榜单 id：本周中国大陆票房榜 / 华语剧集综合评分榜 */
const MAOYAN_MOVIE_BOARD_ID: string = '56';
const MAOYAN_TV_BOARD_ID: string = '81';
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

interface BaiduHotScore {
  value?: string;
  desc?: string;
}

interface BaiduImgInfo {
  src?: string;
}

interface BaiduHotItem {
  title?: string;
  url?: string;
  desc?: string[];
  imgInfo?: BaiduImgInfo;
  hotScore?: BaiduHotScore;
  Sa?: string;
}

interface BaiduHotGroup {
  content?: BaiduHotItem[];
}

interface BaiduHotCard {
  component?: string;
  content?: BaiduHotGroup[];
}

interface BaiduBoardData {
  cards?: BaiduHotCard[];
}

interface BaiduBoardResp {
  success?: boolean;
  data?: BaiduBoardData;
}

interface MaoyanLabel {
  number?: string;
  text?: string;
}

interface MaoyanMovie {
  id?: number;
  nm?: string;
  img?: string;
  cat?: string;
  pubDesc?: string;
  rt?: string;
  label?: MaoyanLabel;
}

interface MaoyanBoardDetail {
  title?: string;
  content?: string;
  movies?: MaoyanMovie[];
}

interface MaoyanBoardResp {
  success?: boolean;
  data?: MaoyanBoardDetail;
}

/** 从 "2026-12-16 09:00中国大陆上映" / "2015-09-19 00:00:00" 提取年份 */
function parseYearOf(text: string): number {
  const m: RegExpMatchArray | null = text.match(/(19|20)\d{2}/);
  if (m === null) return 0;
  const y: number = parseInt(m[0], 10);
  return isNaN(y) ? 0 : y;
}

function parseMaoyanBoard(body: string, isMovie: boolean): VodItem[] {
  const resp: MaoyanBoardResp = JSON.parse(body) as MaoyanBoardResp;
  const detail: MaoyanBoardDetail | undefined = resp && resp.data ? resp.data : undefined;
  const movies: MaoyanMovie[] = detail && detail.movies ? detail.movies : [];
  const out: VodItem[] = [];
  const seen: Set<string> = new Set<string>();
  for (const m of movies) {
    const title: string = (m && m.nm ? m.nm : '').trim();
    if (title.length === 0 || seen.has(title)) continue;
    seen.add(title);
    const labelText: string = m && m.label
      ? ((m.label.number ?? '') + (m.label.text ?? '')).trim() : '';
    const year: number = parseYearOf((m && m.pubDesc) ?? (m && m.rt) ?? '');
    const extras: string[] = [];
    if (m && m.cat && m.cat.trim().length > 0) extras.push(m.cat.trim());
    if (m && m.pubDesc && m.pubDesc.trim().length > 0) extras.push(m.pubDesc.trim());
    out.push({
      id: 'maoyan_' + (isMovie ? 'mv_' : 'tv_') + (m && m.id !== undefined ? String(m.id) : out.length) + '_' + title,
      tid: isMovie ? 1 : 2,
      name: title,
      type: isMovie ? '电影' : '电视剧',
      pic: m && m.img ? m.img : '',
      lang: '',
      area: '',
      year: year,
      state: '',
      note: labelText.length > 0 ? labelText : '猫眼榜单',
      actor: '',
      director: '',
      des: extras.join(' / '),
      sourceKey: DOUBAN_SOURCE_KEY,
      tag: '',
      action: '',
      last: ''
    });
    if (out.length >= 10) break;
  }
  return out;
}

/** 把热搜指数格式化为简短文案（10.6万 / 9548），避免卡片角标过长 */
function formatHotValue(raw: string): string {
  const n: number = Number(raw);
  if (!Number.isFinite(n) || n <= 0) return '';
  if (n >= 10000) return (n / 10000).toFixed(1).replace(/\.0$/, '') + '万';
  return String(Math.round(n));
}

function parseBaiduHot(body: string, isMovie: boolean): VodItem[] {
  const resp: BaiduBoardResp = JSON.parse(body) as BaiduBoardResp;
  const cards: BaiduHotCard[] = resp && resp.data && resp.data.cards ? resp.data.cards : [];
  const out: VodItem[] = [];
  const seen: Set<string> = new Set<string>();
  for (const card of cards) {
    const groups: BaiduHotGroup[] = card && card.content ? card.content : [];
    for (const group of groups) {
      const items: BaiduHotItem[] = group && group.content ? group.content : [];
      for (const it of items) {
        const title: string = (it && it.title ? it.title : '').trim();
        if (title.length === 0 || seen.has(title)) continue;
        seen.add(title);
        const descs: string[] = it && it.desc ? it.desc : [];
        const hot: string = formatHotValue(
          it && it.hotScore && it.hotScore.value ? String(it.hotScore.value) : '');
        const cover: string = it && it.imgInfo && it.imgInfo.src ? it.imgInfo.src.trim() : '';
        out.push({
          id: 'baidu_' + (isMovie ? 'mv_' : 'tv_') + out.length + '_' + title,
          tid: isMovie ? 1 : 2,
          name: title,
          type: isMovie ? '电影' : '电视剧',
          pic: cover,
          lang: '',
          area: '',
          year: 0,
          state: '',
          note: hot.length > 0 ? '热搜 ' + hot : '百度热搜',
          actor: '',
          director: '',
          des: descs.join(' / '),
          sourceKey: DOUBAN_SOURCE_KEY,
          tag: '',
          action: '',
          last: ''
        });
        if (out.length >= 10) return out;
      }
    }
  }
  return out;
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
  private static baiduMemory: DoubanCategory[] | null = null;
  private static baiduInflight: Promise<DoubanCategory[]> | null = null;
  private static maoyanMemory: DoubanCategory[] | null = null;
  private static maoyanInflight: Promise<DoubanCategory[]> | null = null;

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

  /** 百度热搜推荐缓存是否新鲜（供首页跳过无效的源 homeVideoContent 请求） */
  static hasFreshBaiduCache(): boolean {
    if (DoubanRecommend.baiduMemory !== null && DoubanRecommend.baiduMemory.length > 0) return true;
    try {
      const raw: string = PreferencesUtil.getSync(BAIDU_CACHE_KEY, '');
      const ts: number = parseInt(PreferencesUtil.getSync(BAIDU_CACHE_TS_KEY, ''), 10);
      return raw.length > 0 && !isNaN(ts) && Date.now() - ts < TTL_MS;
    } catch (_e) {
      return false;
    }
  }

  /** 百度热搜电影 / 电视剧各 10 条，6 小时缓存；无需任何配置，默认来源 */
  static async getBaiduHotCategories(): Promise<DoubanCategory[]> {
    if (DoubanRecommend.baiduInflight !== null) return await DoubanRecommend.baiduInflight;
    if (DoubanRecommend.baiduMemory !== null) return DoubanRecommend.baiduMemory;
    const task: Promise<DoubanCategory[]> = DoubanRecommend.fetchBaiduHotCategories();
    DoubanRecommend.baiduInflight = task;
    try {
      const cats: DoubanCategory[] = await task;
      if (DoubanRecommend.baiduMemory === null && cats.length > 0) DoubanRecommend.baiduMemory = cats;
      return cats;
    } finally {
      DoubanRecommend.baiduInflight = null;
    }
  }

  private static async fetchBaiduHotCategories(): Promise<DoubanCategory[]> {
    try {
      const raw: string = PreferencesUtil.getSync(BAIDU_CACHE_KEY, '');
      const tsStr: string = PreferencesUtil.getSync(BAIDU_CACHE_TS_KEY, '');
      const ts: number = parseInt(tsStr, 10);
      if (raw.length > 0 && !isNaN(ts) && Date.now() - ts < TTL_MS) {
        const cached: DoubanCategory[] = JSON.parse(raw) as DoubanCategory[];
        if (cached.length > 0) return cached;
      }
    } catch (_e) {}

    const defs: Array<[string, string, boolean]> = [
      ['百度热搜电影', 'movie', true],
      ['百度热搜电视剧', 'teleplay', false]
    ];
    // 电影 / 电视剧两个榜单并发拉取
    const fetched: Array<DoubanCategory | null> = await Promise.all(
      defs.map(async (def: [string, string, boolean]): Promise<DoubanCategory | null> => {
        try {
          const headers: Map<string, string> = new Map();
          headers.set('User-Agent', 'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36');
          headers.set('Referer', 'https://top.baidu.com/');
          const body: string = await httpGet(BAIDU_BOARD_BASE + def[1], headers, 8000, 0);
          const items: VodItem[] = parseBaiduHot(body, def[2]);
          return items.length > 0 ? { name: def[0], items: items } : null;
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'fetch baidu %{public}s failed: %{public}s', def[0], JSON.stringify(e) ?? '');
          return null;
        }
      }));
    const cats: DoubanCategory[] = [];
    for (const c of fetched) { if (c !== null) cats.push(c); }
    if (cats.length > 0) {
      try {
        await PreferencesUtil.put(BAIDU_CACHE_KEY, JSON.stringify(cats));
        await PreferencesUtil.put(BAIDU_CACHE_TS_KEY, String(Date.now()));
      } catch (_e) {}
      return cats;
    }
    // 网络失败：回退旧缓存（即便过期）
    try {
      const raw: string = PreferencesUtil.getSync(BAIDU_CACHE_KEY, '');
      if (raw.length > 0) {
        const old: DoubanCategory[] = JSON.parse(raw) as DoubanCategory[];
        if (old.length > 0) return old;
      }
    } catch (_e) {}
    return [];
  }

  /** 猫眼榜单缓存是否新鲜（供首页跳过无效的源 homeVideoContent 请求） */
  static hasFreshMaoyanCache(): boolean {
    if (DoubanRecommend.maoyanMemory !== null && DoubanRecommend.maoyanMemory.length > 0) return true;
    try {
      const raw: string = PreferencesUtil.getSync(MAOYAN_CACHE_KEY, '');
      const ts: number = parseInt(PreferencesUtil.getSync(MAOYAN_CACHE_TS_KEY, ''), 10);
      return raw.length > 0 && !isNaN(ts) && Date.now() - ts < TTL_MS;
    } catch (_e) {
      return false;
    }
  }

  /** 猫眼榜单：周票房榜（电影）与华语剧集高分榜（电视剧），各 10 条，6 小时缓存 */
  static async getMaoyanCategories(): Promise<DoubanCategory[]> {
    if (DoubanRecommend.maoyanInflight !== null) return await DoubanRecommend.maoyanInflight;
    if (DoubanRecommend.maoyanMemory !== null) return DoubanRecommend.maoyanMemory;
    const task: Promise<DoubanCategory[]> = DoubanRecommend.fetchMaoyanCategories();
    DoubanRecommend.maoyanInflight = task;
    try {
      const cats: DoubanCategory[] = await task;
      if (DoubanRecommend.maoyanMemory === null && cats.length > 0) DoubanRecommend.maoyanMemory = cats;
      return cats;
    } finally {
      DoubanRecommend.maoyanInflight = null;
    }
  }

  private static async fetchMaoyanCategories(): Promise<DoubanCategory[]> {
    try {
      const raw: string = PreferencesUtil.getSync(MAOYAN_CACHE_KEY, '');
      const tsStr: string = PreferencesUtil.getSync(MAOYAN_CACHE_TS_KEY, '');
      const ts: number = parseInt(tsStr, 10);
      if (raw.length > 0 && !isNaN(ts) && Date.now() - ts < TTL_MS) {
        const cached: DoubanCategory[] = JSON.parse(raw) as DoubanCategory[];
        if (cached.length > 0) return cached;
      }
    } catch (_e) {}

    const defs: Array<[string, string, boolean]> = [
      ['猫眼电影榜', MAOYAN_MOVIE_BOARD_ID, true],
      ['猫眼电视剧榜', MAOYAN_TV_BOARD_ID, false]
    ];
    const fetched: Array<DoubanCategory | null> = await Promise.all(
      defs.map(async (def: [string, string, boolean]): Promise<DoubanCategory | null> => {
        try {
          const headers: Map<string, string> = new Map();
          headers.set('User-Agent', 'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36');
          headers.set('Referer', 'https://m.maoyan.com/asgard/board/aggregation');
          const url: string = MAOYAN_DETAIL_BASE + def[1] + '.json?ci=1&limit=10&offset=0';
          const body: string = await httpGet(url, headers, 8000, 0);
          const items: VodItem[] = parseMaoyanBoard(body, def[2]);
          return items.length > 0 ? { name: def[0], items: items } : null;
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'fetch maoyan %{public}s failed: %{public}s', def[0], JSON.stringify(e) ?? '');
          return null;
        }
      }));
    const cats: DoubanCategory[] = [];
    for (const c of fetched) { if (c !== null) cats.push(c); }
    if (cats.length > 0) {
      try {
        await PreferencesUtil.put(MAOYAN_CACHE_KEY, JSON.stringify(cats));
        await PreferencesUtil.put(MAOYAN_CACHE_TS_KEY, String(Date.now()));
      } catch (_e) {}
      return cats;
    }
    try {
      const raw: string = PreferencesUtil.getSync(MAOYAN_CACHE_KEY, '');
      if (raw.length > 0) {
        const old: DoubanCategory[] = JSON.parse(raw) as DoubanCategory[];
        if (old.length > 0) return old;
      }
    } catch (_e) {}
    return [];
  }

  /** 按开关聚合首页推荐来源：猫眼榜单（默认）+ 百度热搜 + 豆瓣 + 可选 TMDB，任一启用且有数据即返回 */
  static async getHomeCategories(doubanOn: boolean, tmdbOn: boolean,
    baiduOn: boolean = false, maoyanOn: boolean = true): Promise<DoubanCategory[]> {
    const wantTmdb: boolean = tmdbOn && DoubanRecommend.isTmdbConfigured();
    if (!doubanOn && !wantTmdb && !baiduOn && !maoyanOn) return [];
    const jobs: Array<Promise<DoubanCategory[]>> = [];
    // 百度热搜、猫眼榜单排在最前，作为首页推荐的默认首选来源
    if (baiduOn) jobs.push(DoubanRecommend.getBaiduHotCategories());
    if (maoyanOn) jobs.push(DoubanRecommend.getMaoyanCategories());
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
