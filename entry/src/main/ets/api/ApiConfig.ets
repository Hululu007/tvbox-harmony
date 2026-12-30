/**
 * API 配置管理
 * 加?解?管理视频源、解析规则、直播配置、代理规
 */
import { SourceBean, isSearchable } from '../model/SourceBean';
import { ParseBean } from '../model/ParseBean';
import { ProxyRule, parseProxyRules } from '../model/ProxyRule';
import { ParseRule, parseSniffRules, VideoParseRulerManager } from '../util/VideoParseRuler';
import { IJKCode } from '../model/IJKCode';
import { LiveChannelGroup } from '../model/LiveChannel';
import { httpGet, httpGetWithMirrorRace, isGithubUrl, formatError, isHostPendingContent } from '../utils/HttpUtil';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { findResult, isJson, sha256Hex } from '../util/AESUtil';
import { safeJsonString, safeJsonInt, safeJsonStringList, safeJsonObject, safeJsonArray, trimJsonObject, fixContentPath } from '../util/DefaultConfig';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Spider } from './Spider';
import { JsSpider, clearEngineCache } from './JsSpider';
import { PythonSpider } from './PythonSpider';
import { T4Spider } from './T4Spider';
import { T2Spider } from './T2Spider';
import { CspSpider } from './CspSpider';
import { XbpqSpider } from './XbpqSpider';
import { GuardRuleSpider, hasGuardRule, clearGuardSpiders } from './GuardRuleSpider';
import { JvmSpider, clearJvmCaches } from './JvmSpider';
import { CatVodNodeSpider } from './CatVodNodeSpider';
import { getCatVodNodeRuntime, isCatVodMd5Url, resolveSavedCatVodMd5Url } from './CatVodNodeRuntime';
import { ensureJvmForTvbox, isJvmStarted, setJvmStopDrainHook } from './JvmBoot';
import { GuardDexEngine, GuardDexResult } from './GuardDexEngine';
import { regenerateAllGuardRules, loadPersistedRules, hasRuntimeRuleFor, cleanupGuardWorkDir, AutoBatchResult } from './GuardAutoRule';
import { loadUserRules, GuardRuleStoreResult } from './GuardRuleStore';
import { getInjectedContext } from '../utils/PreferencesUtil';
import { getLocalPackageManager } from '../utils/LocalPackageManager';
import { common } from '@kit.AbilityKit';
import { KeyedMutex } from '../utils/KeyedMutex';
import { DataCache } from '../utils/DataCache';
import { isHikerApi, isHikerRulesEnabledSync, loadHikerSourceBeans } from '../utils/HikerRuleStore';
import {
  detectConfigLineKind, normalizeConfigAddress, getActiveHikerKey, getActiveLineKind, LINE_KIND_CATVOD,
  LINE_KIND_HIKER, LINE_KIND_TVBOX, loadConfigLines, setActiveLine, defaultLineName, isLocalPyAddress
} from '../utils/ConfigLineStore';

interface WarehouseLine {
  name: string;
  url: string;
}

/** 配置文本短时缓存项 */
interface CachedConfigText {
  text: string;
  time: number;
}

/** 在线配置更新检测结果 */
export interface ConfigUpdateCheck {
  hasUpdate: boolean;
  urls: string[];
  remoteJson: string;
  digest: string;
  forcedKind: string;
  reason: string;
}

/** 稳定序列化：按键名排序，避免远端仅改动空白/字段顺序导致误报更新 */
function stableConfigString(value: Object, depth: number = 0): string {
  if (value === null || value === undefined || depth > 12) return 'null';
  if (Array.isArray(value)) {
    const arr: Object[] = value as Object[];
    let s: string = '[';
    for (let i: number = 0; i < arr.length; i++) {
      if (i > 0) s += ',';
      s += stableConfigString(arr[i], depth + 1);
    }
    return s + ']';
  }
  if (typeof value !== 'object') return JSON.stringify(value);
  const rec: Record<string, Object> = value as Record<string, Object>;
  const keys: string[] = Object.keys(rec).sort();
  let s: string = '{';
  for (let i: number = 0; i < keys.length; i++) {
    if (i > 0) s += ',';
    s += JSON.stringify(keys[i]) + ':' + stableConfigString(rec[keys[i]], depth + 1);
  }
  return s + '}';
}

function pickEntryString(rec: Record<string, Object>, keys: string[]): string {
  for (const k of keys) {
    const v: Object | undefined = rec[k];
    if (v !== undefined && v !== null) {
      const s: string = String(v).trim();
      if (s.length > 0 && s !== 'undefined' && s !== 'null') return s;
    }
  }
  return '';
}

function toWarehouseLine(item: Object, index: number): WarehouseLine | null {
  if (item === null || item === undefined) return null;
  if (typeof item === 'string') {
    const s: string = (item as string).trim();
    if (!s.startsWith('http://') && !s.startsWith('https://') &&
        !s.startsWith('localpkg://') && !s.startsWith('/')) return null;
    return { name: '线路 ' + (index + 1), url: s };
  }
  if (typeof item !== 'object') return null;
  const rec: Record<string, Object> = item as Record<string, Object>;
  const url: string = pickEntryString(rec, ['url', 'sourceUrl', 'source', 'link', 'configUrl', 'address']);
  if (url.length === 0) return null;
  if (!url.startsWith('http://') && !url.startsWith('https://') &&
      !url.startsWith('localpkg://') && !url.startsWith('/')) return null;
  const nameRaw: string = pickEntryString(rec, ['name', 'sourceName', 'title', 'label', 'desc']);
  return {
    name: nameRaw.length > 0 ? nameRaw : ('线路 ' + (index + 1)),
    url: url
  };
}

/**
 * 识别多仓 / 变体源列表：
 *   1. 标准多仓 {"urls":[{"name":"x","url":"https://..."}]}
 *   2. 影视仓/宝盒 {"storeHouse":[{"sourceName":"x","sourceUrl":"https://..."}]}
 *   3. {"sources":[...]} / {"repos":[...]} / {"warehouse":[...]} / {"lines":[...]}
 *   4. 顶层就是数组 [{"name":"x","url":"..."}] 或 ["https://..."]
 * 普通单仓配置（含 sites）返回空数组。
 */
function extractWarehouseLines(root: Object): WarehouseLine[] {
  if (root === null || root === undefined) return [];
  const items: Object[] = [];
  if (Array.isArray(root)) {
    const arr: Object[] = root as Object[];
    for (const it of arr) items.push(it);
  } else {
    const rec: Record<string, Object> = root as Record<string, Object>;
    const hasSites: boolean = rec['sites'] !== undefined;
    // 普通单仓配置（含 sites）不按多仓处理，避免误把配置里的同名扩展字段当线路列表
    if (hasSites) return [];
    const keys: string[] = ['urls', 'storeHouse', 'sources', 'repos', 'warehouse', 'lines'];
    for (const k of keys) {
      const v: Object | undefined = rec[k];
      if (v !== undefined && Array.isArray(v)) {
        const arr: Object[] = v as Object[];
        for (const it of arr) items.push(it);
      }
    }
    if (items.length === 0 && !hasSites) {
      // 单个线路对象：{"name":"x","sourceUrl":"https://..."}
      const single: WarehouseLine | null = toWarehouseLine(root, 0);
      if (single !== null) items.push(root);
    }
  }
  const out: WarehouseLine[] = [];
  const seen: Set<string> = new Set<string>();
  for (let i: number = 0; i < items.length; i++) {
    const line: WarehouseLine | null = toWarehouseLine(items[i], out.length);
    if (line === null) continue;
    if (seen.has(line.url)) continue;
    seen.add(line.url);
    out.push(line);
  }
  return out;
}

const PREF_KEY_CONFIG_URL = 'config_url';
const PREF_KEY_CURRENT_SOURCE = 'current_source_key';
const PREF_KEY_CONFIG_JSON = 'config_json';
const PREF_KEY_DEFAULT_PARSE = 'default_parse';
const PREF_KEY_LIVE_API_URL = 'live_api_url';
const PREF_KEY_HOME_API = 'home_api';
// 用户是否手动选择过首页源：检测自动设的最快源不应覆盖用户手选。
const PREF_KEY_HOME_API_USER_PICKED = 'home_api_user_picked';
const PREF_KEY_FILTER_NONVIDEO = 'filter_nonvideo';
const PREF_KEY_SOURCE_FILTER_KEYWORDS = 'source_filter_keywords';
const PREF_KEY_FILTER_NONVIDEO_CATEGORIES = 'filter_nonvideo_categories';
const PREF_KEY_HIDE_EMPTY_SOURCES = 'hide_empty_sources';
const PREF_KEY_EMPTY_SOURCE_KEYS = 'empty_source_keys';
// 检测成功的源白名单：一旦成功就立即落盘，检测中断/失败不会丢失已有成果。
const PREF_KEY_SOURCE_WHITELIST = 'source_whitelist';

interface ConfigJson {
  spider: string;
  spiderJvm: string;
  parkSources: string;
  hgxSources: string;
  jarCache: string;
  wallpaper: string;
  homepage: string;
  sites: SourceBean[];
  parses: ParseBean[];
  flags: string[];
  hosts: Map<string, string>;
  lives: Object[];
  doh: Object[];
  ads: string[];
  rules: Object[];
  proxyRules: ProxyRule[];
}

/** 配置中因缺少执行器而未纳入源列表的站点，供诊断/提示，避免静默丢失 */
export interface UnsupportedSource {
  key: string;
  name: string;
  api: string;
  reason: string;
}


/**
 * 解决源的 jar：优先用源自己的，没有则继承配置级 spider。
 * spider 字段常见形态 `url;md5;hash`，原样保留（下游会自己 split(';')）。
 */
/**
 * csp_XBPQ 是「明文规则源」：ext 里直接就是中文键名的解析规则，不用 jar。
 * 判断必须大小写不敏感——不同订阅里写过 csp_XBPQ / csp_xbpq / CSP_XBPQ 都有。
 */
export function isXbpqApi(api: string): boolean {
  return api.trim().toUpperCase().startsWith('CSP_XBPQ');
}

