/**
 * 视频解析规则
 * 管理按域名匹配的解析规则、过滤器、正则提取
 *
 * 【2026-12-30 解析链路增强】
 * 1. 解析接口返回结构化解析：支持嵌套 data/result、数组包裹、header/headers 提取；
 *    旧实现只认顶层 url/data/playUrl/source 且必须带视频扩展名，嵌套返回与无扩展名直链全被丢弃。
 * 2. 接受「与原地址不同的 http(s) 地址」作为解析结果（TVBox 原版口径），排除 .html 与嵌套 url= 的回显。
 * 3. 解析结果短缓存（10 分钟 / 64 条）：切集、重试、预取不再重复请求同一解析接口。
 * 4. 自动解析按「上次成功接口优先 + 失败次数少的优先」排序，并分批竞速（每批 3 个，最多 3 批），
 *    旧实现只试前 3 个接口，全失败后其余接口永远不会被尝试。
 * 5. 非 VIP 域名的非直链地址也会尝试解析接口（旧实现 needParse 要求命中 VIP 域名才真正请求）。
 */
import { httpGet } from '../utils/HttpUtil';
import { isVipUrl } from '../util/DefaultConfig';
import { decodePlaybackToken } from '../utils/PlaybackUrlResolver';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 单条嗅探规则 —— 对应 TVBox 配置的 rules 项。
 *
 * 配置形态：
 *   { "name": "抖音嗅探", "hosts": ["douyin.com"], "regex": ["is_play_url="] }
 *   { "name": "proxy", "hosts": ["a.com=b.com", ".*boku.*"] }
 *   { "name": "夜市點擊", "hosts": ["yeslivetv.com"], "script": ["..."] }
 *
 * hosts 三种写法：
 *   - `a.com=b.com` 域名替换：把地址里的 a.com 换成 b.com
 *   - `.*boku.*`    正则匹配（TVBox 原版语义，按正则编译）
 *   - `douyin.com`  字面量匹配（子串包含）
 */
export interface ParseRule {
  name: string;
  /** 域名匹配项：字面量 / `a=b` 域名替换 / 正则 */
  hosts: string[];
  /** 嗅探白名单：命中 hosts 的候选地址必须匹配其一才放行；空表示只标记不限制 */
  regex: string[];
  /** WebView 点击脚本：当前没有 WebView 嗅探器，仅保留字段、不执行 */
  script: string[];
}

/** 兼容配置里写成单值或数组的字段 */
function toStringList(v: Object | undefined): string[] {
  if (v === undefined || v === null) { return []; }
  if (Array.isArray(v)) {
    const out: string[] = [];
    for (const item of v as Object[]) {
      const s: string = String(item).trim();
      if (s.length > 0) { out.push(s); }
    }
    return out;
  }
  const single: string = String(v).trim();
  return single.length > 0 ? [single] : [];
}

/**
 * script 规则降级用的视频格式白名单：
 * 配置里的 click 脚本（如 video.js 播放按钮、确认弹窗）需要 WebView DOM 才能执行，
 * 当前没有 WebView 嗅探器。取其意图——「该站点的视频地址是媒体直链」——
 * 转成 regex 白名单，让页面嗅探只放行带视频扩展名的候选，过滤广告/预览片段。
 */
const SCRIPT_FALLBACK_REGEX: string[] = [
  '\\.(?:m3u8|mp4|flv|mkv|m4v|ts)(?:[?&#]|$)',
  'video/tos/'
];

/**
 * 把配置里的 rules 数组转成 ParseRule[]。
 * 容错：非对象项、空项一律跳过；hosts/regex/script 允许写成单值。
 */
export function parseSniffRules(arr: Object[] | null): ParseRule[] {
  const out: ParseRule[] = [];
  if (arr === null || !Array.isArray(arr)) { return out; }
  for (const item of arr) {
    if (item === null || item === undefined || typeof item !== 'object' || Array.isArray(item)) { continue; }
    const rec: Record<string, Object> = item as Record<string, Object>;
    const rule: ParseRule = {
      name: rec['name'] !== undefined ? String(rec['name']) : '',
      hosts: toStringList(rec['hosts']),
      regex: toStringList(rec['regex']),
      script: toStringList(rec['script'])
    };
    if (rule.hosts.length === 0 && rule.regex.length === 0 && rule.script.length === 0) { continue; }
    if (rule.regex.length === 0 && rule.script.length > 0) {
      rule.regex = SCRIPT_FALLBACK_REGEX.slice();
    }
    out.push(rule);
  }
  return out;
}

