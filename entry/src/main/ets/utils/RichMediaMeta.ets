/**
 * 详情页富元数据：doubaninfo → Bangumi → TMDB → OMDb 逐级兜底。
 * 全部失败时返回 null，详情页仍展示原始解析结果。
 */
import { httpGet, httpPost, formatError, httpRaceGet, httpRacePost } from './HttpUtil';
import { META_DOH, bestEndpointSync } from './MetaNetworkProbe';
import { PreferencesUtil } from './PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';

/** 元数据请求统一走 DoH，绕开本地 DNS 污染 */
async function metaGet(url: string, headers?: Map<string, string>, timeoutMs: number = 20000,
  retries: number = 2): Promise<string> {
  return await httpGet(url, headers, timeoutMs, retries, META_DOH);
}
async function metaPost(url: string, body?: string, headers?: Map<string, string>, timeoutMs: number = 20000,
  retries: number = 2): Promise<string> {
  return await httpPost(url, body, headers, timeoutMs, retries, META_DOH);
}
async function metaRaceGet(urls: string[], headers?: Map<string, string>, timeoutMs: number = 6000): Promise<string> {
  return await httpRaceGet(urls, headers, timeoutMs, META_DOH);
}
async function metaRacePost(urls: string[], body: string, headers?: Map<string, string>, timeoutMs: number = 6000): Promise<string> {
  return await httpRacePost(urls, body, headers, timeoutMs, META_DOH);
}

function orderedHosts(key: string, defaults: string[]): string[] {
  const best: string = bestEndpointSync(key, '');
  if (best.length === 0) return defaults;
  return [best].concat(defaults.filter((h: string): boolean => h !== best));
}


/** Bangumi 官方域名在国内常被 DNS 污染；按顺序尝试可达的公开镜像 */
const BANGUMI_HOSTS: string[] = [
  'https://bgmapi.anibt.net',
  'https://api.bgm.lat',
  'https://api.bgm.tv'
];
/** 网络抖动保护：全部域名失败后冷却 60s，避免每开一页都卡十几秒 */
const BANGUMI_FAIL_COOLDOWN_MS: number = 60 * 1000;
let bangumiFailedUntil: number = 0;
/** 元数据获取失败负缓存：同一影片 60s 内不再重试整条链路 */
const metaMissUntil: Map<string, number> = new Map<string, number>();

const DOMAIN: number = 0x0001;
const TAG: string = 'RichMediaMeta';
export const KEY_DOUBANINFO: string = 'doubaninfo_api_key';
export const KEY_TMDB: string = 'tmdb_api_key';
export const KEY_OMDB: string = 'omdb_api_key';
export const KEY_BANGUMI: string = 'bangumi_access_token';
export const KEY_META_FETCH: string = 'meta_fetch_enabled';
export const KEY_SRC_DOUBANINFO: string = 'meta_src_doubaninfo_enabled';
export const KEY_SRC_TMDB: string = 'meta_src_tmdb_enabled';
export const KEY_SRC_OMDB: string = 'meta_src_omdb_enabled';
export const KEY_SRC_BANGUMI: string = 'meta_src_bangumi_enabled';
const IMG_BASE: string = 'https://image.tmdb.org/t/p/';
// api.tmdb.org 国内可达（实测 ~1s）；api.themoviedb.org 常超时（实测 20s+），放后面兜底。
const TMDB_HOSTS: string[] = ['https://api.tmdb.org/3/', 'https://api.themoviedb.org/3/'];
/** 上次成功的 TMDB 域名，下次直接用，避免每次都撞死域名等超时 */
let tmdbLastGoodHost: string = '';
const CACHE_PREFIX: string = 'rich_meta_cache_';
const CACHE_INDEX: string = 'rich_meta_cache_index';
const CACHE_TTL_MS: number = 7 * 24 * 60 * 60 * 1000;

export class RichCast {
  name: string = '';
  character: string = '';
  image: string = '';
  role: string = '';
  /** TMDB person id；为空时点击详情会退化为按姓名搜索 */
  id: string = '';
}

export class RichCompany {
  name: string = '';
  logo: string = '';
  /** TMDB company id；为空时点击详情会退化为按名称搜索 */
  id: string = '';
}

/** 演员/导演详情（TMDB /person/{id}） */
export class PersonDetail {
  id: string = '';
  name: string = '';
  image: string = '';
  biography: string = '';
  birthday: string = '';
  deathday: string = '';
  placeOfBirth: string = '';
  department: string = '';
  alsoKnownAs: string = '';
  knownFor: string[] = [];
}

/** 制作方详情（TMDB /company/{id}） */
export class CompanyDetail {
  id: string = '';
  name: string = '';
  logo: string = '';
  description: string = '';
  headquarters: string = '';
  homepage: string = '';
  parentCompany: string = '';
}

export class RichSimilar {
  title: string = '';
  year: string = '';
  poster: string = '';
  rating: string = '';
  overview: string = '';
}

export class RichParental {
  label: string = '';
  level: string = '';
  detail: string = '';
}

export class RichMediaMeta {
  origin: string = ''; // doubaninfo / bangumi / tmdb / omdb
  title: string = '';
  originalTitle: string = '';
  year: string = '';
  region: string = '';
  language: string = '';
  duration: string = '';
  summary: string = '';
  poster: string = '';
  backdrop: string = '';
  genres: string[] = [];
  doubanRating: string = '';
  doubanVotes: string = '';
  tmdbRating: string = '';
  tmdbVotes: string = '';
  imdbRating: string = '';
  imdbVotes: string = '';
  imdbId: string = '';
  doubanId: string = '';
  bangumiId: string = '';
  bangumiRating: string = '';
  bangumiVotes: string = '';
  shortComment: string = '';
  releaseDate: string = '';
  rtRating: string = '';
  metacriticRating: string = '';
  tmdbId: string = '';
  tmdbType: string = '';
  cast: RichCast[] = [];
  directors: string[] = [];
  writers: string[] = [];
  companies: RichCompany[] = [];
  trailerUrl: string = '';
  trailerCover: string = '';
  trailerTitle: string = '';
  backdrops: string[] = [];
  posters: string[] = [];
  logos: string[] = [];
  similar: RichSimilar[] = [];
  parental: RichParental[] = [];
  certification: string = '';
}

function str(v: Object | undefined | null): string {
  if (v === undefined || v === null) return '';
  if (typeof v === 'string') return (v as string).trim();
  if (typeof v === 'number' || typeof v === 'boolean') return String(v);
  return '';
}

function arr(v: Object | undefined | null): Object[] {
  if (v !== undefined && v !== null && Array.isArray(v)) return v as Object[];
  return [];
}

function rec(v: Object | undefined | null): Record<string, Object> {
  if (v !== undefined && v !== null && typeof v === 'object' && !Array.isArray(v)) {
    return v as Record<string, Object>;
  }
  return {};
}

function strList(v: Object | undefined | null): string[] {
  const out: string[] = [];
  for (const item of arr(v)) {
    const s: string = str(item);
    if (s.length > 0) out.push(s);
  }
  return out;
}

function cleanCharacter(raw: string): string {
  let s: string = raw.trim();
  if (s.startsWith('(') && s.endsWith(')')) s = s.substring(1, s.length - 1).trim();
  if (s.startsWith('饰 ')) s = s.substring(2).trim();
  if (s.startsWith('饰')) s = s.substring(1).trim();
  return s;
}

function cleanPersonName(raw: string): string {
  return raw.trim().replace(/\s+/g, ' ');
}

function imageUrl(pathOrUrl: string, size: string): string {
  const v: string = pathOrUrl.trim();
  if (v.length === 0) return '';
  if (v.startsWith('http://') || v.startsWith('https://')) return v;
  if (v.startsWith('/')) return IMG_BASE + size + v;
  return v;
}

