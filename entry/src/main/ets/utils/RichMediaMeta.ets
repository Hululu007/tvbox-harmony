/**
 * 详情页富元数据：doubaninfo → apizero 豆瓣 → TMDB → OMDb → TVMaze 逐级兜底，
 * 再用 Fanart.tv 补充图片。全部失败时返回 null，详情页仍展示原始解析结果。
 */
import { httpGet } from './HttpUtil';
import { PreferencesUtil } from './PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'RichMediaMeta';
export const KEY_DOUBANINFO: string = 'doubaninfo_api_key';
export const KEY_TMDB: string = 'tmdb_api_key';
export const KEY_APIZERO: string = 'apizero_api_key';
export const KEY_OMDB: string = 'omdb_api_key';
export const KEY_FANART: string = 'fanart_api_key';
export const KEY_TVMAZE: string = 'tvmaze_api_key';
export const KEY_META_FETCH: string = 'meta_fetch_enabled';
export const KEY_SRC_DOUBANINFO: string = 'meta_src_doubaninfo_enabled';
export const KEY_SRC_APIZERO: string = 'meta_src_apizero_enabled';
export const KEY_SRC_TMDB: string = 'meta_src_tmdb_enabled';
export const KEY_SRC_OMDB: string = 'meta_src_omdb_enabled';
export const KEY_SRC_FANART: string = 'meta_src_fanart_enabled';
export const KEY_SRC_TVMAZE: string = 'meta_src_tvmaze_enabled';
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
}

