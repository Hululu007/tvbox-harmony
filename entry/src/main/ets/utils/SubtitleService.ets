import fs from '@ohos.file.fs';
import util from '@ohos.util';
import zlib from '@ohos.zlib';
import { http } from '@kit.NetworkKit';
import { picker } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

export interface SubtitleCandidate {
  id: number;
  language: string;
  format: string;
  label: string;
  downloadUrl: string;
  source: string;
  repoPath?: string;
  subName?: string;
  shareSource?: string;
  shareExt?: string;
}

interface SubtitleApiItem {
  id: number;
  language: string;
  format: string;
  release_name?: string;
  download_url: string;
}

interface SubtitleItems {
  items?: SubtitleApiItem[];
}

interface SubtitleApiEpisode {
  season: number;
  episode: number;
  subtitles?: SubtitleItems;
}

interface SubtitleApiSeason {
  season: number;
  episodes?: SubtitleApiEpisode[];
}

interface SubtitleApiData {
  subtitles?: SubtitleItems;
  seasons?: SubtitleApiSeason[];
}

interface SubtitleApiError {
  code: string;
  message: string;
}

interface SubtitleMatch {
  name?: string;
  score?: number;
}

interface SubtitleApiResponse {
  ok?: boolean;
  data?: SubtitleApiData;
  error?: SubtitleApiError;
  match?: SubtitleMatch;
}

interface SubtitleIndexEntry {
  titleKey: string;
  epKey: string;
  path: string;
  time: number;
}

interface OpenSubtitleItem {
  IDSubtitleFile: string;
  SubFileName: string;
  SubLanguageID: string;
  LanguageName: string;
  SubDownloadLink: string;
  MovieName?: string;
}

interface SubShareItem {
  id: number;
  chs?: string;
  cht?: string;
  jp?: string;
  en?: string;
  rome?: string;
  type?: string;
  source?: string;
  sub_name?: string;
  extension?: string;
  path?: string;
}

interface GitHubContent {
  name: string;
  path: string;
  type: string;
  download_url?: string;
}

interface SeasonEpisodePos {
  season: number;
  episode: number;
}

class SeasonEpisodeResult implements SeasonEpisodePos {
  season: number = 0;
  episode: number = 0;
  constructor(season: number, episode: number) {
    this.season = season;
    this.episode = episode;
  }
}

const API_BASE: string = 'https://api.thesubtitledb.org';
const OS_BASE: string = 'https://rest.opensubtitles.org';
const LANG_PREFERENCE: string[] = ['zh', 'zt', 'en'];
const FORMAT_PREFERENCE: string[] = ['srt', 'ass', 'vtt', 'ssa'];
const UA: string = 'TemporaryUserAgent';
const SUB_SHARE_INDEX: string = 'https://foxofice.github.io/sub_share/subtitles.json';
const GH_PROXY: string = 'https://gh-proxy.com/';

function rankLanguage(lang: string): number {
  const i: number = LANG_PREFERENCE.indexOf(lang);
  return i < 0 ? 99 : i;
}

function rankFormat(format: string): number {
  const i: number = FORMAT_PREFERENCE.indexOf(format);
  return i < 0 ? 99 : i;
}

/** 从剧集名里解析 S01E02 / 第2集 / EP02，用于在线精确匹配 */
export function parseSeasonEpisode(name: string): SeasonEpisodePos {
  const s: string = name.trim();
  let m: RegExpMatchArray | null = s.match(/S(\d{1,2})\s*E(\d{1,3})/i);
  if (m !== null) return new SeasonEpisodeResult(Number(m[1]), Number(m[2]));
  m = s.match(/第\s*(\d{1,3})\s*集/);
  if (m !== null) return new SeasonEpisodeResult(1, Number(m[1]));
  m = s.match(/\bE(?:P)?\s*(\d{1,3})\b/i);
  if (m !== null) return new SeasonEpisodeResult(1, Number(m[1]));
  m = s.match(/^(\d{1,3})$/);
  if (m !== null) return new SeasonEpisodeResult(1, Number(m[1]));
  return new SeasonEpisodeResult(0, 0);
}