function addUnique(list: string[], value: string): void {
  const v: string = value.trim();
  if (v.length > 0 && list.indexOf(v) < 0) list.push(v);
}

function dbHeaders(): Map<string, string> {
  const h: Map<string, string> = new Map();
  h.set('User-Agent', 'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36');
  h.set('Referer', 'https://doubaninfo.com/');
  return h;
}

function tmdbHeaders(): Map<string, string> {
  const h: Map<string, string> = new Map();
  h.set('User-Agent', 'okhttp/3.15');
  return h;
}

async function tmdbGet(pathWithQuery: string, key: string, timeout: number): Promise<string> {
  // 按上次成功域名优先排序，避免每次都先撞不通的域名白等超时
  const defaults: string[] = orderedHosts('tmdb', TMDB_HOSTS);
  const hosts: string[] = tmdbLastGoodHost.length > 0
    ? [tmdbLastGoodHost].concat(defaults.filter((h: string): boolean => h !== tmdbLastGoodHost))
    : defaults;
  for (const host of hosts) {
    const url: string = host + pathWithQuery + (pathWithQuery.indexOf('?') >= 0 ? '&' : '?') +
      'api_key=' + encodeURIComponent(key.trim());
    try {
      const body: string = await metaGet(url, tmdbHeaders(), timeout, 1);
      tmdbLastGoodHost = host;  // 记住可用域名
      return body;
    } catch (_e) {
      // 下一个域名继续尝试
    }
  }
  throw new Error('TMDB unavailable');
}

function cacheKey(title: string, year: number): string {
  return CACHE_PREFIX + encodeURIComponent(title.trim().toLowerCase()) + '_' + String(year);
}

async function loadDiskCache(key: string): Promise<RichMediaMeta | null> {
  let raw: string = '';
  try {
    raw = await PreferencesUtil.get(key, '');
  } catch (_e) { return null; }
  if (raw.length === 0) return null;
  try {
    const box: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
    const savedAt: number = Number(box['time']);
    if (!isFinite(savedAt) || Date.now() - savedAt > CACHE_TTL_MS) { return null; }
    const metaRaw: string = str(box['meta']);
    if (metaRaw.length === 0) return null;
    return JSON.parse(metaRaw) as RichMediaMeta;
  } catch (_e) { return null; }
}

async function saveDiskCache(key: string, meta: RichMediaMeta): Promise<void> {
  try {
    const box: Record<string, Object> = {};
    box['time'] = Date.now();
    box['meta'] = JSON.stringify(meta);
    await PreferencesUtil.put(key, JSON.stringify(box));

    let index: string[] = [];
    try {
      const rawIndex: string = await PreferencesUtil.get(CACHE_INDEX, '');
      if (rawIndex.length > 0) index = JSON.parse(rawIndex) as string[];
    } catch (_e) {}
    if (index.indexOf(key) < 0) index.push(key);
    while (index.length > 30) {
      const old: string | undefined = index.shift();
      if (old !== undefined) { await PreferencesUtil.delete(old); }
    }
    await PreferencesUtil.put(CACHE_INDEX, JSON.stringify(index));
  } catch (_e) {}
}

function firstDataObj(raw: Object): Record<string, Object> {
  if (Array.isArray(raw)) {
    for (const item of raw as Object[]) {
      const r: Record<string, Object> = rec(item);
      if (r['success'] !== false && (str(r['title']).length > 0 || str(r['chinese_title']).length > 0)) {
        return r;
      }
    }
    return {};
  }
  const root: Record<string, Object> = rec(raw);
  const data: Record<string, Object> = rec(root['data']);
  if (str(data['title']).length > 0 || str(data['chinese_title']).length > 0) return data;
  return root;
}

async function fetchDoubanInfo(title: string, year: number, key: string): Promise<RichMediaMeta | null> {
  const query: string = title + (year > 0 ? ' ' + String(year) : '');
  const base: string = bestEndpointSync('doubaninfo', 'https://doubaninfo.com');
  const url: string = base + '/api/v1_douban.php?key=' + encodeURIComponent(key.trim()) +
    '&url=' + encodeURIComponent(query);
  let body: string = '';
  try {
    body = await metaGet(url, dbHeaders(), 12000, 1);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'doubaninfo request failed: %{public}s', formatError(e));
    return null;
  }
  let raw: Object;
  try {
    raw = JSON.parse(body) as Object;
  } catch (_e) {
    hilog.warn(DOMAIN, TAG, 'doubaninfo invalid json');
    return null;
  }
  const item: Record<string, Object> = firstDataObj(raw);
  if (item['success'] === false || (str(item['title']).length === 0 && str(item['chinese_title']).length === 0)) {
    return null;
  }
  const meta: RichMediaMeta = new RichMediaMeta();
  meta.origin = 'doubaninfo';
  const cnTitle: string = str(item['chinese_title']);
  const fullTitle: string = str(item['title']);
  meta.title = cnTitle.length > 0 ? cnTitle : (fullTitle.length > 0 ? fullTitle : title);
  meta.originalTitle = str(item['original_title']);
  meta.year = str(item['year']) || (year > 0 ? String(year) : '');
  meta.region = str(item['region']);
  meta.language = str(item['language']);
  meta.duration = str(item['runtime']) || str(item['duration']);
  meta.summary = str(item['summary']) || str(item['description']);
  meta.poster = str(item['poster']) || str(item['cover']) || str(item['dbposter']);
  meta.backdrop = str(item['backdrop_path']) || meta.poster;
  meta.genres = strList(item['genre']);
  meta.doubanRating = str(item['douban_rating']) || str(item['douban_rating_average']);
  meta.doubanVotes = str(item['douban_votes']);
  meta.tmdbRating = str(item['tmdb_rating']) || str(item['tmdb_rating_average']);
  meta.tmdbVotes = str(item['tmdb_votes']);
  meta.imdbRating = str(item['imdb_rating']);
  meta.imdbVotes = str(item['imdb_votes']);
  meta.imdbId = str(item['imdb_id']);
  meta.doubanId = str(item['douban_id']) || str(item['id']) || extractDoubanId(str(item['douban_url']));
  meta.tmdbId = str(item['tmdb_id']);
  meta.tmdbType = str(item['tmdb_type']);
  meta.trailerUrl = str(item['trailer_url']);
  meta.trailerCover = str(item['trailer_cover']);
  if (meta.poster.length > 0) addUnique(meta.posters, meta.poster);
  if (meta.backdrop.length > 0) addUnique(meta.backdrops, meta.backdrop);

  // 演员/导演：优先 full_celebrities（带头像），否则回退字符串数组
  const full: Record<string, Object> = rec(item['full_celebrities']);
  let castFromFull: RichCast[] = [];
  const directorList: string[] = [];
  const writerList: string[] = [];
  Object.keys(full).forEach((k: string): void => {
    const list: Object[] = arr(full[k]);
    const isActor: boolean = k.indexOf('演员') >= 0 || k.indexOf('Cast') >= 0 || k.indexOf('cast') >= 0;
    const isDirector: boolean = k.indexOf('导演') >= 0 || k.indexOf('Director') >= 0 || k.indexOf('director') >= 0;
    const isWriter: boolean = k.indexOf('编剧') >= 0 || k.indexOf('Writer') >= 0 || k.indexOf('writer') >= 0;
    for (const rawObj of list) {
      const o: Record<string, Object> = rec(rawObj);
      const name: string = cleanPersonName(str(o['name']));
      if (name.length === 0) continue;
      if (isDirector) addUnique(directorList, name);
      if (isWriter) addUnique(writerList, name);
      if (isActor) {
        const c: RichCast = new RichCast();
        c.name = name;
        c.character = cleanCharacter(str(o['character']));
        c.image = str(o['image']);
        c.role = '演员';
        castFromFull.push(c);
      }
    }
  });
  if (castFromFull.length === 0) {
    for (const entry of strList(item['cast'])) {
      const idx: number = entry.indexOf(' (饰 ');
      const c: RichCast = new RichCast();
      c.name = cleanPersonName(idx >= 0 ? entry.substring(0, idx) : entry);
      c.character = idx >= 0 ? cleanCharacter(entry.substring(idx + 1)) : '';
      c.role = '演员';
      castFromFull.push(c);
    }
  }
  meta.cast = castFromFull.slice(0, 24);
  if (directorList.length === 0) {
    for (const d of strList(item['director'])) addUnique(directorList, cleanPersonName(d));
  }
  if (writerList.length === 0) {
    for (const w of strList(item['writer'])) addUnique(writerList, cleanPersonName(w));
  }
  meta.directors = directorList;
  meta.writers = writerList;
  for (const rawComp of arr(item['production_companies'])) {
    const c: Record<string, Object> = rec(rawComp);
    const name: string = str(c['name']);
    if (name.length === 0) continue;
    const comp: RichCompany = new RichCompany();
    comp.name = name;
    comp.id = str(c['id']);
    comp.logo = imageUrl(str(c['logo_path']), 'w300');
    meta.companies.push(comp);
  }
  return meta;
}

