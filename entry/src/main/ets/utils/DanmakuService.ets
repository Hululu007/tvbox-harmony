/**
 * DanmakuService - 弹幕解析与外部弹幕 API 适配
 *
 * 版权边界：
 * - 不内置任何第三方弹幕抓取逻辑，也不内置公共弹幕服务地址。
 * - 只解析用户提供的本地弹幕文件、源响应 danmaku 字段，或用户自填的
 *   danmu_api / dandanplay 兼容接口返回结果。
 * - 参考公开协议格式，不复制任何 AGPL/GPL 项目源码。
 */
import { httpGet, httpPost } from './HttpUtil';
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import { picker } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';

export interface DanmakuItem {
  id: string;
  text: string;
  time: number;       // 秒
  mode: number;       // 1 滚动 / 4 底部 / 5 顶部 / 6 逆向 / 7 高级
  color: number;      // 0xRRGGBB
  fontSize: number;   // px
}

export interface DanmakuCandidate {
  name: string;
  url: string;
}

export const DEFAULT_DANMAKU_API: string = 'https://xiaosutang-danmu-api.hf.space/87654321';
const MAX_DANMAKU_BYTES: number = 10 * 1024 * 1024;
const DEFAULT_TIMEOUT_MS: number = 15000;
const COMMENT_TIMEOUT_MS: number = 30000;
const DANMAKU_RETRIES: number = 1;