export class RichCompany {
  name: string = '';
  logo: string = '';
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
  origin: string = ''; // doubaninfo / apizero / tmdb / omdb / tvmaze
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
  tvmazeId: string = '';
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
  const hosts: string[] = tmdbLastGoodHost.length > 0
    ? [tmdbLastGoodHost].concat(TMDB_HOSTS.filter((h: string): boolean => h !== tmdbLastGoodHost))
    : TMDB_HOSTS;
  for (const host of hosts) {
    const url: string = host + pathWithQuery + (pathWithQuery.indexOf('?') >= 0 ? '&' : '?') +
      'api_key=' + encodeURIComponent(key.trim());
    try {
      const body: string = await httpGet(url, tmdbHeaders(), timeout, 1);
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
  const url: string = 'https://doubaninfo.com/api/v1_douban.php?key=' + encodeURIComponent(key.trim()) +
    '&url=' + encodeURIComponent(query);
  let body: string = '';
  try {
    body = await httpGet(url, dbHeaders(), 12000, 1);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'doubaninfo request failed: %{public}s', JSON.stringify(e) ?? '');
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
  if (meta.poster.length === 0 && posterPath.length > 0) meta.poster = tmdbImage(posterPath, 'w780');
  const backdropPath: string = str(detail['backdrop_path']);
  if (meta.backdrop.length === 0 && backdropPath.length > 0) meta.backdrop = tmdbImage(backdropPath, 'w1280');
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
    hilog.warn(DOMAIN, TAG, 'tmdb detail failed: %{public}s', JSON.stringify(e) ?? '');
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
    hilog.warn(DOMAIN, TAG, 'tmdb search failed: %{public}s', JSON.stringify(e) ?? '');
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

async function fetchApizero(doubanId: string, key: string): Promise<RichMediaMeta | null> {
  if (doubanId.length === 0) return null;
  let headers: Map<string, string> = new Map();
  if (key.trim().length > 0) {
    headers.set('Authorization', 'Bearer ' + key.trim());
  }
  let body: string = '';
  try {
    body = await httpGet('https://v1.apizero.cn/api/douban-movie?id=' + encodeURIComponent(doubanId), headers, 10000, 1);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'apizero failed: %{public}s', JSON.stringify(e) ?? '');
    return null;
  }
  let raw: Object;
  try { raw = JSON.parse(body) as Object; } catch (_e) { return null; }
  const root: Record<string, Object> = rec(raw);
  if (str(root['code']) !== '0') return null;
  const data: Record<string, Object> = rec(root['data']);
  if (str(data['douban_id']).length === 0 && str(data['name']).length === 0) return null;
  const meta: RichMediaMeta = new RichMediaMeta();
  meta.origin = 'apizero';
  meta.doubanId = str(data['douban_id']) || doubanId;
  meta.title = str(data['name']);
  meta.year = str(data['year']);
  meta.doubanRating = str(data['score']);
  meta.directors = splitNames(str(data['director']));
  const actors: string[] = splitNames(str(data['actor']));
  for (const a of actors) {
    const c: RichCast = new RichCast();
    c.name = a;
    c.role = '演员';
    meta.cast.push(c);
  }
  meta.genres = splitNames(str(data['genre']));
  meta.region = str(data['area']);
  meta.duration = str(data['duration']);
  meta.shortComment = str(data['short_comment']);
  if (isTvLabel(str(data['subtype'])) || str(data['is_tv']) === 'true') {
    meta.tmdbType = 'tv';
    meta.duration = meta.duration.length > 0 ? meta.duration : str(data['episodes']);
  }
  return meta;
}

function isTvLabel(value: string): boolean {
  return value.toLowerCase().indexOf('tv') >= 0 || value.indexOf('剧集') >= 0;
}

async function fetchOmdb(title: string, year: number, key: string): Promise<RichMediaMeta | null> {
  if (key.trim().length === 0) return null;
  let url: string = 'https://www.omdbapi.com/?t=' + encodeURIComponent(title) +
    '&apikey=' + encodeURIComponent(key.trim()) + '&plot=short';
  if (year > 0) url += '&y=' + String(year);
  let body: string = '';
  try {
    body = await httpGet(url, new Map<string, string>(), 10000, 1);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'omdb failed: %{public}s', JSON.stringify(e) ?? '');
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
  if (target.tvmazeId.length === 0) target.tvmazeId = src.tvmazeId;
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

async function enrichFanart(meta: RichMediaMeta, key: string): Promise<void> {
  if (key.trim().length === 0) return;
  const artId: string = meta.tmdbId.length > 0 ? meta.tmdbId : meta.imdbId;
  if (artId.length === 0) return;
  const resource: string = meta.tmdbType === 'tv' ? 'tv' : 'movies';
  const source: string = meta.tmdbId.length > 0 ? 'tmdb' : 'imdb';
  const url: string = 'https://webservice.fanart.tv/v3.2/' + resource + '/' + encodeURIComponent(artId) +
    '?api_key=' + encodeURIComponent(key.trim()) + '&source=' + source;
  let body: string = '';
  try {
    body = await httpGet(url, new Map<string, string>(), 10000, 1);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'fanart failed: %{public}s', JSON.stringify(e) ?? '');
    return;
  }
  let raw: Object;
  try { raw = JSON.parse(body) as Object; } catch (_e) { return; }
  const d: Record<string, Object> = rec(raw);
  if (d['error'] !== undefined || d['status'] !== undefined) return;
  for (const field of ['moviebackground', 'movie4kbackground', 'showbackground', 'showbackground4k']) {
    for (const item of arr(d[field])) {
      const u: string = str(rec(item)['url']);
      if (u.length > 0) addUnique(meta.backdrops, u);
    }
  }
  for (const field of ['movieposter', 'showposter', 'moviethumb']) {
    for (const item of arr(d[field])) {
      const u: string = str(rec(item)['url']);
      if (u.length > 0) addUnique(meta.posters, u);
    }
  }
  for (const field of ['hdmovielogo', 'movielogo', 'clearlogo', 'hdmovieclearart']) {
    for (const item of arr(d[field])) {
      const u: string = str(rec(item)['url']);
      if (u.length > 0) addUnique(meta.logos, u);
    }
  }
}

async function fetchTvmaze(title: string, year: number): Promise<RichMediaMeta | null> {
  let body: string = '';
  try {
    body = await httpGet('https://api.tvmaze.com/search/shows?q=' + encodeURIComponent(title),
      new Map<string, string>(), 10000, 1);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'tvmaze failed: %{public}s', JSON.stringify(e) ?? '');
    return null;
  }
  let results: Object[] = [];
  try { results = arr(JSON.parse(body) as Object); } catch (_e) { return null; }
  let show: Record<string, Object> = {};
  let fallbackShow: Record<string, Object> = {};
  for (const rawItem of results) {
    const item: Record<string, Object> = rec(rawItem);
    const s: Record<string, Object> = rec(item['show']);
    const name: string = str(s['name']);
    const premiere: string = str(s['premiered']);
    const showYear: number = premiere.length >= 4 ? Number(premiere.substring(0, 4)) : 0;
    if (name.toLowerCase() === title.trim().toLowerCase() && (year === 0 || showYear === year)) {
      show = s;
      break;
    }
    if (fallbackShow['id'] === undefined) { fallbackShow = s; }
  }
  if (show['id'] === undefined) { show = fallbackShow; }
  const id: string = str(show['id']);
  if (id.length === 0) return null;
  let detail: Record<string, Object> = show;
  try {
    const b: string = await httpGet('https://api.tvmaze.com/shows/' + encodeURIComponent(id),
      new Map<string, string>(), 10000, 1);
    detail = rec(JSON.parse(b) as Object);
  } catch (_e) {}
  const meta: RichMediaMeta = new RichMediaMeta();
  meta.origin = 'tvmaze';
  meta.tvmazeId = id;
  meta.tmdbType = 'tv';
  meta.title = str(detail['name']) || title;
  meta.year = str(detail['premiered']).length >= 4 ? str(detail['premiered']).substring(0, 4) : '';
  meta.language = str(detail['language']);
  meta.duration = str(detail['averageRuntime']) || str(detail['runtime']);
  if (meta.duration.length > 0) meta.duration += '分钟';
  meta.summary = stripHtml(str(detail['summary']));
  meta.tmdbRating = str(rec(detail['rating'])['average']);
  meta.genres = strList(detail['genres']);
  const image: Record<string, Object> = rec(detail['image']);
  meta.poster = str(image['original']) || str(image['medium']);
  meta.imdbId = str(rec(detail['externals'])['imdb']);
  const network: string = str(rec(detail['network'])['name']);
  if (network.length > 0) {
    const comp: RichCompany = new RichCompany();
    comp.name = network;
    meta.companies.push(comp);
  }
  try {
    const castBody: string = await httpGet('https://api.tvmaze.com/shows/' + encodeURIComponent(id) + '/cast',
      new Map<string, string>(), 10000, 1);
    for (const rawC of arr(JSON.parse(castBody) as Object)) {
      const c: Record<string, Object> = rec(rawC);
      const person: Record<string, Object> = rec(c['person']);
      const name: string = str(person['name']);
      if (name.length === 0) continue;
      const rc: RichCast = new RichCast();
      rc.name = name;
      rc.character = str(rec(c['character'])['name']);
      rc.image = str(rec(person['image'])['medium']);
      rc.role = '演员';
      meta.cast.push(rc);
      if (meta.cast.length >= 24) break;
    }
  } catch (_e) {}
  try {
    const imgBody: string = await httpGet('https://api.tvmaze.com/shows/' + encodeURIComponent(id) + '/images',
      new Map<string, string>(), 10000, 1);
    for (const rawI of arr(JSON.parse(imgBody) as Object)) {
      const item: Record<string, Object> = rec(rawI);
      const type: string = str(item['type']);
      const resolutions: Record<string, Object> = rec(item['resolutions']);
      const original: Record<string, Object> = rec(resolutions['original']);
      const u: string = str(original['url']);
      if (u.length === 0) continue;
      if (type === 'poster') addUnique(meta.posters, u);
      else addUnique(meta.backdrops, u);
    }
  } catch (_e) {}
  if (meta.poster.length > 0) addUnique(meta.posters, meta.poster);
  return meta;
}

const metaCache: Map<string, RichMediaMeta> = new Map<string, RichMediaMeta>();

export async function fetchRichMediaMeta(title: string, year: number, hint: string = ''): Promise<RichMediaMeta | null> {
  const cleanTitle: string = title.trim();
  if (cleanTitle.length === 0) return null;
  const masterEnabled: boolean = await PreferencesUtil.getBool(KEY_META_FETCH, true);
  if (!masterEnabled) { return null; }
  const key: string = cacheKey(cleanTitle, year);
  const cached: RichMediaMeta | undefined = metaCache.get(key);
  if (cached !== undefined) return cached;
  const diskCached: RichMediaMeta | null = await loadDiskCache(key);
  if (diskCached !== null) {
    metaCache.set(key, diskCached);
    return diskCached;
  }

  const doubanKey: string = (await PreferencesUtil.get(KEY_DOUBANINFO, '')).trim();
  const tmdbKey: string = (await PreferencesUtil.get(KEY_TMDB, '')).trim();
  const apizeroKey: string = (await PreferencesUtil.get(KEY_APIZERO, '')).trim();
  const omdbKey: string = (await PreferencesUtil.get(KEY_OMDB, '')).trim();
  const fanartKey: string = (await PreferencesUtil.get(KEY_FANART, '')).trim();
  const doubanEnabled: boolean = await PreferencesUtil.getBool(KEY_SRC_DOUBANINFO, true);
  const apizeroEnabled: boolean = await PreferencesUtil.getBool(KEY_SRC_APIZERO, true);
  const tmdbEnabled: boolean = await PreferencesUtil.getBool(KEY_SRC_TMDB, true);
  const omdbEnabled: boolean = await PreferencesUtil.getBool(KEY_SRC_OMDB, true);
  const fanartEnabled: boolean = await PreferencesUtil.getBool(KEY_SRC_FANART, true);
  const tvmazeEnabled: boolean = await PreferencesUtil.getBool(KEY_SRC_TVMAZE, true);
  let doubanId: string = extractDoubanId(hint);
  let result: RichMediaMeta | null = null;

  // 1. doubaninfo（中文主源）
  if (doubanEnabled && doubanKey.length > 0) {
    try {
      result = await fetchDoubanInfo(cleanTitle, year, doubanKey);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'doubaninfo exception: %{public}s', JSON.stringify(e) ?? '');
      result = null;
    }
  }