function tmdbImage(path: string, size: string): string {
  return imageUrl(path, size);
}

function parseTmdbCredits(meta: RichMediaMeta, detail: Record<string, Object>): void {
  const credits: Record<string, Object> = rec(detail['credits']);
  if (meta.cast.length === 0) {
    for (const rawC of arr(credits['cast'])) {
      const c: Record<string, Object> = rec(rawC);
      const name: string = str(c['name']);
      if (name.length === 0) continue;
      const rc: RichCast = new RichCast();
      rc.name = name;
      rc.character = str(c['character']);
      rc.image = tmdbImage(str(c['profile_path']), 'w185');
      rc.role = '演员';
      rc.id = str(c['id']);
      meta.cast.push(rc);
      if (meta.cast.length >= 24) break;
    }
  }
  if (meta.directors.length === 0) {
    for (const rawC of arr(credits['crew'])) {
      const c: Record<string, Object> = rec(rawC);
      if (str(c['job']) === 'Director' || str(c['job']) === 'Series Director') {
        addUnique(meta.directors, str(c['name']));
      }
    }
  }
  if (meta.writers.length === 0) {
    for (const rawC of arr(credits['crew'])) {
      const c: Record<string, Object> = rec(rawC);
      const job: string = str(c['job']);
      if (job === 'Writer' || job === 'Screenplay' || job === 'Teleplay') {
        addUnique(meta.writers, str(c['name']));
      }
    }
  }
}

function parseTmdbImages(meta: RichMediaMeta, detail: Record<string, Object>): void {
  const images: Record<string, Object> = rec(detail['images']);
  for (const b of arr(images['backdrops'])) {
    const p: string = str(rec(b)['file_path']);
    if (p.length > 0) addUnique(meta.backdrops, tmdbImage(p, 'w780'));
    if (meta.backdrops.length >= 12) break;
  }
  for (const p of arr(images['posters'])) {
    const path: string = str(rec(p)['file_path']);
    if (path.length > 0) addUnique(meta.posters, tmdbImage(path, 'w500'));
    if (meta.posters.length >= 12) break;
  }
  for (const l of arr(images['logos'])) {
    const path: string = str(rec(l)['file_path']);
    if (path.length > 0) addUnique(meta.logos, tmdbImage(path, 'w300'));
    if (meta.logos.length >= 12) break;
  }
}

function parseTmdbVideos(meta: RichMediaMeta, detail: Record<string, Object>): void {
  if (meta.trailerUrl.length > 0) return;
  const videos: Record<string, Object> = rec(detail['videos']);
  let chosenKey: string = '';
  let chosenName: string = '';
  let fallbackKey: string = '';
  let fallbackName: string = '';
  for (const rawV of arr(videos['results'])) {
    const v: Record<string, Object> = rec(rawV);
    const site: string = str(v['site']);
    const type: string = str(v['type']);
    const key: string = str(v['key']);
    if (key.length === 0) continue;
    if (site === 'YouTube' && (type === 'Trailer' || type === 'Teaser')) {
      if (fallbackKey.length === 0) { fallbackKey = key; fallbackName = str(v['name']); }
      if (type === 'Trailer' && chosenKey.length === 0) { chosenKey = key; chosenName = str(v['name']); }
    }
  }
  const finalKey: string = chosenKey.length > 0 ? chosenKey : fallbackKey;
  if (finalKey.length > 0) {
    meta.trailerUrl = 'https://www.youtube.com/watch?v=' + finalKey;
    meta.trailerTitle = chosenKey.length > 0 ? chosenName : fallbackName;
    meta.trailerCover = 'https://img.youtube.com/vi/' + finalKey + '/hqdefault.jpg';
  }
}

function parseTmdbSimilar(meta: RichMediaMeta, detail: Record<string, Object>): void {
  if (meta.similar.length > 0) return;
  let source: Object = detail['recommendations'];
  const recs: Record<string, Object> = rec(source);
  let results: Object[] = arr(recs['results']);
  if (results.length === 0) results = arr(rec(detail['similar'])['results']);
  const selfTitle: string = meta.title.trim().toLowerCase();
  for (const rawS of results) {
    const s: Record<string, Object> = rec(rawS);
    const title: string = str(s['title']) || str(s['name']);
    if (title.length === 0 || title.trim().toLowerCase() === selfTitle) continue;
    const item: RichSimilar = new RichSimilar();
    item.title = title;
    const date: string = str(s['release_date']) || str(s['first_air_date']);
    item.year = date.length >= 4 ? date.substring(0, 4) : '';
    item.poster = tmdbImage(str(s['poster_path']), 'w342');
    const rating: string = str(s['vote_average']);
    const rn: number = Number(rating);
    item.rating = isFinite(rn) && rn > 0 ? rn.toFixed(1) : '';
    item.overview = str(s['overview']);
    meta.similar.push(item);
    if (meta.similar.length >= 12) break;
  }
}

function parseTmdbCertification(meta: RichMediaMeta, detail: Record<string, Object>): void {
  let cert: string = '';
  for (const rawR of arr(rec(detail['release_dates'])['results'])) {
    const r: Record<string, Object> = rec(rawR);
    const iso: string = str(r['iso_3166_1']);
    for (const rawD of arr(r['release_dates'])) {
      const d: Record<string, Object> = rec(rawD);
      const c: string = str(d['certification']);
      if (c.length > 0) {
        cert = c;
        if (iso === 'US') break;
      }
    }
    if (cert.length > 0 && iso === 'US') break;
  }
  if (cert.length === 0) {
    for (const rawR of arr(rec(detail['content_ratings'])['results'])) {
      const r: Record<string, Object> = rec(rawR);
      const rating: string = str(r['rating']);
      if (rating.length > 0) {
        cert = rating;
        if (str(r['iso_3166_1']) === 'US') break;
      }
    }
  }
  if (cert.length > 0) {
    meta.certification = cert;
    const p: RichParental = new RichParental();
    p.label = '影视分级';
    p.level = cert;
    p.detail = 'TMDB 发行分级';
    meta.parental.push(p);
  }
}

