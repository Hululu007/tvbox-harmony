/**
 * 搜索结果封面补全：复用「联网获取扩展信息」(RichMediaMeta) 按结果关键词补封面。
 *
 * 设计约束：
 * - 严格受设置页 metaFetchEnabled 控制，关闭时不发起任何网络请求；
 * - 完全异步/后补，不阻塞搜索结果与来源栏渲染；
 * - 按 generation 作废，退页或重新搜索后旧回调一律丢弃；
 * - 限流（最多 12 个不同候选、2 并发），命中 RichMediaMeta 7 天落盘缓存与失败冷却。
 */
import { VodItem } from '../model/Movie';
import { fetchRichMediaMeta, KEY_META_FETCH, RichMediaMeta } from './RichMediaMeta';
import { PreferencesUtil } from './PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';

const MAX_CANDIDATES: number = 12;
const CONCURRENCY: number = 2;

/** 片名检索参数：清洗后的片名 + 从标题/文件名里识别出的年份（0 表示未识别） */
export interface MediaQueryInfo {
  title: string;
  year: number;
}

const VIDEO_EXT_RE: RegExp =
  /\.(mp4|mkv|avi|mov|rmvb|rm|ts|m2ts|mts|wmv|flv|webm|iso|vob|mpg|mpeg|m4v|3gp|flac|mp3|m4a|aac|wav|ape|rar|zip|7z|tar|gz|srt|ass|ssa|sub|idx|nfo|txt|jpg|jpeg|png|torrent)$/i;

/** 单个 ASCII 技术/发布组标签（分辨率、片源、编码、音轨、语言、压制组常见词） */
const TECH_TOKEN_RE: RegExp =
  /^(?:\d{3,4}[pi]|\d{3,4}x\d{3,4}|\d{2,3}fps|[48]k|uhd|fhd|hd|sd|bluray|blu-ray|bdrip|brrip|bdremux|remux|webrip|web-dl|webdl|web|hdtv|hdrip|dvdrip|hdcam|cam|ts|tc|hq|x264|x265|h264|h265|hevc|avc|av1|xvid|divx|10bit|8bit|10-bit|hdr|hdr10|hdr10\+|dv|dovi|sdr|aac|aac2|ac3|eac3|dd|ddp|ddp5|dts|dts-hd|truehd|atmos|flac|mp3|opus|lpcm|pcm|5\.1|7\.1|2\.0|1\.0|chs|cht|eng|gb|big5|sub|subs|subbed|dub|dubbed|multi|dual|chinese|internal|proper|repack|extended|unrated|imax|nf|amzn|dsnp|hmax|atvp|hulu)$/i;

/** 标题里常见的中文噪声词（整词出现即视为发布标签，而非片名） */
const CJK_NOISE_TOKENS: string[] = [
  '高清', '超清', '蓝光', '原盘', '中字', '中英', '双语', '字幕', '国语', '粤语', '简繁', '简体', '繁体',
  '内封', '外挂', '无删减', '未删减', '全集', '完结', '抢先版', '枪版', '片源', '首发', '压制', '搬运', '下载'
];

/** 方括号/圆括号里的内容像站点、发布组、技术标签时整体丢弃（如 【电影天堂www.xx.com】[1080p]） */
function isNoiseGroup(content: string): boolean {
  const c: string = content.trim();
  if (c.length === 0) return true;
  const lower: string = c.toLowerCase();
  if (lower.indexOf('www.') >= 0 || lower.indexOf('.com') >= 0 || lower.indexOf('.net') >= 0
    || lower.indexOf('.org') >= 0 || lower.indexOf('http') >= 0) {
    return true;
  }
  for (const kw of CJK_NOISE_TOKENS) {
    if (c.indexOf(kw) >= 0) return true;
  }
  if (/^\d{4}$/.test(c)) return true;
  if (/^\d+(\.\d+)?\s*(gb|mb|gib|mib)$/i.test(c)) return true;
  if (/^(s\d+e?\d*|ep?\s*\d+|第\s*[0-9一二三四五六七八九十百千万零两]+\s*[集期话回季部弹].*)$/i.test(c)) return true;
  // 方括号内全部是技术标签/纯数字 → 噪声；纯 ASCII 的方括号组（如 [BTFOX] [YTS.MX]）也按发布组丢弃
  const parts: string[] = c.split(/[\s._\-]+/).filter((x: string): boolean => x.length > 0);
  let allNoise: boolean = parts.length > 0;
  for (const p of parts) {
    if (!TECH_TOKEN_RE.test(p) && !/^\d+$/.test(p)) { allNoise = false; break; }
  }
  if (allNoise) return true;
  if (!/[\u4e00-\u9fff]/.test(c)) return true;
  return false;
}

