import fs from '@ohos.file.fs';
import util from '@ohos.util';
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

interface SubtitleApiResponse {
  ok?: boolean;
  data?: SubtitleApiData;
  error?: SubtitleApiError;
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
const LANG_PREFERENCE: string[] = ['zh', 'zt', 'en'];
const FORMAT_PREFERENCE: string[] = ['srt', 'ass', 'vtt', 'ssa'];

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

export class SubtitleService {
  /** 在线自动匹配：TheSubtitleDB 公开 API，无需 key */
  async searchOnline(title: string, epName: string): Promise<SubtitleCandidate[]> {
    const cleanTitle: string = title.trim();
    if (cleanTitle.length === 0) return [];
    const pos = parseSeasonEpisode(epName);
    let path: string = '/v1/by-title';
    if (pos.season > 0) {
      path += '/season/' + pos.season;
      if (pos.episode > 0) path += '/episode/' + pos.episode;
    }
    const url: string = API_BASE + path + '?q=' + encodeURIComponent(cleanTitle) +
      '&lang=zh,zt,en&limit=30';
    const request = http.createHttp();
    try {
      const response = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 5000,
        readTimeout: 10000,
        usingCache: false
      });
      if (response.responseCode !== 200 || typeof response.result !== 'string') {
        throw new Error('字幕搜索失败：HTTP ' + response.responseCode);
      }
      hilog.info(0x0001, 'SubtitleService', 'search response http=%{public}d len=%{public}d', response.responseCode, (response.result as string).length);
      const body = JSON.parse(response.result as string) as SubtitleApiResponse;
      if (body.ok === false || !body.data) {
        const msg: string = body.error?.message || '未知错误';
        hilog.error(0x0001, 'SubtitleService', 'search api error %{public}s', msg);
        throw new Error('字幕服务：' + msg);
      }
      const out: SubtitleCandidate[] = [];
      const pushItems = (items: SubtitleApiItem[] | undefined, label: string): void => {
        if (!items) return;
        for (const item of items) {
          if (!item.download_url || item.id <= 0) continue;
          out.push({
            id: item.id,
            language: item.language,
            format: item.format,
            label: (label.length > 0 ? label + ' · ' : '') +
              (item.release_name || ('#' + item.id)) + ' [' + item.language + '/' + item.format + ']',
            downloadUrl: item.download_url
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
      hilog.info(0x0001, 'SubtitleService', 'search candidates=%{public}d', out.length);
      return out.slice(0, 12);
    } finally {
      request.destroy();
    }
  }

  /** 下载候选字幕到应用沙箱 */
  async download(candidate: SubtitleCandidate, filesDir: string): Promise<string> {
    const dir: string = filesDir + '/subtitles';
    if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
    const safeName: string = 'online_' + candidate.id + '.' + candidate.format;
    const dest: string = dir + '/' + safeName;
    const request = http.createHttp();
    try {
      const response = await request.request(candidate.downloadUrl, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 5000,
        readTimeout: 12000,
        usingCache: false
      });
      if (response.responseCode !== 200) throw new Error('字幕下载失败：HTTP ' + response.responseCode);
      const text: string = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(response.result as ArrayBuffer));
      if (text.length === 0) throw new Error('字幕内容为空');
      const f = fs.openSync(dest, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, text);
      } finally {
        fs.closeSync(f);
      }
      return dest;
    } finally {
      request.destroy();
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
    const dst = fs.openSync(dest, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(dst.fd, text);
    } finally {
      fs.closeSync(dst);
    }
    hilog.info(0x0001, 'SubtitleService', 'local saved %{public}s', dest);
    return dest;
  }
}