function parseTmdbDetail(meta: RichMediaMeta, detail: Record<string, Object>, isTv: boolean): void {
  const title: string = str(detail['title']) || str(detail['name']);
  if (meta.title.length === 0 && title.length > 0) meta.title = title;
  if (meta.originalTitle.length === 0) {
    meta.originalTitle = str(detail['original_title']) || str(detail['original_name']);
  }
  if (meta.year.length === 0) {
    const date: string = str(detail['release_date']) || str(detail['first_air_date']);
    if (date.length >= 4) meta.year = date.substring(0, 4);
  }
  if (meta.region.length === 0) {
    meta.region = strList(detail['origin_country']).concat(strList(detail['production_countries'])).join(' / ');
  }
  if (meta.language.length === 0) meta.language = str(detail['original_language']);
  if (meta.duration.length === 0) {
    const mins: string = str(detail['runtime']);
    if (mins.length > 0 && mins !== '0') meta.duration = mins + '分钟';
  }
  if (meta.summary.length === 0) meta.summary = str(detail['overview']);
  const posterPath: string = str(detail['poster_path']);
  const backdropPath: string = str(detail['backdrop_path']);
  // 【高清海报替换】doubaninfo 主源带来的 poster 常是 doubanio 的 s_ratio_poster（约 270px 低清），
  // backdrop 又直接用这张低清竖图兜底。若在 TMDB enrich 时只按"字段为空"补图，高清 w780/w1280
  // 只会进 backdrops/posters 数组（图库用），而详情页顶部大图读取的单数字段仍是低清图——
  // 表现就是"刮削后没替换高清海报"。这里判断到低清兜底图时主动用 TMDB 高清图升级。
  const oldPoster: string = meta.poster;
  const lowResPoster: boolean = oldPoster.length === 0 ||
    oldPoster.includes('s_ratio_poster') || oldPoster.includes('doubanio.com');
  const fallbackBackdrop: boolean = meta.backdrop.length === 0 ||
    meta.backdrop === oldPoster || meta.backdrop.includes('s_ratio_poster') ||
    meta.backdrop.includes('doubanio.com');
  if (lowResPoster && posterPath.length > 0) meta.poster = tmdbImage(posterPath, 'w780');
  if (fallbackBackdrop && backdropPath.length > 0) meta.backdrop = tmdbImage(backdropPath, 'w1280');
  if (meta.genres.length === 0) {
    for (const g of arr(detail['genres'])) {
      addUnique(meta.genres, str(rec(g)['name']));
    }
  }
  const vote: string = str(detail['vote_average']);
  const vn: number = Number(vote);
  if (meta.tmdbRating.length === 0 && isFinite(vn) && vn > 0) meta.tmdbRating = vn.toFixed(1);
  if (meta.tmdbVotes.length === 0) meta.tmdbVotes = str(detail['vote_count']);
  if (meta.imdbId.length === 0) meta.imdbId = str(rec(detail['external_ids'])['imdb_id']);
  if (meta.tmdbId.length === 0) meta.tmdbId = str(detail['id']);
  if (meta.tmdbType.length === 0) meta.tmdbType = isTv ? 'tv' : 'movie';
  if (meta.poster.length > 0) addUnique(meta.posters, meta.poster);
  if (meta.backdrop.length > 0) addUnique(meta.backdrops, meta.backdrop);
  parseTmdbCredits(meta, detail);
  parseTmdbImages(meta, detail);
  parseTmdbVideos(meta, detail);
  parseTmdbSimilar(meta, detail);
  parseTmdbCertification(meta, detail);
  if (meta.companies.length === 0) {
    for (const rawC of arr(detail['production_companies'])) {
      const c: Record<string, Object> = rec(rawC);
      const name: string = str(c['name']);
      if (name.length === 0) continue;
      const comp: RichCompany = new RichCompany();
      comp.name = name;
      comp.id = str(c['id']);
      comp.logo = tmdbImage(str(c['logo_path']), 'w300');
      meta.companies.push(comp);
      if (meta.companies.length >= 6) break;
    }
  }
}

async function fetchTmdbDetail(id: string, mediaType: string, key: string): Promise<RichMediaMeta | null> {
  const type: string = mediaType === 'tv' ? 'tv' : 'movie';
  const path: string = type + '/' + encodeURIComponent(id) + '?language=zh-CN' +
    '&append_to_response=credits,videos,images,similar,release_dates,content_ratings,external_ids' +
    '&include_image_language=zh,en,null';
  let body: string = '';
  try {
    body = await tmdbGet(path, key, 10000);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'tmdb detail failed: %{public}s', formatError(e));
    return null;
  }
  let raw: Object;
  try {
    raw = JSON.parse(body) as Object;
  } catch (_e) { return null; }
  const detail: Record<string, Object> = rec(raw);
  if (detail['status_code'] !== undefined || detail['success'] === false) return null;
  const meta: RichMediaMeta = new RichMediaMeta();
  meta.origin = 'tmdb';
  meta.tmdbId = str(detail['id']);
  meta.tmdbType = type;
  const title: string = str(detail['title']) || str(detail['name']);
  meta.title = title;
  parseTmdbDetail(meta, detail, type === 'tv');
  if (meta.title.length === 0) return null;
  return meta;
}

async function searchTmdb(title: string, year: number, key: string): Promise<RichMediaMeta | null> {
  let path: string = 'search/multi?language=zh-CN&query=' + encodeURIComponent(title) + '&include_adult=false';
  if (year > 0) path += '&year=' + String(year);
  let body: string = '';
  try {
    body = await tmdbGet(path, key, 8000);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'tmdb search failed: %{public}s', formatError(e));
    return null;
  }
  let raw: Object;
  try { raw = JSON.parse(body) as Object; } catch (_e) { return null; }
  let results: Object[] = arr(rec(raw)['results']);
  if (results.length === 0 && year > 0) {
    // 带年份可能无结果，去掉年份再搜一次
    const retryPath: string = 'search/multi?language=zh-CN&query=' + encodeURIComponent(title) + '&include_adult=false';
    try {
      const b2: string = await tmdbGet(retryPath, key, 8000);
      results = arr(rec(JSON.parse(b2) as Object)['results']);
    } catch (_e2) {}
  }
  for (const rawR of results) {
    const r: Record<string, Object> = rec(rawR);
    const mediaType: string = str(r['media_type']);
    if (mediaType !== 'movie' && mediaType !== 'tv') continue;
    const id: string = str(r['id']);
    if (id.length === 0) continue;
    const detail: RichMediaMeta | null = await fetchTmdbDetail(id, mediaType, key);
    if (detail !== null) {
      if (detail.title.length === 0) detail.title = str(r['title']) || str(r['name']);
      return detail;
    }
  }
  return null;
}

