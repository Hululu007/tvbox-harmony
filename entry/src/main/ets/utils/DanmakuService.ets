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

const MAX_DANMAKU_BYTES: number = 10 * 1024 * 1024;
const DEFAULT_TIMEOUT_MS: number = 25000;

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
        const keys: string[] = ['data', 'list', 'result', 'results', 'items', 'danmakus', 'danmaku'];
        for (let i: number = 0; i < keys.length; i++) {
          const v: Object | undefined = p[keys[i]];
          if (Array.isArray(v)) { arr = v as ESObject[]; break; }
        }
      }
      for (let i: number = 0; i < arr.length; i++) {
        const obj: ESObject = arr[i];
        if (obj === null || typeof obj !== 'object') continue;
        const rec: Record<string, Object> = obj as Record<string, Object>;
        const t: number = normalizeTime(numFrom(rec['time'] !== undefined ? rec['time'] : rec['t'], 0));
        const content: string = strFrom(rec['text'] !== undefined ? rec['text'] : rec['content'], '').trim();
        if (t >= 0 && content.length > 0) {
          const item: DanmakuItem = {
            id: strFrom(rec['id'], String(i)),
            text: content,
            time: t,
            mode: normalizeMode(numFrom(rec['mode'], 1)),
            color: colorFrom(rec['color']),
            fontSize: numFrom(rec['font_size'] !== undefined ? rec['font_size'] : rec['fontSize'], 25)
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
    const body: string = await httpGet(url, undefined, DEFAULT_TIMEOUT_MS);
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

  /** 搜索候选：优先 /danmaku 短接口，兼容 dandanplay 两跳协议 */
  static async searchCandidates(api: string, name: string, episode: string): Promise<DanmakuCandidate[]> {
    const base: string = DanmakuService.normalizeApiUrl(api);
    if (base.length === 0 || name.trim().length === 0 || episode.trim().length === 0) return [];
    const headers: Map<string, string> = new Map<string, string>();
    headers.set('Content-Type', 'application/x-www-form-urlencoded');
    const form: string = 'name=' + encodeURIComponent(name) + '&episode=' + encodeURIComponent(episode);
    try {
      const body: string = await httpPost(base + '/danmaku', form, headers);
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
      return out;
    } catch (_e) {
      return [];
    }
  }
}
