// 修改（2026-12-06）：ensureLoaded 改 protected + preloadedCode；引擎从 ArkWeb V8 切到 native QuickJS。
/**
 * JsSpider - Spider implementation for type=3 (JS) sources
 * JS 源 Spider 实现
 *
 * Uses QuickJsEngine (native QuickJS) to execute JS spider code.
 * All Spider interface methods delegate to the JS spider object
 * loaded in the native QuickJS runtime.
 *
 * Method mapping (ArkTS -> JS spider):
 *   homeContent(filter)     -> spider.home(filter)
 *   homeVideoContent()      -> spider.homeVod()
 *   categoryContent(tid,pg) -> spider.category(tid, pg, filter, extend)
 *   detailContent(ids)      -> spider.detail(ids[0])
 *   searchContent(key,quick)-> spider.search(key, quick)
 *   playerContent(flag,id)  -> spider.play(flag, id, vipFlags)
 *   isVideoFormat(url)      -> spider.isVideo(url)
 *   manualVideoCheck()      -> spider.sniffer()
 *   liveContent(url)        -> spider.live(url)
 */
import { PlayInfo } from '../model/Movie';
import { SourceBean } from '../model/SourceBean';
import { VideoParseRulerManager, SniffResult, checkVideoFormat } from '../util/VideoParseRuler';
import { isVipUrl } from '../util/DefaultConfig';
import { decodePlaybackToken } from '../utils/PlaybackUrlResolver';
import { getApiConfig } from './ApiConfig';
import * as QuickJsEngine from './QuickJsEngine';
import { EsmModuleBundler } from './EsmModuleBundler';
import * as DrpyEngine from './DrpyEngine';
import { Spider } from './Spider';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { getInjectedContext } from '../utils/PreferencesUtil';
import { sha256Hex } from '../util/AESUtil';

/** 引擎/站点脚本源码缓存（按 URL）——151 源检测时避免重复下载同一份引擎 */
const engineCache: Map<string, string> = new Map();
/** 缓存条目上限：drpy2.min.js 约 1MB/份，不设上限时每换一次配置就永久多留几份 */
const ENGINE_CACHE_MAX: number = 32;
const ENGINE_DISK_DIR: string = 'engine_cache_v1';
const ENGINE_DISK_MAX_BYTES: number = 4 * 1024 * 1024;
/** 并发 ESM 依赖下载去重：12 个 drpy_js 源同时加载 dual.js 时只发一次请求 */
const esmFetchTasks: Map<string, Promise<string>> = new Map();

/**
 * 校验下载到的内容是否是有效 JS 脚本，而不是网关错误页 / 反爬 Loading 页。
 * 返回空串表示无效；非空返回原内容。
 * qist 审计实测：部分站点返回 200 但 body 是 '<html><title>Loading...' 之类，
 * 直接喂给 QuickJS 会静默失败，用户只看到空源。
 */
function validateJsContent(code: string, url: string): string {
  if (code.length === 0) return '';
  const head: string = code.substring(0, 512).toLowerCase();
  // 网关/反爬页：HTML 文档开头
  if (head.startsWith('<!doctype html') || head.startsWith('<html') ||
      (head.indexOf('<title>loading') >= 0 && code.length < 2048)) {
    console.warn('[JsSpider] 脚本内容疑似 HTML 错误页，拒绝加载: ' + url);
    return '';
  }
  // 必须是 JS 特征：function/var/let/const/import 之一
  if (!/\b(function|var|let|const|import)\b/.test(code.substring(0, 4096))) {
    console.warn('[JsSpider] 脚本内容无 JS 特征，拒绝加载: ' + url);
    return '';
  }
  return code;
}

/** 写缓存（超上限按插入顺序淘汰最旧的） */
function putEngineCache(key: string, code: string): void {
  if (code.length === 0) return;
  if (engineCache.size >= ENGINE_CACHE_MAX && !engineCache.has(key)) {
    const first = engineCache.keys().next().value as string | undefined;
    if (first !== undefined) engineCache.delete(first);
  }
  engineCache.set(key, code);
}

/** 配置切换时清空内存引擎缓存；磁盘缓存按 URL 指纹保留，换配置免重复下载 ~1MB */
export function clearEngineCache(): void {
  engineCache.clear();
}