async function enrichFromTmdb(meta: RichMediaMeta, title: string, year: number, key: string): Promise<void> {
  let tmdb: RichMediaMeta | null = null;
  if (meta.tmdbId.length > 0) {
    tmdb = await fetchTmdbDetail(meta.tmdbId, meta.tmdbType.length > 0 ? meta.tmdbType : 'movie', key);
  } else {
    tmdb = await searchTmdb(title, year, key);
  }
  if (tmdb === null) return;
  // 只补 doubaninfo 缺失的字段
  if (meta.title.length === 0) meta.title = tmdb.title;
  if (meta.originalTitle.length === 0) meta.originalTitle = tmdb.originalTitle;
  if (meta.year.length === 0) meta.year = tmdb.year;
  if (meta.region.length === 0) meta.region = tmdb.region;
  if (meta.language.length === 0) meta.language = tmdb.language;
  if (meta.duration.length === 0) meta.duration = tmdb.duration;
  if (meta.summary.length === 0) meta.summary = tmdb.summary;
  if (meta.poster.length === 0) meta.poster = tmdb.poster;
  if (meta.backdrop.length === 0) meta.backdrop = tmdb.backdrop;
  if (meta.genres.length === 0) meta.genres = tmdb.genres.slice();
  if (meta.tmdbRating.length === 0) meta.tmdbRating = tmdb.tmdbRating;
  if (meta.tmdbVotes.length === 0) meta.tmdbVotes = tmdb.tmdbVotes;
  if (meta.imdbRating.length === 0) meta.imdbRating = tmdb.imdbRating;
  if (meta.imdbId.length === 0) meta.imdbId = tmdb.imdbId;
  if (meta.directors.length === 0) meta.directors = tmdb.directors.slice();
  if (meta.writers.length === 0) meta.writers = tmdb.writers.slice();
  if (meta.companies.length === 0) meta.companies = tmdb.companies.slice();
  if (meta.cast.length === 0) meta.cast = tmdb.cast.slice();
  if (meta.trailerUrl.length === 0) {
    meta.trailerUrl = tmdb.trailerUrl;
    meta.trailerCover = tmdb.trailerCover;
    meta.trailerTitle = tmdb.trailerTitle;
  }
  if (meta.similar.length === 0) meta.similar = tmdb.similar.slice();
  if (meta.certification.length === 0) meta.certification = tmdb.certification;
  if (meta.parental.length === 0) meta.parental = tmdb.parental.slice();
  for (const b of tmdb.backdrops) addUnique(meta.backdrops, b);
  for (const p of tmdb.posters) addUnique(meta.posters, p);
  for (const l of tmdb.logos) addUnique(meta.logos, l);
  if (meta.poster.length > 0) addUnique(meta.posters, meta.poster);
  if (meta.backdrop.length > 0) addUnique(meta.backdrops, meta.backdrop);
}


function extractDoubanId(hint: string): string {
  const m: RegExpMatchArray | null = hint.match(/subject\/(\d{4,10})/);
  if (m !== null && m.length > 1) return m[1];
  const m2: RegExpMatchArray | null = hint.match(/douban[^\d]{0,12}(\d{6,10})/i);
  if (m2 !== null && m2.length > 1) return m2[1];
  return '';
}

function stripHtml(raw: string): string {
  return raw.replace(/<[^>]+>/g, ' ').replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/\s+/g, ' ').trim();
}

function splitNames(raw: string): string[] {
  const out: string[] = [];
  const parts: string[] = raw.split(/[,，\/]/);
  for (const p of parts) {
    const v: string = p.trim();
    if (v.length > 0) out.push(v);
  }
  return out;
}

async function fetchOmdb(title: string, year: number, key: string): Promise<RichMediaMeta | null> {
  if (key.trim().length === 0) return null;
  const base: string = bestEndpointSync('omdb', 'https://www.omdbapi.com');
  let url: string = base + '/?t=' + encodeURIComponent(title) +
    '&apikey=' + encodeURIComponent(key.trim()) + '&plot=short';
  if (year > 0) url += '&y=' + String(year);
  let body: string = '';
  try {
    body = await metaGet(url, new Map<string, string>(), 10000, 1);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'omdb failed: %{public}s', formatError(e));
    return null;
  }
  let raw: Object;
  try { raw = JSON.parse(body) as Object; } catch (_e) { return null; }
  const d: Record<string, Object> = rec(raw);
  if (str(d['Response']) !== 'True') return null;
  const meta: RichMediaMeta = new RichMediaMeta();
  meta.origin = 'omdb';
  meta.title = str(d['Title']);
  meta.year = str(d['Year']);
  meta.originalTitle = str(d['Title']);
  meta.region = str(d['Country']);
  meta.language = str(d['Language']);
  meta.duration = str(d['Runtime']);
  meta.summary = str(d['Plot']);
  meta.certification = str(d['Rated']);
  meta.poster = str(d['Poster']) === 'N/A' ? '' : str(d['Poster']);
  meta.imdbId = str(d['imdbID']);
  meta.imdbRating = str(d['imdbRating']) === 'N/A' ? '' : str(d['imdbRating']);
  meta.imdbVotes = str(d['imdbVotes']) === 'N/A' ? '' : str(d['imdbVotes']);
  meta.genres = splitNames(str(d['Genre']));
  meta.directors = splitNames(str(d['Director']));
  meta.writers = splitNames(str(d['Writer']));
  meta.releaseDate = str(d['Released']) === 'N/A' ? '' : str(d['Released']);
  for (const a of splitNames(str(d['Actors']))) {
    const c: RichCast = new RichCast();
    c.name = a;
    c.role = '演员';
    meta.cast.push(c);
  }
  for (const rawR of arr(d['Ratings'])) {
    const r: Record<string, Object> = rec(rawR);
    const source: string = str(r['Source']);
    const value: string = str(r['Value']);
    if (source.indexOf('Rotten') >= 0) meta.rtRating = value;
    if (source.indexOf('Metacritic') >= 0) meta.metacriticRating = value;
  }
  if (meta.certification.length > 0) {
    const p: RichParental = new RichParental();
    p.label = '影视分级';
    p.level = meta.certification;
    p.detail = 'OMDb 分级';
    meta.parental.push(p);
  }
  return meta;
}

function mergeMeta(target: RichMediaMeta, src: RichMediaMeta): void {
  if (target.title.length === 0) target.title = src.title;
  if (target.originalTitle.length === 0) target.originalTitle = src.originalTitle;
  if (target.year.length === 0) target.year = src.year;
  if (target.region.length === 0) target.region = src.region;
  if (target.language.length === 0) target.language = src.language;
  if (target.duration.length === 0) target.duration = src.duration;
  if (target.summary.length === 0) target.summary = src.summary;
  if (target.poster.length === 0) target.poster = src.poster;
  if (target.backdrop.length === 0) target.backdrop = src.backdrop;
  if (target.genres.length === 0) target.genres = src.genres.slice();
  if (target.doubanRating.length === 0) target.doubanRating = src.doubanRating;
  if (target.doubanVotes.length === 0) target.doubanVotes = src.doubanVotes;
  if (target.tmdbRating.length === 0) target.tmdbRating = src.tmdbRating;
  if (target.tmdbVotes.length === 0) target.tmdbVotes = src.tmdbVotes;
  if (target.imdbRating.length === 0) target.imdbRating = src.imdbRating;
  if (target.imdbVotes.length === 0) target.imdbVotes = src.imdbVotes;
  if (target.imdbId.length === 0) target.imdbId = src.imdbId;
  if (target.doubanId.length === 0) target.doubanId = src.doubanId;
  if (target.bangumiId.length === 0) target.bangumiId = src.bangumiId;
  if (target.bangumiRating.length === 0) target.bangumiRating = src.bangumiRating;
  if (target.bangumiVotes.length === 0) target.bangumiVotes = src.bangumiVotes;
  if (target.shortComment.length === 0) target.shortComment = src.shortComment;
  if (target.rtRating.length === 0) target.rtRating = src.rtRating;
  if (target.metacriticRating.length === 0) target.metacriticRating = src.metacriticRating;
  if (target.certification.length === 0) target.certification = src.certification;
  if (target.tmdbId.length === 0) target.tmdbId = src.tmdbId;
  if (target.tmdbType.length === 0) target.tmdbType = src.tmdbType;
  if (target.directors.length === 0) target.directors = src.directors.slice();
  if (target.writers.length === 0) target.writers = src.writers.slice();
  if (target.cast.length === 0) target.cast = src.cast.slice();
  if (target.companies.length === 0) target.companies = src.companies.slice();
  if (target.trailerUrl.length === 0) {
    target.trailerUrl = src.trailerUrl;
    target.trailerCover = src.trailerCover;
    target.trailerTitle = src.trailerTitle;
  }
  if (target.similar.length === 0) target.similar = src.similar.slice();
  if (target.parental.length === 0) target.parental = src.parental.slice();
  if (target.releaseDate.length === 0) target.releaseDate = src.releaseDate;
  for (const b of src.backdrops) addUnique(target.backdrops, b);
  for (const p of src.posters) addUnique(target.posters, p);
  for (const l of src.logos) addUnique(target.logos, l);
  if (target.poster.length > 0) addUnique(target.posters, target.poster);
  if (target.backdrop.length > 0) addUnique(target.backdrops, target.backdrop);
}