/** TVBox py 类源：api 指向 .py 脚本（相对路径已由 fixContentPath 展开为 URL） */
export function isPyApi(api: string): boolean {
  const a: string = api.trim().toLowerCase();
  return /\.py(\?|#|$)/i.test(a) || /^\.\.?\/py\//i.test(a);
}

/**
 * TVBox py 依赖型源：api 是依赖名（如 py_cctv_full / py_qie / py_huya），
 * 真实 .py 脚本地址放在 ext 里。必须与 isPyApi 区分，否则会被静默过滤。
 */
export function isPyExtApi(api: string, ext: string): boolean {
  return /^py_[A-Za-z0-9_]+$/i.test(api.trim()) && /\.py(\?|#|$)/i.test(ext.trim());
}

/** 综合判定：api 直接指向 .py，或 api 为 py_* 依赖名且 ext 指向 .py */
export function isPySource(api: string, ext: string): boolean {
  return isPyApi(api) || isPyExtApi(api, ext);
}

function resolveJar(s: Record<string, Object>, configSpider: string): string {
  const own: string = safeJsonString(s, 'jar', '').trim();
  if (own.length > 0 && own !== 'null') return own;
  // csp_XBPQ 源不需要 jar。一旦给它继承配置级 spider，jar.length > 0 会让
  // isCspSource / isGuard 这些判断把它当 jar 容器源，抢掉 XbpqSpider 的分发，
  // 结果所有 XBPQ 源都退化成 Guard 模式解析不出来。
  if (isXbpqApi(safeJsonString(s, 'api', ''))) return '';
  if (isPySource(safeJsonString(s, 'api', ''), safeJsonString(s, 'ext', ''))) return '';
  if (isHikerApi(safeJsonString(s, 'api', ''))) return '';
  return configSpider;
}

/** 并行拉取配置的结果（ArkTS 不允许用对象字面量当类型） */
interface ConfigFetchResult {
  url: string;
  objs: Record<string, Object>[];
}

// 规则补齐 single-flight（模块级：并发调用共享同一个 Promise）
let guardRulesTask: Promise<boolean> | null = null;

export class ApiConfig {
  /** loadConfig 递归深度（urls 型配置取第一条时会自调用，需限深防自引用死循环） */
  private loadDepth: number = 0;

  private static instance: ApiConfig | null = null;
  private sourceBeanList: Map<string, SourceBean> = new Map();
  private sourceKeyList: string[] = [];
  private homeSourceKey: string = '';
  // 用户是否手动选过源（true=检测自动设置不再覆盖）
  private homeSourceUserPicked: boolean = false;
  private spiders: Map<string, Spider> = new Map();
  private jsSpiders: Map<string, JsSpider> = new Map();
  private spiderLastUsed: Map<string, number> = new Map();
  private static readonly SPIDER_CACHE_MAX: number = 24;
  private static readonly SPIDER_IDLE_TTL_MS: number = 5 * 60 * 1000;
  private configLoaded: boolean = false;
  private wallpaper: string = '';
  private homepageConfig: string = '';
  private spider: string = '';
  private spiderJvm: string = '';
  private parkSources: string = '';
  private hgxSources: string = '';
  private unsupportedSourceList: UnsupportedSource[] = [];
  private jarCache: string = 'true';
  private vipParseFlags: string[] = [];
  private parseBeanList: ParseBean[] = [];
  private defaultParse: ParseBean | null = null;
  private myHosts: Map<string, string> = new Map();
  private liveChannelGroupList: LiveChannelGroup[] = [];
  private proxyRules: ProxyRule[] = [];
  private sniffRules: ParseRule[] = [];
  private ijkCodes: IJKCode[] = [];
  private searchSourceBeanList: SourceBean[] = [];
  private loadedLiveConfigUrl: string = '';
  private adHosts: Set<string> = new Set();
  private liveUrl: string = '';
  private emptySourceKeys: Set<string> = new Set<string>();
  private sourceWhitelist: Set<string> = new Set<string>();
  private whitelistLoaded: boolean = false;
  private emptyKeysLoaded: boolean = false;
  private lastFailedConfigUrls: string[] = [];

  // ==== spider native 调用互斥 / 配置切换排空（猫源↔TVBox 切换 SIGSEGV 修复）====
  /** 在途 spider 调用计数：drain 判据 */
  private inFlightSpiderOps: number = 0;
  /** 配置切换中：期间阻塞新的 spider 调用，避免拿到即将被销毁的 handle */
  private configSwitching: boolean = false;
  /** 切换屏障嵌套深度：设置页整个加载流程与 resetConfigData 可能嵌套进入 */
  private configSwitchDepth: number = 0;
  /** drain 等待者：在途计数归零时统一放行 */
  private spiderDrainWaiters: Array<() => void> = [];
  /** 等待配置切换结束的 spider 调用者 */
  private configSwitchWaiters: Array<() => void> = [];
  /** 每个 key 当前在途 withSpider 调用数：prune/clear 必须避开正在使用的 spider 实例 */
  private spiderBusyKeys: Map<string, number> = new Map();

  private constructor() {}

  /** 【P2-3】有限并发拉取多个子线路配置（并发上限 4，结果按输入顺序返回） */
  private async fetchSubUrlsLimited(subUrls: string[], depth: number): Promise<Record<string, Object>[][]> {
    const results: Record<string, Object>[][] = [];
    for (let i = 0; i < subUrls.length; i++) { results.push([]); }
    let cursor: number = 0;
    const runners: Promise<void>[] = [];
    const count: number = Math.min(4, subUrls.length);
    for (let i = 0; i < count; i++) {
      runners.push((async (): Promise<void> => {
        while (true) {
          const idx: number = cursor++;
          if (idx >= subUrls.length) break;
          let objs: Record<string, Object>[] = [];
          try {
            objs = await this.fetchConfigObjects(subUrls[idx], depth);
          } catch (err) {
            hilog.warn(0x0001, 'YSC', 'fetchSubUrlsLimited: 子线路失败 url=%{public}s err=%{public}s',
              subUrls[idx], formatError(err));
          }
          results[idx] = objs;
        }
      })());
    }
    await Promise.all(runners);
    return results;
  }

  /** 【P2-3】有限并发拉取多个配置地址（并发上限 4，结果按输入顺序返回） */
  private async fetchConfigUrlsLimited(urls: string[]): Promise<ConfigFetchResult[]> {
    const results: ConfigFetchResult[] = [];
    for (let i = 0; i < urls.length; i++) { results.push({ url: urls[i], objs: [] }); }
    let cursor: number = 0;
    const runners: Promise<void>[] = [];
    const count: number = Math.min(4, urls.length);
    for (let i = 0; i < count; i++) {
      runners.push((async (): Promise<void> => {
        while (true) {
          const idx: number = cursor++;
          if (idx >= urls.length) break;
          let objs: Record<string, Object>[] = [];
          try {
            objs = await this.fetchConfigObjects(urls[idx]);
          } catch (err) {
            hilog.warn(0x0001, 'YSC', 'fetchConfigUrlsLimited: 跳过失败地址 url=%{public}s err=%{public}s',
              urls[idx], formatError(err));
          }
          results[idx] = { url: urls[idx], objs: objs };
        }
      })());
    }
    await Promise.all(runners);
    return results;
  }

  static getInstance(): ApiConfig {
    if (!ApiConfig.instance) {
      ApiConfig.instance = new ApiConfig();
    }
    return ApiConfig.instance;
  }

  /** Check if a source api is usable on HarmonyOS (HTTP CMS or JS file, not JAR/csp_) */
  private isUsableSource(bean: SourceBean): boolean {
    const api: string = bean.api;
    if (api.startsWith('http://') || api.startsWith('https://')) {
      return true;
    }
    if (api.endsWith('.js') || api.includes('.js?')) {
      return true;
    }
    if (isPySource(api, bean.ext)) {
      return true;
    }
    // Guard/内嵌 JVM 源（如 csp_AiNewHuaJuanGuard）：api 是类名而非 URL，
    // 但它们是可用源。不认的话用户选了这类源后，重启 parseConfig 会因
    // isUsableSource(savedBean)=false 把默认源重置掉，记不住用户选择。
    if (api.startsWith('csp_')) {
      return true;
    }
    return false;
  }

  /**
   * 是否为本 App 支持解析的源。
   * 有些订阅（如 box.json）混入了大量本 App 没有执行器的源：
   *   - 空 api 的分组占位标题（"--- 1 ---" 等）
   *   - csp_XBPQ 明文规则源（有 XbpqSpider 执行器，保留）
   *   - csp_XBPQ 明文规则源（有 XbpqSpider 执行器，保留）
   *   - ./py/*.py 脚本源（内嵌 CPython 3.12 + PythonSpider 执行器，支持）
   *   - csp_* + 无 jar（取不到 payload，无法解析）
   * 把这些源加进列表只会导致检测时空转、首页点开无内容，甚至是异常来源。
   * 直接不加入 sourceKeyList，用户看到的都是能真正工作的源。
   */
  private isSupportedSource(bean: SourceBean): boolean {
    const api: string = bean.api.trim();
    if (api.length === 0) return false;                       // 分组占位标题
    if (isPySource(api, bean.ext)) return true;                 // py 脚本有内嵌 CPython 执行器
    if (api.startsWith('http://') || api.startsWith('https://')) return true;
    if (api.endsWith('.js') || api.includes('.js?')) return true;
    if (isXbpqApi(api)) return true;                          // XBPQ 有专用执行器
    if (isHikerApi(api)) return true;                         // Hiker 规则走独立 Java HikerRule
    // csp_<Java类名>：内嵌 JVM 用 lmw-classes.jar 里的内置 spider 跑，不需要 site.jar。
    if (api.startsWith('csp_')) {
      const cls: string = api.substring(4).split(';')[0];
      return bean.jar.length > 0 || /^[A-Z][A-Za-z0-9_]*$/.test(cls);
    }
    return bean.type === 1 || bean.type === 2 || bean.type === 4; // CMS/T2/T4
  }

  /** 不支持源归类原因，供诊断展示（不把占位标题算作协议缺口） */
  private unsupportedReason(bean: SourceBean): string {
    const api: string = bean.api.trim();
    if (api.length === 0) return 'EMPTY_API';
    if (api.startsWith('park:')) return 'PARK_UNSUPPORTED';
    if (api.startsWith('hgx:')) return 'HGX_UNSUPPORTED';
    return 'OTHER_UNSUPPORTED';
  }

  /** 默认配置 URL (empty means require user input) */
  private getDefaultConfigUrl(): string {
    return '';
  }

  /** 解析配置 URL, 提?;pk; 密?*/
  private tempKey: string | null = null;

  /** 规范化用户输入的 URL：修正全??中文标点、零宽字符、首尾空白?*/
  private normalizeUrl(raw: string): string {
    let s: string = raw;
    // 去除零宽字符BOM
    s = s.replace(/[\u200B-\u200D\uFEFF]/g, '');
    // 去除所有空??含中间意外空换?
    s = s.replace(/\s+/g, '');
    // 全角字?-> 半?
    s = s.replace(/\uFF1A/g, ':');   // ??> :
    s = s.replace(/\uFF1B/g, ':');   // ??全角分号误? 在URL里应:
    s = s.replace(/\uFF1F/g, '?');   // ??> ?
    s = s.replace(/\uFF0F/g, '/');   // ??> /
    s = s.replace(/\uFF0E/g, '.');   // ??> .
    s = s.replace(/\u3002/g, '.');   // ??> .
    s = s.replace(/\uFF1D/g, '=');   // ??> =
    s = s.replace(/\uFF06/g, '&');   // ??> &
    s = s.replace(/\uFF05/g, '%');   // ??> %
    // 修?scheme 里被误输成分号的冒? http;// ??https;// -> http:// 
    s = s.replace(/^(https?);\/\//i, '$1://');
    // 修正端口前误输的分? 域名与数字端口间??; -> :
    s = s.replace(/([A-Za-z0-9\.\-]);(\d{2,5})(\/|\?|$)/g, '$1:$2$3');
    return s;
  }

  private configUrl(apiUrl: string): string {
    this.tempKey = null;
    const trimmed: string = apiUrl.trim();
    if (trimmed.startsWith('localpkg://') || trimmed.startsWith('/data/app/') ||
        trimmed.startsWith('/data/storage/')) {
      return trimmed;
    }
    let url = this.normalizeUrl(apiUrl).replace('file://', 'clan://localhost/');
    const pk = ';pk;';
    if (url.includes(pk)) {
      const parts = url.split(pk);
      this.tempKey = parts[1];
      url = parts[0];
    }
    if (url.startsWith('clan')) {
      // clan:// 协议暂不支持，降级?http
      return url.replace('clan://localhost/', 'http://127.0.0.1/');
    }
    if (!url.startsWith('http')) {
      url = 'http://' + url;
    }
    return url;
  }

  /** 配置文本短时缓存：切换线路时 getWarehouseLines 与 loadConfig 会对同一 URL
   *  各下载一次，慢网下相当于把等待翻倍。15s 内复用可省掉一次完整网络往返。
   *  换配置时由 resetConfigData 清理。 */
  private textCache: Map<string, CachedConfigText> = new Map();

  /** 用户在配置地址弹窗显式选择的源类型（'' / tvbox / catvod）；hiker 走 loadHikerLine 独立入口 */
  private forcedKind: string = '';
  /** 显式选择猫源时推导出的 .js.md5 入口，供 Node 运行时下载 index.js 并校验哈希 */
  private forcedCatVodMd5: string = '';

  /** 设置本次配置加载的强制类型；每次 loadConfig 调用均显式重置 */
  private applyForcedKind(kind: string): void {
    this.forcedKind = kind === LINE_KIND_CATVOD || kind === LINE_KIND_TVBOX ? kind : '';
    this.forcedCatVodMd5 = '';
  }

  /** 当前有效猫源判定：显式类型优先，否则按 .js.md5 后缀 */
  private isCatVodConfig(url: string): boolean {
    if (this.forcedKind === LINE_KIND_TVBOX) return false;
    if (this.forcedKind === LINE_KIND_CATVOD) return true;
    return isCatVodMd5Url(url);
  }

  /** 显式选择猫源时，由 .js / .js.md5 地址推导 .md5 校验入口 */
  private resolveCatVodMd5(url: string): string {
    const t: string = url.trim();
    if (isCatVodMd5Url(t)) return t;
    if (/\.js(\?.*)?$/i.test(t)) return t.replace(/(\.js)(\?.*)?$/i, '$1.md5$2');
    throw new Error('猫源地址需以 .js.md5 或 .js 结尾，请核对地址或改选「自动识别」');
  }

  /** 清空配置文本短时缓存，保证「检测在线源更新」真正发起联网请求 */
  invalidateConfigTextCache(): void {
    this.textCache.clear();
  }

  private async fetchConfigText(url: string): Promise<string> {
    const key: string = url.trim();
    const hit: CachedConfigText | undefined = this.textCache.get(key);
    if (hit !== undefined && Date.now() - hit.time < 15000 && hit.text.length > 0) {
      return hit.text;
    }
    const text: string = await this.fetchConfigTextUncached(url);
    if (text.length > 0) {
      const entry: CachedConfigText = { text: text, time: Date.now() };
      this.textCache.set(key, entry);
    }
    return text;
  }

  /** 统一配置文本读取：http(s) 走网络，本地包走沙箱文件（并改寫相对路径） */
  private async fetchConfigTextUncached(url: string): Promise<string> {
    if (isLocalPyAddress(url)) {
      this.tempKey = null;
      return this.buildLocalPyConfig(url);
    }
    if (url.startsWith('localpkg://') || url.startsWith('/data/app/') ||
        url.startsWith('/data/storage/')) {
      this.tempKey = null;
      if (url.startsWith('localpkg://')) {
        return getLocalPackageManager().readConfigText(url);
      }
      return getLocalPackageManager().readConfigTextByPath(url);
    }
    const resolvedUrl: string = this.configUrl(url);
    // .js.md5（或用户显式选择猫源）是猫源整包入口：启动内嵌 Node 服务并读取其生成的 TVBox 配置
    if (this.isCatVodConfig(resolvedUrl)) {
      const md5Url: string = this.forcedCatVodMd5.length > 0
        ? this.forcedCatVodMd5 : this.resolveCatVodMd5(resolvedUrl);
      hilog.info(0x0001, 'YSC', 'loadConfig: CatVod Node source %{public}s', md5Url);
      return await getCatVodNodeRuntime().loadConfigJson(md5Url);
    }
    const configKey: string | null = this.tempKey;
    // GitHub 配置走镜像竞速，非 GitHub 保留原有的重试策略（配置文件是启动关键路径，不宜去掉重试）
    const rawResponse: string = isGithubUrl(resolvedUrl)
      ? await httpGetWithMirrorRace(resolvedUrl, undefined, 15000)
      : await httpGet(resolvedUrl);
    return fixContentPath(resolvedUrl, await findResult(rawResponse, configKey));
  }

  /** 把本地 Python 脚本线路合成单源 TVBox 配置；PythonSpider 会从沙箱绝对路径直接读取 */
  private buildLocalPyConfig(url: string): string {
    const manager = getLocalPackageManager();
    const absPath: string = manager.resolveFilePath(url);
    const code: string = manager.readTextByPath(absPath);
    if (code.trim().length === 0) {
      throw new Error('本地 Python 文件为空或无法读取：' + absPath);
    }
    let name: string = defaultLineName(url);
    const stored = loadConfigLines().find((l): boolean => l.url === url);
    if (stored !== undefined && stored.name.trim().length > 0) {
      name = stored.name.trim();
    }
    let hash: number = 5381;
    for (let i: number = 0; i < absPath.length; i++) {
      hash = ((hash * 33) + absPath.charCodeAt(i)) >>> 0;
    }
    let hex: string = hash.toString(16);
    while (hex.length < 8) hex = '0' + hex;
    const key: string = 'py_local_' + hex;
    return '{"sites":[{"key":' + JSON.stringify(key)
      + ',"name":' + JSON.stringify(name)
      + ',"type":3,"api":' + JSON.stringify(absPath)
      + ',"searchable":1,"quickSearch":1,"filterable":1}],"parses":[],"flags":[]}';
  }

  /** 配置加载互斥：后台刷新与用户操作并发时，resetConfigData 会 destroy
   *  正在被检测/播放使用的 spider。单线程事件循环下 await 会让出，故需显式锁。 */
  private configLoading: boolean = false;
  /** 等待 configLoading 释放的调用者（用户手动切换配置时等待后台刷新让路） */
  private configLoadWaiters: Array<() => void> = [];
  /** 用户正在设置页切换配置：后台自动刷新应让路，且丢弃旧代际结果 */
  private userLoadActive: boolean = false;
  /** 配置代际：用户开始切换配置时递增，后台刷新据此丢弃已过期的结果 */
  private configEpoch: number = 0;

  /** 标记用户开始切换配置：后台刷新让路并作废旧代际结果 */
  markUserConfigLoadStart(): void {
    this.userLoadActive = true;
    this.configEpoch++;
  }

  /** 标记用户切换配置结束 */
  markUserConfigLoadEnd(): void {
    this.userLoadActive = false;
  }

  isUserConfigLoadActive(): boolean {
    return this.userLoadActive;
  }

  /** 配置加载互斥释放时唤醒等待者 */
  private notifyConfigLoadIdle(): void {
    if (this.configLoading) return;
    if (this.configLoadWaiters.length === 0) return;
    const waiters: Array<() => void> = this.configLoadWaiters.splice(0);
    for (const w of waiters) { w(); }
  }

  /** 等待在途配置加载结束；超时返回 false（避免无限挂住设置页） */
  private waitConfigIdle(timeoutMs: number): Promise<boolean> {
    if (!this.configLoading) return Promise.resolve(true);
    return new Promise<boolean>((resolve: (ok: boolean) => void): void => {
      let settled: boolean = false;
      const timer: number = setTimeout((): void => {
        if (!settled) { settled = true; resolve(false); }
      }, timeoutMs);
      this.configLoadWaiters.push((): void => {
        if (!settled) { settled = true; clearTimeout(timer); resolve(true); }
      });
    });
  }

  /**
   * 进入配置切换屏障（可嵌套）：期间新的 spider 调用排队等待，
   * 旧配置的在途调用自然结束，避免 drain 被新调用不断续期。
   */
  beginConfigSwitch(): void {
    this.configSwitchDepth++;
    this.configSwitching = true;
  }

  /** 退出配置切换屏障；嵌套深度归零时放行等待中的 spider 调用 */
  endConfigSwitch(): void {
    if (this.configSwitchDepth > 0) this.configSwitchDepth--;
    if (this.configSwitchDepth > 0) return;
    this.configSwitching = false;
    const waiters: Array<() => void> = this.configSwitchWaiters.splice(0);
    for (const w of waiters) { w(); }
  }

  /** 当前源需要的运行时是否与正在运行的运行时不同（UI 用来显示切换等待提示） */
  isRuntimeSwitchNeeded(url: string): boolean {
    const wantNode: boolean = this.isCatVodConfig(this.configUrl(url));
    return wantNode ? !getCatVodNodeRuntime().isStarted() : !isJvmStarted();
  }

  /** 自动切换运行环境：Node 与 JVM 互斥，先停旧运行时再按需拉起新运行时 */
  private async prepareRuntimeForConfig(url: string): Promise<void> {
    if (isLocalPyAddress(url)) return;
    const wantNode: boolean = this.isCatVodConfig(this.configUrl(url));
    if (wantNode) {
      if (this.forcedCatVodMd5.length === 0) {
        this.forcedCatVodMd5 = this.resolveCatVodMd5(this.configUrl(url));
      }
      return;
    }
    try {
      await ensureJvmForTvbox();
    } catch (e) {
      hilog.warn(0x0001, 'YSC', 'prepareRuntimeForConfig: JVM 拉起失败 %{public}s', formatError(e));
    }
  }

  /**
   * 冷启动/重进应用：按已保存配置确保运行环境就绪（猫源拉起 Node 并同步凭证，其余拉起 JVM）。
   * 供首页在取数前 await，避免首轮请求赶在运行环境启动完成前必然失败。
   */
  async ensureRuntimeForCurrentConfig(ctx?: common.UIAbilityContext): Promise<boolean> {
    // 海阔独立线路走 JVM 内的 HikerRule，不启动猫源 Node
    if (getActiveLineKind() === LINE_KIND_HIKER && isHikerRulesEnabledSync()) {
      try { return await ensureJvmForTvbox(ctx); } catch (_e) { return false; }
    }
    let md5Url: string = '';
    // 用户显式把某条地址标为 TVBox 时，即使地址形似 .js.md5 也不拉起 Node
    const savedUrl: string = await PreferencesUtil.get(PREF_KEY_CONFIG_URL, '');
    if (isLocalPyAddress(savedUrl)) return true;
    const lines = loadConfigLines();
    const matched = lines.find((l): boolean => l.url === savedUrl);
    const kind: string = matched !== undefined ? matched.kind : detectConfigLineKind(savedUrl);
    if (kind !== LINE_KIND_TVBOX) {
      try { md5Url = await resolveSavedCatVodMd5Url(); } catch (_eUrl) { md5Url = ''; }
    }
    if (md5Url.length > 0) {
      try {
        await getCatVodNodeRuntime().ensure(md5Url);
        try { await getCatVodNodeRuntime().syncCredentials(false); } catch (_eSync) {}
        return true;
      } catch (e) {
        hilog.warn(0x0001, 'YSC', 'ensureRuntime: CatVod Node 启动失败 %{public}s', formatError(e));
        return false;
      }
    }
    try {
      return await ensureJvmForTvbox(ctx);
    } catch (e) {
      hilog.warn(0x0001, 'YSC', 'ensureRuntime: JVM 拉起失败 %{public}s', formatError(e));
      return false;
    }
  }

  /** 加载配置 (主入 */
  async loadConfig(configUrlStr: string, forcedKind: string = ''): Promise<boolean> {
    this.applyForcedKind(forcedKind);
    if (this.configLoading) {
      // 后台刷新可能正占用加载锁：等待它结束后再加载用户指定的新配置，
      // 而不是直接返回 false 让设置页误判“配置为空”并逐个尝试历史备用地址。
      hilog.info(0x0001, 'YSC', 'loadConfig: 等待在途配置任务结束…');
      const idle: boolean = await this.waitConfigIdle(20000);
      if (!idle || this.configLoading) {
        hilog.warn(0x0001, 'YSC', 'loadConfig: 等待在途任务超时，忽略本次请求');
        return false;
      }
    }
    this.configLoading = true;
    const tLoadStart: number = Date.now();
    try {
      let jsonStr = '';
      const url = normalizeConfigAddress(configUrlStr);
      await this.prepareRuntimeForConfig(url);

      if (url.startsWith('{') || url.startsWith('[')) {
        jsonStr = url;
        // 粘贴 JSON 没有基准 URL，无法把 ./js/xxx.js 拼成可下载地址。
        // 明确提示，避免用户加了配置后看到一堆空源却不知原因。
        if (jsonStr.includes('\"./') || jsonStr.includes('\"../')) {
          console.warn('[ApiConfig] 粘贴配置含相对路径脚本，无基准 URL 无法下载；请用配置 URL 导入');
        }
      } else {
        jsonStr = await this.fetchConfigText(url);
      }

      // 宽松解析配置（容忍 // 注释行、图片/文本噪声前缀、多个 JSON 对象/尾部杂项、顶层数组）
      const checkRoot: Object | null = this.parseVariantRoot(jsonStr);
      if (checkRoot !== null) {
        const warehouseLines: WarehouseLine[] = extractWarehouseLines(checkRoot);
        if (warehouseLines.length > 0 && this.loadDepth < 3) {
          // 多仓 / 变体源：展开全部线路并合并（重名源只保留第一条）。
          // 不能递归调用 loadConfig —— 外层 configLoading 锁未释放，会被直接拒绝。
          const subUrls: string[] = [];
          for (const line of warehouseLines) {
            if (line.url.length > 0 && subUrls.indexOf(line.url) < 0) subUrls.push(line.url);
          }
          if (subUrls.length > 0) {
            this.loadDepth = this.loadDepth + 1;
            try {
              const fetchedSubs: Record<string, Object>[][] = await this.fetchSubUrlsLimited(subUrls, 1);
              const subObjs: Record<string, Object>[] = [];
              for (const arr of fetchedSubs) {
                for (const o of arr) subObjs.push(o);
              }
              if (subObjs.length === 0) {
                throw new Error('所有子线路配置加载失败');
              }
              const combined = this.mergeConfigObjs(subObjs);
              const mergedSites: Object[] = safeJsonArray(combined, 'sites') ?? [];
              hilog.info(0x0001, 'YSC', 'loadConfig: 多仓展开 %{public}d 条线路, 合并后 sites=%{public}d', subUrls.length, mergedSites.length);
              jsonStr = JSON.stringify(combined);
            } finally {
              this.loadDepth = this.loadDepth - 1;
            }
          }
        } else if (!Array.isArray(checkRoot)) {
          jsonStr = JSON.stringify(checkRoot);
        } else {
          jsonStr = JSON.stringify(checkRoot);
        }
      }

      // 配置文本已就绪：此时才退出海阔独立线路，失败时保留用户当前线路视图
      await setActiveLine(this.forcedKind === LINE_KIND_CATVOD ? LINE_KIND_CATVOD : LINE_KIND_TVBOX, '');
      await this.parseConfigJson(jsonStr);
      hilog.info(0x0001, 'YSC', 'loadConfig: parsed in %{public}dms url=%{public}s', Date.now() - tLoadStart, url.substring(0, 80));

      const prevUrl: string = await PreferencesUtil.get(PREF_KEY_CONFIG_URL, '');
      const configUrlChanged: boolean = prevUrl !== url;
      if (configUrlChanged) {
        try { await this.clearEmptySourceKeys(); } catch (_e) {}
        try { await this.clearSourceWhitelist(); } catch (_e) {}
      }
      const savedUrl: boolean = await PreferencesUtil.put(PREF_KEY_CONFIG_URL, url);
      const savedJson: boolean = PreferencesUtil.getSync(PREF_KEY_CONFIG_JSON, '') === jsonStr
        ? true : await PreferencesUtil.put(PREF_KEY_CONFIG_JSON, jsonStr);
      if (!savedUrl || !savedJson) {
        hilog.warn(0x0001, 'YSC', 'loadConfig: 配置持久化失败，仅本次内存生效，重启后会丢失');
      }
      // 空源检测统一由设置页加载成功后的 scanAllSources 执行，此处不再分头探测。

      this.configLoaded = true;
      hilog.info(0x0001, 'YSC', 'loadConfig: total %{public}dms url=%{public}s', Date.now() - tLoadStart, url.substring(0, 80));
      return true;
    } catch (e) {
      const errMsg: string = formatError(e);
      console.error('loadConfig error: ' + errMsg);
      throw new Error(errMsg);
    } finally {
      this.configLoading = false;
      this.notifyConfigLoadIdle();
    }
  }

  /** 去掉 BOM 与整行 // / # 注释 */
  private stripJsonNoise(text: string): string {
    let s: string = text.replace(/^\uFEFF/, '').trim();
    if (s.length === 0) return '';
    const lines: string[] = s.split('\n');
    const kept: string[] = [];
    for (const ln of lines) {
      const t: string = ln.trim();
      if (t.startsWith('//') || t.startsWith('#')) continue;
      kept.push(ln);
    }
    return kept.join('\n');
  }

  /** 宽松解析配置文本：从任意位置尝试完整 JSON 对象（容忍图片封装前缀、尾部 Extra data） */
  private parseConfigObjLoose(text: string): Record<string, Object> | null {
    const s: string = this.stripJsonNoise(text);
    if (s.length === 0) return null;
    let search: number = 0;
    while (search < s.length) {
      const start: number = s.indexOf('{', search);
      if (start < 0) return null;
      let depth: number = 0;
      let inStr: boolean = false;
      let esc: boolean = false;
      let end: number = -1;
      for (let i: number = start; i < s.length; i++) {
        const ch: string = s.charAt(i);
        if (inStr) {
          if (esc) {
            esc = false;
          } else if (ch === '\\') {
            esc = true;
          } else if (ch === '"') {
            inStr = false;
          }
        } else if (ch === '"') {
          inStr = true;
        } else if (ch === '{') {
          depth++;
        } else if (ch === '}') {
          depth--;
          if (depth === 0) {
            end = i;
            break;
          }
        }
      }
      if (end >= 0) {
        try {
          return JSON.parse(s.substring(start, end + 1)) as Record<string, Object>;
        } catch (_e) {
          // 当前 { 可能是图片/文本噪声，继续找下一个
        }
      }
      search = start + 1;
    }
    return null;
  }

  /** 解析配置根：支持对象（普通/多仓）与顶层数组（数组型多仓/变体源） */
  private parseVariantRoot(text: string): Object | null {
    const s: string = this.stripJsonNoise(text);
    if (s.length === 0) return null;
    const firstChar: string = s.charAt(0);
    if (firstChar === '[') {
      // 顶层数组：按括号配对截取完整 JSON 数组
      let depth: number = 0;
      let inStr: boolean = false;
      let esc: boolean = false;
      let end: number = -1;
      for (let i: number = 0; i < s.length; i++) {
        const ch: string = s.charAt(i);
        if (inStr) {
          if (esc) {
            esc = false;
          } else if (ch === '\\') {
            esc = true;
          } else if (ch === '"') {
            inStr = false;
          }
        } else if (ch === '"') {
          inStr = true;
        } else if (ch === '[') {
          depth++;
        } else if (ch === ']') {
          depth--;
          if (depth === 0) {
            end = i;
            break;
          }
        }
      }
      if (end >= 0) {
        try {
          return JSON.parse(s.substring(0, end + 1)) as Object;
        } catch (_e) {
          // fallthrough
        }
      }
    }
    const obj: Record<string, Object> | null = this.parseConfigObjLoose(s);
    if (obj !== null) return obj;
    return null;
  }

  /**
   * 解析多仓 / 变体源配置，返回线路 name/url。
   * 兼容：urls、storeHouse/sourceUrl、sources/repos/warehouse/lines、顶层数组、
   * 纯文本按行 URL 列表、.jpg/.webp/.txt 伪装 JSON。普通单仓配置返回空数组。
   */
  async getWarehouseLines(rawUrl: string): Promise<Object[]> {
    if (rawUrl.length === 0) return [];
    try {
      let jsonStr: string = '';
      if (rawUrl.trim().startsWith('{') || rawUrl.trim().startsWith('[')) {
        jsonStr = rawUrl;
      } else {
        jsonStr = await this.fetchConfigText(rawUrl);
      }
      const root: Object | null = this.parseVariantRoot(jsonStr);
      if (root !== null) {
        const lines: WarehouseLine[] = extractWarehouseLines(root);
        if (lines.length > 0) return lines as Object[];
      }
      // 纯文本变体：按行列出 http(s) 地址（# / // 注释跳过）
      const plain: string[] = this.stripJsonNoise(jsonStr).split(/\r?\n/);
      const out: WarehouseLine[] = [];
      const seen: Set<string> = new Set<string>();
      for (const rawLine of plain) {
        const t: string = rawLine.trim();
        if (!t.startsWith('http://') && !t.startsWith('https://') &&
            !t.startsWith('localpkg://') && !t.startsWith('/')) continue;
        if (seen.has(t)) continue;
        seen.add(t);
        out.push({ name: '线路 ' + (out.length + 1), url: t });
      }
      if (out.length > 0 && !jsonStr.includes('"sites"')) return out as Object[];
      return [];
    } catch (err) {
      hilog.warn(0x0001, 'YSC', 'getWarehouseLines failed: %{public}s', formatError(err));
      return [];
    }
  }

  /** 抓取并解析配置地址，返回所有叶子配置对象（urls 多线路递归展开全部子线路） */
  private async fetchConfigObjects(url: string, depth: number = 0): Promise<Record<string, Object>[]> {
    if (depth > 3) return [];
    let jsonStr = '';
    if (url.startsWith('{') || url.startsWith('[')) {
      jsonStr = url;
    } else {
      jsonStr = await this.fetchConfigText(url);
    }
    const root: Object | null = this.parseVariantRoot(jsonStr);
    if (root === null) return [];
    const lines: WarehouseLine[] = extractWarehouseLines(root);
    if (lines.length > 0) {
      const subUrls: string[] = [];
      for (const line of lines) {
        if (line.url.length > 0 && subUrls.indexOf(line.url) < 0) subUrls.push(line.url);
      }
      const perUrl: Record<string, Object>[][] = await this.fetchSubUrlsLimited(subUrls, depth + 1);
      const out: Record<string, Object>[] = [];
      for (const arr of perUrl) {
        for (const o of arr) out.push(o);
      }
      return out;
    }
    if (Array.isArray(root)) return [];
    return [root as Record<string, Object>];
  }

  /** 合并多个配置对象：sites 按 key 去重并自动改名 key#2/key#3，直播源按名称去重，并继承各自配置级 spider */
  private mergeConfigObjs(configObjs: Record<string, Object>[]): Record<string, Object> {
    const allSites: Object[] = [];
    const allLives: Object[] = [];
    const allParses: Object[] = [];
    const allFlags: string[] = [];
    const allHosts: string[] = [];
    const allAds: Object[] = [];
    const allRules: Object[] = [];
    const siteKeys: Set<string> = new Set<string>();
    const seenLives: Set<string> = new Set<string>();
    const seenParses: Set<string> = new Set<string>();
    const seenFlags: Set<string> = new Set<string>();
    const seenHosts: Set<string> = new Set<string>();
    const seenAds: Set<string> = new Set<string>();
    const seenRules: Set<string> = new Set<string>();

    let spider: string = '';
    let jarCache: string = 'true';
    let wallpaper: string = '';
    let homepage: string = '';
    let firstSet: boolean = false;

    for (const obj of configObjs) {
      if (!firstSet) {
        spider = safeJsonString(obj, 'spider', '');
        jarCache = safeJsonString(obj, 'jarCache', 'true');
        wallpaper = safeJsonString(obj, 'wallpaper', '');
        homepage = safeJsonString(obj, 'homepage', '');
        firstSet = true;
      }

      const sites = safeJsonArray(obj, 'sites');
      if (sites) {
        // 每条配置有自己的 spider：拍平前注入到该配置下缺 jar 的 site，
        // 否则合并后所有源会错误继承第一条配置的 spider。
        const cfgSpider: string = safeJsonString(obj, 'spider', '');
        for (const site of sites) {
          const s = site as Record<string, Object>;
          const key = safeJsonString(s, 'key', '').trim();
          if (key.length === 0) continue;
          const name = safeJsonString(s, 'name', '').trim();
          // 重复 key 不再丢源：按 TVBox 约定自动改名 key#2 / key#3
          let uniqKey: string = key;
          let seq: number = 2;
          while (siteKeys.has(uniqKey)) { uniqKey = key + '#' + seq; seq++; }
          siteKeys.add(uniqKey);
          if (uniqKey !== key) s['key'] = uniqKey;
          const ownJar: string = safeJsonString(s, 'jar', '').trim();
          if (ownJar.length === 0 && cfgSpider.length > 0) {
            s['jar'] = cfgSpider;
          }
          allSites.push(s);
        }
      }

      const lives = safeJsonArray(obj, 'lives');
      if (lives) {
        for (const l of lives) {
          const lo = l as Record<string, Object>;
          const lname = safeJsonString(lo, 'name', '').trim();
          const lurl = safeJsonString(lo, 'url', '').trim();
          const lkey = lname.length > 0 ? ('n:' + lname) : ('u:' + lurl);
          if (seenLives.has(lkey)) continue;
          seenLives.add(lkey);
          allLives.push(lo);
        }
      }

      const parses = safeJsonArray(obj, 'parses');
      if (parses) {
        for (const p of parses) {
          const po = p as Record<string, Object>;
          const name = safeJsonString(po, 'name', '');
          if (name.length === 0 || seenParses.has(name)) continue;
          seenParses.add(name);
          allParses.push(po);
        }
      }

      const flags = safeJsonStringList(obj, 'flags');
      for (const f of flags) {
        if (!seenFlags.has(f)) {
          seenFlags.add(f);
          allFlags.push(f);
        }
      }

      const hosts = safeJsonArray(obj, 'hosts');
      if (hosts) {
        for (const h of hosts) {
          const entry = String(h);
          if (!seenHosts.has(entry)) {
            seenHosts.add(entry);
            allHosts.push(entry);
          }
        }
      }

      const ads = safeJsonArray(obj, 'ads');
      if (ads) {
        for (const a of ads) {
          const entry = String(a);
          if (!seenAds.has(entry)) {
            seenAds.add(entry);
            allAds.push(entry);
          }
        }
      }

      const rules = safeJsonArray(obj, 'rules');
      if (rules) {
        // 规则按 name 去重（无 name 的用首个 host 兜底），保持配置顺序
        for (const r of rules) {
          const ro = r as Record<string, Object>;
          const rname = safeJsonString(ro, 'name', '');
          const rhosts = safeJsonStringList(ro, 'hosts');
          const rkey = rname.length > 0 ? rname : ('h:' + (rhosts.length > 0 ? rhosts[0] : ''));
          if (seenRules.has(rkey)) continue;
          seenRules.add(rkey);
          allRules.push(ro);
        }
      }
    }

    const combined: Record<string, Object> = {};
    combined['spider'] = spider;
    combined['jarCache'] = jarCache;
    combined['wallpaper'] = wallpaper;
    combined['homepage'] = homepage;
    combined['sites'] = allSites;
    combined['lives'] = allLives;
    combined['parses'] = allParses;
    combined['flags'] = allFlags;
    combined['hosts'] = allHosts;
    combined['ads'] = allAds;
    combined['rules'] = allRules;
    return combined;
  }

  /** 加载并聚合多个配置地址，合并所有源
   *  @param isBackground 后台自动刷新：用户手动切换配置时直接让路，并丢弃过期代际结果 */
  async loadConfigs(configUrls: string[], isBackground: boolean = false, forcedKind: string = ''): Promise<boolean> {
    this.applyForcedKind(forcedKind);
    if (isBackground) {
      // 海阔独立线路不依赖订阅配置 URL：启动后后台刷新不得把用户激活的海阔线路覆盖回 TVBox/猫源
      if (getActiveLineKind() === LINE_KIND_HIKER && isHikerRulesEnabledSync()) {
        hilog.info(0x0001, 'YSC', 'loadConfigs(background): 海阔独立线路已激活，跳过订阅后台刷新');
        return false;
      }
      if (this.userLoadActive) {
        hilog.info(0x0001, 'YSC', 'loadConfigs(background): 用户正在切换配置，跳过后台刷新');
        return false;
      }
      if (this.configLoading) {
        hilog.info(0x0001, 'YSC', 'loadConfigs(background): 已有配置加载任务，跳过本次后台刷新');
        return false;
      }
    } else if (this.configLoading) {
      // 用户手动加载多地址配置：等待在途任务（通常是启动后台刷新）让路，
      // 避免直接返回 false 被当作加载失败。
      hilog.info(0x0001, 'YSC', 'loadConfigs: 等待在途配置任务结束…');
      const idle: boolean = await this.waitConfigIdle(20000);
      if (!idle || this.configLoading) {
        hilog.warn(0x0001, 'YSC', 'loadConfigs: 等待在途任务超时，忽略本次请求');
        return false;
      }
    }
    const epoch: number = this.configEpoch;
    this.configLoading = true;
    const tLoadStart: number = Date.now();
    try {
      const validUrls: string[] = [];
      for (const u of configUrls) {
        const t = u.trim();
        if (t.length > 0 && validUrls.indexOf(t) < 0) validUrls.push(t);
      }
      if (validUrls.length === 0) {
        throw new Error('请输入配置地址');
      }
      await this.prepareRuntimeForConfig(validUrls[0]);

      this.lastFailedConfigUrls = [];

      const autoSwitch: boolean = PreferencesUtil.getBoolSync('history_auto_switch', false);
      let historyUrls: string[] = [];
      if (autoSwitch) {
        const historyRaw: string = PreferencesUtil.getSync('config_history', '');
        if (historyRaw.length > 0) {
          try {
            historyUrls = JSON.parse(historyRaw) as string[];
          } catch (_e) {
            historyUrls = [];
          }
        }
      }

      const configObjs: Record<string, Object>[] = [];
      const usedUrls: Set<string> = new Set<string>();

      // 多个配置地址并行拉取（并发上限 4，结果按原 URL 顺序写回，避免瞬时压力过大）
      const fetched: ConfigFetchResult[] = await this.fetchConfigUrlsLimited(validUrls);
      for (const item of fetched) {
        const url: string = item.url;
        usedUrls.add(url);
        const objs: Record<string, Object>[] = item.objs;
        if (objs.length > 0) {
          for (const o of objs) configObjs.push(o);
        } else {
          this.lastFailedConfigUrls.push(url);
          if (autoSwitch) {
            for (const hUrl of historyUrls) {
              if (usedUrls.has(hUrl)) continue;
              usedUrls.add(hUrl);
              try {
                const hObjs: Record<string, Object>[] = await this.fetchConfigObjects(hUrl);
                if (hObjs.length > 0) {
                  for (const ho of hObjs) configObjs.push(ho);
                  break;
                }
              } catch (_he) {
                hilog.warn(0x0001, 'YSC', 'loadConfigs: skip history url=%{public}s', hUrl);
              }
            }
          }
        }
      }

      if (configObjs.length === 0) {
        throw new Error('所有配置地址加载失败');
      }

      if (isBackground && (this.userLoadActive || this.configEpoch !== epoch)) {
        hilog.info(0x0001, 'YSC', 'loadConfigs(background): 用户已开始切换配置，丢弃本次后台结果');
        return false;
      }

      const combined = this.mergeConfigObjs(configObjs);
      const combinedSites: Object[] = safeJsonArray(combined, 'sites') ?? [];
      const combinedJson = JSON.stringify(combined);
      hilog.info(0x0001, 'YSC', 'loadConfigs: merged %{public}d configs, sites=%{public}d in %{public}dms',
        configObjs.length, combinedSites.length, Date.now() - tLoadStart);

      await setActiveLine(this.forcedKind === LINE_KIND_CATVOD ? LINE_KIND_CATVOD : LINE_KIND_TVBOX, '');
      await this.parseConfigJson(combinedJson);

      const prevUrl: string = await PreferencesUtil.get(PREF_KEY_CONFIG_URL, '');
      const joinedUrls: string = validUrls.join('\n');
      const configUrlChanged: boolean = prevUrl !== joinedUrls;
      if (configUrlChanged) {
        try { await this.clearEmptySourceKeys(); } catch (_e) {}
        try { await this.clearSourceWhitelist(); } catch (_e) {}
      }
      const savedUrl2: boolean = await PreferencesUtil.put(PREF_KEY_CONFIG_URL, joinedUrls);
      const savedJson2: boolean = PreferencesUtil.getSync(PREF_KEY_CONFIG_JSON, '') === combinedJson
        ? true : await PreferencesUtil.put(PREF_KEY_CONFIG_JSON, combinedJson);
      if (!savedUrl2 || !savedJson2) {
        hilog.warn(0x0001, 'YSC', 'loadConfigs: 配置持久化失败，仅本次内存生效，重启后会丢失');
      }
      // 空源检测统一由设置页加载成功后的 scanAllSources 执行，此处不再分头探测。

      this.configLoaded = true;
      hilog.info(0x0001, 'YSC', 'loadConfigs: total %{public}dms sites=%{public}d', Date.now() - tLoadStart, combinedSites.length);
      return true;
    } catch (e) {
      const errMsg: string = formatError(e);
      hilog.error(0x0001, 'YSC', 'loadConfigs error: %{public}s', errMsg);
      throw new Error(errMsg);
    } finally {
      this.configLoading = false;
      this.notifyConfigLoadIdle();
    }
  }

  /**
   * 激活海阔独立线路：只保留指定海阔规则的源，清空 TVBox/猫源视图。
   * 不修改 PREF_KEY_CONFIG_URL / config_json，切回配置线路时原订阅与缓存仍可恢复。
   */
  async loadHikerLine(key: string): Promise<boolean> {
    if (!isHikerRulesEnabledSync()) return false;
    const cleanKey: string = key.trim();
    if (cleanKey.length === 0) return false;
    await setActiveLine(LINE_KIND_HIKER, cleanKey);
    await this.drainAllSpiderOps();
    this.beginConfigSwitch();
    try {
      await this.parseConfigJson('{"sites":[]}');
      this.configLoaded = this.sourceKeyList.length > 0;
      hilog.info(0x0001, 'YSC', 'loadHikerLine: key=%{public}s sources=%{public}d',
        cleanKey, this.sourceKeyList.length);
      return this.configLoaded;
    } finally {
      this.endConfigSwitch();
    }
  }

  /** 从缓存恢复配置 */
  async restoreConfig(): Promise<boolean> {
    const jsonStr = await PreferencesUtil.get(PREF_KEY_CONFIG_JSON, '');
    if (jsonStr.length === 0) return false;
    try {
      await this.parseConfigJson(jsonStr);
      this.configLoaded = this.sourceKeyList.length > 0;
      return this.configLoaded;
    } catch (_e) {
      return false;
    }
  }

  /** 恢复备份后强制重载内存配置与空源/白名单缓存，避免检测仍用旧配置 */
  async reloadFromPreferences(): Promise<boolean> {
    this.emptyKeysLoaded = false;
    this.whitelistLoaded = false;
    return await this.restoreConfig();
  }

  /** 解析配置 JSON - 对?parseJson */
  private async parseConfigJson(jsonStr: string): Promise<void> {
    await this.resetConfigData();
    // 配置版本哈希 = 配置文本 + 配置 URL；带进 DataCache 的 key，保证同名源换到新站点时不命中旧内容
    DataCache.loadTier();
    const cfgUrl: string = PreferencesUtil.getSync(PREF_KEY_CONFIG_URL, '');
    // 海阔独立线路按 rule key 区分缓存版本，避免切换不同规则时命中旧内容
    const cacheKey: string = getActiveLineKind() === LINE_KIND_HIKER
      ? jsonStr + '|hiker:' + getActiveHikerKey() : jsonStr + '|' + cfgUrl;
    await DataCache.setConfigVersion(await sha256Hex(cacheKey));
    hilog.info(0x0001, 'YSC', 'DataCache configVersion=%{public}s tier=%{public}s',
      DataCache.getConfigVersion().substring(0, 8), DataCache.getTier());
    const obj = JSON.parse(jsonStr) as Record<string, Object>;

    this.spider = safeJsonString(obj, 'spider', '');
    this.spiderJvm = safeJsonString(obj, 'spiderJvm', '');
    this.parkSources = safeJsonString(obj, 'parkSources', '');
    this.hgxSources = safeJsonString(obj, 'hgxSources', '');
    hilog.info(0x0001, 'YSC', 'parseConfig: spider=%{public}s spiderJvm=%{public}s parkSources=%{public}s hgxSources=%{public}s',
      this.spider, this.spiderJvm, this.parkSources, this.hgxSources);
    this.jarCache = safeJsonString(obj, 'jarCache', 'true');
    this.wallpaper = safeJsonString(obj, 'wallpaper', '');
    this.homepageConfig = safeJsonString(obj, 'homepage', '');

    // 解?sites
    const sites = safeJsonArray(obj, 'sites');
    let firstUsableSite: SourceBean | null = null;
    if (sites) {
      for (const site of sites) {
        const s = site as Record<string, Object>;
        const key = safeJsonString(s, 'key', '').trim();
        if (key.length === 0) continue;
        const bean: SourceBean = {
          key: key,
          name: safeJsonString(s, 'name', key),
          api: safeJsonString(s, 'api', ''),
          type: safeJsonInt(s, 'type', 0),
          searchable: safeJsonInt(s, 'searchable', 1),
          quickSearch: safeJsonInt(s, 'quickSearch', 1),
          filterable: key.startsWith('py_') ? 1 : safeJsonInt(s, 'filterable', 1),
          playerUrl: safeJsonString(s, 'playUrl', ''),
          ext: safeJsonString(s, 'ext', ''),
          // 标准 tvbox 行为：源自身没写 jar 时继承配置级 spider。
          // 现在的配置普遍用「一个全局 spider + 每个源只写 api=csp_XxxGuard」，
          // 不回退继承的话所有源的 jar 都是空的，csp_ 源全部解析不了。
          jar: resolveJar(s, this.spider),
          categories: safeJsonStringList(s, 'categories'),
          playerType: safeJsonInt(s, 'playerType', -1),
          timeout: safeJsonInt(s, 'timeout', 0),
          clickSelector: safeJsonString(s, 'click', ''),
          style: safeJsonString(s, 'style', '')
        };
        // 过滤本 App 无执行器的源（py 脚本/空 api 占位/无 jar 的 csp），
        // 避免检测空转和首页点开异常。box.json 这类订阅混有大量此类源。
        if (!this.isSupportedSource(bean)) {
          this.unsupportedSourceList.push({
            key: key,
            name: bean.name,
            api: bean.api,
            reason: this.unsupportedReason(bean)
          });
          continue;
        }
        if (firstUsableSite === null && this.isUsableSource(bean)
          && (!this.isFilterNonVideo() || !this.isNonVideoSource(bean))) firstUsableSite = bean;
        this.sourceBeanList.set(key, bean);
        this.sourceKeyList.push(key);
      }
    }

    // 设置首页
    const unsupportedSummary: string = this.getUnsupportedSourceSummary();
    if (unsupportedSummary.length > 0) {
      hilog.warn(0x0001, 'YSC', 'parseConfig: %{public}s', unsupportedSummary);
    }
    if (this.sourceKeyList.length > 0) {
      const savedKey = PreferencesUtil.getSync(PREF_KEY_HOME_API, '');
      this.homeSourceUserPicked = PreferencesUtil.getBoolSync(PREF_KEY_HOME_API_USER_PICKED, false);
      const savedBean = savedKey.length > 0 ? this.sourceBeanList.get(savedKey) : null;
      let usableCount = 0;
      for (const sk of this.sourceKeyList) {
        const sb = this.sourceBeanList.get(sk);
        if (sb && this.isUsableSource(sb)) {
          usableCount++;
          hilog.info(0x0001, 'YSC', '  USABLE source key=%{public}s api=%{public}s type=%{public}d', sk, sb.api, sb.type);
        }
      }
      hilog.info(0x0001, 'YSC', 'parseConfig: savedKey=%{public}s totalSources=%{public}d usableCount=%{public}d',
        savedKey, this.sourceKeyList.length, usableCount);
      // Log first 3 sources for reference
      for (let logIdx = 0; logIdx < Math.min(3, this.sourceKeyList.length); logIdx++) {
        const sb2 = this.sourceBeanList.get(this.sourceKeyList[logIdx]);
        if (sb2) hilog.info(0x0001, 'YSC', '  source[%{public}d] key=%{public}s api=%{public}s type=%{public}d jar=%{public}s ext=%{public}s',
          logIdx, this.sourceKeyList[logIdx], sb2.api, sb2.type, sb2.jar, sb2.ext.substring(0, Math.min(100, sb2.ext.length)));
      }
      if (savedBean && this.isUsableSource(savedBean)) {
        this.homeSourceKey = savedKey;
      } else if (firstUsableSite) {
        this.homeSourceKey = firstUsableSite.key;
      } else {
        this.homeSourceKey = this.sourceKeyList[0];
      }
      hilog.info(0x0001, 'YSC', 'parseConfig: selectedHomeSource=%{public}s', this.homeSourceKey);
    }

    // 【Hiker 独立线路】仅当激活线路为海阔且 flag 开启时，清空 TVBox 源视图，
    // 只保留该海阔规则对应的源；其余线路不合并任何 Hiker 源，两类线路严格互斥。
    if (getActiveLineKind() === LINE_KIND_HIKER && isHikerRulesEnabledSync()) {
      const hikerKey: string = getActiveHikerKey();
      const hikers: SourceBean[] = loadHikerSourceBeans().filter((b: SourceBean): boolean => b.key === hikerKey);
      this.sourceBeanList.clear();
      this.sourceKeyList.length = 0;
      // 清空内存白名单（不写回 Preferences），避免历史 TVBox 空源白名单裁掉海阔源
      this.sourceWhitelist.clear();
      this.whitelistLoaded = true;
      for (const hb of hikers) {
        this.sourceBeanList.set(hb.key, hb);
        this.sourceKeyList.push(hb.key);
      }
      this.homeSourceKey = hikers.length > 0 ? hikers[0].key : '';
      hilog.info(0x0001, 'YSC', 'parseConfig: Hiker-only line key=%{public}s count=%{public}d',
        hikerKey, hikers.length);
    }

    // VIP 解?flags
    this.vipParseFlags = safeJsonStringList(obj, 'flags');

    // 解?parses
    this.parseBeanList = [];
    const parses = safeJsonArray(obj, 'parses');
    if (parses) {
      for (const p of parses) {
        const po = p as Record<string, Object>;
        const pb: ParseBean = {
          name: safeJsonString(po, 'name', ''),
          url: safeJsonString(po, 'url', ''),
          ext: '',
          type: safeJsonInt(po, 'type', 0),
          isDefault: false
        };
        const extObj = safeJsonObject(po, 'ext');
        if (extObj) pb.ext = JSON.stringify(extObj);
        this.parseBeanList.push(pb);
      }
    }
    // 自动解析：置于列表首位，尝试所有可用解析器直到成功（仅在存在解析器时可用）
    if (this.parseBeanList.length > 0) {
      const autoParse: ParseBean = { name: '自动解析', url: '', ext: '', type: -1, isDefault: false };
      this.parseBeanList.unshift(autoParse);
    }

    // ?解?
    if (this.parseBeanList.length > 0) {
      const savedParse = PreferencesUtil.getSync(PREF_KEY_DEFAULT_PARSE, '');
      let found = false;
      if (savedParse.length > 0) {
        for (const pb of this.parseBeanList) {
          if (pb.name === savedParse) {
            pb.isDefault = true;
            this.defaultParse = pb;
            found = true;
            break;
          }
        }
      }
      if (!found) {
        this.parseBeanList[0].isDefault = true;
        this.defaultParse = this.parseBeanList[0];
      }
    }

    // hosts
    this.myHosts = new Map();
    const hostsArr = safeJsonArray(obj, 'hosts');
    if (hostsArr) {
      for (const h of hostsArr) {
        const entry = String(h);
        const eqIdx = entry.indexOf('=');
        if (eqIdx > 0) {
          this.myHosts.set(entry.substring(0, eqIdx), entry.substring(eqIdx + 1));
        }
      }
    }

    // 代理规则
    this.proxyRules = parseProxyRules(safeJsonArray(obj, 'proxy'));

    // 嗅探规则 rules：交给 VideoParseRulerManager 做 regex 白名单与 a=b 域名替换
    this.sniffRules = parseSniffRules(safeJsonArray(obj, 'rules'));
    VideoParseRulerManager.setRules(this.sniffRules);
    hilog.info(0x0001, 'YSC', 'parseConfig: rules=%{public}d', this.sniffRules.length);

    // 广告拦截
    const ads = safeJsonArray(obj, 'ads');
    if (ads) {
      for (const a of ads) {
        this.adHosts.add(String(a));
      }
    }

   // 清空搜索源缓??
   this.searchSourceBeanList = [];

    // 解析直播??
    this.liveUrl = '';
    const livesArr = safeJsonArray(obj, 'lives');
    if (livesArr && livesArr.length > 0) {
      const firstLive = livesArr[0] as Record<string, Object>;
      // type 0: 直?URL
      const liveType: string = firstLive['type'] !== undefined ? String(firstLive['type']) : '0';
      const liveApi: string = firstLive['api'] !== undefined ? String(firstLive['api']) : '';
      const liveUrlVal: string = firstLive['url'] !== undefined ? String(firstLive['url']) : '';
      if (liveType === '0' || liveType === '3') {
        let url: string = liveUrlVal.length > 0 ? liveUrlVal : liveApi;
        if (url.length > 0 && !url.startsWith('http://127.0.0.1')) {
          this.liveUrl = url;
        }
      }
    }
  }

  private async resetConfigData(): Promise<void> {
    // 换配置后旧 URL 的文本缓存不再代表当前配置，清理避免下次加载命中陈旧内容
    this.textCache.clear();
    // 业务内容缓存由 parseConfigJson 按配置版本哈希决定是否失效：
    // 版本未变（如启动恢复、后台刷新同一配置）保留磁盘缓存，避免冷启动误清。
    const tReset: number = Date.now();
    // 【方案2】切换屏障：先挡住新 spider 调用，再等在途调用全部结束。
    // 顺序很重要——若先 drain 再置屏障，drain 期间的新调用会不断续期导致永不收敛。
    this.beginConfigSwitch();
    try {
      await this.drainAllSpiderOps();
      // 【方案1】按 key 取独占锁：drain 后理论上已无在途调用，这里再逐 key 上锁，
      // 形成 destroy 与 spider native 调用的互斥闭环（与 withSpider 同一把锁）。
      const keys: string[] = Array.from(this.spiders.keys()).concat(Array.from(this.jsSpiders.keys()));
      const unlocks: Array<() => void> = [];
      for (const k of keys) {
        unlocks.push(await KeyedMutex.acquire('spider:' + k));
      }
      try {
        this.destroyAllSpidersUnsafe();
      } finally {
        for (const u of unlocks) { u(); }
      }
      hilog.info(0x0001, 'YSC', 'resetConfigData: done in %{public}dms keys=%{public}d', Date.now() - tReset, keys.length);
    } finally {
      this.endConfigSwitch();
    }
  }

  /** 真正销毁 spider/native handle（调用方须已持全部 spider key 锁） */
  private destroyAllSpidersUnsafe(): void {
    // clearGuardSpiders 清 resolvedBase/homeCache 两个模块级 Map（destroy 管不到），
    // 不清则换配置后规则解析仍指向旧域名。
    clearGuardSpiders();
    clearEngineCache();      // drpy 引擎源码缓存（单份可达 1MB）
    clearJvmCaches(true);    // 换配置保留仍存在的 jar 预热标记，清在途转换任务
    GuardDexEngine.clearCache(); // 实验路径的 dex VM 缓存（每 jar 数 MB）
    // 先 destroy 所有 JS/QuickJS 上下文再清 Map，换配置时释放旧 VM，避免内存泄漏
    this.spiders.forEach((sp: Spider): void => { try { sp.destroy(); } catch (_e) {} });
    this.jsSpiders.forEach((sp: Spider): void => { try { sp.destroy(); } catch (_e) {} });
    this.sourceBeanList.clear();
    this.sourceKeyList = [];
    this.unsupportedSourceList = [];
    this.spiderJvm = '';
    this.parkSources = '';
    this.hgxSources = '';
    this.spiders.clear();
    this.jsSpiders.clear();
    this.spiderLastUsed.clear();
    this.parseBeanList = [];
    this.liveChannelGroupList = [];
    this.vipParseFlags = [];
    this.myHosts.clear();
    // adHosts 在 parseConfigJson 里只 add 不清：不在这里清会跨配置累积（isAdHost 目前 0 调用）
    this.adHosts.clear();
    this.proxyRules = [];
    // 规则必须跟着清：否则切到没有 rules 的配置后，旧配置的 regex 白名单仍会过滤嗅探结果
    this.sniffRules = [];
    VideoParseRulerManager.setRules(this.sniffRules);
    this.searchSourceBeanList = [];
    this.defaultParse = null;
  }

  /** 判定源是否命中用户自定义的过滤关键字(空格分隔) */
  isNonVideoSource(bean: SourceBean): boolean {
    const kws: string[] = this.getSourceFilterKeywords();
    if (kws.length === 0) return false;
    const name: string = bean.name || '';
    for (const k of kws) {
      if (k.length > 0 && name.indexOf(k) >= 0) {
        return true;
      }
    }
    return false;
  }

  /** 用户自定义源过滤关键字，空格分隔，返回去重后的关键字数组 */
  getSourceFilterKeywords(): string[] {
    const raw: string = PreferencesUtil.getSync(PREF_KEY_SOURCE_FILTER_KEYWORDS, '');
    if (raw.length === 0) return [];
    const parts: string[] = raw.split(/\s+/);
    const out: string[] = [];
    for (const p of parts) {
      const t: string = p.trim();
      if (t.length > 0 && out.indexOf(t) < 0) out.push(t);
    }
    return out;
  }

  getSourceFilterKeywordsRaw(): string {
    return PreferencesUtil.getSync(PREF_KEY_SOURCE_FILTER_KEYWORDS, '');
  }

  async setSourceFilterKeywords(text: string): Promise<void> {
    await PreferencesUtil.put(PREF_KEY_SOURCE_FILTER_KEYWORDS, text);
  }

  /** 是否开启“过滤非视频源”开*/
  isFilterNonVideo(): boolean {
    return PreferencesUtil.getBoolSync(PREF_KEY_FILTER_NONVIDEO, false);
  }

  /** 设置“过滤非视频源”开*/
  async setFilterNonVideo(on: boolean): Promise<void> {
    await PreferencesUtil.putBool(PREF_KEY_FILTER_NONVIDEO, on);
  }

  /** 是否开启“分类解析时隐藏小说/图片/听书等非视频分类”（默认开启） */
  isFilterNonVideoCategories(): boolean {
    return PreferencesUtil.getBoolSync(PREF_KEY_FILTER_NONVIDEO_CATEGORIES, true);
  }
  async setFilterNonVideoCategories(on: boolean): Promise<void> {
    await PreferencesUtil.putBool(PREF_KEY_FILTER_NONVIDEO_CATEGORIES, on);
  }

  /** 隐藏无资源的源（依赖尝试探测后得到的 empty 集合） */
  isHideEmptySources(): boolean {
    return PreferencesUtil.getBoolSync(PREF_KEY_HIDE_EMPTY_SOURCES, true);
  }
  async setHideEmptySources(on: boolean): Promise<void> {
    await PreferencesUtil.putBool(PREF_KEY_HIDE_EMPTY_SOURCES, on);
  }

  private ensureEmptyKeysLoaded(): void {
    if (this.emptyKeysLoaded) return;
    const raw: string = PreferencesUtil.getSync(PREF_KEY_EMPTY_SOURCE_KEYS, '');
    this.emptySourceKeys = new Set<string>();
    if (raw.length > 0) {
      try {
        const arr: Object = JSON.parse(raw) as Object;
        if (Array.isArray(arr)) {
          const list: string[] = arr as string[];
          for (const it of list) { if (typeof it === 'string' && it.length > 0) this.emptySourceKeys.add(it); }
        }
      } catch (_e) {}
    }
    this.emptyKeysLoaded = true;
  }

  isEmptySource(key: string): boolean {
    this.ensureEmptyKeysLoaded();
    return this.emptySourceKeys.has(key);
  }

  getEmptySourceKeys(): string[] {
    // 兼容旧 UI：隐藏数 = 当前源里不在白名单的源（白名单为空表示还没检测，全部可见）
    this.ensureWhitelistLoaded();
    if (this.sourceWhitelist.size === 0) return [];
    const out: string[] = [];
    for (const k of this.sourceKeyList) {
      if (!this.sourceWhitelist.has(k)) out.push(k);
    }
    return out;
  }

  async setEmptySourceKeys(keys: string[]): Promise<void> {
    this.emptySourceKeys = new Set<string>();
    for (const k of keys) { if (k && k.length > 0) this.emptySourceKeys.add(k); }
    this.emptyKeysLoaded = true;
    await PreferencesUtil.put(PREF_KEY_EMPTY_SOURCE_KEYS, JSON.stringify(keys));
  }

  async clearEmptySourceKeys(): Promise<void> {
    await this.setEmptySourceKeys([]);
  }

  private ensureWhitelistLoaded(): void {
    if (this.whitelistLoaded) return;
    const raw: string = PreferencesUtil.getSync(PREF_KEY_SOURCE_WHITELIST, '');
    this.sourceWhitelist = new Set<string>();
    if (raw.length > 0) {
      try {
        const arr: Object = JSON.parse(raw) as Object;
        if (Array.isArray(arr)) {
          for (const it of (arr as string[])) {
            if (typeof it === 'string' && it.length > 0) this.sourceWhitelist.add(it);
          }
        }
      } catch (_e) {}
    }
    this.whitelistLoaded = true;
  }

  /** 检测成功的源：立即落盘，避免检测中断/失败导致白名单丢失 */
  async addSourceWhitelist(key: string): Promise<void> {
    if (key.length === 0) return;
    this.ensureWhitelistLoaded();
    if (this.sourceWhitelist.has(key)) return;
    this.sourceWhitelist.add(key);
    await PreferencesUtil.put(PREF_KEY_SOURCE_WHITELIST, JSON.stringify(Array.from(this.sourceWhitelist)));
  }

  isSourceWhitelisted(key: string): boolean {
    this.ensureWhitelistLoaded();
    return this.sourceWhitelist.has(key);
  }

  getSourceWhitelist(): string[] {
    this.ensureWhitelistLoaded();
    return Array.from(this.sourceWhitelist);
  }

  /** 首页可选的源 = 白名单；白名单为空（还没检测过）时全部可选 */
  isSourceSelectable(key: string): boolean {
    if (!this.isHideEmptySources()) return true;
    this.ensureWhitelistLoaded();
    if (this.sourceWhitelist.size === 0) return true;
    return this.sourceWhitelist.has(key);
  }

  async setSourceWhitelist(keys: string[]): Promise<void> {
    this.sourceWhitelist = new Set<string>();
    for (const k of keys) { if (k.length > 0) this.sourceWhitelist.add(k); }
    this.whitelistLoaded = true;
    await PreferencesUtil.put(PREF_KEY_SOURCE_WHITELIST, JSON.stringify(Array.from(this.sourceWhitelist)));
  }

  async clearSourceWhitelist(): Promise<void> {
    this.sourceWhitelist = new Set<string>();
    this.whitelistLoaded = true;
    await PreferencesUtil.put(PREF_KEY_SOURCE_WHITELIST, '[]');
  }

  /**
   * 实验性：用 dexvm 真执行某个 csp_*Guard 源（走解密后的完整 payload dex）。
   * 供诊断/手动验证用，默认分派仍走规则路线；shim 覆盖完整后再考虑自动接管。
   */
  async probeGuardDex(bean: SourceBean, workDir: string): Promise<GuardDexResult> {
    const cls: string = GuardDexEngine.spiderClassOf(bean);
    if (cls.length === 0) {
      return { ok: false, value: '', error: '无法从 key 推断 spider 类名' };
    }
    const opened: GuardDexResult = GuardDexEngine.open(bean, workDir, cls);
    if (!opened.ok) return opened;
    return this.callGuardDexOnce(cls);
  }

  private callGuardDexOnce(cls: string): GuardDexResult {
    return { ok: false, value: '', error: '需通过 GuardDexEngine 实例调用（见 probeGuardDex 完整实现）' };
  }

  /** 后台并发探测所有源是否有资源，标记空源。切换配置后自动调用。 */
  /**
   * 确保所有 csp_*Guard 源都有可用规则。
   *
   * csp_*Guard 的 jar 里只有 .dex 没有 .js，没有规则时会落到 CspSpider 解 jar 找 JS，
   * 必然返回空 → 被误判成空源。而规则生成（下载 jar + 解密 + 抽 DEX + 探测站点）
   * 需要几十秒，远超检测超时。所以在检测开始前先补齐规则。
   *
   * @returns 是否本次新生成过规则
   */
  async ensureGuardRules(filesDir: string): Promise<boolean> {
    // single-flight：冷启动/配置刷新/检测可能同时触发规则补齐，避免重复下载解密 jar
    if (guardRulesTask !== null) return await guardRulesTask;
    const task: Promise<boolean> = this.ensureGuardRulesInner(filesDir);
    guardRulesTask = task;
    try {
      return await task;
    } finally {
      guardRulesTask = null;
    }
  }

  private async ensureGuardRulesInner(filesDir: string): Promise<boolean> {
    // 清理上次累积的 jar/payload 中间产物，避免 filesDir 越写越大
    cleanupGuardWorkDir(filesDir + '/guard_auto');
    // 冷启动读回上次生成的规则
    loadPersistedRules(filesDir);

    // 外部规则文件（用户导入 / guard_rules 目录）优先级最高，最后加载以覆盖前两层。
    // 站点改版或换域名时，用户只改规则文件即可，不用重新打包。
    const ext: GuardRuleStoreResult = loadUserRules(filesDir);
    if (ext.count > 0) {
      hilog.info(0x0001, 'YSC', 'ensureGuardRules: 外部规则生效 %{public}d 条, 来源 %{public}s',
        ext.count, ext.source);
    } else if (ext.errors.length > 0) {
      hilog.warn(0x0001, 'YSC', 'ensureGuardRules: 外部规则未生效: %{public}s', ext.errors.join('; '));
    }

    // 必须遍历「全部源」，不能用 getSources()——后者会按「隐藏空源」把已判成
    // 空源的过滤掉。而 Guard 源恰恰因为没规则早就被判成空源了，用 getSources()
    // 会拿到空列表，missing 为空，函数 36ms 就返回 false，规则永远生成不出来。
    const all: SourceBean[] = [];
    for (const k of this.sourceKeyList) {
      const sb = this.sourceBeanList.get(k);
      if (sb !== undefined) all.push(sb);
    }
    const missing: SourceBean[] = [];
    for (const b of all) {
      if (!b.api.startsWith('csp_')) continue;
      if (b.jar.length === 0) continue;
      // csp_XBPQ 是明文规则源，不需要 jar 解析
      if (isXbpqApi(b.api)) continue;
      if (hasGuardRule(b)) continue;
      missing.push(b);
    }
    hilog.info(0x0001, 'YSC', 'ensureGuardRules: 全部源 %{public}d, 待补规则 %{public}d',
      all.length, missing.length);
    if (missing.length === 0) return false;

    hilog.info(0x0001, 'YSC', 'ensureGuardRules: 缺规则的 Guard 源 %{public}d 个', missing.length);
    // 这一步要下载 jar + 解压 + 解密 + 抽 DEX + 探测站点，几十秒级，
    // 必须给 UI 明确进度，否则用户会以为检测卡死了。
    AppStorage.setOrCreate('guardRulePreparing', true);
    AppStorage.setOrCreate('guardRulePrepareMsg', `正在解析 ${missing.length} 个 Guard 源…`);
    try {
      const r: AutoBatchResult = await regenerateAllGuardRules(missing, filesDir + '/guard_auto', filesDir);
      hilog.info(0x0001, 'YSC', 'ensureGuardRules: 生成 %{public}d 条, 失败 %{public}d 项',
        r.generated, r.failed.length);
      // 把生成过程日志暴露到 UI，用户可直接看到卡在哪一步（下载/解密/探测/注册）
      AppStorage.setOrCreate('guardRuleDetailLog',
        `生成 ${r.generated} 条 / 失败 ${r.failed.length} 项\n` +
        r.log.join('\n') +
        (r.failed.length > 0 ? '\n失败: ' + r.failed.slice(0, 6).join(' | ') : ''));
      if (r.generated > 0) this.clearAllSpiders();
      return r.generated > 0;
    } finally {
      AppStorage.setOrCreate('guardRulePreparing', false);
      AppStorage.setOrCreate('guardRulePrepareMsg', '');
    }
  }

  async probeEmptySources(perSourceTimeoutMs: number = 8000, concurrency: number = 4): Promise<void> {
    const alreadyProbing: boolean | undefined = AppStorage.get<boolean>('emptyProbing');
    if (alreadyProbing === true) return;
    const allKeys: string[] = this.sourceKeyList.slice();
    if (allKeys.length === 0) return;

    // 阶段 0：csp_*Guard 源在没有规则时必然返回空（jar 里只有 .dex，CspSpider 找不到 JS），
    // 必须先补齐规则再检测，否则一加源就被误判成空源。
    try {
      const ctx: common.UIAbilityContext | null = getInjectedContext();
      if (ctx !== null) {
        await this.ensureGuardRules(ctx.filesDir);
      }
    } catch (_e) {
      // 规则补齐失败不阻断检测，宁可按空源处理也不要卡死
    }

    const effectiveConcurrency: number = allKeys.length > 200 ? 2 : concurrency;
    const emptyKeys: string[] = [];
    const pendingRuleKeys: string[] = [];
    let idx: number = 0;
    // 并发 worker 共享计数：自增必须放在同步段里做完，再算 ok/fail，
    // 否则两个 worker 同时读-改-写会把 done 丢掉，进度卡在总数之前。
    let done: number = 0;
    let probeTimer: number = -1;
    const applyProbeProgress = (): void => {
      const cur: number = done;
      const emptyN: number = emptyKeys.length;
      const pendingN: number = pendingRuleKeys.length;
      const ok: number = cur - emptyN - pendingN;
      AppStorage.setOrCreate('emptyProbeDone', cur);
      AppStorage.setOrCreate('emptyProbeFound', emptyN);
      AppStorage.setOrCreate('emptyProbeOk', ok < 0 ? 0 : ok);
      AppStorage.setOrCreate('emptyProbePending', pendingN);
    };
    const finish = (): void => {
      done = done + 1;
      if (done >= allKeys.length) {
        if (probeTimer >= 0) { clearTimeout(probeTimer); probeTimer = -1; }
        applyProbeProgress();
        return;
      }
      if (probeTimer < 0) {
        probeTimer = setTimeout((): void => {
          probeTimer = -1;
          applyProbeProgress();
        }, 150);
      }
    };
    AppStorage.setOrCreate('emptyProbing', true);
    AppStorage.setOrCreate('emptyProbeTotal', allKeys.length);
    AppStorage.setOrCreate('emptyProbeDone', 0);
    AppStorage.setOrCreate('emptyProbeFound', 0);
    AppStorage.setOrCreate('emptyProbeOk', 0);
    AppStorage.setOrCreate('emptyProbePending', 0);
    AppStorage.setOrCreate('emptyProbeDialogText', '');
    const runOne = async (key: string): Promise<void> => {
      const bean = this.getSource(key);
      if (!bean) { emptyKeys.push(key); finish(); return; }
      const api: string = bean.api;
      const isJs: boolean = api.endsWith('.js') || api.includes('.js?');
      const isHttp: boolean = api.startsWith('http://') || api.startsWith('https://');
      // csp_ 源由 CspSpider 处理（jar 内 JS 或 dexvm 执行 Java 字节码），必须纳入探测
      const isCsp: boolean = (api.startsWith('csp_') && bean.jar.length > 0) || isXbpqApi(api);
      if (!isHttp && !isJs && !isCsp) { emptyKeys.push(key); finish(); return; }
      // Guard 源：jar 里是 .dex，没有规则时必然解析失败，失败不能判成空源
      const isGuard: boolean = api.startsWith('csp_') && bean.jar.length > 0 && !isXbpqApi(api);
      let hasContent: boolean = false;
      try {
        const spider = this.getSpider(key);
        const probePromise: Promise<boolean> = (async (): Promise<boolean> => {
          const content: string = await spider.homeContent(true);
          if (!content || content.length === 0) return false;
          // FishGuard 加固源未获准入的占位 JSON（__host_pending__）不算有内容
          if (isHostPendingContent(content)) return false;
          const t: string = content.trim();
          const looksJson: boolean = t.startsWith('{') || t.startsWith('[');
          if (looksJson) {
            return t.indexOf('"list"') > 0 || t.indexOf('"vod_id"') > 0 || t.indexOf('"class"') > 0 || t.indexOf('"vod_name"') > 0;
          }
          return t.indexOf('<video') > 0 || t.indexOf('<class') > 0 || t.indexOf('<list') > 0;
        })();
        // csp_*Guard 首次要走域名探测 + 真实站点抓取，比普通 HTTP 源慢得多；
        // 用固定 8s 会把它误判成空源。
        const effTimeout: number = isGuard ? (perSourceTimeoutMs * 5) : perSourceTimeoutMs;
        const timeoutPromise: Promise<boolean> = new Promise<boolean>((_resolve, reject) => {
          setTimeout((): void => { reject(new Error('probe-timeout')); }, effTimeout);
        });
        hasContent = await Promise.race([probePromise, timeoutPromise]);
      } catch (_e) {
        hasContent = false;
      }
      if (!hasContent) {
        // csp_*Guard 的失败绝大多数不是"源是空的"，而是规则还没生成好
        // （jar 里只有 .dex，没规则时 CspSpider 解不出 JS 必然返回空）。
        // 这类源不能判成空源，否则用户一加源就看到"失败"并被隐藏，
        // 而实际上规则生成后是能用的。
        const needsRule: boolean = isGuard && !hasGuardRule(bean);
        if (needsRule) {
          pendingRuleKeys.push(key);
        } else {
          emptyKeys.push(key);
        }
      }

      finish();
    };
    const worker = async (): Promise<void> => {
      while (idx < allKeys.length) {
        const my: number = idx;
        idx = idx + 1;
        if (my >= allKeys.length) break;
        await runOne(allKeys[my]);
        await new Promise<void>((resolve: () => void): void => { setTimeout((): void => { resolve(); }, 50); });
      }
    };
    const workers: Promise<void>[] = [];
    for (let i = 0; i < effectiveConcurrency; i++) workers.push(worker());
    try {
      await Promise.all(workers);
      await this.setEmptySourceKeys(emptyKeys);
      AppStorage.setOrCreate('guardPendingRuleCount', pendingRuleKeys.length);
      hilog.info(0x0001, 'YSC', 'probeEmptySources: total=%{public}d empty=%{public}d guardPending=%{public}d',
        allKeys.length, emptyKeys.length, pendingRuleKeys.length);
      if (pendingRuleKeys.length > 0) {
        hilog.info(0x0001, 'YSC', 'guard 源缺规则(未判空源): %{public}s', pendingRuleKeys.slice(0, 8).join(','));
      }
    } finally {
      AppStorage.setOrCreate('emptyProbing', false);
      AppStorage.setOrCreate('emptyProbeShowResult', true);
      const totalN: number = allKeys.length;
      const emptyN: number = emptyKeys.length;
      const pendingN: number = pendingRuleKeys.length;
      const okN: number = totalN - emptyN - pendingN;
      // 检测结果弹窗：成功/失败分开报，Guard 缺规则的单列，别混进"失败"里吓人
      let msg: string = `共检测 ${totalN} 个源\n成功 ${okN < 0 ? 0 : okN} 个 · 失败 ${emptyN} 个`;
      if (pendingN > 0) {
        msg += `\n另有 ${pendingN} 个 Guard 源待生成规则`;
      }
      AppStorage.setOrCreate('emptyProbeDialogText', msg);
      setTimeout((): void => { AppStorage.setOrCreate('emptyProbeShowResult', false); }, 4000);
    }
  }

  getSources(): SourceBean[] {
    const filterOn: boolean = this.isFilterNonVideo();
    const hideEmpty: boolean = this.isHideEmptySources();
    if (hideEmpty) this.ensureEmptyKeysLoaded();
    const list: SourceBean[] = [];
    for (const key of this.sourceKeyList) {
      const sb = this.sourceBeanList.get(key);
      if (!sb) continue;
      if (filterOn && this.isNonVideoSource(sb)) continue;
      if (hideEmpty && !this.isSourceSelectable(key)) continue;
      list.push(sb);
    }
    return list;
  }

  getSourceKeys(): string[] {
    return this.sourceKeyList.slice();
  }

  /** 本配置被跳过的源明细（不含空 api 分组占位） */
  getUnsupportedSources(): UnsupportedSource[] {
    return this.unsupportedSourceList.filter((u: UnsupportedSource): boolean => u.reason !== 'EMPTY_API');
  }

  /** 不支持源按原因计数，如「已跳过 N 个不支持源：PARK_UNSUPPORTED=85」 */
  getUnsupportedSourceSummary(): string {
    const counts: Map<string, number> = new Map();
    for (const u of this.unsupportedSourceList) {
      if (u.reason === 'EMPTY_API') continue;
      counts.set(u.reason, (counts.get(u.reason) ?? 0) + 1);
    }
    if (counts.size === 0) return '';
    let total: number = 0;
    const parts: string[] = [];
    counts.forEach((v: number, k: string): void => {
      total += v;
      parts.push(k + '=' + v);
    });
    return '已跳过 ' + total + ' 个不支持源（' + parts.join(', ') + '）';
  }

  getConfigSpiderJvm(): string {
    return this.spiderJvm;
  }

  getParkSources(): string {
    return this.parkSources;
  }

  getHgxSources(): string {
    return this.hgxSources;
  }

  getSource(key: string): SourceBean | null {
    return this.sourceBeanList.get(key) ?? null;
  }

  getHomeSource(): SourceBean | null {
    if (this.homeSourceKey.length === 0) return null;
    return this.sourceBeanList.get(this.homeSourceKey) ?? null;
  }

  getHomeSourceKey(): string {
    return this.homeSourceKey;
  }

  /**
   * 设置首页源。picked=true 表示用户手动选择（记住并阻止检测自动覆盖）；
   * picked=false 表示检测/初始化自动设置。
   */
  async setHomeSource(key: string, picked: boolean = true): Promise<void> {
    if (this.sourceBeanList.has(key)) {
      this.homeSourceKey = key;
      await PreferencesUtil.put(PREF_KEY_HOME_API, key);
      if (picked) {
        this.homeSourceUserPicked = true;
        await PreferencesUtil.putBool(PREF_KEY_HOME_API_USER_PICKED, true);
      }
    }
  }

  /** 用户是否手动选择过首页源 */
  isHomeSourceUserPicked(): boolean {
    return this.homeSourceUserPicked;
  }

  /**
   * 【方案1：按 key 串行化】在 spider native 调用 outer 持锁执行 op。
   * 与 resetConfigData 的 destroy 共用同一把 KeyedMutex('spider:'+key)，
   * 保证「取 handle → 调用 → 销毁」不会交错，杜绝 use-after-free。
   * 若正处配置切换（configSwitching），先等待切换完成再取锁，避免拿到旧 handle。
   */
  async withSpider<T>(key: string, op: () => Promise<T>): Promise<T> {
    while (this.configSwitching) {
      await new Promise<void>((resolve: () => void): void => {
        this.configSwitchWaiters.push(resolve);
      });
    }
    // 同步递增在途计数：紧随 configSwitching 检查且中间无 await，
    // 避免「取锁完成 → 计数递增」之间的微任务窗口让 drain 误判为空闲。
    this.inFlightSpiderOps++;
    let unlock: (() => void) | null = null;
    try {
      unlock = await KeyedMutex.acquire('spider:' + key);
      this.spiderBusyKeys.set(key, (this.spiderBusyKeys.get(key) ?? 0) + 1);
      try {
        return await op();
      } finally {
        const busy: number = (this.spiderBusyKeys.get(key) ?? 1) - 1;
        if (busy <= 0) this.spiderBusyKeys.delete(key);
        else this.spiderBusyKeys.set(key, busy);
      }
    } finally {
      this.inFlightSpiderOps--;
      if (unlock !== null) { unlock(); }
      this.notifySpiderDrainedIfIdle();
    }
  }

  /** 与同 key 的 withSpider 串行销毁：搜索/规则站点并发时不再误伤在途调用 */
  async clearSpiderSafely(key: string): Promise<void> {
    if (this.configSwitching) return;
    const unlock: () => void = await KeyedMutex.acquire('spider:' + key);
    try {
      this.clearSpider(key);
    } catch (_e) {}
    finally {
      unlock();
    }
  }

  /** 在途计数归零时放行所有 drain 等待者 */
  private notifySpiderDrainedIfIdle(): void {
    if (this.inFlightSpiderOps === 0 && this.spiderDrainWaiters.length > 0) {
      const waiters: Array<() => void> = this.spiderDrainWaiters.splice(0);
      for (const w of waiters) { w(); }
    }
  }

  /**
   * 【方案2：切换前 drain】等待全部在途 spider native 调用结束。
   * 已在途的调用自然跑完；新调用由 configSwitching 屏障挡住，drain 不会被无限续期。
   */
  async drainAllSpiderOps(): Promise<void> {
    if (this.inFlightSpiderOps === 0) return;
    await new Promise<void>((resolve: () => void): void => {
      this.spiderDrainWaiters.push(resolve);
    });
  }

  getSpider(key: string): Spider {
    this.spiderLastUsed.set(key, Date.now());
    this.pruneIdleSpiders();
    let sp = this.spiders.get(key);
    if (!sp) {
      const bean = this.getSource(key);
      if (!bean) throw new Error('source not found: ' + key);
      // type=4 (T4 后端: ??T4Spider
      const isT4Source: boolean = bean.type === 4
        && (bean.api.startsWith('http://') || bean.api.startsWith('https://'));
      if (isT4Source) {
        const t4sp = new T4Spider();
        t4sp.init(bean);
        this.spiders.set(key, t4sp);
        return t4sp;
      }
      // csp_XBPQ 规则源（无 JAR）：ext 是明文中文规则 JSON，用规则引擎解析
      if (isXbpqApi(bean.api)) {
        let xsp = this.spiders.get(key);
        if (!xsp) {
          xsp = new XbpqSpider();
          xsp.init(bean);
          this.spiders.set(key, xsp);
        }
        return xsp;
      }
      // 【参考 TVBox 原生模式】csp_<类名> → com.github.catvod.spider.<类名>，用内嵌 JVM 跑真正的 Java spider。
      // TVBox 没有"生成规则"机制：能 Class.forName 加载就跑，加壳 dex/没开源的类跳过。
      // 这里同样：类名符合 Java 命名就交给 JVM；跑不了的类 JVM 返回空，检测时判空源自动隐藏。
      if (bean.api.startsWith('csp_')) {
        const cls: string = bean.api.substring(4).split(';')[0];
        const javaName: boolean = cls.length > 0 && /^[A-Z][A-Za-z0-9_]*$/.test(cls);
        if (javaName) {
          let jvmSp = this.spiders.get(key);
          if (!jvmSp) {
            jvmSp = new JvmSpider();
            jvmSp.init(bean);
            this.spiders.set(key, jvmSp);
          }
          return jvmSp;
        }
      }
      // csp_*Guard 兜底：类名不是 Java 命名（含小写/特殊字符）且已有规则时，用规则引擎。
      // 排 JVM 之后——TVBox 模式下只兜底 JVM 接不了的遗留源，不再自动生成规则。
      if (bean.api.startsWith('csp_') && hasGuardRule(bean)) {
        let gsp = this.spiders.get(key);
        if (!gsp) {
          gsp = new GuardRuleSpider();
          gsp.init(bean);
          this.spiders.set(key, gsp);
        }
        return gsp;
      }
      // csp_ 源（type 3）：jar 只是 zip 容器，解出 JS 交给 QuickJsEngine 执行。
      // 真正的 Java 字节码 spider 无 JVM 可用，不支持。
      const isCspSource: boolean = bean.api.startsWith('csp_') && bean.jar.length > 0;
      if (isCspSource) {
        let csp = this.jsSpiders.get(key);
        if (!csp) {
          const ncsp = new CspSpider();
          ncsp.init(bean);
          this.jsSpiders.set(key, ncsp);
          return ncsp;
        }
        return csp;
      }
      // CatVod Node 源（本地 Node 服务生成的 /spider/... 地址）
      if (getCatVodNodeRuntime().isCatVodApi(bean.api)) {
        const catKey: string = 'catvod_' + key;
        let cat: Spider | undefined = this.spiders.get(catKey);
        if (!cat) {
          cat = new CatVodNodeSpider();
          cat.init(bean);
          this.spiders.set(catKey, cat);
        }
        return cat;
      }
      // Python(py) 源：内嵌 CPython 3.12 + PythonSpider 执行（含 py_* 依赖名 + ext 脚本）
      if (isPySource(bean.api, bean.ext)) {
        let pysp: Spider | undefined = this.spiders.get('py_' + key);
        if (!pysp) {
          pysp = new PythonSpider();
          pysp.init(bean);
          this.spiders.set('py_' + key, pysp);
        }
        return pysp;
      }
      // JS spider 判定：JS (.js)
      const isJsSource: boolean = bean.api.endsWith('.js')
        || bean.api.includes('.js?');
      if (isJsSource) {
        let jsp = this.jsSpiders.get(key);
        if (!jsp) {
          jsp = new JsSpider();
          jsp.init(bean);
          this.jsSpiders.set(key, jsp);
        }
        return jsp;
      }
      // type 2 = JSON 扩展（api 走 CMS，ext 为详情/播放地址前缀）
      if (bean.type === 2) {
        const t2 = new T2Spider();
        t2.init(bean);
        this.spiders.set(key, t2);
        return t2;
      }
      // 其余 type 3（无 jar 的 csp_ / 非 js 的 spider）走 CMS 兼容路径
      sp = new Spider();
      sp.init(bean);
      this.spiders.set(key, sp);
    }
    return sp;
  }

  /** 规则注册/变更后清全部 spider 缓存：否则注册前已 getSpider 的 csp_ 源
   *  缓存的是 CspSpider，不会自动升级成 GuardRuleSpider。 */
  clearAllSpiders(): void {
    this.spiders.forEach((sp: Spider): void => { try { sp.destroy(); } catch (_e) {} });
    this.jsSpiders.forEach((sp: Spider): void => { try { sp.destroy(); } catch (_e) {} });
    this.spiders.clear();
    this.jsSpiders.clear();
    this.spiderLastUsed.clear();
  }

  /** 淘汰长时间未使用及超上限的 spider（含 QuickJS/Drpy 上下文），避免内存只增不减 */
  private pruneIdleSpiders(): void {
    const now: number = Date.now();
    const keys: string[] = Array.from(this.spiderLastUsed.keys());
    for (const key of keys) {
      const at: number | undefined = this.spiderLastUsed.get(key);
      // 正在执行 native 调用的 spider 不允许淘汰，否则「有时有结果、有时没结果」
      if (at !== undefined && now - at > ApiConfig.SPIDER_IDLE_TTL_MS && !this.spiderBusyKeys.has(key)) {
        this.clearSpider(key);
      }
    }
    if (this.spiderLastUsed.size > ApiConfig.SPIDER_CACHE_MAX) {
      const sorted: Array<[string, number]> = Array.from(this.spiderLastUsed.entries())
        .sort((a: [string, number], b: [string, number]): number => a[1] - b[1]);
      for (const entry of sorted) {
        if (this.spiderLastUsed.size <= ApiConfig.SPIDER_CACHE_MAX) break;
        // 只淘汰 2 秒前使用的，避免正在执行的 worker 上下文被释放
        if (now - entry[1] > 2000 && !this.spiderBusyKeys.has(entry[0])) this.clearSpider(entry[0]);
      }
    }
  }

  clearSpider(key: string): void {
    this.spiderLastUsed.delete(key);
    const sp = this.spiders.get(key);
    if (sp) {
      sp.destroy();
      this.spiders.delete(key);
    }
    const jsp = this.jsSpiders.get(key);
    if (jsp) {
      jsp.destroy();
      this.jsSpiders.delete(key);
    }
  }

  isConfigLoaded(): boolean {
    return this.configLoaded;
  }

  getWallpaper(): string {
    return this.wallpaper;
  }
  getLiveUrl(): string {
    return this.liveUrl;
  }

  setLiveUrl(url: string): void {
    this.liveUrl = url;
  }

  getHomepageConfig(): string {
    return this.homepageConfig;
  }

  getSpiderUrl(): string {
    return this.spider;
  }

  getVipParseFlags(): string[] {
    return this.vipParseFlags;
  }

  getParseBeanList(): ParseBean[] {
    return this.parseBeanList;
  }

  getDefaultParse(): ParseBean | null {
    return this.defaultParse;
  }

  async setDefaultParseByName(name: string): Promise<void> {
    let matched: ParseBean | null = null;
    for (const pb of this.parseBeanList) {
      pb.isDefault = pb.name === name;
      if (pb.isDefault) matched = pb;
    }
    this.defaultParse = matched;
    await PreferencesUtil.put(PREF_KEY_DEFAULT_PARSE, name);
  }

  getSearchableSources(includeEmpty: boolean = false): SourceBean[] {
    const filterOn: boolean = this.isFilterNonVideo();
    // 搜索页传 includeEmpty=true：home 探测为空不代表该源搜不到（很多源 home 无数据但 search 可用），
    // 搜索源栏应显示全部可搜索源，不受空源过滤裁剪。
    const hideEmpty: boolean = !includeEmpty && this.isHideEmptySources();
    if (hideEmpty) this.ensureEmptyKeysLoaded();
    if (this.searchSourceBeanList.length === 0) {
      for (const key of this.sourceKeyList) {
        const sb = this.sourceBeanList.get(key);
        if (sb && isSearchable(sb)) this.searchSourceBeanList.push(sb);
      }
    }
    if (!filterOn && !hideEmpty) return this.searchSourceBeanList;
    const out: SourceBean[] = [];
    for (const sb of this.searchSourceBeanList) {
      if (filterOn && this.isNonVideoSource(sb)) continue;
      if (hideEmpty && !this.isSourceSelectable(sb.key)) continue;
      out.push(sb);
    }
    return out;
  }

  getMyHosts(): Map<string, string> {
    return this.myHosts;
  }

  getProxyRules(): ProxyRule[] {
    return this.proxyRules;
  }

  getSniffRules(): ParseRule[] {
    return this.sniffRules;
  }

  isAdHost(host: string): boolean {
    return this.adHosts.has(host);
  }

  getLastFailedConfigUrls(): string[] {
    return this.lastFailedConfigUrls;
  }

  async getSavedConfigUrl(): Promise<string> {
    return await PreferencesUtil.get(PREF_KEY_CONFIG_URL, '');
  }

  /** 更新检测单飞：启动与设置页手动触发并发时只发一轮联网请求 */
  private configUpdateChecking: boolean = false;

  /**
   * 在线源加载前联网检测是否有更新：
   * 逐个拉取已保存的在线配置地址（含多仓展开），合并后与本地 config_json 做稳定指纹比对。
   * 仅对纯 http(s) 地址生效；本地包 / 粘贴 JSON / 海阔独立线路直接跳过。
   */
  async checkConfigUpdate(): Promise<ConfigUpdateCheck> {
    const skipped: ConfigUpdateCheck = {
      hasUpdate: false, urls: [], remoteJson: '', digest: '', forcedKind: '', reason: 'skipped'
    };
    if (this.configUpdateChecking) return skipped;
    if (getActiveLineKind() === LINE_KIND_HIKER && isHikerRulesEnabledSync()) return skipped;
    const savedUrl: string = (await PreferencesUtil.get(PREF_KEY_CONFIG_URL, '')).trim();
    const localJson: string = await PreferencesUtil.get(PREF_KEY_CONFIG_JSON, '');
    if (savedUrl.length === 0 || localJson.length === 0) return skipped;

    const urls: string[] = [];
    for (const part of savedUrl.split('\n')) {
      const t: string = part.trim();
      if (t.length === 0) continue;
      if (!t.startsWith('http://') && !t.startsWith('https://')) return skipped;
      if (urls.indexOf(t) < 0) urls.push(t);
    }
    if (urls.length === 0) return skipped;

    this.configUpdateChecking = true;
    this.invalidateConfigTextCache();
    try {
      // 沿用用户已保存的显式类型（TVBox / 猫源），避免自动识别与当前线路不一致
      const savedLines = loadConfigLines();
      let forcedKind: string = '';
      for (const u of urls) {
        const matched = savedLines.find((l): boolean => l.url === u);
        const k: string = matched !== undefined ? matched.kind : detectConfigLineKind(u);
        if (k === LINE_KIND_TVBOX || k === LINE_KIND_CATVOD) {
          forcedKind = k;
          break;
        }
      }
      this.applyForcedKind(forcedKind);
      const objs: Record<string, Object>[] = [];
      for (const u of urls) {
        const fetched: Record<string, Object>[] = await this.fetchConfigObjects(u);
        if (fetched.length === 0) {
          hilog.warn(0x0001, 'YSC', 'checkConfigUpdate: fetch empty url=%{public}s', u.substring(0, 80));
          return { hasUpdate: false, urls: urls, remoteJson: '', digest: '', forcedKind: forcedKind, reason: 'failed' };
        }
        for (const o of fetched) objs.push(o);
      }
      const remoteJson: string = JSON.stringify(this.mergeConfigObjs(objs));
      const localDigest: string = await sha256Hex(stableConfigString(JSON.parse(localJson) as Object));
      const remoteDigest: string = await sha256Hex(stableConfigString(JSON.parse(remoteJson) as Object));
      const hasUpdate: boolean = localDigest !== remoteDigest;
      hilog.info(0x0001, 'YSC',
        'checkConfigUpdate: urls=%{public}d hasUpdate=%{public}d local=%{public}s remote=%{public}s',
        urls.length, hasUpdate ? 1 : 0, localDigest.substring(0, 10), remoteDigest.substring(0, 10));
      return {
        hasUpdate: hasUpdate,
        urls: urls,
        remoteJson: remoteJson,
        digest: remoteDigest,
        forcedKind: forcedKind,
        reason: hasUpdate ? 'updated' : 'no_change'
      };
    } catch (e) {
      hilog.warn(0x0001, 'YSC', 'checkConfigUpdate failed: %{public}s', formatError(e));
      return { hasUpdate: false, urls: urls, remoteJson: '', digest: '', forcedKind: '', reason: 'failed' };
    } finally {
      this.invalidateConfigTextCache();
      this.configUpdateChecking = false;
    }
  }
}

let jvmStopHookRegistered: boolean = false;

export function getApiConfig(): ApiConfig {
  const inst: ApiConfig = ApiConfig.getInstance();
  // 【P0-1】注册 JVM 销毁前的 drain 钩子：stopJvmForNode 会先等在途 spider 调用结束，
  // 避免 DestroyJavaVM 与正在执行的 JNI 帧竞态（SIGSEGV）。此处注册避免 JvmBoot 反向依赖本模块。
  if (!jvmStopHookRegistered) {
    jvmStopHookRegistered = true;
    setJvmStopDrainHook(async (): Promise<void> => {
      await inst.drainAllSpiderOps();
    });
  }
  return inst;
}