/** 识别标题/文件名中的发行年份：取最后一个合法 19xx/20xx，且不是 1920x1080 这类分辨率的一部分 */
function pickYear(raw: string): number {
  const re: RegExp = /(19|20)\d{2}/g;
  let best: number = 0;
  let m: RegExpExecArray | null = re.exec(raw);
  while (m !== null) {
    const start: number = m.index;
    const end: number = start + 4;
    const prev: string = start > 0 ? raw.charAt(start - 1) : '';
    const next: string = end < raw.length ? raw.charAt(end) : '';
    const next2: string = end + 1 < raw.length ? raw.charAt(end + 1) : '';
    const prevOk: boolean = prev === '' || !/[0-9a-zA-Z]/.test(prev);
    const nextOk: boolean = next === '' || !/[0-9a-zA-Z]/.test(next);
    // 年份前紧贴中文时仅接受位于末尾（如「明日乐园2026」），避免把「2001太空漫游」的片名当年份剥掉
    const prevCjkOk: boolean = !/[\u4e00-\u9fff]/.test(prev) || end >= raw.length;
    // 年份后紧贴中文（如「2001太空漫游」）视为片名的一部分，不做年份
    const nextCjkOk: boolean = !/[\u4e00-\u9fff]/.test(next);
    // 排除 1920x1080 / 2048x 这类分辨率写法
    const notResolution: boolean = !(next === 'x' || next === 'X') && !(next2 === 'x' || next2 === 'X');
    const num: number = Number(m[0]);
    // 限定 1900~2029，避免把「Blade Runner 2049」这类片名里的数字当年份剥掉
    if (prevOk && nextOk && prevCjkOk && nextCjkOk && notResolution && num >= 1900 && num <= 2029) {
      best = num;
    }
    m = re.exec(raw);
  }
  return best;
}

/**
 * 把搜索/磁力结果名解析为可检索的片名与年份。
 * 典型输入：`【明日乐园】第六集06 4K`、`You.Can.See.Everything.2026.1080p.WEBRip.10Bit.DDP5.1.x265-NeoNoir.mkv`、
 * `兰香如故09-12.2160p`；链接/磁力/口令/状态行返回空片名。
 */