interface BangumiSearchFilter {
  type: number[];
}

interface BangumiSearchBody {
  keyword: string;
  filter: BangumiSearchFilter;
}

function bangumiHeaders(token: string): Map<string, string> {
  const h: Map<string, string> = new Map<string, string>();
  // Bangumi 要求可识别的 User-Agent（裸浏览器 UA 可能被 403）
  h.set('User-Agent', 'Wyf841015/tvbox-harmony (https://github.com/Wyf841015)');
  h.set('Accept', 'application/json');
  if (token.trim().length > 0) {
    h.set('Authorization', 'Bearer ' + token.trim());
  }
  return h;
}

/** 依次尝试 Bangumi 官方/镜像域名，任一成功即返回 */
async function bangumiRequest(path: string, method: 'GET' | 'POST', body: string, token: string): Promise<string> {
  if (Date.now() < bangumiFailedUntil) {
    throw new Error('Bangumi 网络抖动，冷却中');
  }
  const urls: string[] = [];
  for (const host of orderedHosts('bangumi', BANGUMI_HOSTS)) { urls.push(host + path); }
  const headers: Map<string, string> = bangumiHeaders(token);
  if (method === 'POST') headers.set('Content-Type', 'application/json');
  try {
    // 多镜像并发竞速：谁先成功用谁，并立即取消其余请求
    const result: string = method === 'POST'
      ? await metaRacePost(urls, body, headers, 6000)
      : await metaRaceGet(urls, headers, 6000);
    bangumiFailedUntil = 0;
    return result;
  } catch (e) {
    bangumiFailedUntil = Date.now() + BANGUMI_FAIL_COOLDOWN_MS;
    throw new Error(formatError(e));
  }
}

function infoboxValues(v: Object | undefined): string[] {
  const out: string[] = [];
  if (v === undefined || v === null) return out;
  if (typeof v === 'string') {
    const t: string = (v as string).trim();
    if (t.length > 0) out.push(t);
    return out;
  }
  for (const item of arr(v as Object)) {
    if (typeof item === 'string') {
      const t: string = (item as string).trim();
      if (t.length > 0) out.push(t);
    } else {
      const o: Record<string, Object> = rec(item);
      const s: string = str(o['v']) || str(o['value']) || str(o['name']);
      if (s.length > 0) out.push(s);
    }
  }
  return out;
}

function bangumiKeyMatches(key: string, names: string[]): boolean {
  for (const n of names) {
    if (key.indexOf(n) >= 0) return true;
  }
  return false;
}

function titleMatchScore(candidate: string, wantLower: string): number {
  const a: string = candidate.trim().toLowerCase();
  if (a.length === 0 || wantLower.length === 0) return 0;
  if (a === wantLower) return 2;
  if (a.length >= 2 && wantLower.length >= 2 && (a.indexOf(wantLower) >= 0 || wantLower.indexOf(a) >= 0)) return 1;
  return 0;
}

async function fetchBangumi(title: string, year: number, token: string): Promise<RichMediaMeta | null> {
  const filterBody: BangumiSearchFilter = { type: [2, 6] };
  const searchBody: BangumiSearchBody = { keyword: title, filter: filterBody };
  const payload: string = JSON.stringify(searchBody);
  let body: string = '';
  try {
    body = await bangumiRequest('/v0/search/subjects?limit=6', 'POST', payload, token);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'bangumi search failed: %{public}s', formatError(e));
    return null;
  }
  let parsed: Object;
  try { parsed = JSON.parse(body) as Object; } catch (_e) { return null; }
  const items: Object[] = arr(rec(parsed)['data']);
  if (items.length === 0) return null;

  const wantLower: string = title.trim().toLowerCase();
  let chosen: Record<string, Object> = {};
  let yearMatched: Record<string, Object> = {};
  for (const raw of items) {
    const item: Record<string, Object> = rec(raw);
    const ncn: string = str(item['name_cn']);
    const n: string = str(item['name']);
    const date: string = str(item['date']);
    const iy: number = date.length >= 4 ? Number(date.substring(0, 4)) : 0;
    const yearOk: boolean = year <= 0 || iy <= 0 || iy === year;
    const exactTitle: boolean = titleMatchScore(ncn, wantLower) >= 2 || titleMatchScore(n, wantLower) >= 2;
    const fuzzyTitle: boolean = titleMatchScore(ncn, wantLower) === 1 || titleMatchScore(n, wantLower) === 1;
    if (exactTitle && yearOk) { chosen = item; break; }
    if (exactTitle && chosen['id'] === undefined) chosen = item;
    if (fuzzyTitle && yearOk && yearMatched['id'] === undefined) yearMatched = item;
  }
  if (chosen['id'] === undefined) chosen = yearMatched;
  // 标题/年份都对不上宁可返回空，避免把无关动画的资料套到别的影片上
  const id: string = str(chosen['id']);
  if (id.length === 0) return null;

  let detail: Record<string, Object> = chosen;
  try {
    const detailBody: string = await bangumiRequest('/v0/subjects/' + encodeURIComponent(id), 'GET', '', token);
    const dObj: Record<string, Object> = rec(JSON.parse(detailBody) as Object);
    if (Object.keys(dObj).length > 0) detail = dObj;
  } catch (_e) {}

  const meta: RichMediaMeta = new RichMediaMeta();
  meta.origin = 'bangumi';
  meta.bangumiId = id;
  meta.title = str(detail['name_cn']) || str(detail['name']) || title;
  meta.originalTitle = str(detail['name']);
  meta.summary = stripHtml(str(detail['summary']));
  const images: Record<string, Object> = rec(detail['images']);
  meta.poster = str(images['large']) || str(images['common']) || str(images['medium']) || str(images['small']);
  meta.backdrop = meta.poster;
  const rating: Record<string, Object> = rec(detail['rating']);
  const score: string = str(rating['score']);
  if (score.length > 0 && Number(score) > 0) meta.bangumiRating = Number(score).toFixed(1);
  meta.bangumiVotes = str(rating['total']);
  const date: string = str(detail['date']);
  if (date.length >= 4) meta.year = date.substring(0, 4);

  const tags: Object[] = arr(detail['tags']);
  for (const rawTag of tags) {
    const tag: Record<string, Object> = rec(rawTag);
    const tn: string = str(tag['name']);
    if (tn.length === 0) continue;
    addUnique(meta.genres, tn);
    if (meta.genres.length >= 8) break;
  }

  const directorKeys: string[] = ['导演', '总导演', '监督', '动画导演', '演出'];
  const writerKeys: string[] = ['编剧', '系列构成', '脚本', '原作'];
  const actorKeys: string[] = ['主演', '声优', '配音', '演员', 'CAST'];
  const regionKeys: string[] = ['制片国家/地区', '国家/地区', '地区', '制片地区'];
  const langKeys: string[] = ['语言'];
  const durationKeys: string[] = ['片长', '单集片长', '时长', '每集片长'];
  const companyKeys: string[] = ['动画制作', '制作公司', '制作', '出品', '出品公司', '制片公司'];
  const genreKeys: string[] = ['类型', '题材'];
  const altTitleKeys: string[] = ['又名', '别名', '中文名'];
  const dateKeys: string[] = ['放送开始', '首播', '上映日期', '上映年度', '开始'];
  const infobox: Object[] = arr(detail['infobox']);
  for (const rawBox of infobox) {
    const box: Record<string, Object> = rec(rawBox);
    const k: string = str(box['key']);
    if (k.length === 0) continue;
    const vals: string[] = infoboxValues(box['value']);
    if (vals.length === 0) continue;
    if (bangumiKeyMatches(k, directorKeys)) {
      for (const v of vals) addUnique(meta.directors, cleanPersonName(v));
    } else if (bangumiKeyMatches(k, writerKeys)) {
      for (const v of vals) addUnique(meta.writers, cleanPersonName(v));
    } else if (bangumiKeyMatches(k, actorKeys)) {
      for (const v of vals) {
        const nm: string = cleanPersonName(v);
        if (nm.length === 0 || meta.cast.length >= 24) continue;
        const c: RichCast = new RichCast();
        c.name = nm;
        c.role = '演员';
        meta.cast.push(c);
      }
    } else if (bangumiKeyMatches(k, regionKeys)) {
      if (meta.region.length === 0) meta.region = vals.join(' / ');
    } else if (bangumiKeyMatches(k, langKeys)) {
      if (meta.language.length === 0) meta.language = vals.join(' / ');
    } else if (bangumiKeyMatches(k, durationKeys)) {
      if (meta.duration.length === 0) meta.duration = vals.join(' / ');
    } else if (bangumiKeyMatches(k, companyKeys)) {
      for (const v of vals) {
        if (meta.companies.length >= 6) break;
        const comp: RichCompany = new RichCompany();
        comp.name = v;
        meta.companies.push(comp);
      }
    } else if (bangumiKeyMatches(k, genreKeys)) {
      for (const v of vals) addUnique(meta.genres, v);
    } else if (bangumiKeyMatches(k, altTitleKeys)) {
      if (meta.originalTitle.length === 0) meta.originalTitle = vals[0];
    } else if (bangumiKeyMatches(k, dateKeys)) {
      if (meta.year.length === 0 && vals[0].length >= 4) meta.year = vals[0].substring(0, 4);
    }
  }
  if (meta.poster.length > 0) {
    addUnique(meta.posters, meta.poster);
    addUnique(meta.backdrops, meta.poster);
  }
  if (meta.title.length === 0) return null;
  return meta;
}