/** 解析结果 */
export interface SniffResult {
  url: string;
  headers: Map<string, string>;
  isVideo: boolean;
}

/** 单个解析接口的结构化返回 */
export interface ParseApiResult {
  /** 是否拿到可用直链 */
  ok: boolean;
  url: string;
  headers: Map<string, string>;
}

/** 视频格式检查的扩展后缀 */
const VIDEO_EXTS: string[] = [
  '.m3u8', '.mp4', '.flv', '.mkv', '.avi', '.mov', '.wmv', '.ts', '.rmvb', '.rm',
  '.webm', '.mpg', '.mpeg', '.m4v', '.f4v', '.3gp', '.asf'
];

/** 解析结果缓存：同一 (解析接口 + 视频地址) 短时间内复用，避免切集/重试重复请求 */
const PARSE_CACHE_TTL_MS: number = 10 * 60 * 1000;
const PARSE_CACHE_MAX: number = 64;
/** 上次成功的解析接口（持久化键） */
const PREF_LAST_OK_PARSE: string = 'parse_api_last_ok';
/** 自动解析：每批并发数与最大批数 */
const AUTO_BATCH_SIZE: number = 3;
const AUTO_MAX_BATCHES: number = 3;

const LOG_DOMAIN: number = 0x0001;
const LOG_TAG: string = 'VideoParseRuler';

class ParseCacheEntry {
  url: string = '';
  headers: Map<string, string> = new Map<string, string>();
  at: number = 0;
}

/** 检查 URL 是否为视频格式 */
export function checkVideoFormat(url: string): boolean {
  if (url.length === 0) return false;
  const lower: string = url.toLowerCase().split('?')[0].split('#')[0];
  for (const ext of VIDEO_EXTS) {
    if (lower.endsWith(ext)) return true;
  }
  // 检查 URL 参数中的格式
  const lowerFull: string = url.toLowerCase();
  for (const ext of VIDEO_EXTS) {
    if (lowerFull.includes(ext + '?') || lowerFull.includes(ext + '&')) return true;
  }
  return false;
}

/** 从 JS 播放器配置片段中取第一个视频地址（兼容 src/file/url 字段与纯字符串数组） */
function findVideoInJsConfig(content: string, baseUrl: string): string {
  const fieldMatch: RegExpMatchArray | null = content.match(/(?:src|file|url)\s*:\s*["']([^"']+)["']/i);
  if (fieldMatch !== null && fieldMatch[1] !== undefined) {
    const u: string = fieldMatch[1].trim();
    if (checkVideoFormat(u)) { return resolveUrl(baseUrl, u); }
  }
  const plainMatch: RegExpMatchArray | null =
    content.match(/["']([^"']+\.(?:m3u8|mp4|flv|mkv|m4v|ts)(?:[?&#][^"']*)?)["']/i);
  if (plainMatch !== null && plainMatch[1] !== undefined) {
    return resolveUrl(baseUrl, plainMatch[1].trim());
  }
  return '';
}