  // 2. apizero 豆瓣（需要豆瓣 ID；匿名或 Bearer Key 均可）
  if (apizeroEnabled && result === null && doubanId.length > 0) {
    try {
      result = await fetchApizero(doubanId, apizeroKey);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'apizero exception: %{public}s', JSON.stringify(e) ?? '');
      result = null;
    }
  }

  // 3. TMDB（富媒体兜底）
  if (tmdbEnabled && result === null && tmdbKey.length > 0) {
    try {
      result = await searchTmdb(cleanTitle, year, tmdbKey);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'tmdb fallback exception: %{public}s', JSON.stringify(e) ?? '');
      result = null;
    }
  }

  // 4. OMDb（IMDb/烂番茄/Metacritic 评分兜底）
  if (omdbEnabled && result === null && omdbKey.length > 0) {
    try {
      result = await fetchOmdb(cleanTitle, year, omdbKey);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'omdb fallback exception: %{public}s', JSON.stringify(e) ?? '');
      result = null;
    }
  }

  // 5. TVMaze（仅剧集，免 Key）
  if (tvmazeEnabled && result === null) {
    try {
      result = await fetchTvmaze(cleanTitle, year);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'tvmaze fallback exception: %{public}s', JSON.stringify(e) ?? '');
      result = null;
    }
  }

  if (result !== null) {
    doubanId = doubanId.length > 0 ? doubanId : result.doubanId;
    // apizero 补短评/豆瓣评分
    if (apizeroEnabled && doubanId.length > 0 && (result.shortComment.length === 0 || result.doubanRating.length === 0)) {
      try {
        const db: RichMediaMeta | null = await fetchApizero(doubanId, apizeroKey);
        if (db !== null) { mergeMeta(result, db); }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'apizero enrich exception: %{public}s', JSON.stringify(e) ?? '');
      }
    }
    // TMDB 补图片/演员/相似/预告
    if (tmdbEnabled && tmdbKey.length > 0 && result.origin !== 'tmdb' &&
      (result.backdrops.length === 0 || result.cast.length === 0 || result.similar.length === 0)) {
      try {
        await enrichFromTmdb(result, cleanTitle, year, tmdbKey);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'tmdb enrich exception: %{public}s', JSON.stringify(e) ?? '');
      }
    }
    // OMDb 补 IMDb/烂番茄/Metacritic 评分
    if (omdbEnabled && omdbKey.length > 0 && (result.imdbRating.length === 0 || result.rtRating.length === 0)) {
      try {
        const omdb: RichMediaMeta | null = await fetchOmdb(cleanTitle, year, omdbKey);
        if (omdb !== null) { mergeMeta(result, omdb); }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'omdb enrich exception: %{public}s', JSON.stringify(e) ?? '');
      }
    }
    // Fanart.tv 补剧照/海报/Logo
    if (fanartEnabled && fanartKey.length > 0 &&
      (result.backdrops.length === 0 || result.posters.length <= 1 || result.logos.length === 0)) {
      try {
        await enrichFanart(result, fanartKey);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'fanart enrich exception: %{public}s', JSON.stringify(e) ?? '');
      }
    }
    metaCache.set(key, result);
    if (metaCache.size > 30) {
      const first: string | undefined = metaCache.keys().next().value;
      if (first !== undefined) metaCache.delete(first);
    }
    await saveDiskCache(key, result);
  }
  return result;
}

export async function clearRichMetaCache(): Promise<void> {
  metaCache.clear();
  try {
    const raw: string = await PreferencesUtil.get(CACHE_INDEX, '');
    if (raw.length === 0) return;
    const keys: string[] = JSON.parse(raw) as string[];
    for (const k of keys) { await PreferencesUtil.delete(k); }
    await PreferencesUtil.delete(CACHE_INDEX);
  } catch (_e) {}
}