const metaCache: Map<string, RichMediaMeta> = new Map<string, RichMediaMeta>();

export async function fetchRichMediaMeta(title: string, year: number, hint: string = ''): Promise<RichMediaMeta | null> {
  const cleanTitle: string = title.trim();
  if (cleanTitle.length === 0) return null;
  const masterEnabled: boolean = await PreferencesUtil.getBool(KEY_META_FETCH, false);
  if (!masterEnabled) { return null; }
  const key: string = cacheKey(cleanTitle, year);
  const cached: RichMediaMeta | undefined = metaCache.get(key);
  if (cached !== undefined) return cached;
  const diskCached: RichMediaMeta | null = await loadDiskCache(key);
  if (diskCached !== null) {
    metaCache.set(key, diskCached);
    return diskCached;
  }
  const missUntil: number | undefined = metaMissUntil.get(key);
  if (missUntil !== undefined && Date.now() < missUntil) return null;

  const doubanKey: string = (await PreferencesUtil.get(KEY_DOUBANINFO, '')).trim();
  const tmdbKey: string = (await PreferencesUtil.get(KEY_TMDB, '')).trim();
  const omdbKey: string = (await PreferencesUtil.get(KEY_OMDB, '')).trim();
  const bangumiToken: string = (await PreferencesUtil.get(KEY_BANGUMI, '')).trim();
  const doubanEnabled: boolean = await PreferencesUtil.getBool(KEY_SRC_DOUBANINFO, false);
  const tmdbEnabled: boolean = await PreferencesUtil.getBool(KEY_SRC_TMDB, false);
  const omdbEnabled: boolean = await PreferencesUtil.getBool(KEY_SRC_OMDB, false);
  const bangumiEnabled: boolean = await PreferencesUtil.getBool(KEY_SRC_BANGUMI, false);
  let doubanId: string = extractDoubanId(hint);
  let result: RichMediaMeta | null = null;

  // 1. doubaninfo（中文主源）
  if (doubanEnabled && doubanKey.length > 0) {
    try {
      result = await fetchDoubanInfo(cleanTitle, year, doubanKey);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'doubaninfo exception: %{public}s', formatError(e));
      result = null;
    }
  }

  // 2. Bangumi（动画/剧集/三次元，免 Key；可选 Access Token 仅提高限额）
  if (bangumiEnabled && result === null) {
    try {
      result = await fetchBangumi(cleanTitle, year, bangumiToken);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'bangumi fallback exception: %{public}s', formatError(e));
      result = null;
    }
  }

  // 3. TMDB（富媒体兜底）
  if (tmdbEnabled && result === null && tmdbKey.length > 0) {
    try {
      result = await searchTmdb(cleanTitle, year, tmdbKey);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'tmdb fallback exception: %{public}s', formatError(e));
      result = null;
    }
  }

  // 4. OMDb（IMDb/烂番茄/Metacritic 评分兜底）
  if (omdbEnabled && result === null && omdbKey.length > 0) {
    try {
      result = await fetchOmdb(cleanTitle, year, omdbKey);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'omdb fallback exception: %{public}s', formatError(e));
      result = null;
    }
  }

  if (result !== null) {
    doubanId = doubanId.length > 0 ? doubanId : result.doubanId;
    // TMDB 补图片/演员/相似/预告
    if (tmdbEnabled && tmdbKey.length > 0 && result.origin !== 'tmdb' &&
      (result.backdrops.length === 0 || result.cast.length === 0 || result.similar.length === 0)) {
      try {
        await enrichFromTmdb(result, cleanTitle, year, tmdbKey);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'tmdb enrich exception: %{public}s', formatError(e));
      }
    }
    // OMDb 补 IMDb/烂番茄/Metacritic 评分
    if (omdbEnabled && omdbKey.length > 0 && (result.imdbRating.length === 0 || result.rtRating.length === 0)) {
      try {
        const omdb: RichMediaMeta | null = await fetchOmdb(cleanTitle, year, omdbKey);
        if (omdb !== null) { mergeMeta(result, omdb); }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'omdb enrich exception: %{public}s', formatError(e));
      }
    }
    // Bangumi 补缺失的中文简介/导演阵容/Bangumi 评分
    if (bangumiEnabled && result.origin !== 'bangumi' && result.bangumiId.length === 0 &&
      (result.summary.length === 0 || result.poster.length === 0 || result.directors.length === 0)) {
      try {
        const bgm: RichMediaMeta | null = await fetchBangumi(cleanTitle, year, bangumiToken);
        if (bgm !== null) { mergeMeta(result, bgm); }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'bangumi enrich exception: %{public}s', formatError(e));
      }
    }
    metaMissUntil.delete(key);
    metaCache.set(key, result);
    if (metaCache.size > 30) {
      const first: string | undefined = metaCache.keys().next().value;
      if (first !== undefined) metaCache.delete(first);
    }
    await saveDiskCache(key, result);
  } else {
    metaMissUntil.set(key, Date.now() + BANGUMI_FAIL_COOLDOWN_MS);
  }
  return result;
}

/**
 * 校验用户输入的影片信息 Key 是否可用。
 * 返回空串表示可用；否则返回给用户的错误提示。
 */