/** 从 HTML 内容中嗅探视频 URL */
export function sniffVideoUrl(html: string, baseUrl: string): string {
  if (html.length === 0) return '';
  // 内嵌 JSON / JS 里常把 '/' 写成 '\\/'（如 https:\/\/cdn...\/index.m3u8），
  // 不先还原会让所有 URL 正则漏检。
  const text: string = html.replace(/\\\//g, '/');

  // 策略 1: 查找 player_aaaa 变量 (常见 CMS)
  const playerMatch: RegExpMatchArray | null = text.match(/player_aaaa\s*=\s*(\{[^}]+\})/);
  if (playerMatch) {
    try {
      const playerObj: Record<string, Object> = JSON.parse(playerMatch[1]) as Record<string, Object>;
      const playUrl: string = playerObj['url'] !== undefined ? String(playerObj['url']) : '';
      if (playUrl.length > 0 && checkVideoFormat(playUrl)) return resolveUrl(baseUrl, playUrl);
    } catch (_e) {}
  }

  // 策略 2: video.js / jwplayer 的 sources 配置：
  //   sources: [{src:"...", type:"application/x-mpegURL"}] 或 sources: ["..."]
  const sourcesMatch: RegExpMatchArray | null = text.match(/sources\s*:\s*\[([^\]]{0,4000})\]/i);
  if (sourcesMatch !== null && sourcesMatch[1] !== undefined) {
    const found: string = findVideoInJsConfig(sourcesMatch[1], baseUrl);
    if (found.length > 0) return found;
  }

  // 策略 3: player.src("...") / player.src({src:"..."})
  const playerSrcMatch: RegExpMatchArray | null =
    text.match(/\.src\s*\(\s*(\{[^}]{0,1000}\}|["'][^"']{1,2000}["'])/i);
  if (playerSrcMatch !== null && playerSrcMatch[1] !== undefined) {
    const found: string = findVideoInJsConfig(playerSrcMatch[1], baseUrl);
    if (found.length > 0) return found;
  }

  // 策略 4: 查找 m3u8/mp4 直接链接
  const patterns: RegExp[] = [
    /https?:\/\/[^"'\s<>]+\.m3u8[^"'\s<>]*/gi,
    /https?:\/\/[^"'\s<>]+\.mp4[^"'\s<>]*/gi,
    /https?:\/\/[^"'\s<>]+\.flv[^"'\s<>]*/gi,
    /https?:\/\/[^"'\s<>]+\.mkv[^"'\s<>]*/gi
  ];

  for (const pattern of patterns) {
    const matches: RegExpMatchArray | null = text.match(pattern);
    if (matches && matches.length > 0) {
      return resolveUrl(baseUrl, matches[0]);
    }
  }

  // 策略 5: 查找 src 属性中的视频
  const srcMatch: RegExpMatchArray | null = text.match(/src\s*=\s*["']([^"']+)["']/i);
  if (srcMatch && srcMatch[1]) {
    const srcUrl: string = srcMatch[1];
    if (checkVideoFormat(srcUrl)) return resolveUrl(baseUrl, srcUrl);
  }

  // 策略 6: 查找 data-url 或 data-src
  const dataMatch: RegExpMatchArray | null = text.match(/data-(?:url|src)\s*=\s*["']([^"']+)["']/i);
  if (dataMatch && dataMatch[1]) {
    const dataUrl: string = dataMatch[1];
    if (checkVideoFormat(dataUrl)) return resolveUrl(baseUrl, dataUrl);
  }

  return '';
}

/** 解析相对 URL 为绝对 URL */
function resolveUrl(baseUrl: string, url: string): string {
  if (url.startsWith('http://') || url.startsWith('https://')) return url;
  if (url.startsWith('//')) return 'https:' + url;
  if (url.startsWith('/')) {
    const idx: number = baseUrl.indexOf('://');
    if (idx < 0) return url;
    const rest: string = baseUrl.substring(idx + 3);
    const slash: number = rest.indexOf('/');
    const host: string = slash < 0 ? rest : rest.substring(0, slash);
    return baseUrl.substring(0, idx + 3) + host + url;
  }
  // 相对路径
  const lastSlash: number = baseUrl.lastIndexOf('/');
  if (lastSlash > 8) return baseUrl.substring(0, lastSlash + 1) + url;
  return baseUrl + '/' + url;
}

/** URL 字段优先级：越靠前越优先命中 */
const URL_KEYS: string[] = ['url', 'playUrl', 'play_url', 'playurl', 'src', 'source', 'video', 'm3u8', 'mp4', 'data', 'result'];
/** header 字段名 */
const HEADER_KEYS: string[] = ['header', 'headers', 'reqHeaders', 'requestHeaders'];

function asRecord(v: Object | null | undefined): Record<string, Object> {
  if (v !== null && v !== undefined && typeof v === 'object' && !Array.isArray(v)) {
    return v as Record<string, Object>;
  }
  return {};
}

function isHttpUrl(u: string): boolean {
  return u.startsWith('http://') || u.startsWith('https://');
}

/** 目标 host 合法性：只允许域名/端口，不允许路径、协议或空白，避免配置写错拼坏地址 */
const HOST_ONLY_RE: RegExp = /^[A-Za-z0-9.\-]+(:\d{1,5})?$/;

/** hosts 项是否是 `a=b` 域名替换（两侧都要有内容） */
function isRedirectEntry(item: string): boolean {
  const eq: number = item.indexOf('=');
  return eq > 0 && eq < item.length - 1;
}

/** 含有正则元字符的 host 项按正则处理（TVBox 原版语义） */
function looksLikeRegex(item: string): boolean {
  return /[*?[\](){}|^$\\]/.test(item);
}

/** 编译正则；非法表达式返回 null，调用方退化为字面量匹配 */
function compileSafe(pattern: string): RegExp | null {
  try {
    return new RegExp(pattern, 'i');
  } catch (_e) {
    return null;
  }
}

/** 取地址的 host（小写、不含端口与 userinfo）；解析不出返回空串 */
function extractHost(url: string): string {
  const m: RegExpMatchArray | null = url.match(/^[A-Za-z][A-Za-z0-9+.\-]*:\/\/([^/?#]+)/);
  if (m === null || m[1] === undefined) { return ''; }
  let authority: string = m[1];
  const at: number = authority.lastIndexOf('@');
  if (at >= 0) { authority = authority.substring(at + 1); }
  const colon: number = authority.indexOf(':');
  if (colon >= 0) { authority = authority.substring(0, colon); }
  return authority.toLowerCase();
}

/**
 * 解析接口返回的地址是否可以当作直链使用：
 * 必须与原地址不同、是 http(s)、不是 .html 页面回显、也不是把原地址再包一层的嵌套解析地址。
 */
function isAcceptableDirect(candidate: string, original: string): boolean {
  if (candidate.length === 0 || !isHttpUrl(candidate)) return false;
  if (candidate === original) return false;
  const lower: string = candidate.toLowerCase();
  if (lower.includes('url=http') || lower.includes('url%3dhttp')) return false;
  const path: string = lower.split('?')[0].split('#')[0];
  if (path.endsWith('.html') || path.endsWith('.htm') || path.endsWith('.shtml')) return false;
  // 无视频扩展名又落在 VIP 站点域名上 = 解析接口失败时回显的播放页，不是直链。
  // 放行会把它当直链交给播放器，并把 parse/jx 清零，阻断后续重试。
  // 带扩展名的地址仍放行，避免误杀 iqiyi / qq / mgtv 自己的 m3u8 分发地址。
  if (!checkVideoFormat(candidate) && isVipUrl(candidate)) return false;
  return true;
}

/** 在 JSON 结构里递归找直链与 header（深度上限 4，兼容 {data:{url,header}} / [{url}] 等形态） */
function extractFromJson(node: Object | null, original: string, depth: number,
  outUrl: string[], outHeaders: Map<string, string>): void {
  if (node === null || node === undefined || depth > 4) return;
  if (Array.isArray(node)) {
    const arr: Object[] = node as Object[];
    for (let i = 0; i < arr.length; i++) {
      extractFromJson(arr[i], original, depth + 1, outUrl, outHeaders);
    }
    return;
  }
  if (typeof node !== 'object') return;
  const rec: Record<string, Object> = asRecord(node);

  // 先收集 header（可能被包在 data 里）
  for (let i = 0; i < HEADER_KEYS.length; i++) {
    const raw: Object | undefined = rec[HEADER_KEYS[i]];
    if (raw === undefined || raw === null) continue;
    let hdr: Record<string, Object> = asRecord(raw);
    if (typeof raw === 'string' && (raw as string).trim().length > 0) {
      try { hdr = asRecord(JSON.parse(raw as string) as Object); } catch (_e) { hdr = {}; }
    }
    Object.keys(hdr).forEach((k: string): void => {
      const v: Object = hdr[k];
      if (typeof v === 'string' && (v as string).length > 0) { outHeaders.set(k, v as string); }
    });
  }

  // 再按优先级找地址
  for (let i = 0; i < URL_KEYS.length; i++) {
    const raw: Object | undefined = rec[URL_KEYS[i]];
    if (raw === undefined || raw === null) continue;
    if (typeof raw === 'string') {
      const s: string = (raw as string).trim();
      if (isAcceptableDirect(s, original) && outUrl.length === 0) { outUrl.push(s); }
    } else if (typeof raw === 'object') {
      extractFromJson(raw, original, depth + 1, outUrl, outHeaders);
    }
  }
}

/** 预编译后的规则：避免每次匹配都 new RegExp */
class CompiledRule {
  rule: ParseRule;
  /** 字面量 host（小写） */
  hostLiterals: string[] = [];
  /** 正则 host（编译失败已退化为字面量，不会出现在这里） */
  hostRegexps: RegExp[] = [];
  /** 预编译的嗅探白名单 */
  regexps: RegExp[] = [];

  constructor(rule: ParseRule) {
    this.rule = rule;
    for (const raw of rule.hosts) {
      const item: string = raw.trim();
      if (item.length === 0) { continue; }
      // `a=b` 是域名替换项，不参与匹配
      if (isRedirectEntry(item)) { continue; }
      if (looksLikeRegex(item)) {
        const re: RegExp | null = compileSafe(item);
        if (re !== null) { this.hostRegexps.push(re); continue; }
      }
      this.hostLiterals.push(item.toLowerCase());
    }
    for (const raw of rule.regex) {
      const item: string = raw.trim();
      if (item.length === 0) { continue; }
      const re: RegExp | null = compileSafe(item);
      if (re !== null) { this.regexps.push(re); }
    }
  }

  /** host（已小写）是否命中本规则的任一 hosts 项 */
  matchesHost(host: string): boolean {
    for (const lit of this.hostLiterals) {
      if (host.includes(lit)) { return true; }
    }
    for (const re of this.hostRegexps) {
      if (re.test(host)) { return true; }
    }
    return false;
  }

  /** 规则未配 regex 时不限制；配了则必须命中其一 */
  acceptsUrl(url: string): boolean {
    if (this.regexps.length === 0) { return true; }
    for (const re of this.regexps) {
      if (re.test(url)) { return true; }
    }
    return false;
  }
}

/** 解析规则管理器 - 对应 VideoParseRuler */
export class VideoParseRulerManager {
  private static rules: ParseRule[] = [];
  private static compiled: CompiledRule[] = [];
  /** 域名替换表（rules 的 `a=b` 项）：原 host（小写） -> 目标 host */
  private static redirects: Map<string, string> = new Map<string, string>();
  private static cache: Map<string, ParseCacheEntry> = new Map<string, ParseCacheEntry>();
  /** 解析接口失败次数（进程内）：次数多的排到后面 */
  private static failCount: Map<string, number> = new Map<string, number>();
  private static lastOkApi: string = '';
  private static lastOkLoaded: boolean = false;

  /** 载入配置里的 rules（ApiConfig 在解析配置后调用） */
  static setRules(rules: ParseRule[]): void {
    VideoParseRulerManager.rules = rules;
    const compiled: CompiledRule[] = [];
    const redirects: Map<string, string> = new Map<string, string>();
    for (const rule of rules) {
      compiled.push(new CompiledRule(rule));
      for (const raw of rule.hosts) {
        const item: string = raw.trim();
        if (!isRedirectEntry(item)) { continue; }
        const eq: number = item.indexOf('=');
        const from: string = item.substring(0, eq).trim().toLowerCase();
        const to: string = item.substring(eq + 1).trim();
        // 目标必须长得像 host，否则配置写错会把地址拼坏
        if (from.length > 0 && HOST_ONLY_RE.test(to) && !redirects.has(from)) {
          redirects.set(from, to);
        }
      }
    }
    VideoParseRulerManager.compiled = compiled;
    VideoParseRulerManager.redirects = redirects;
  }

  /** 当前载入的规则条数（诊断用） */
  static getRuleCount(): number {
    return VideoParseRulerManager.rules.length;
  }

  /** 命中该 host 的第一条规则；没有命中返回 null */
  static getRulesForHost(host: string): ParseRule | null {
    const lower: string = host.toLowerCase();
    for (const c of VideoParseRulerManager.compiled) {
      if (c.matchesHost(lower)) { return c.rule; }
    }
    return null;
  }

  /**
   * 嗅探候选是否被规则放行。
   * 命中某条规则的 hosts 且该规则配了 regex 时，候选必须匹配 regex 之一；
   * 未命中任何规则、或规则没配 regex 时一律放行（保持无 rules 配置时的既有行为）。
   */
  static acceptByRules(url: string): boolean {
    if (VideoParseRulerManager.compiled.length === 0) { return true; }
    const host: string = extractHost(url);
    if (host.length === 0) { return true; }
    for (const c of VideoParseRulerManager.compiled) {
      if (!c.matchesHost(host)) { continue; }
      if (c.acceptsUrl(url)) { return true; }
      hilog.info(LOG_DOMAIN, LOG_TAG, 'sniff rejected by rule=%{public}s host=%{public}s',
        c.rule.name, host);
      return false;
    }
    return true;
  }

  /** 按 rules 的 `a=b` 项替换地址里的 host；无匹配返回原地址 */
  static applyHostRedirect(url: string): string {
    if (VideoParseRulerManager.redirects.size === 0) { return url; }
    const host: string = extractHost(url);
    if (host.length === 0) { return url; }
    const to: string | undefined = VideoParseRulerManager.redirects.get(host);
    if (to === undefined) { return url; }
    // 只替换 host 段：scheme、端口、路径、参数都不动
    const idx: number = url.toLowerCase().indexOf(host);
    if (idx < 0) { return url; }
    return url.substring(0, idx) + to + url.substring(idx + host.length);
  }

  /** 检查 URL 是否需要解析 (是 VIP / 命中配置 rules 的站点，或非视频格式) */
  static needParse(url: string): boolean {
    if (url.length === 0) return false;
    if (checkVideoFormat(url)) return false;
    // base64 JSON 网盘播放令牌不是网页/视频 URL：不得发给解析接口或当 URL 嗅探，
    // 交给 PlaybackUrlResolver 换真实直链。
    if (decodePlaybackToken(url) !== null) return false;
    // 配置了 rules 的站点同样允许页面嗅探（不再局限于硬编码 VIP 域名列表）
    const host: string = extractHost(url);
    if (host.length > 0 && VideoParseRulerManager.getRulesForHost(host) !== null) { return true; }
    return isVipUrl(url);
  }

  /** 是否可以尝试解析接口：非直链、非网盘令牌的 http(s) 地址都可以试（不再要求命中 VIP 域名） */
  static canTryParse(url: string): boolean {
    if (url.length === 0 || !isHttpUrl(url)) return false;
    if (checkVideoFormat(url)) return false;
    if (decodePlaybackToken(url) !== null) return false;
    return true;
  }

  /** 读取上次成功的解析接口（只读一次，失败静默忽略） */
  private static async ensureLastOkLoaded(): Promise<void> {
    if (VideoParseRulerManager.lastOkLoaded) return;
    VideoParseRulerManager.lastOkLoaded = true;
    try {
      const saved: string = await PreferencesUtil.get(PREF_LAST_OK_PARSE, '');
      if (saved.length > 0) { VideoParseRulerManager.lastOkApi = saved; }
    } catch (_e) {}
  }

  private static cacheKey(parseUrl: string, videoUrl: string): string {
    return parseUrl + '\n' + videoUrl;
  }

  private static readCache(parseUrl: string, videoUrl: string): ParseCacheEntry | null {
    const key: string = VideoParseRulerManager.cacheKey(parseUrl, videoUrl);
    const hit: ParseCacheEntry | undefined = VideoParseRulerManager.cache.get(key);
    if (hit === undefined) return null;
    if (Date.now() - hit.at > PARSE_CACHE_TTL_MS) {
      VideoParseRulerManager.cache.delete(key);
      return null;
    }
    return hit;
  }

  private static writeCache(parseUrl: string, videoUrl: string, url: string, headers: Map<string, string>): void {
    if (VideoParseRulerManager.cache.size >= PARSE_CACHE_MAX) {
      // 简单淘汰：删掉最早写入的一条（Map 保持插入顺序）
      let oldestKey: string = '';
      let oldestAt: number = Number.MAX_SAFE_INTEGER;
      VideoParseRulerManager.cache.forEach((v: ParseCacheEntry, k: string): void => {
        if (v.at < oldestAt) { oldestAt = v.at; oldestKey = k; }
      });
      if (oldestKey.length > 0) { VideoParseRulerManager.cache.delete(oldestKey); }
    }
    const entry: ParseCacheEntry = new ParseCacheEntry();
    entry.url = url;
    entry.headers = headers;
    entry.at = Date.now();
    VideoParseRulerManager.cache.set(VideoParseRulerManager.cacheKey(parseUrl, videoUrl), entry);
  }

  private static recordOk(parseUrl: string): void {
    VideoParseRulerManager.failCount.delete(parseUrl);
    if (VideoParseRulerManager.lastOkApi !== parseUrl) {
      VideoParseRulerManager.lastOkApi = parseUrl;
      PreferencesUtil.put(PREF_LAST_OK_PARSE, parseUrl).catch((_e: Error): void => {});
    }
  }

  private static recordFail(parseUrl: string): void {
    const prev: number = VideoParseRulerManager.failCount.get(parseUrl) ?? 0;
    VideoParseRulerManager.failCount.set(parseUrl, prev + 1);
  }

  /** 组装解析接口请求地址 */
  private static buildParseUrl(parseUrl: string, videoUrl: string): string {
    let url: string = parseUrl;
    if (url.includes('{url}')) {
      url = url.replace('{url}', encodeURIComponent(videoUrl));
    } else if (url.includes('{v}')) {
      url = url.replace('{v}', encodeURIComponent(videoUrl));
    } else {
      url = url + encodeURIComponent(videoUrl);
    }
    return url;
  }

  /**
   * 调用单个解析接口并结构化解析返回（底层 HTTP 自带短超时且不重试，避免竞速超时后遗留长连接）。
   * 命中缓存直接返回；失败返回 ok=false，不抛异常。
   */
  static async parseWithApiEx(parseUrl: string, videoUrl: string, timeoutMs: number = 5000): Promise<ParseApiResult> {
    const empty: ParseApiResult = { ok: false, url: '', headers: new Map<string, string>() };
    if (parseUrl.length === 0) return empty;

    const cached: ParseCacheEntry | null = VideoParseRulerManager.readCache(parseUrl, videoUrl);
    if (cached !== null) {
      return { ok: true, url: cached.url, headers: cached.headers };
    }

    const url: string = VideoParseRulerManager.buildParseUrl(parseUrl, videoUrl);
    try {
      const body: string = await httpGet(url, undefined, timeoutMs, 0);
      const trimmed: string = body.trim();
      let candidate: string = '';
      const headers: Map<string, string> = new Map<string, string>();

      if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
        try {
          const found: string[] = [];
          extractFromJson(JSON.parse(trimmed) as Object, videoUrl, 0, found, headers);
          if (found.length > 0) { candidate = found[0]; }
        } catch (_e) {}
      }
      if (candidate.length === 0) {
        // 纯文本返回：整段就是一个地址，或正文里带 "url":"..."
        if (isAcceptableDirect(trimmed, videoUrl) && trimmed.length < 2048 && trimmed.indexOf('\n') < 0) {
          candidate = trimmed;
        } else {
          const m: RegExpMatchArray | null = trimmed.match(/"(?:url|playUrl|src)"\s*:\s*"(https?:[^"]+)"/i);
          if (m && m[1] && isAcceptableDirect(m[1], videoUrl)) { candidate = m[1]; }
        }
      }

      if (candidate.length === 0) {
        VideoParseRulerManager.recordFail(parseUrl);
        return empty;
      }
      // 解析接口给出的地址不做 rules 的 regex 过滤（那是给页面嗅探用的），
      // 但 `a=b` 域名替换照常应用。
      const finalUrl: string = VideoParseRulerManager.applyHostRedirect(candidate);
      VideoParseRulerManager.recordOk(parseUrl);
      VideoParseRulerManager.writeCache(parseUrl, videoUrl, finalUrl, headers);
      return { ok: true, url: finalUrl, headers: headers };
    } catch (_e) {
      VideoParseRulerManager.recordFail(parseUrl);
      return empty;
    }
  }

  /** 兼容旧签名：成功返回解析出的地址，失败返回原地址 */
  static async parseWithApi(parseUrl: string, videoUrl: string, timeoutMs: number = 5000): Promise<string> {
    const res: ParseApiResult = await VideoParseRulerManager.parseWithApiEx(parseUrl, videoUrl, timeoutMs);
    return res.ok ? res.url : videoUrl;
  }

  /** 单批并发竞速：首个返回可用地址的接口生效，全部失败返回空串 */
  private static raceBatch(parseUrls: string[], videoUrl: string, timeoutMs: number): Promise<ParseApiResult> {
    return new Promise<ParseApiResult>((resolve: (value: ParseApiResult) => void): void => {
      if (parseUrls.length === 0) {
        resolve({ ok: false, url: '', headers: new Map<string, string>() });
        return;
      }
      let settled: boolean = false;
      let finished: number = 0;
      for (const parseUrl of parseUrls) {
        VideoParseRulerManager.parseWithApiEx(parseUrl, videoUrl, timeoutMs).then((res: ParseApiResult): void => {
          if (settled) return;
          if (res.ok && res.url.length > 0) {
            settled = true;
            resolve(res);
            return;
          }
          finished++;
          if (finished >= parseUrls.length) {
            settled = true;
            resolve({ ok: false, url: '', headers: new Map<string, string>() });
          }
        }).catch((): void => {
          if (settled) return;
          finished++;
          if (finished >= parseUrls.length) {
            settled = true;
            resolve({ ok: false, url: '', headers: new Map<string, string>() });
          }
        });
      }
    });
  }

  /** 自动解析候选排序：上次成功优先 → 失败次数少优先 → 保持配置原顺序 */
  private static orderCandidates(parseUrls: string[]): string[] {
    const list: string[] = [];
    for (const u of parseUrls) {
      if (u && u.length > 0 && list.indexOf(u) < 0) { list.push(u); }
    }
    const lastOk: string = VideoParseRulerManager.lastOkApi;
    list.sort((a: string, b: string): number => {
      if (a === lastOk && b !== lastOk) return -1;
      if (b === lastOk && a !== lastOk) return 1;
      const fa: number = VideoParseRulerManager.failCount.get(a) ?? 0;
      const fb: number = VideoParseRulerManager.failCount.get(b) ?? 0;
      return fa - fb;
    });
    return list;
  }

  /** 嗅探页面里的直链（失败返回空串） */
  private static async sniffPage(url: string, headers: Map<string, string>): Promise<string> {
    try {
      const html: string = await httpGet(url, headers, 5000, 0);
      const sniffed: string = sniffVideoUrl(html, url);
      if (sniffed.length === 0) { return ''; }
      // rules 的 regex 白名单只作用于页面嗅探：命中 hosts 但不匹配 regex 的候选直接丢弃
      // （典型场景：页面里混着广告位 / 预览片段的 m3u8）。
      if (!VideoParseRulerManager.acceptByRules(sniffed)) { return ''; }
      return VideoParseRulerManager.applyHostRedirect(sniffed);
    } catch (_e) {
      return '';
    }
  }

  /** 综合解析: 先检查是否需解析, 再嗅探或使用解析接口 */
  static async resolveVideoUrl(url: string, parseUrl: string, headers: Map<string, string>): Promise<SniffResult> {
    const result: SniffResult = { url: url, headers: headers, isVideo: false };

    // 如果已是视频格式, 直接返回
    if (checkVideoFormat(url)) {
      result.isVideo = true;
      return result;
    }
    // 网盘令牌由 PlaybackUrlResolver 统一换链，不进入通用解析/嗅探流程
    if (decodePlaybackToken(url) !== null) {
      return result;
    }

    // 解析接口：非直链就尝试（旧实现要求命中 VIP 域名，非 VIP 落地页永远不会走解析）
    if (parseUrl.length > 0 && VideoParseRulerManager.canTryParse(url)) {
      const parsed: ParseApiResult = await VideoParseRulerManager.parseWithApiEx(parseUrl, url);
      if (parsed.ok && parsed.url.length > 0) {
        result.url = parsed.url;
        parsed.headers.forEach((v: string, k: string): void => { result.headers.set(k, v); });
        result.isVideo = true;
        return result;
      }
    }

    // 尝试嗅探页面
    if (VideoParseRulerManager.needParse(url)) {
      const sniffed: string = await VideoParseRulerManager.sniffPage(url, headers);
      if (sniffed.length > 0) {
        result.url = sniffed;
        result.isVideo = true;
        return result;
      }
    }

    result.url = url;
    result.isVideo = checkVideoFormat(url);
    return result;
  }

  /** 自动解析：按成功记忆排序后分批竞速（每批 3 个，最多 3 批），全部失败后再嗅探页面 */
  static async resolveVideoUrlAuto(url: string, parseUrls: string[], headers: Map<string, string>): Promise<SniffResult> {
    const result: SniffResult = { url: url, headers: headers, isVideo: false };
    if (checkVideoFormat(url)) {
      result.isVideo = true;
      return result;
    }
    // 网盘令牌由 PlaybackUrlResolver 统一换链，不进入通用解析/嗅探流程
    if (decodePlaybackToken(url) !== null) {
      return result;
    }
    await VideoParseRulerManager.ensureLastOkLoaded();

    const perParseTimeoutMs: number = 5000;
    if (VideoParseRulerManager.canTryParse(url)) {
      const candidates: string[] = VideoParseRulerManager.orderCandidates(parseUrls);
      const maxCount: number = Math.min(candidates.length, AUTO_BATCH_SIZE * AUTO_MAX_BATCHES);
      for (let start = 0; start < maxCount; start += AUTO_BATCH_SIZE) {
        const batch: string[] = candidates.slice(start, Math.min(start + AUTO_BATCH_SIZE, maxCount));
        const parsed: ParseApiResult = await VideoParseRulerManager.raceBatch(batch, url, perParseTimeoutMs);
        if (parsed.ok && parsed.url.length > 0) {
          result.url = parsed.url;
          parsed.headers.forEach((v: string, k: string): void => { result.headers.set(k, v); });
          result.isVideo = true;
          hilog.info(LOG_DOMAIN, LOG_TAG, 'auto parse hit batch=%{public}d url=%{public}s',
            Math.floor(start / AUTO_BATCH_SIZE) + 1, parsed.url.substring(0, 80));
          return result;
        }
      }
    }

    // 最后尝试嗅探页面
    if (VideoParseRulerManager.needParse(url)) {
      const sniffed: string = await VideoParseRulerManager.sniffPage(url, headers);
      if (sniffed.length > 0) {
        result.url = sniffed;
        result.isVideo = true;
        return result;
      }
    }
    result.url = url;
    result.isVideo = checkVideoFormat(url);
    return result;
  }
}