function writeTextFile(dest: string, text: string): void {
  const f = fs.openSync(dest, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, text);
  } finally {
    fs.closeSync(f);
  }
}

function normalizeKey(text: string): string {
  return text.trim().toLowerCase().replace(/[^0-9a-zA-Z\u4e00-\u9fa5]+/g, '');
}

function episodeKey(pos: SeasonEpisodePos): string {
  if (pos.episode <= 0) return '';
  const s: string = pos.season > 0 ? pos.season.toString() : '1';
  return 's' + s.padStart(2, '0') + 'e' + pos.episode.toString().padStart(2, '0');
}

export class SubtitleService {
  private subShareCache: SubShareItem[] = [];

  /** TheSubtitleDB 优先，字幕共享计划补充；两者都无需 key */
  async searchOnline(title: string, epName: string): Promise<SubtitleCandidate[]> {
    const cleanTitle: string = title.trim();
    if (cleanTitle.length === 0) return [];
    const pos: SeasonEpisodePos = parseSeasonEpisode(epName);
    let out: SubtitleCandidate[] = [];
    try {
      out = await this.searchTheSubtitleDb(cleanTitle, pos, epName);
    } catch (e) {
      hilog.error(0x0001, 'SubtitleService', 'primary failed %{public}s', String((e as Error).message || e));
    }
    try {
      const shared: SubtitleCandidate[] = await this.searchSubShare(cleanTitle);
      for (const c of shared) {
        if (out.length >= 12) break;
        out.push(c);
      }
    } catch (e) {
      hilog.error(0x0001, 'SubtitleService', 'subshare failed %{public}s', String((e as Error).message || e));
    }
    if (out.length === 0 && !/[\u4e00-\u9fa5]/.test(cleanTitle)) {
      hilog.info(0x0001, 'SubtitleService', 'fallback OpenSubtitles');
      try {
        out = await this.searchOpenSubtitles(cleanTitle, pos);
      } catch (e) {
        hilog.error(0x0001, 'SubtitleService', 'fallback failed %{public}s', String((e as Error).message || e));
      }
    }
    hilog.info(0x0001, 'SubtitleService', 'search done candidates=%{public}d', out.length);
    return out;
  }