export async function checkMetaKey(target: string, key: string): Promise<string> {
  const v: string = key.trim();
  if (v.length === 0) return '';
  if (target === 'douban') {
    const meta: RichMediaMeta | null = await fetchDoubanInfo('肖申克的救赎', 1994, v);
    return meta === null ? '豆瓣信息 Key 无效或网络不可用' : '';
  }
  if (target === 'tmdb') {
    try {
      const body: string = await tmdbGet(
        'search/multi?language=zh-CN&query=' + encodeURIComponent('肖申克的救赎') + '&include_adult=false', v, 8000);
      const obj: Record<string, Object> = rec(JSON.parse(body) as Object);
      if (obj['status_code'] !== undefined || str(obj['status_message']).length > 0) {
        return 'TMDB Key 无效：' + (str(obj['status_message']) || String(obj['status_code']));
      }
      if (arr(obj['results']).length === 0) return 'TMDB Key 可用但未返回测试数据';
      return '';
    } catch (e) {
      return 'TMDB 网络不可用或 Key 无效：' + formatError(e);
    }
  }
  if (target === 'omdb') {
    const meta: RichMediaMeta | null = await fetchOmdb('The Shawshank Redemption', 1994, v);
    return meta === null ? 'OMDb Key 无效或网络不可用' : '';
  }
  if (target === 'bangumi') {
    try {
      const urls: string[] = [];
      for (const host of orderedHosts('bangumi', BANGUMI_HOSTS)) { urls.push(host + '/v0/me'); }
      const body: string = await metaRaceGet(urls, bangumiHeaders(v), 6000);
      const me: Record<string, Object> = rec(JSON.parse(body) as Object);
      if (str(me['id']).length > 0 || str(me['username']).length > 0) return '';
      return 'Bangumi Token 无效：' + (str(me['message']) || '未返回用户信息');
    } catch (e) {
      return 'Bangumi 网络不可用或 Token 无效：' + formatError(e);
    }
  }
  return '未知的 Key 类型';
}

/** 演员详情内存缓存：同页重复点击不重复请求 */
const personDetailCache: Map<string, PersonDetail> = new Map<string, PersonDetail>();
/** 制作方详情内存缓存 */
const companyDetailCache: Map<string, CompanyDetail> = new Map<string, CompanyDetail>();

async function currentTmdbKey(): Promise<string> {
  try {
    return (await PreferencesUtil.get(KEY_TMDB, '')).trim();
  } catch (_e) {
    return '';
  }
}

/** 没有 TMDB id 时按姓名搜索补一个 id，失败返回空串（调用方降级展示本地信息） */
async function resolvePersonId(id: string, name: string, key: string): Promise<string> {
  const clean: string = id.trim();
  if (clean.length > 0) return clean;
  const query: string = name.trim();
  if (query.length === 0) return '';
  try {
    const body: string = await tmdbGet(
      'search/person?language=zh-CN&query=' + encodeURIComponent(query) + '&include_adult=false', key, 8000);
    const results: Object[] = arr(rec(JSON.parse(body) as Object)['results']);
    if (results.length === 0) return '';
    return str(rec(results[0])['id']);
  } catch (_e) {
    return '';
  }
}

async function resolveCompanyId(id: string, name: string, key: string): Promise<string> {
  const clean: string = id.trim();
  if (clean.length > 0) return clean;
  const query: string = name.trim();
  if (query.length === 0) return '';
  try {
    const body: string = await tmdbGet(
      'search/company?language=zh-CN&query=' + encodeURIComponent(query), key, 8000);
    const results: Object[] = arr(rec(JSON.parse(body) as Object)['results']);
    if (results.length === 0) return '';
    return str(rec(results[0])['id']);
  } catch (_e) {
    return '';
  }
}

function parsePersonKnownFor(detail: Record<string, Object>): string[] {
  const credits: Record<string, Object> = rec(detail['combined_credits']);
  const out: string[] = [];
  for (const raw of arr(credits['cast'])) {
    const c: Record<string, Object> = rec(raw);
    const title: string = str(c['title']) || str(c['name']);
    if (title.length === 0 || out.indexOf(title) >= 0) continue;
    out.push(title);
    if (out.length >= 6) break;
  }
  return out;
}

/**
 * 演员/导演详情：TMDB /person/{id}。
 * 无 API Key、网络失败或未找到时返回 null，由 UI 降级展示本地已有信息。
 */
export async function fetchPersonDetail(id: string, name: string = ''): Promise<PersonDetail | null> {
  const key: string = await currentTmdbKey();
  if (key.length === 0) return null;
  const resolvedId: string = await resolvePersonId(id, name, key);
  if (resolvedId.length === 0) return null;
  const cached: PersonDetail | undefined = personDetailCache.get(resolvedId);
  if (cached !== undefined) return cached;
  let body: string = '';
  try {
    body = await tmdbGet('person/' + encodeURIComponent(resolvedId) +
      '?language=zh-CN&append_to_response=combined_credits', key, 10000);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'tmdb person failed: %{public}s', formatError(e));
    return null;
  }
  let detail: Record<string, Object>;
  try {
    detail = rec(JSON.parse(body) as Object);
  } catch (_e) {
    return null;
  }
  if (detail['status_code'] !== undefined || detail['success'] === false) return null;
  const personName: string = str(detail['name']);
  if (personName.length === 0) return null;
  const p: PersonDetail = new PersonDetail();
  p.id = str(detail['id']);
  p.name = personName;
  p.image = tmdbImage(str(detail['profile_path']), 'w500');
  p.biography = str(detail['biography']);
  p.birthday = str(detail['birthday']);
  p.deathday = str(detail['deathday']);
  p.placeOfBirth = str(detail['place_of_birth']);
  p.department = str(detail['known_for_department']);
  p.alsoKnownAs = strList(detail['also_known_as']).slice(0, 5).join(' / ');
  p.knownFor = parsePersonKnownFor(detail);
  personDetailCache.set(resolvedId, p);
  return p;
}

/**
 * 制作方详情：TMDB /company/{id}。
 * 无 API Key、网络失败或未找到时返回 null，由 UI 降级展示本地已有信息。
 */
export async function fetchCompanyDetail(id: string, name: string = ''): Promise<CompanyDetail | null> {
  const key: string = await currentTmdbKey();
  if (key.length === 0) return null;
  const resolvedId: string = await resolveCompanyId(id, name, key);
  if (resolvedId.length === 0) return null;
  const cached: CompanyDetail | undefined = companyDetailCache.get(resolvedId);
  if (cached !== undefined) return cached;
  let body: string = '';
  try {
    body = await tmdbGet('company/' + encodeURIComponent(resolvedId) + '?language=zh-CN', key, 10000);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'tmdb company failed: %{public}s', formatError(e));
    return null;
  }
  let detail: Record<string, Object>;
  try {
    detail = rec(JSON.parse(body) as Object);
  } catch (_e) {
    return null;
  }
  if (detail['status_code'] !== undefined || detail['success'] === false) return null;
  const compName: string = str(detail['name']);
  if (compName.length === 0) return null;
  const comp: CompanyDetail = new CompanyDetail();
  comp.id = str(detail['id']);
  comp.name = compName;
  comp.logo = tmdbImage(str(detail['logo_path']), 'w300');
  comp.description = str(detail['description']);
  comp.headquarters = str(detail['headquarters']);
  comp.homepage = str(detail['homepage']);
  comp.parentCompany = str(rec(detail['parent_company'])['name']);
  companyDetailCache.set(resolvedId, comp);
  return comp;
}

export async function clearRichMetaCache(): Promise<void> {
  metaCache.clear();
  metaMissUntil.clear();
  bangumiFailedUntil = 0;
  personDetailCache.clear();
  companyDetailCache.clear();
  try {
    const raw: string = await PreferencesUtil.get(CACHE_INDEX, '');
    if (raw.length === 0) return;
    const keys: string[] = JSON.parse(raw) as string[];
    for (const k of keys) { await PreferencesUtil.delete(k); }
    await PreferencesUtil.delete(CACHE_INDEX);
  } catch (_e) {}
}