export function parseMediaQuery(rawName: string): MediaQueryInfo {
  const raw: string = (rawName || '').trim();
  if (raw.length === 0) return { title: '', year: 0 };
  if (/^(magnet:|thunder:|ed2k:|http:\/\/|https:\/\/|hiker:\/\/|copy:\/\/)/i.test(raw)) return { title: '', year: 0 };
  if (/^[0-9a-f]{32,64}$/i.test(raw)) return { title: '', year: 0 };
  if (/^(hash|size|filesize|md5|sha1|sha256|info|note|desc|备注|说明|大小|文件大小|哈希|校验|磁力|链接|编号)\s*[:：]/i.test(raw)) {
    return { title: '', year: 0 };
  }

  let s: string = raw;
  s = s.replace(VIDEO_EXT_RE, '');
  const year: number = pickYear(s);
  if (year > 0) {
    // 只剥掉识别为年份的那一处（最后一个），避免误删片名里的同名数字
    const idx: number = s.lastIndexOf(String(year));
    if (idx >= 0) {
      s = s.substring(0, idx) + ' ' + s.substring(idx + 4);
    }
  }

  // 方括号组：片名保留、发布组/站点/技术标签丢弃
  s = s.replace(/[\[\(【（\{]([^\]\)】）\}]*)[\]\)】）\}]/g, (_m: string, inner: string): string => {
    return isNoiseGroup(inner) ? ' ' : (' ' + inner + ' ');
  });
  // 书名号/引号只去符号保留内容
  s = s.replace(/[《》「」『』]/g, ' ');
  // 统一分隔符
  s = s.replace(/[._]+/g, ' ');
  s = s.replace(/[\u00a0\u3000]/g, ' ');

  // 剧集/季集标记
  const hasEpisode: boolean =
    /第\s*[0-9一二三四五六七八九十百千万零两]+\s*[集期话回季部弹]|\bS\d{1,2}\s*E\d{1,3}\b|\bEP?\s*\d{1,3}\b/i.test(s);
  s = s.replace(/第\s*[0-9一二三四五六七八九十百千万零两]+\s*[集期话回季部弹]\s*\d{0,3}/g, ' ');
  s = s.replace(/\bS\d{1,2}\s*E\d{1,3}\b/gi, ' ');
  s = s.replace(/\bS\d{1,2}\b/gi, ' ');
  s = s.replace(/\bEP?\s*\d{1,3}\b/gi, ' ');

  const tokens: string[] = s.split(/\s+/).filter((t: string): boolean => t.length > 0);
  const kept: string[] = [];
  for (let tk of tokens) {
    tk = tk.replace(/^[-~@#+,;:]+|[-~@#+,;:]+$/g, '');
    if (tk.length === 0) continue;
    // 连字符复合词（x265-NeoNoir / WEB-DL / Blu-Ray / 10-bit）：含技术标签则整体丢弃，避免把发布组拼回片名；
    // 普通片名（Spider-Man）不含技术标签，原样保留
    if (tk.indexOf('-') > 0) {
      const parts: string[] = tk.split('-').filter((p: string): boolean => p.length > 0);
      let hasTech: boolean = false;
      for (const p of parts) {
        if (TECH_TOKEN_RE.test(p)) { hasTech = true; break; }
      }
      if (hasTech) {
        for (const p of parts) {
          if (!TECH_TOKEN_RE.test(p) && /[\u4e00-\u9fff]/.test(p)) kept.push(p);
        }
        continue;
      }
    }
    if (TECH_TOKEN_RE.test(tk)) continue;
    if (CJK_NOISE_TOKENS.indexOf(tk) >= 0) continue;
    if (/^\d+(\.\d+)?(gb|mb|gib|mib)$/i.test(tk)) continue;
    if (/^\d{1,2}[-~]\d{1,2}$/.test(tk)) continue;
    // 「12集全」「06集」「EP12」这类集数标记
    if (/^\d{1,3}\s*[集期话回季部](全|完|全集)?$/.test(tk)) continue;
    if (/^(ep|e)\s*\d{1,3}$/i.test(tk)) continue;
    if (/^\d+$/.test(tk)) {
      // 1~2 位纯数字基本是集数/音轨/分卷；3 位以上可能是片名（300、1917 已作为年份处理）
      if (tk.length <= 2) continue;
      kept.push(tk);
      continue;
    }
    // 中文紧贴集数/日期：兰香如故09-12 → 兰香如故；明日乐园06 → 明日乐园；保留「流浪地球2」这类单数字续集
    let m: RegExpExecArray | null = /^(.*[\u4e00-\u9fff])(\d{1,2}[-~]\d{1,2})$/.exec(tk);
    if (m !== null) { tk = m[1]; }
    m = /^(.*[\u4e00-\u9fff])(0\d|\d{2,3})$/.exec(tk);
    if (m !== null) { tk = m[1]; }
    if (tk.length === 0) continue;
    kept.push(tk);
  }
  let title: string = kept.join(' ').replace(/\s+/g, ' ').trim();
  title = title.replace(/^[\s\-_:：,，.。!！?？~]+|[\s\-_:：,，.。!！?？~]+$/g, '');
  // 「剧名 第六集：本集标题」：带集数标记时冒号后是单集副标题，检索片名只保留冒号前部分
  if (hasEpisode) {
    const c1: number = title.indexOf('：');
    const c2: number = title.indexOf(':');
    let ci: number = -1;
    if (c1 >= 0 && c2 >= 0) { ci = Math.min(c1, c2); }
    else if (c1 >= 0) { ci = c1; }
    else if (c2 >= 0) { ci = c2; }
    if (ci > 0) { title = title.substring(0, ci).trim(); }
  }
  if (title.length === 0) {
    // 全被过滤时退回原始串（仅去扩展名与括号符号），至少保留可搜索线索
    title = raw.replace(VIDEO_EXT_RE, '').replace(/[\[\]\(\)【】（）《》「」『』]/g, ' ')
      .replace(/\s+/g, ' ').trim();
  }
  if (title.length > 40) title = title.substring(0, 40).trim();
  return { title, year };
}

/** 从结果标题提取查封面的片名关键词；链接/磁力/口令类条目返回空串 */
export function extractCoverQuery(rawName: string): string {
  return parseMediaQuery(rawName).title;
}

/** 从结果标题/文件名提取年份；未识别返回 0 */
export function extractCoverYear(rawName: string): number {
  return parseMediaQuery(rawName).year;
}

function posterOf(meta: RichMediaMeta | null): string {
  if (meta === null) return '';
  if (meta.poster.length > 0) return meta.poster;
  return meta.backdrop;
}

/**
 * 异步补全封面；每查到一个有效封面立即回调 onBatch(gen, titleToPoster)。
 * 回调中的 gen 与当前搜索 generation 不一致时必须忽略。
 */
export async function enrichSearchCovers(
  gen: number,
  items: VodItem[],
  keyword: string,
  isCurrent: (gen: number) => boolean,
  onBatch: (gen: number, titleToPoster: Map<string, string>) => void
): Promise<void> {
  if (items.length === 0) return;
  try {
    const enabled: boolean = await PreferencesUtil.getBool(KEY_META_FETCH, false);
    if (!enabled || !isCurrent(gen)) return;
  } catch (_e) {
    return;
  }

  const kw: string = keyword.trim();
  const candidates: string[] = [];
  const titleYear: Map<string, number> = new Map<string, number>();
  const seen: Set<string> = new Set<string>();
  const add = (s: string, year: number): void => {
    if (s.length < 2 || seen.has(s)) return;
    seen.add(s);
    candidates.push(s);
    if (year >= 1900 && year <= 2100) titleYear.set(s, year);
  };
  // 优先取真正带片名的结果；标题与关键词相关的排前面
  const named: string[] = [];
  const others: string[] = [];
  for (const v of items) {
    if (v.pic.length > 0) continue;
    const q: MediaQueryInfo = parseMediaQuery(v.name);
    const clean: string = q.title;
    if (clean.length === 0) continue;
    const lower: string = clean.toLowerCase();
    // 列表项没给年份时从标题/文件名里提取（磁力结果常见 2026 / 2160p 这类文件名）
    const year: number = (v.year >= 1900 && v.year <= 2100) ? v.year : q.year;
    if (kw.length > 0 && (lower.indexOf(kw.toLowerCase()) >= 0 || kw.toLowerCase().indexOf(lower) >= 0)) {
      named.push(clean);
    } else {
      others.push(clean);
    }
    if (year >= 1900 && year <= 2100) titleYear.set(clean, year);
  }
  for (const s of named) { add(s, titleYear.get(s) ?? 0); if (candidates.length >= MAX_CANDIDATES) break; }
  for (const s of others) { add(s, titleYear.get(s) ?? 0); if (candidates.length >= MAX_CANDIDATES) break; }
  // 结果标题全是文件名/口令时，直接用搜索关键词兜底一张封面
  if (kw.length > 0) add(kw, 0);
  if (candidates.length === 0) return;
  hilog.info(0x0001, 'SearchCoverEnricher', 'enabled gen=%{public}d candidates=%{public}d',
    gen, candidates.length);

  const found: Map<string, string> = new Map<string, string>();
  let cursor: number = 0;
  const runners: Promise<void>[] = [];
  const count: number = Math.min(CONCURRENCY, candidates.length);
  for (let i: number = 0; i < count; i++) {
    runners.push((async (): Promise<void> => {
      while (true) {
        if (!isCurrent(gen)) return;
        const idx: number = cursor++;
        if (idx >= candidates.length) return;
        const title: string = candidates[idx];
        try {
          const meta: RichMediaMeta | null = await fetchRichMediaMeta(title, titleYear.get(title) ?? 0, '');
          const pic: string = posterOf(meta);
          if (pic.length > 0) {
            hilog.info(0x0001, 'SearchCoverEnricher', 'cover hit title=%{public}s',
              title.substring(0, 40));
            found.set(title, pic);
            onBatch(gen, new Map<string, string>(found));
          }
        } catch (_e) {
          // 单个片名查询失败不影响其余结果封面
        }
      }
    })());
  }
  await Promise.all(runners);
  if (!isCurrent(gen) || found.size === 0) return;
  // 兜底：结果标题各自查不到时，用关键词封面回填无封面条目
  const fallback: string = found.get(kw) ?? '';
  if (fallback.length > 0) {
    onBatch(gen, new Map<string, string>(found));
  }
}