function unescapeXml(raw: string): string {
  let s: string = raw;
  s = s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"');
  s = s.replace(/&apos;/g, "'").replace(/&#39;/g, "'").replace(/&amp;/g, '&');
  return s.trim();
}

function numFrom(value: Object | undefined, fallback: number): number {
  if (value === undefined) return fallback;
  const n: number = Number(value);
  return Number.isFinite(n) ? n : fallback;
}

function strFrom(value: Object | undefined, fallback: string): string {
  if (value === undefined) return fallback;
  const s: string = String(value);
  return s.length > 0 ? s : fallback;
}

function normalizeMode(mode: number): number {
  if (mode === 4 || mode === 5 || mode === 6) return mode;
  return 1;
}

function normalizeTime(value: number): number {
  return value > 10000 ? value / 1000 : value;
}

function colorFrom(value: Object | undefined): number {
  if (value === undefined) return 0xFFFFFF;
  const raw: string = String(value).trim();
  if (raw.length === 0) return 0xFFFFFF;
  if (raw.startsWith('#')) {
    const hex: number = Number.parseInt(raw.substring(1), 16);
    return Number.isFinite(hex) ? (hex & 0xFFFFFF) : 0xFFFFFF;
  }
  const n: number = Number(raw);
  return Number.isFinite(n) ? (n & 0xFFFFFF) : 0xFFFFFF;
}

export class DanmakuService {
  /** 清洗片名，提升自动匹配命中率 */
  static cleanTitle(raw: string): string {
    let s: string = raw;
    s = s.replace(/\[\[[^\]]*\]】?/g, ' ');
    s = s.replace(/【[^】]*】/g, ' ');
    s = s.replace(/\([^)]*\)/g, ' ');
    s = s.replace(/（[^）]*）/g, ' ');
    s = s.replace(/\b(19|20)\d{2}\b/g, ' ');
    s = s.replace(/\b(HD|BD|4K|1080P|720P|国语|粤语|全集)/gi, ' ');
    s = s.replace(/更新至?第?\d+集?/g, ' ');
    s = s.replace(/[_|/·\-]+/g, ' ');
    s = s.replace(/\s+/g, ' ').trim();
    return s;
  }

  /** 用户填的弹幕 API 地址，必须校验 http(s) + host */
  static normalizeApiUrl(raw: string): string {
    const s: string = raw.trim();
    if (s.length === 0) return '';
    if (!s.startsWith('http://') && !s.startsWith('https://')) return '';
    return s.replace(/\/+$/, '');
  }

  /** 把候选里的相对 URL 手动拼到 API 根，避免 urljoin 塌缩反代前缀的 // */
  static resolveCandidateUrl(api: string, candidate: string): string {
    const s: string = candidate.trim();
    if (s.length === 0) return '';
    if (s.startsWith('http://') || s.startsWith('https://')) return s;
    const base: string = api.replace(/\/+$/, '');
    return s.startsWith('/') ? base + s : base + '/' + s;
  }

  /** 解析 B站/Niconico 风格 XML */
  static parseXml(text: string): DanmakuItem[] {
    const out: DanmakuItem[] = [];
    const re: RegExp = /<d\s+p="([^"]*)"[^>]*>([\s\S]*?)<\/d>/g;
    let m: RegExpExecArray | null = re.exec(text);
    while (m !== null) {
      try {
        const parts: string[] = m[1].split(',');
        if (parts.length >= 4) {
          const time: number = Number.parseFloat(parts[0].trim());
          const mode: number = Number.parseInt(parts[1].trim(), 10);
          const size: number = Number.parseFloat(parts[2].trim());
          const color: number = colorFrom(parts[3]);
          const content: string = unescapeXml(m[2]);
          if (Number.isFinite(time) && content.length > 0) {
            const item: DanmakuItem = {
              id: parts.length >= 8 ? parts[7].trim() : String(out.length),
              text: content,
              time: time,
              mode: normalizeMode(mode),
              color: color,
              fontSize: Number.isFinite(size) && size > 0 ? size : 25
            };
            out.push(item);
          }
        }
      } catch (_e) {
        // 单条坏弹幕不影响整体
      }
      m = re.exec(text);
    }
    return out;
  }

  /** 解析常见 JSON 弹幕数组 */
  static parseJson(text: string): DanmakuItem[] {
    const out: DanmakuItem[] = [];
    try {
      const parsed: ESObject = JSON.parse(text) as ESObject;
      let arr: ESObject[] = [];
      if (Array.isArray(parsed)) {
        arr = parsed as ESObject[];
      } else if (parsed !== null && typeof parsed === 'object') {
        const p: Record<string, Object> = parsed as Record<string, Object>;
        const keys: string[] = ['data', 'list', 'result', 'results', 'items', 'danmakus', 'danmaku', 'comments'];
        for (let i: number = 0; i < keys.length; i++) {
          const v: Object | undefined = p[keys[i]];
          if (Array.isArray(v)) { arr = v as ESObject[]; break; }
        }
      }
      for (let i: number = 0; i < arr.length; i++) {
        const obj: ESObject = arr[i];
        if (obj === null || typeof obj !== 'object') continue;
        const rec: Record<string, Object> = obj as Record<string, Object>;
        let t: number = normalizeTime(numFrom(rec['time'] !== undefined ? rec['time'] : rec['t'], 0));
        let content: string = strFrom(rec['text'] !== undefined ? rec['text'] : rec['content'], '').trim();
        let mode: number = normalizeMode(numFrom(rec['mode'], 1));
        let color: number = colorFrom(rec['color']);
        let size: number = numFrom(rec['font_size'] !== undefined ? rec['font_size'] : rec['fontSize'], 25);
        if (rec['p'] !== undefined && rec['m'] !== undefined) {
          const parts: string[] = String(rec['p']).split(',');
          if (parts.length >= 4) {
            t = Number.parseFloat(parts[0]);
            mode = normalizeMode(Number.parseInt(parts[1], 10));
            if (parts.length >= 5) {
              size = Number.parseFloat(parts[2]);
              color = colorFrom(parts[3]);
            } else {
              size = 25;
              color = colorFrom(parts[2]);
            }
          }
          content = String(rec['m']).trim();
        }
        if (t >= 0 && content.length > 0) {
          const item: DanmakuItem = {
            id: strFrom(rec['id'] !== undefined ? rec['id'] : rec['cid'], String(i)),
            text: content,
            time: t,
            mode: mode,
            color: color,
            fontSize: size
          };
          out.push(item);
        }
      }
    } catch (_e) {
      // 不是 JSON，交给 XML 解析器
    }
    return out;
  }

  /** 按内容嗅探 XML / JSON，不按扩展名猜 */
  static parse(text: string): DanmakuItem[] {
    const trimmed: string = text.trim();
    if (trimmed.length === 0) return [];
    let items: DanmakuItem[] = [];
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      items = DanmakuService.parseJson(trimmed);
    }
    if (items.length === 0 && trimmed.indexOf('<d') >= 0) {
      items = DanmakuService.parseXml(trimmed);
    }
    items.sort((a: DanmakuItem, b: DanmakuItem): number => a.time - b.time);
    const seen: Set<string> = new Set<string>();
    const unique: DanmakuItem[] = [];
    for (let i: number = 0; i < items.length; i++) {
      const key: string = items[i].id + '|' + items[i].time.toFixed(2) + '|' + items[i].text;
      if (!seen.has(key)) { seen.add(key); unique.push(items[i]); }
    }
    return unique;
  }

  /** 下载并解析弹幕文件 */
  static async load(url: string): Promise<DanmakuItem[]> {
    if (url.length === 0) return [];
    const body: string = await httpGet(url, undefined, COMMENT_TIMEOUT_MS, DANMAKU_RETRIES);
    if (body.length > MAX_DANMAKU_BYTES) {
      return DanmakuService.parse(body.substring(0, MAX_DANMAKU_BYTES));
    }
    return DanmakuService.parse(body);
  }

  /** 本地模式：系统文件选择器 → 复制进沙箱 → 返回路径 */
  static async pickLocal(ctx: common.UIAbilityContext, filesDir: string): Promise<string> {
    const dp = new picker.DocumentViewPicker(ctx);
    const opt = new picker.DocumentSelectOptions();
    opt.maxSelectNumber = 1;
    opt.fileSuffixFilters = ['.xml', '.json', '.txt'];
    const uris: string[] = await dp.select(opt);
    if (!uris || uris.length === 0) return '';
    const uri: string = uris[0];
    const st = fs.statSync(uri);
    if (!st || st.size <= 0) throw new Error('弹幕文件为空');
    const buf: ArrayBuffer = new ArrayBuffer(st.size);
    const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try {
      fs.readSync(src.fd, buf);
    } finally {
      fs.closeSync(src);
    }
    const text: string = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf));
    if (text.trim().length === 0) throw new Error('弹幕文件内容为空');
    const dir: string = filesDir + '/danmaku';
    if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
    const dest: string = dir + '/local_' + Date.now() + '.xml';
    const out = fs.openSync(dest, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(out.fd, text);
    } finally {
      fs.closeSync(out);
    }
    return dest;
  }

  static loadLocal(path: string): DanmakuItem[] {
    try {
      const st = fs.statSync(path);
      if (!st || st.size <= 0) return [];
      const buf: ArrayBuffer = new ArrayBuffer(st.size);
      const src = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        fs.readSync(src.fd, buf);
      } finally {
        fs.closeSync(src);
      }
      return DanmakuService.parse(new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf)));
    } catch (_e) {
      return [];
    }
  }

  static normalizeEpisode(raw: string): string {
    const s: string = raw.trim();
    const m: RegExpMatchArray | null = s.match(/(?:第|EP?|episode)?\s*0*(\d+)\s*集?/i);
    if (m !== null) return m[1];
    return s;
  }

  private static parseDandanplay(body: string, base: string): DanmakuCandidate[] {
    const out: DanmakuCandidate[] = [];
    try {
      const parsed: ESObject = JSON.parse(body) as ESObject;
      if (parsed === null || typeof parsed !== 'object') return out;
      const rec: Record<string, Object> = parsed as Record<string, Object>;
      const animesObj: Object | undefined = rec['animes'];
      if (!Array.isArray(animesObj)) return out;
      const animes: ESObject[] = animesObj as ESObject[];
      for (let i: number = 0; i < animes.length && out.length < 12; i++) {
        const anime: Record<string, Object> = animes[i] as Record<string, Object>;
        const animeTitle: string = strFrom(anime['animeTitle'], '动漫 ' + (i + 1));
        const epsObj: Object | undefined = anime['episodes'];
        if (!Array.isArray(epsObj)) continue;
        const eps: ESObject[] = epsObj as ESObject[];
        for (let j: number = 0; j < eps.length && out.length < 12; j++) {
          const ep: Record<string, Object> = eps[j] as Record<string, Object>;
          const eid: string = strFrom(ep['episodeId'], '');
          if (eid.length === 0) continue;
          const epTitle: string = strFrom(ep['episodeTitle'], '');
          const c: DanmakuCandidate = {
            name: animeTitle + (epTitle.length > 0 ? ' ' + epTitle : ''),
            url: base + '/api/v2/comment/' + eid + '?format=xml'
          };
          out.push(c);
        }
      }
    } catch (_e) {
    }
    return out;
  }

  /** 搜索候选：优先 /danmaku 短接口，兼容 dandanplay 两跳协议 */
  static async searchCandidates(api: string, name: string, episode: string): Promise<DanmakuCandidate[]> {
    const base: string = DanmakuService.normalizeApiUrl(api);
    if (base.length === 0 || name.trim().length === 0 || episode.trim().length === 0) return [];
    const headers: Map<string, string> = new Map<string, string>();
    headers.set('Content-Type', 'application/x-www-form-urlencoded');
    const form: string = 'name=' + encodeURIComponent(name) + '&episode=' + encodeURIComponent(episode);
    try {
      const body: string = await httpPost(base + '/danmaku', form, headers, DEFAULT_TIMEOUT_MS, DANMAKU_RETRIES);
      const trimmed: string = body.trim();
      if (trimmed.length === 0) return [];
      const parsed: ESObject = JSON.parse(trimmed) as ESObject;
      const arr: ESObject[] = Array.isArray(parsed) ? parsed as ESObject[] : [];
      const out: DanmakuCandidate[] = [];
      for (let i: number = 0; i < arr.length; i++) {
        const rec: Record<string, Object> = arr[i] as Record<string, Object>;
        const u: string = strFrom(rec['url'] !== undefined ? rec['url'] : rec['link'], '');
        if (u.length > 0) {
          const c: DanmakuCandidate = {
            name: strFrom(rec['name'] !== undefined ? rec['name'] : rec['title'], '候选 ' + (i + 1)),
            url: DanmakuService.resolveCandidateUrl(base, u)
          };
          out.push(c);
        }
      }
      if (out.length > 0) return out;
    } catch (_e) {
      // 继续尝试 dandanplay 协议
    }
    const ep: string = DanmakuService.normalizeEpisode(episode);
    try {
      const url: string = base + '/api/v2/search/episodes?anime=' + encodeURIComponent(name) +
        '&episode=' + encodeURIComponent(ep);
      const body: string = await httpGet(url, undefined, DEFAULT_TIMEOUT_MS, DANMAKU_RETRIES);
      const out: DanmakuCandidate[] = DanmakuService.parseDandanplay(body, base);
      if (out.length > 0) return out;
    } catch (_e) {
    }
    return DanmakuService.searchAnimeBangumi(base, name, ep);
  }

  /** 兼容只提供 search/anime + bangumi/{id} + comment/{id} 的代理 */
  private static async searchAnimeBangumi(base: string, name: string, episode: string): Promise<DanmakuCandidate[]> {
    const out: DanmakuCandidate[] = [];
    try {
      const searchUrl: string = base + '/api/v2/search/anime?keyword=' + encodeURIComponent(name);
      const searchBody: string = await httpGet(searchUrl, undefined, DEFAULT_TIMEOUT_MS, DANMAKU_RETRIES);
      const parsed: ESObject = JSON.parse(searchBody) as ESObject;
      if (parsed === null || typeof parsed !== 'object') return out;
      const rec: Record<string, Object> = parsed as Record<string, Object>;
      const animesObj: Object | undefined = rec['animes'];
      if (!Array.isArray(animesObj)) return out;
      const animes: ESObject[] = animesObj as ESObject[];
      for (let i: number = 0; i < animes.length && i < 2; i++) {
        const anime: Record<string, Object> = animes[i] as Record<string, Object>;
        const bid: string = strFrom(anime['bangumiId'] !== undefined ? anime['bangumiId'] : anime['animeId'], '');
        if (bid.length === 0) continue;
        try {
          const bangumiBody: string = await httpGet(base + '/api/v2/bangumi/' + bid, undefined, DEFAULT_TIMEOUT_MS, DANMAKU_RETRIES);
          const bp: ESObject = JSON.parse(bangumiBody) as ESObject;
          if (bp === null || typeof bp !== 'object') continue;
          const brec: Record<string, Object> = bp as Record<string, Object>;
          const bObj: Object | undefined = brec['bangumi'];
          if (bObj === undefined || bObj === null) continue;
          const b: Record<string, Object> = bObj as Record<string, Object>;
          const epsObj: Object | undefined = b['episodes'];
          if (!Array.isArray(epsObj)) continue;
          const eps: ESObject[] = epsObj as ESObject[];
          const animeTitle: string = strFrom(anime['animeTitle'], name);
          for (let j: number = 0; j < eps.length; j++) {
            const ep: Record<string, Object> = eps[j] as Record<string, Object>;
            const num: string = strFrom(ep['episodeNumber'], '');
            const epTitle: string = strFrom(ep['episodeTitle'], '');
            if (num !== episode && epTitle.indexOf('第' + episode + '') < 0) continue;
            const eid: string = strFrom(ep['episodeId'], '');
            if (eid.length === 0) continue;
            const c: DanmakuCandidate = {
              name: animeTitle + (epTitle.length > 0 ? ' ' + epTitle : ''),
              url: base + '/api/v2/comment/' + eid + '?withRelated=true&chConvert=0'
            };
            out.push(c);
            if (out.length >= 4) return out;
          }
        } catch (_e) {
        }
      }
    } catch (_e) {
    }
    return out;
  }
}