  private async loadSubShareIndex(): Promise<SubShareItem[]> {
    if (this.subShareCache.length > 0) return this.subShareCache;
    const request = http.createHttp();
    try {
      const response = await request.request(SUB_SHARE_INDEX, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 8000,
        readTimeout: 25000,
        usingCache: true,
        header: { 'User-Agent': UA }
      });
      if (response.responseCode !== 200 || typeof response.result !== 'string') {
        throw new Error('subshare index HTTP ' + response.responseCode);
      }
      this.subShareCache = JSON.parse(response.result as string) as SubShareItem[];
      hilog.info(0x0001, 'SubtitleService', 'subshare index loaded=%{public}d', this.subShareCache.length);
      return this.subShareCache;
    } finally {
      request.destroy();
    }
  }

  private async searchSubShare(title: string): Promise<SubtitleCandidate[]> {
    const key: string = normalizeKey(title);
    if (key.length === 0) return [];
    const items: SubShareItem[] = await this.loadSubShareIndex();
    const seen: Set<string> = new Set<string>();
    const out: SubtitleCandidate[] = [];
    for (const item of items) {
      const fields: string[] = [item.chs || '', item.cht || '', item.jp || '', item.en || '', item.rome || ''];
      let hit: boolean = false;
      for (const f of fields) {
        const nk: string = normalizeKey(f);
        if (nk.length > 0 && (nk.includes(key) || key.includes(nk))) { hit = true; break; }
      }
      if (!hit || !item.path) continue;
      const group: string = item.path + '|' + (item.source || '') + '|' + (item.sub_name || '') + '|' + (item.extension || '');
      if (seen.has(group)) continue;
      seen.add(group);
      const ext: string = (item.extension || '.ass').replace('.', '').toLowerCase();
      out.push({
        id: item.id,
        language: 'zh',
        format: ext,
        label: '字幕共享计划 · ' + (item.chs || item.jp || title) + ' · ' + (item.sub_name || '') + ' · ' + ext.toUpperCase(),
        downloadUrl: '',
        source: 'share',
        repoPath: item.path.replace(/\\/g, '/'),
        subName: item.sub_name || '',
        shareSource: item.source || 'BD',
        shareExt: item.extension || '.ass'
      });
      if (out.length >= 6) break;
    }
    return out;
  }

  private encodePath(path: string): string {
    return path.split('/').map((part: string): string => encodeURIComponent(part)).join('/');
  }

  private async resolveSubShare(candidate: SubtitleCandidate, epName: string): Promise<string> {
    const folder: string = 'subs_list/' + (candidate.repoPath || '') + '/' +
      (candidate.shareSource || 'BD') + '/' + (candidate.subName || '');
    const api: string = GH_PROXY + 'https://api.github.com/repos/foxofice/sub_share/contents/' + this.encodePath(folder);
    const request = http.createHttp();
    let files: GitHubContent[] = [];
    try {
      const response = await request.request(api, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 8000,
        readTimeout: 20000,
        usingCache: false,
        header: { 'User-Agent': UA }
      });
      if (response.responseCode !== 200 || typeof response.result !== 'string') {
        throw new Error('GitHub目录 HTTP ' + response.responseCode);
      }
      files = JSON.parse(response.result as string) as GitHubContent[];
    } finally {
      request.destroy();
    }
    const pos: SeasonEpisodePos = parseSeasonEpisode(epName);
    const ext: string = candidate.shareExt || '.ass';
    const candidates: string[] = files.filter((f: GitHubContent): boolean => {
      if (f.type !== 'file') return false;
      const n: string = f.name.toLowerCase();
      return n.endsWith('.chs' + ext.toLowerCase()) || n.endsWith('.sc_' + ext.toLowerCase());
    }).map((f: GitHubContent): string => f.name);
    let chosen: string = '';
    for (const name of candidates) {
      if (pos.episode <= 0) { chosen = name; break; }
      const m: RegExpMatchArray | null = name.match(/#(\d{1,3})|EP(?:ISODE)?\s*(\d{1,3})|第\s*(\d{1,3})\s*[话集]/i);
      if (m === null) continue;
      const n: number = Number(m[1] || m[2] || m[3]);
      if (n === pos.episode) { chosen = name; break; }
    }
    if (chosen.length === 0) throw new Error('未找到匹配集数字幕');
    const raw: string = 'https://raw.githubusercontent.com/foxofice/sub_share/master/' +
      this.encodePath(folder + '/' + chosen);
    return GH_PROXY + raw;
  }

  private searchVariants(title: string): string[] {
    const out: string[] = [title];
    const part: string = title.split(/[·:：\-—|]/)[0].trim();
    if (part.length > 0 && out.indexOf(part) < 0) out.push(part);
    const de: string = title.split('的')[0].trim();
    if (de.length >= 3 && out.indexOf(de) < 0) out.push(de);
    if (title.length > 6) {
      const head: string = title.slice(0, 6);
      if (out.indexOf(head) < 0) out.push(head);
    }
    return out.slice(0, 4);
  }

  private async searchTheSubtitleDb(title: string, pos: SeasonEpisodePos, epName: string): Promise<SubtitleCandidate[]> {
    for (const q of this.searchVariants(title)) {
      const out: SubtitleCandidate[] = await this.queryTheSubtitleDb(q, pos, epName);
      if (out.length > 0) return out;
    }
    return [];
  }

  private async queryTheSubtitleDb(title: string, pos: SeasonEpisodePos, epName: string): Promise<SubtitleCandidate[]> {
    let path: string = '/v1/by-title';
    if (pos.season > 0) {
      path += '/season/' + pos.season;
      if (pos.episode > 0) path += '/episode/' + pos.episode;
    }
    const url: string = API_BASE + path + '?q=' + encodeURIComponent(title) + '&lang=zh,zt,en&limit=30';
    hilog.info(0x0001, 'SubtitleService', 'primary q=%{public}s ep=%{public}s', title, epName);
    const request = http.createHttp();
    try {
      const response = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 8000,
        readTimeout: 18000,
        usingCache: false,
        header: { 'User-Agent': UA }
      });
      if (response.responseCode !== 200 || typeof response.result !== 'string') {
        throw new Error('TheSubtitleDB HTTP ' + response.responseCode);
      }
      const body = JSON.parse(response.result as string) as SubtitleApiResponse;
      if (!body.data) throw new Error('TheSubtitleDB 无数据');
      const matched: string = body.match?.name || body.data.subtitles?.items?.[0]?.release_name || title;
      const out: SubtitleCandidate[] = [];
      const pushItems = (items: SubtitleApiItem[] | undefined, label: string): void => {
        if (!items) return;
        for (const item of items) {
          if (!item.download_url || item.id <= 0) continue;
          out.push({
            id: item.id,
            language: item.language,
            format: item.format,
            label: matched + (label.length > 0 ? ' · ' + label : '') +
              ' · ' + (item.release_name || ('#' + item.id)) + ' [' + item.language + '/' + item.format + ']',
            downloadUrl: item.download_url,
            source: 'sdb'
          });
        }
      };
      pushItems(body.data.subtitles?.items, '');
      const seasons: SubtitleApiSeason[] = body.data.seasons || [];
      for (const season of seasons) {
        const episodes: SubtitleApiEpisode[] = season.episodes || [];
        for (const ep of episodes) {
          if (pos.episode > 0 && ep.episode !== pos.episode) continue;
          pushItems(ep.subtitles?.items, 'S' + ep.season + 'E' + ep.episode);
        }
      }
      out.sort((a: SubtitleCandidate, b: SubtitleCandidate): number => {
        const d: number = rankLanguage(a.language) - rankLanguage(b.language);
        if (d !== 0) return d;
        return rankFormat(a.format) - rankFormat(b.format);
      });
      return out.slice(0, 12);
    } finally {
      request.destroy();
    }
  }

  private async searchOpenSubtitles(title: string, pos: SeasonEpisodePos): Promise<SubtitleCandidate[]> {
    const langs: string[] = ['chi', 'eng'];
    const out: SubtitleCandidate[] = [];
    for (const lang of langs) {
      let path: string = '/search/';
      if (pos.episode > 0) path += 'episode-' + pos.episode + '/';
      path += 'query-' + encodeURIComponent(title.toLowerCase());
      if (pos.season > 0) path += '/season-' + pos.season;
      path += '/sublanguageid-' + lang;
      const request = http.createHttp();
      try {
        const response = await request.request(OS_BASE + path, {
          method: http.RequestMethod.GET,
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 8000,
          readTimeout: 30000,
          usingCache: false,
          header: { 'User-Agent': UA }
        });
        if (response.responseCode !== 200 || typeof response.result !== 'string') continue;
        const items: OpenSubtitleItem[] = JSON.parse(response.result as string) as OpenSubtitleItem[];
        for (const item of items) {
          if (!item.SubDownloadLink || item.IDSubtitleFile.length === 0) continue;
          const movie: string = normalizeKey(item.MovieName || item.SubFileName);
          const wanted: string = normalizeKey(title);
          if (movie.length > 0 && wanted.length > 0 && movie.indexOf(wanted) < 0) continue;
          out.push({
            id: Number(item.IDSubtitleFile),
            language: lang === 'chi' ? 'zh' : 'en',
            format: 'srt',
            label: (item.MovieName || item.SubFileName) + ' [' + (item.LanguageName || lang) + ']',
            downloadUrl: item.SubDownloadLink,
            source: 'os'
          });
          if (out.length >= 12) break;
        }
      } catch (e) {
        hilog.error(0x0001, 'SubtitleService', 'os %{public}s failed', lang);
      } finally {
        request.destroy();
      }
      if (out.length >= 12) break;
    }
    return out;
  }

  /** 记住「片名+集数 → 字幕文件」，供下次播放自动加载 */
  remember(filesDir: string, title: string, epName: string, path: string): void {
    if (path.length === 0) return;
    const dir: string = filesDir + '/subtitles';
    if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
    const indexFile: string = dir + '/auto_index.json';
    let entries: SubtitleIndexEntry[] = [];
    try {
      if (fs.accessSync(indexFile)) {
        const st = fs.statSync(indexFile);
        const buf = new ArrayBuffer(st.size);
        const f = fs.openSync(indexFile, fs.OpenMode.READ_ONLY);
        try { fs.readSync(f.fd, buf); } finally { fs.closeSync(f); }
        entries = JSON.parse(new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf))) as SubtitleIndexEntry[];
      }
    } catch (e) {
      entries = [];
    }
    const key: string = normalizeKey(title);
    const ep: string = episodeKey(parseSeasonEpisode(epName));
    const rest: SubtitleIndexEntry[] = entries.filter((e: SubtitleIndexEntry): boolean =>
      !(e.titleKey === key && e.epKey === ep));
    rest.push({ titleKey: key, epKey: ep, path: path, time: Date.now() });
    writeTextFile(indexFile, JSON.stringify(rest));
    hilog.info(0x0001, 'SubtitleService', 'remember %{public}s %{public}s -> %{public}s', key, ep, path);
  }

  /** 播放时自动找已下载/已选择的本地字幕 */
  findLocal(filesDir: string, title: string, epName: string): string {
    const dir: string = filesDir + '/subtitles';
    if (!fs.accessSync(dir)) return '';
    const key: string = normalizeKey(title);
    const ep: string = episodeKey(parseSeasonEpisode(epName));
    if (key.length === 0) return '';
    const indexFile: string = dir + '/auto_index.json';
    try {
      if (fs.accessSync(indexFile)) {
        const st = fs.statSync(indexFile);
        const buf = new ArrayBuffer(st.size);
        const f = fs.openSync(indexFile, fs.OpenMode.READ_ONLY);
        try { fs.readSync(f.fd, buf); } finally { fs.closeSync(f); }
        const entries: SubtitleIndexEntry[] = JSON.parse(
          new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf))) as SubtitleIndexEntry[];
        for (const e of entries) {
          if (e.titleKey === key && (e.epKey === ep || e.epKey.length === 0) &&
            e.path.length > 0 && fs.accessSync(e.path)) return e.path;
        }
      }
    } catch (e) {
      hilog.error(0x0001, 'SubtitleService', 'read index failed');
    }
    // 兼容早期版本：文件名里直接带片名
    try {
      const names: string[] = fs.listFileSync(dir);
      for (const name of names) {
        const lower: string = normalizeKey(name);
        if (!lower.includes(key)) continue;
        if (ep.length > 0 && !lower.includes(ep.toLowerCase())) continue;
        const path: string = dir + '/' + name;
        if (fs.accessSync(path)) return path;
      }
    } catch (e) {}
    return '';
  }

  /** 下载候选字幕到应用沙箱 */
  async download(candidate: SubtitleCandidate, filesDir: string, epName: string = ''): Promise<string> {
    const dir: string = filesDir + '/subtitles';
    if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
    const dest: string = dir + '/' + candidate.source + '_' + candidate.id + '.' + candidate.format;
    let url: string = candidate.downloadUrl;
    if (candidate.source === 'share') {
      url = await this.resolveSubShare(candidate, epName);
    }
    hilog.info(0x0001, 'SubtitleService', 'download source=%{public}s url=%{public}s', candidate.source, url);
    if (candidate.source === 'os') {
      await this.downloadOpenSubtitle(url, dest, dir);
      return dest;
    }
    const request = http.createHttp();
    try {
      const response = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 8000,
        readTimeout: 20000,
        usingCache: false,
        header: { 'User-Agent': UA }
      });
      hilog.info(0x0001, 'SubtitleService', 'sdb download http=%{public}d', response.responseCode);
      if (response.responseCode !== 200) throw new Error('字幕下载失败：HTTP ' + response.responseCode);
      const text: string = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(response.result as ArrayBuffer));
      if (text.length === 0) throw new Error('字幕内容为空');
      writeTextFile(dest, text);
      return dest;
    } finally {
      request.destroy();
    }
  }

  private async downloadOpenSubtitle(url: string, dest: string, dir: string): Promise<void> {
    const gzPath: string = dir + '/_tmp_' + Date.now() + '.gz';
    const request = http.createHttp();
    try {
      const response = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 8000,
        readTimeout: 20000,
        usingCache: false,
        header: { 'User-Agent': UA }
      });
      hilog.info(0x0001, 'SubtitleService', 'os download http=%{public}d', response.responseCode);
      if (response.responseCode !== 200) throw new Error('字幕下载失败：HTTP ' + response.responseCode);
      const gzFile = fs.openSync(gzPath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(gzFile.fd, response.result as ArrayBuffer);
      } finally {
        fs.closeSync(gzFile);
      }
      const gz = await zlib.createGZip();
      const chunks: Uint8Array[] = [];
      let total: number = 0;
      try {
        await gz.gzopen(gzPath, 'r');
        while (true) {
          const buf = new ArrayBuffer(64 * 1024);
          const n: number = await gz.gzread(buf);
          if (n <= 0) break;
          const part: Uint8Array = new Uint8Array(buf).slice(0, n);
          chunks.push(part);
          total += n;
        }
      } finally {
        try { await gz.gzclose(); } catch (_e) {}
      }
      const all = new Uint8Array(total);
      let off: number = 0;
      for (const part of chunks) {
        all.set(part, off);
        off += part.length;
      }
      hilog.info(0x0001, 'SubtitleService', 'os decompressed bytes=%{public}d', total);
      const text: string = new util.TextDecoder('utf-8').decodeToString(all);
      if (text.length === 0) throw new Error('字幕内容为空');
      writeTextFile(dest, text);
    } finally {
      request.destroy();
      try { fs.unlinkSync(gzPath); } catch (_e) {}
    }
  }

  /** 本地模式：系统文件选择器 → 复制进沙箱 → 返回可播放路径 */
  async pickLocal(ctx: common.UIAbilityContext, filesDir: string): Promise<string> {
    const dp = new picker.DocumentViewPicker(ctx);
    const opt = new picker.DocumentSelectOptions();
    opt.maxSelectNumber = 1;
    opt.fileSuffixFilters = ['.srt', '.ass', '.ssa', '.vtt'];
    const uris: string[] = await dp.select(opt);
    if (!uris || uris.length === 0) return '';
    const uri: string = uris[0];
    const st = fs.statSync(uri);
    if (!st || st.size <= 0) throw new Error('文件为空');
    const buf = new ArrayBuffer(st.size);
    const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try {
      fs.readSync(src.fd, buf);
    } finally {
      fs.closeSync(src);
    }
    const text: string = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf));
    if (text.length === 0) throw new Error('字幕内容为空');
    const dir: string = filesDir + '/subtitles';
    if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
    const extMatch: RegExpMatchArray | null = uri.toLowerCase().match(/\.(srt|ass|ssa|vtt)$/);
    const ext: string = extMatch === null ? 'srt' : extMatch[1];
    const dest: string = dir + '/local_' + Date.now() + '.' + ext;
    writeTextFile(dest, text);
    hilog.info(0x0001, 'SubtitleService', 'local saved %{public}s', dest);
    return dest;
  }
}