function engineDiskDir(): string {
  try {
    const ctx: common.UIAbilityContext = getInjectedContext() ?? (getContext() as common.UIAbilityContext);
    const dir: string = ctx.cacheDir + '/' + ENGINE_DISK_DIR;
    if (!fileIo.accessSync(dir)) fileIo.mkdirSync(dir, true);
    return dir;
  } catch (_e) {
    return '';
  }
}

async function engineDiskPath(url: string): Promise<string> {
  const dir: string = engineDiskDir();
  if (dir.length === 0) return '';
  return dir + '/' + (await sha256Hex(url)).substring(0, 24) + '.js';
}

async function readEngineDisk(url: string): Promise<string> {
  try {
    const p: string = await engineDiskPath(url);
    if (p.length === 0 || !fileIo.accessSync(p)) return '';
    const st = fileIo.statSync(p);
    if (st.size <= 0 || st.size > ENGINE_DISK_MAX_BYTES) return '';
    const buf = new ArrayBuffer(st.size);
    const f = fileIo.openSync(p, fileIo.OpenMode.READ_ONLY);
    try { fileIo.readSync(f.fd, buf); } finally { fileIo.closeSync(f); }
    const code: string = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf));
    return validateJsContent(code, url);
  } catch (_e) {
    return '';
  }
}

async function writeEngineDisk(url: string, code: string): Promise<void> {
  try {
    const p: string = await engineDiskPath(url);
    if (p.length === 0) return;
    const tmp: string = p + '.tmp';
    const f = fileIo.openSync(tmp, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
    try { fileIo.writeSync(f.fd, code); } finally { fileIo.closeSync(f); }
    fileIo.renameSync(tmp, p);
  } catch (_e) {}
}

/** 统一调用结果（drpy / 标准 spider 共用） */
interface JsCallOut {
  success: boolean;
  result: string;
  error: string;
}

/** 影视仓 APK 内置的 drpy 引擎脚本：配置 api 形态 ./lib/drpy2.min.js 等 */
function bundledEngineName(api: string): string {
  const lower: string = api.toLowerCase();
  if (lower.indexOf('drpy2') >= 0) return 'js/lib/drpy2.min.js';
  if (lower.indexOf('drpy') >= 0) return 'js/lib/drpy.min.js';
  return '';
}

/** 读 rawfile 里的本地引擎；缺失返回空串交给网络兜底 */
function loadBundledEngine(fileName: string): string {
  if (fileName.length === 0) return '';
  try {
    const ctx = getContext() as common.UIAbilityContext;
    const data: Uint8Array = ctx.resourceManager.getRawFileContentSync(fileName);
    const decoder: util.TextDecoder = new util.TextDecoder('utf-8');
    const code: string = decoder.decodeToString(data);
    return code;
  } catch (e) {
    console.warn('[JsSpider] 本地引擎不可用: ' + fileName + ' ' + String(e));
    return '';
  }
}

export class JsSpider extends Spider {
  private initialized: boolean = false;
  /**
   * 已取得的 JS 源码（csp_ 源从 jar 解出后填入）。
   * 非空时不再从 api URL 拉取脚本 —— csp_xxx 不是 URL。
   */
  protected preloadedCode: string = '';
  init(bean: SourceBean): void {
    super.init(bean);
  }

  /** 是否 drpy 规则源：api 指向 drpy2.min.js 引擎，站点脚本在 ext */
  private isDrpyMode(): boolean {
    if (DrpyEngine.isDrpyApi(this.siteApi)) return true;
    // 自定义 drpy 引擎：很多配置把 drpy2 引擎改名为「通用api数据.js / 儿童启蒙api数据.js」，
    // 此时 api 指向引擎脚本，ext 指向规则脚本（豆瓣推荐.js 等 var rule = {...}）。
    // 只看历史 drpy2.min.js 名字会把这类配置当普通 JS 源，未调用 init(ext) → rule 为空 → 全部空结果。
    const ext: string = this.sourceBean !== null ? this.sourceBean.ext : '';
    const extUrl: string = ext.split('$$$')[0].trim();
    const isJsApi: boolean = /\.js(\?|#|$)/i.test(this.siteApi);
    const isJsExt: boolean = /\.js(\?|#|$)/i.test(extUrl);
    return isJsApi && isJsExt;
  }

  /**
   * 统一的脚本/引擎读取：内存 → URL 指纹磁盘缓存 → 网络（镜像竞速）→ 可选内置引擎。
   * 磁盘缓存按完整 URL 键控，换配置复用同一份引擎脚本，且不影响配置隔离。
   */
  private async loadEngineScript(url: string, allowBundled: boolean): Promise<string> {
    const mem: string | undefined = engineCache.get(url);
    if (mem !== undefined && mem.length > 0) return mem;
    const disk: string = await readEngineDisk(url);
    if (disk.length > 0) {
      putEngineCache(url, disk);
      return disk;
    }
    try {
      const downloaded: string = await this.reqScript(url);
      const valid: string = validateJsContent(downloaded, url);
      if (valid.length > 0) {
        putEngineCache(url, valid);
        await writeEngineDisk(url, valid);
        return valid;
      }
    } catch (e) {
      console.warn('[JsSpider] 引擎网络拉取失败 ' + url + ': ' + String(e));
    }
    if (allowBundled) {
      const local: string = loadBundledEngine(bundledEngineName(url));
      if (local.length > 0) {
        putEngineCache(url, local);
        return local;
      }
    }
    return '';
  }

  /**
   * 加载 drpy 源：引擎脚本来自 api，站点规则脚本来自 ext。
   * ext 可能是 "url$$$参数" 形式，只取第一段；非 .js 说明该源不是脚本式 drpy。
   */
  private async ensureDrpyLoaded(): Promise<boolean> {
    if (this.initialized && DrpyEngine.isLoaded(this.siteKey)) {
      return true;
    }
    // 回归修复：网络/磁盘缓存优先，本地 rawfile 只在两者都失败时兜底。
    // 影视仓 APK 里的 drpy2.min.js 版本可能与站点脚本不匹配，优先用会破坏原本能用的源。
    let engineCode: string = await this.loadEngineScript(this.siteApi, true);
    if (engineCode.length === 0) {
      console.error('[JsSpider] drpy 引擎加载失败（磁盘/网络/本地均不可用）');
      return false;
    }

    let siteCode: string = this.preloadedCode;
    if (siteCode.length === 0) {
      const ext: string = this.sourceBean !== null ? this.sourceBean.ext : '';
      const extUrl: string = ext.split('$$$')[0].trim();
      if (extUrl.length === 0 || !/\.js(\?|#|$)/i.test(extUrl)) {
        console.error('[JsSpider] drpy ext 不是脚本地址: ' + ext);
        return false;
      }
      siteCode = await this.loadEngineScript(extUrl, false);
    }
    if (siteCode.length === 0) return false;

    const res: DrpyEngine.DrpyCallResult = await DrpyEngine.loadSource(this.siteKey, engineCode, siteCode);
    if (!res.success) {
      console.error('[JsSpider] drpy 初始化失败: ' + res.error);
      return false;
    }
    this.initialized = true;
    return true;
  }

  /** 统一调用：drpy 源走 DrpyEngine，标准 spider 走 QuickJsEngine */
  private async callJsResult(method: string, args: Object[]): Promise<JsCallOut> {
    if (this.isDrpyMode()) {
      const r: DrpyEngine.DrpyCallResult = await DrpyEngine.call(this.siteKey, method, args);
      if (!r.success) {
        console.error('[JsSpider] drpy.' + method + ' 失败: ' + r.error);
        return { success: false, result: '', error: r.error };
      }
      try {
        const o: Record<string, Object> = JSON.parse(r.data) as Record<string, Object>;
        const v: Object | undefined = o['v'];
        if (v === undefined || v === null) {
          return { success: false, result: '', error: 'null' };
        }
        const text: string = typeof v === 'string' ? String(v) : JSON.stringify(v);
        return { success: true, result: text, error: '' };
      } catch (e) {
        return { success: false, result: '', error: String(e) };
      }
    }
    const res = await QuickJsEngine.callSpider(this.siteKey, method, JSON.stringify(args));
    return { success: res.success, result: res.result, error: res.error };
  }

  /** 拉取 ESM import 依赖脚本（走同一缓存/超时策略；失败返回空串不阻塞主流程） */
  private async fetchEsmModule(url: string): Promise<string> {
    const cached: string | undefined = engineCache.get(url);
    if (cached !== undefined) return cached;
    const inflight: Promise<string> | undefined = esmFetchTasks.get(url);
    if (inflight !== undefined) return await inflight;
    const task: Promise<string> = this.downloadEsmModule(url);
    esmFetchTasks.set(url, task);
    try {
      const text: string = await task;
      if (text.length > 0) putEngineCache(url, text);
      return text;
    } finally {
      esmFetchTasks.delete(url);
    }
  }

  private async downloadEsmModule(url: string): Promise<string> {
    const valid: string = await this.loadEngineScript(url, false);
    if (valid.length === 0) console.error('[JsSpider] ESM 依赖内容无效: ' + url);
    return valid;
  }

  /** 用 QuickJS native 引擎加载 spider（同步；脚本从 api URL 或 preloadedCode 取） */
  protected async ensureLoaded(): Promise<boolean> {
    if (this.isDrpyMode()) {
      return await this.ensureDrpyLoaded();
    }
    if (this.initialized && QuickJsEngine.isLoaded(this.siteKey)) {
      return true;
    }
    let code: string = this.preloadedCode.length > 0
      ? this.preloadedCode : await this.loadEngineScript(this.siteApi, false);
    if (code.length === 0) return false;
    // TVBox 新式 JS 源（qist js/*.js）使用 ESM：import {dual} from "../lib/dual.js"。
    // QuickJS 全局 eval 没有模块加载器，先把依赖递归打包成模块命名空间。
    if (this.siteApi.startsWith('http://') || this.siteApi.startsWith('https://')) {
      if (/^[ \t]*import[ \t]/m.test(code)) {
        try {
          const bundler: EsmModuleBundler = new EsmModuleBundler(
            (u: string): Promise<string> => this.fetchEsmModule(u));
          code = await bundler.bundle(code, this.siteApi);
        } catch (e) {
          console.error('[JsSpider] ESM 依赖打包失败: ' + String(e));
        }
      }
    }
    const success: boolean = await QuickJsEngine.loadSpider(this.siteKey, code);
    if (success) {
      this.initialized = true;
    }
    return success;
  }

  /** Home content - calls spider.home(filter) */
  async homeContent(filter: boolean): Promise<string> {
    const loaded = await this.ensureLoaded();
    if (!loaded) return '';

    const result = await this.callJsResult('home', [filter]);
    if (result.success && result.result.length > 0) {
      try {
        const raw: string = result.result;
        const trimmed: string = raw.trim();
        if (trimmed.startsWith('"') && trimmed.endsWith('"')) {
          return String(JSON.parse(raw));
        }
        return raw;
      } catch (_e) {
        return result.result;
      }
    }
    return '';
  }

  /** Home video content - calls spider.homeVod() */
  async homeVideoContent(): Promise<string> {
    const loaded = await this.ensureLoaded();
    if (!loaded) return '';

    const result = await this.callJsResult('homeVod', []);
    if (result.success && result.result.length > 0) {
      try {
        const raw: string = result.result;
        const trimmed: string = raw.trim();
        if (trimmed.startsWith('"') && trimmed.endsWith('"')) {
          return String(JSON.parse(raw));
        }
        return raw;
      } catch (_e) {
        return result.result;
      }
    }
    return '';
  }

  /** Category content - calls spider.category(tid, pg, filter, extend) */
  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    const loaded = await this.ensureLoaded();
    if (!loaded) return '';

    const extendObj: Record<string, string> = {};
    extend.forEach((v: string, k: string) => { extendObj[k] = v; });

    const result = await this.callJsResult('category', [tid, String(pg), true, extendObj]);
    if (result.success && result.result.length > 0) {
      try {
        const raw: string = result.result;
        const trimmed: string = raw.trim();
        if (trimmed.startsWith('"') && trimmed.endsWith('"')) {
          return String(JSON.parse(raw));
        }
        return raw;
      } catch (_e) {
        return result.result;
      }
    }
    return '';
  }

  /** Detail content - calls spider.detail(id) */
  async detailContent(ids: string[]): Promise<string> {
    const loaded = await this.ensureLoaded();
    if (!loaded) return '';

    const id = ids.length > 0 ? ids[0] : '';
    const result = await this.callJsResult('detail', [id]);
    if (result.success && result.result.length > 0) {
      try {
        const raw: string = result.result;
        const trimmed: string = raw.trim();
        if (trimmed.startsWith('"') && trimmed.endsWith('"')) {
          return String(JSON.parse(raw));
        }
        return raw;
      } catch (_e) {
        return result.result;
      }
    }
    return '';
  }

  /** Search content - calls spider.search(key, quick) */
  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    const loaded = await this.ensureLoaded();
    if (!loaded) return '';

    const page = pg ?? 1;
    const result = await this.callJsResult('search', [key, quick, String(page)]);
    if (result.success && result.result.length > 0) {
      try {
        const raw: string = result.result;
        const trimmed: string = raw.trim();
        if (trimmed.startsWith('"') && trimmed.endsWith('"')) {
          return String(JSON.parse(raw));
        }
        return raw;
      } catch (_e) {
        return result.result;
      }
    }
    return '';
  }

  /** Player content - calls spider.play(flag, id, vipFlags) */
  /** 兼容 JS 源返回的 url 字段：字符串 / 交替数组 / 对象数组 / 嵌套对象 */
  private pickPlayUrl(raw: Object | undefined, fallback: string): string {
    if (raw === undefined || raw === null) return fallback;
    if (typeof raw === 'string') {
      const s: string = (raw as string).trim();
      if (s.length === 0) return fallback;
      // "m3u8#mp4" 之类的多线路写法取第一段
      const first: string = s.split('#')[0].trim();
      return first.length > 0 ? first : fallback;
    }
    if (Array.isArray(raw)) {
      const arr: Object[] = raw as Object[];
      for (const item of arr) {
        if (typeof item === 'string') {
          const s: string = (item as string).trim();
          if (/^(https?:|proxy:|fd:|\/\/)/i.test(s)) return s;
        } else if (item !== null && typeof item === 'object') {
          const obj: Record<string, Object> = item as Record<string, Object>;
          const u: Object | undefined = obj['url'] !== undefined ? obj['url'] : obj['playUrl'];
          if (u !== undefined && u !== null) return String(u).trim();
        }
      }
      return fallback;
    }
    if (typeof raw === 'object') {
      const obj: Record<string, Object> = raw as Record<string, Object>;
      const u: Object | undefined = obj['url'] !== undefined ? obj['url'] : obj['playUrl'];
      if (u !== undefined && u !== null) return String(u).trim();
    }
    return String(raw);
  }

  /** header 可能是对象，也可能是 JSON 字符串（JVM 源常见，JS 源也有） */
  private pickHeaders(raw: Object | undefined): Map<string, string> {
    const headers: Map<string, string> = new Map<string, string>();
    if (raw === undefined || raw === null) return headers;
    let obj: Record<string, Object> | null = null;
    if (typeof raw === 'string') {
      try { obj = JSON.parse(raw as string) as Record<string, Object>; } catch (_e) { return headers; }
    } else {
      obj = raw as Record<string, Object>;
    }
    if (obj !== null && typeof obj === 'object') {
      for (const k of Object.keys(obj)) headers.set(k, String(obj[k]));
    }
    return headers;
  }

  async playerContent(flag: string, id: string): Promise<PlayInfo | null> {
    const loaded = await this.ensureLoaded();

    // Try JS spider play method first
    if (loaded) {
      const config = getApiConfig();
      const vipFlags = config.getVipParseFlags();
      const result = await this.callJsResult('play', [flag, id, vipFlags]);

      if (result.success && result.result.length > 0) {
        try {
          const parsed = JSON.parse(result.result) as Record<string, Object>;
          // JS 源的 url 也可能是 ["线路名","url"] 或 [{name,url}]，
          // String(array) 会得到 "线路名,url" 这种非法地址，AVPlayer 直接失败。
          const playUrl: string = this.pickPlayUrl(parsed['url'], id);
          const parse: number = parsed['parse'] !== undefined ? Number(parsed['parse']) : 0;
          const jx: number = parsed['jx'] !== undefined ? Number(parsed['jx']) : 0;
          const headers: Map<string, string> = this.pickHeaders(parsed['header']);

          // 若源明确要求解析/嗅探，或返回的 url 不是可播放直链（很多 JS 源只给落地页），
          // 都走解析接口；否则页面 URL 会被直接喂给 AVPlayer，表现为「有内容但播不了」。
          const needSniff: boolean = jx === 1 || parse === 1
            || (playUrl.length > 0 && !checkVideoFormat(playUrl)
              && !playUrl.startsWith('proxy://') && !playUrl.startsWith('fd://')
              && decodePlaybackToken(playUrl) === null);
          if (needSniff) {
            const defaultParse = config.getDefaultParse();
            const isAuto: boolean = !!defaultParse && defaultParse.type === -1;
            const parseUrl: string = defaultParse ? defaultParse.url : '';
            const autoUrls: string[] = [];
            if (isAuto) {
              for (const pb of config.getParseBeanList()) {
                if (pb.type !== -1 && pb.url.length > 0) autoUrls.push(pb.url);
              }
            }
            if (parseUrl.length > 0 || isAuto) {
              const sniffResult: SniffResult = isAuto
                ? await VideoParseRulerManager.resolveVideoUrlAuto(playUrl, autoUrls, headers)
                : await VideoParseRulerManager.resolveVideoUrl(playUrl, parseUrl, headers);
              if (sniffResult.url.length > 0 && sniffResult.isVideo) {
                const playInfo: PlayInfo = {
                  url: sniffResult.url,
                  header: sniffResult.headers.size > 0 ? sniffResult.headers : headers,
                  parse: 0,
                  jx: 0
                };
                return playInfo;
              }
            }
          }

          const playInfo: PlayInfo = { url: playUrl, header: headers, parse: parse, jx: jx };
          return playInfo;
        } catch (_e) {
          // Fall through to default behavior
        }
      }
    }

    // Fallback: use sniffing/parse like the base Spider
    const headers: Map<string, string> = new Map();
    let playUrl: string = id;
    let parse: number = 0;
    let jx: number = 0;

    const isVideo: boolean = checkVideoFormat(id);
    const isVip: boolean = isVipUrl(id);

    if ((!isVideo || isVip) && decodePlaybackToken(id) === null) {
      const cfg2 = getApiConfig();
      const defaultParse = cfg2.getDefaultParse();
      const isAuto: boolean = !!defaultParse && defaultParse.type === -1;
      const parseUrl: string = defaultParse ? defaultParse.url : '';
      const autoUrls: string[] = [];
      if (isAuto) {
        for (const pb of cfg2.getParseBeanList()) {
          if (pb.type !== -1 && pb.url.length > 0) autoUrls.push(pb.url);
        }
      }
      if (parseUrl.length > 0 || isAuto) { jx = 1; }

      try {
        const sniffResult: SniffResult = isAuto
          ? await VideoParseRulerManager.resolveVideoUrlAuto(id, autoUrls, headers)
          : await VideoParseRulerManager.resolveVideoUrl(id, parseUrl, headers);
        if (sniffResult.url.length > 0) { playUrl = sniffResult.url; }
        if (sniffResult.headers.size > 0) {
          sniffResult.headers.forEach((v: string, k: string) => { headers.set(k, v); });
        }
        if (!sniffResult.isVideo && (parseUrl.length > 0 || isAuto)) { parse = 1; }
      } catch (_e) {
        // ignore
      }
    }

    const result: PlayInfo = { url: playUrl, header: headers, parse: parse, jx: jx };
    return result;
  }

  /** Is video format - calls spider.isVideo(url) */
  isVideoFormat(url: string): boolean {
    return checkVideoFormat(url);
  }

  /** Manual video check (sniffer) - calls spider.sniffer() */
  manualVideoCheck(): boolean {
    return false;
  }

  /** Live content - calls spider.live(url) */
  async liveContent(url: string): Promise<string> {
    const loaded = await this.ensureLoaded();
    if (!loaded) return '';

    const result = await this.callJsResult('live', [url]);
    if (result.success && result.result.length > 0) {
      try {
        const raw: string = result.result;
        const trimmed: string = raw.trim();
        if (trimmed.startsWith('"') && trimmed.endsWith('"')) {
          return String(JSON.parse(raw));
        }
        return raw;
      } catch (_e) {
        return result.result;
      }
    }
    return '';
  }

  destroy(): void {
    this.initialized = false;
    void QuickJsEngine.destroySpiderAsync(this.siteKey).catch((): void => {});
    void DrpyEngine.destroyAsync(this.siteKey).catch((): void => {});
    super.destroy();
  }
}
