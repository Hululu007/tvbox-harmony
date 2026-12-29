/**
 * PythonSpider —— TVBox py 类源（type:3, api:*.py）的 Spider 实现。
 *
 * 流程：
 *   1. 从 api URL 下载 .py 源脚本（复用 ArkTS HttpUtil，兼容相对路径已由 fixContentPath 展开）；
 *   2. 写入沙箱 <filesDir>/python/spiders/<key>.py；
 *   3. 通过 PythonRuntime 动态 import 并实例化 Spider()，调用 init(extend)，常驻于解释器；
 *   4. homeContent / homeVideoContent / categoryContent / detailContent /
 *      searchContent / playerContent 逐一映射到 Python Spider 同名方法，返回标准 TVBox JSON。
 *
 * 内置 base.spider.Spider 与 requests 及其纯 Python 依赖，典型 py 源无需额外适配。
 */
import { PlayInfo } from '../model/Movie';
import { SourceBean } from '../model/SourceBean';
import { VideoParseRulerManager, SniffResult, checkVideoFormat } from '../util/VideoParseRuler';
import { isVipUrl } from '../util/DefaultConfig';
import { decodePlaybackToken } from '../utils/PlaybackUrlResolver';
import { getApiConfig, isPyExtApi } from './ApiConfig';
import { Spider } from './Spider';
import { getPythonRuntime } from './PythonRuntime';
import { KeyedMutex } from '../utils/KeyedMutex';
import { httpGetWithMirrorRace } from '../utils/HttpUtil';
import { fileIo as fs } from '@kit.CoreFileKit';
import { buffer } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'PythonSpider';
/**
 * py 脚本下载独立超时：不受检测期短 requestTimeoutMs 限制。
 * GitHub 源的镜像回退是串行的「直连→镜像1→镜像2」，单次 20s 最多可覆盖 3 个候选；
 * 检测期的 10s 短超时会在镜像切换完成前就判失败，故脚本下载单独用较长超时。
 */
const PY_SCRIPT_DOWNLOAD_TIMEOUT_MS: number = 20000;

/** 校验下载内容是否是有效 Python 源码而非 HTML 错误页 */
function validatePyContent(code: string, url: string): string {
  if (code.length < 40) return '';
  const head: string = code.substring(0, 1024).toLowerCase();
  if (head.startsWith('<!doctype html') || head.startsWith('<html') || head.includes('<title>domain suspended')) {
    hilog.warn(DOMAIN, TAG, 'py 脚本疑似 HTML 错误页: %{public}s', url);
    return '';
  }
  if (!/^\s*(#|import\s|from\s|class\s|def\s)/m.test(code)) return '';
  return code;
}

function pyLit(v: Object): string {
  if (v === undefined || v === null) return '""';
  return JSON.stringify(v);
}

export class PythonSpider extends Spider {
  private loaded: boolean = false;
  private loadTask: Promise<boolean> | null = null;

  private safeKey(): string {
    return this.siteKey.replace(/[^A-Za-z0-9_-]/g, '_');
  }

  /**
   * py_* 依赖型源（如 api: py_cctv_full / py_qie / py_huya）的真实脚本 URL 在 ext，
   * api 只声明依赖类型；其余 py 源脚本 URL 即 api。
   */
  private scriptUrl(): string {
    if (this.sourceBean !== null && isPyExtApi(this.siteApi, this.sourceBean.ext)) {
      return this.sourceBean.ext.trim();
    }
    return this.siteApi;
  }

  /** py_* 依赖型源的 ext 已被脚本 URL 占用，不再作为 Spider.init 的扩展参数 */
  private initExt(): string {
    if (this.sourceBean !== null && isPyExtApi(this.siteApi, this.sourceBean.ext)) {
      return '';
    }
    return this.sourceBean !== null ? this.sourceBean.ext : '';
  }

  private scriptPath(): string {
    return getPythonRuntime().pythonHome() + '/spiders/' + this.safeKey() + '.py';
  }

  private moduleName(): string {
    return 'tvbox_py_' + this.safeKey();
  }

  /**
   * 源级串行锁：Python 侧 __py_instances[key] 是同一 spider 实例，
   * 同源的 home/category/detail/search/play 并发会竞争 self.session 与临时缓存；
   * 这里按 key 串行化，跨 key 仍走 native 3 路并发池，网络等待期可重叠。
   */
  private async withKeyLock<T>(op: () => Promise<T>): Promise<T> {
    const unlock: () => void = await KeyedMutex.acquire('py:' + this.safeKey());
    try {
      return await op();
    } finally {
      unlock();
    }
  }

  private async callPy(body: string, tag: string): Promise<string> {
    const res: string = await getPythonRuntime().exec(body, tag);
    if (res.startsWith('ERR:')) {
      hilog.warn(DOMAIN, TAG, '%{public}s / %{public}s: %{public}s',
        this.siteKey, tag, res.substring(0, 400));
      return '';
    }
    const trimmed: string = res.trim();
    if (trimmed.startsWith('"') && trimmed.endsWith('"')) {
      try { return String(JSON.parse(trimmed)); } catch (_e) { return res; }
    }
    return res;
  }

  /** 缓存标记文件：记录脚本对应的源 URL，URL 变化即失效重下 */
  private stampPath(): string {
    return this.scriptPath() + '.url';
  }

  /** 读本地缓存脚本；内容无效（空/HTML 错误页）返回 '' */
  private readCachedScript(): string {
    try {
      const p: string = this.scriptPath();
      if (!fs.accessSync(p)) return '';
      const st = fs.statSync(p);
      if (st.size < 40) return '';
      return validatePyContent(fs.readTextSync(p), this.scriptUrl());
    } catch (_e) {
      return '';
    }
  }

  /** 读缓存标记，返回下载时的源 URL */
  private readStamp(): string {
    try {
      const p: string = this.stampPath();
      if (!fs.accessSync(p)) return '';
      return fs.readTextSync(p).trim();
    } catch (_e) {
      return '';
    }
  }

  /** 写缓存标记（源 URL），下载成功后调用 */
  private writeStamp(): void {
    const p: string = this.stampPath();
    try {
      const f = fs.openSync(p, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
      fs.writeSync(f.fd, buffer.from(this.scriptUrl(), 'utf8').buffer);
      fs.closeSync(f);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '写 py 缓存标记失败 %{public}s: %{public}s', p, String(e));
    }
  }

  private async loadScript(): Promise<string> {
    const scriptUrl: string = this.scriptUrl();
    // 本地包内的 py 源：api 已被 LocalPackageManager 改写为沙箱绝对路径
    if (scriptUrl.startsWith('/data/storage/') || scriptUrl.startsWith('/data/app/')) {
      try {
        return fs.readTextSync(scriptUrl);
      } catch (e) {
        hilog.error(DOMAIN, TAG, '读取本地 py 源失败 %{public}s: %{public}s', scriptUrl, String(e));
        return '';
      }
    }

    // 先读沙箱缓存：冷启动时 spider 实例是新建的（loaded=false），但磁盘脚本仍在。
    // URL 未变 + 内容有效 → 直接复用，不再走网络（含镜像回退），大幅缩短冷启动与检测耗时。
    const cached: string = this.readCachedScript();
    const cacheMatched: boolean = cached.length > 0 && this.readStamp() === scriptUrl;
    if (cacheMatched) {
      hilog.info(DOMAIN, TAG, 'py 脚本命中本地缓存 %{public}s', this.siteKey);
      return cached;
    }

    // 缓存未命中/URL 变化：走镜像竞速 + 独立短超时下载（不继承检测期的 10s 短超时，
    // 也不打满 20s×3 或串行等两个慢镜像）。
    let raw: string = '';
    try {
      raw = await httpGetWithMirrorRace(scriptUrl, undefined, PY_SCRIPT_DOWNLOAD_TIMEOUT_MS);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '下载 py 源失败 %{public}s: %{public}s', scriptUrl, String(e));
    }
    const code: string = validatePyContent(raw, scriptUrl);
    if (code.length > 0) {
      const path: string = this.writeScript(code);
      if (path.length > 0) {
        this.writeStamp();
        hilog.info(DOMAIN, TAG, 'py 脚本已缓存 %{public}s (%{public}d bytes)', this.siteKey, code.length);
        return code;
      }
    }

    // stale-while-error：仅当本地缓存对应同一 URL（cacheMatched）时，下载失败才回退旧脚本，
    // 避免网络抖动/镜像全挂时把本来可用的源误判为空源。
    // URL 已变化说明是不同脚本，下载失败时不能拿旧脚本冒充新源（会返回错误数据），
    // 下次新地址恢复可达后会重新下载并覆盖。
    if (cacheMatched && cached.length > 0) {
      hilog.warn(DOMAIN, TAG, 'py 脚本下载失败，回退本地缓存 %{public}s', this.siteKey);
      return cached;
    }
    return '';
  }

  private writeScript(code: string): string {
    const path: string = this.scriptPath();
    try {
      const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
      fs.writeSync(f.fd, code);
      fs.closeSync(f);
      return path;
    } catch (e) {
      hilog.error(DOMAIN, TAG, '写入 py 源失败 %{public}s: %{public}s', path, String(e));
      return '';
    }
  }

  private async ensureLoaded(): Promise<boolean> {
    if (this.loaded) return true;
    if (this.loadTask !== null) return await this.loadTask;
    this.loadTask = this.doLoad();
    const ok: boolean = await this.loadTask;
    this.loadTask = null;
    this.loaded = ok;
    return ok;
  }

  private async doLoad(): Promise<boolean> {
    const raw: string = await this.loadScript();
    const code: string = validatePyContent(raw, this.scriptUrl());
    if (code.length === 0) return false;
    const path: string = this.writeScript(code);
    if (path.length === 0) return false;

    const key: string = this.safeKey();
    const modName: string = this.moduleName();
    const ext: string = this.initExt();
    const body: string =
      'import importlib.util, sys, json\n' +
      '__mname = ' + pyLit(modName) + '\n' +
      '__mpath = ' + pyLit(path) + '\n' +
      '__mod = __py_spiders.get(' + pyLit(key) + ')\n' +
      'if __mod is None:\n' +
      '    __spec = importlib.util.spec_from_file_location(__mname, __mpath)\n' +
      '    if __spec is None or __spec.loader is None:\n' +
      '        raise RuntimeError("spec_from_file_location failed")\n' +
      '    __mod = importlib.util.module_from_spec(__spec)\n' +
      '    sys.modules[__mname] = __mod\n' +
      '    __spec.loader.exec_module(__mod)\n' +
      '    __py_spiders[' + pyLit(key) + '] = __mod\n' +
      'if not hasattr(__mod, "Spider"):\n' +
      '    raise RuntimeError("py source has no Spider class")\n' +
      '__sp = __mod.Spider()\n' +
      '__sp.init(' + pyLit(ext) + ')\n' +
      '__py_instances[' + pyLit(key) + '] = __sp\n' +
      'RESULT = "ok"';
    const out: string = await this.callPy(body, 'py_init');
    if (out === 'ok') {
      hilog.info(DOMAIN, TAG, 'loaded py spider %{public}s (%{public}d bytes)', this.siteKey, code.length);
      return true;
    }
    return false;
  }

  private callMethod(method: string, argsCode: string, tag: string): Promise<string> {
    const body: string =
      '__sp = __py_instances.get(' + pyLit(this.safeKey()) + ')\n' +
      'if __sp is None:\n' +
      '    raise RuntimeError("python spider not loaded: ' + this.safeKey() + '")\n' +
      'if not hasattr(__sp, ' + pyLit(method) + '):\n' +
      '    raise RuntimeError("python spider missing method: ' + method + '")\n' +
      '__res = __sp.' + method + '(' + argsCode + ')\n' +
      'RESULT = __res if isinstance(__res, str) else json.dumps(__res, ensure_ascii=False)';
    return this.callPy(body, tag);
  }

  async homeContent(filter: boolean): Promise<string> {
    return await this.withKeyLock(async (): Promise<string> => {
      if (!await this.ensureLoaded()) return '';
      return await this.callMethod('homeContent', filter ? 'True' : 'False', 'home');
    });
  }

  async homeVideoContent(): Promise<string> {
    return await this.withKeyLock(async (): Promise<string> => {
      if (!await this.ensureLoaded()) return '';
      return await this.callMethod('homeVideoContent', '', 'homeVod');
    });
  }

  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    return await this.withKeyLock(async (): Promise<string> => {
      if (!await this.ensureLoaded()) return '';
      const extObj: Record<string, string> = {};
      extend.forEach((v: string, k: string): void => { extObj[k] = v; });
      return await this.callMethod('categoryContent',
        pyLit(tid) + ', ' + String(pg) + ', True, ' + pyLit(extObj), 'category');
    });
  }

  async detailContent(ids: string[]): Promise<string> {
    return await this.withKeyLock(async (): Promise<string> => {
      if (!await this.ensureLoaded()) return '';
      return await this.callMethod('detailContent', '[' + pyLit(ids.length > 0 ? ids[0] : '') + ']', 'detail');
    });
  }

  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    return await this.withKeyLock(async (): Promise<string> => {
      if (!await this.ensureLoaded()) return '';
      return await this.callMethod('searchContent',
        pyLit(key) + ', ' + (quick ? 'True' : 'False') + ', ' + pyLit(String(pg ?? 1)), 'search');
    });
  }

  /** 兼容 py 源 playerContent 返回的 url / header 多种形态 */
  private pickPlayUrl(raw: Object | undefined, fallback: string): string {
    if (raw === undefined || raw === null) return fallback;
    if (typeof raw === 'string') {
      const s: string = (raw as string).trim();
      if (s.length === 0) return fallback;
      return s.split('#')[0].trim() || fallback;
    }
    if (Array.isArray(raw)) {
      for (const item of raw as Object[]) {
        if (typeof item === 'string' && /^(https?:|proxy:|fd:|\/\/)/i.test((item as string).trim())) {
          return (item as string).trim();
        }
        if (item !== null && typeof item === 'object') {
          const obj: Record<string, Object> = item as Record<string, Object>;
          const u: Object | undefined = obj['url'] ?? obj['playUrl'];
          if (u !== undefined && u !== null) return String(u).trim();
        }
      }
      return fallback;
    }
    if (typeof raw === 'object') {
      const obj: Record<string, Object> = raw as Record<string, Object>;
      const u: Object | undefined = obj['url'] ?? obj['playUrl'];
      if (u !== undefined && u !== null) return String(u).trim();
    }
    return String(raw);
  }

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
    const cfg = getApiConfig();
    const vipFlags: string[] = cfg.getVipParseFlags();
    // 仅 Python spider 调用需要源级串行；后续 sniff 是纯网络探测，可并发
    const raw: string = await this.withKeyLock(async (): Promise<string> => {
      if (!await this.ensureLoaded()) return '';
      return await this.callMethod('playerContent',
        pyLit(flag) + ', ' + pyLit(id) + ', ' + pyLit(vipFlags), 'play');
    });
    if (raw.length > 0) {
      try {
        const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
        const playUrl: string = this.pickPlayUrl(parsed['url'], id);
        const parse: number = parsed['parse'] !== undefined ? Number(parsed['parse']) : 0;
        const jx: number = parsed['jx'] !== undefined ? Number(parsed['jx']) : 0;
        const headers: Map<string, string> = this.pickHeaders(parsed['header']);
        const isLocalStream: boolean = /^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?\//i.test(playUrl);
        const needSniff: boolean = jx === 1 || parse === 1
          || (playUrl.length > 0 && !checkVideoFormat(playUrl) && !isLocalStream
            && !playUrl.startsWith('proxy://') && !playUrl.startsWith('fd://')
            && decodePlaybackToken(playUrl) === null);
        if (needSniff) {
          const defaultParse = cfg.getDefaultParse();
          const isAuto: boolean = !!defaultParse && defaultParse.type === -1;
          const parseUrl: string = defaultParse ? defaultParse.url : '';
          const autoUrls: string[] = [];
          if (isAuto) {
            for (const pb of cfg.getParseBeanList()) {
              if (pb.type !== -1 && pb.url.length > 0) autoUrls.push(pb.url);
            }
          }
          if (parseUrl.length > 0 || isAuto) {
            const sn: SniffResult = isAuto
              ? await VideoParseRulerManager.resolveVideoUrlAuto(playUrl, autoUrls, headers)
              : await VideoParseRulerManager.resolveVideoUrl(playUrl, parseUrl, headers);
            if (sn.url.length > 0 && sn.isVideo) {
              return { url: sn.url, header: sn.headers.size > 0 ? sn.headers : headers, parse: 0, jx: 0 };
            }
          }
        }
        return { url: playUrl, header: headers, parse: parse, jx: jx };
      } catch (_e) {
        hilog.warn(DOMAIN, TAG, 'playerContent JSON 解析失败 %{public}s', raw.substring(0, 200));
      }
    }
    const headers: Map<string, string> = new Map<string, string>();
    let playUrl: string = id;
    let parse: number = 0;
    let jx: number = 0;
    if ((!checkVideoFormat(id) || isVipUrl(id)) && decodePlaybackToken(id) === null) {
      const defaultParse = cfg.getDefaultParse();
      const isAuto: boolean = !!defaultParse && defaultParse.type === -1;
      const parseUrl: string = defaultParse ? defaultParse.url : '';
      const autoUrls: string[] = [];
      if (isAuto) {
        for (const pb of cfg.getParseBeanList()) {
          if (pb.type !== -1 && pb.url.length > 0) autoUrls.push(pb.url);
        }
      }
      if (parseUrl.length > 0 || isAuto) { jx = 1; }
      try {
        const sn: SniffResult = isAuto
          ? await VideoParseRulerManager.resolveVideoUrlAuto(id, autoUrls, headers)
          : await VideoParseRulerManager.resolveVideoUrl(id, parseUrl, headers);
        if (sn.url.length > 0) playUrl = sn.url;
        if (sn.headers.size > 0) sn.headers.forEach((v: string, k: string): void => { headers.set(k, v); });
        if (!sn.isVideo && (parseUrl.length > 0 || isAuto)) parse = 1;
      } catch (_e) {}
    }
    return { url: playUrl, header: headers, parse: parse, jx: jx };
  }

  isVideoFormat(url: string): boolean {
    return checkVideoFormat(url);
  }

  manualVideoCheck(): boolean {
    return false;
  }

  destroy(): void {
    // 解释器常驻：仅清除当前源的实例引用，不终止 CPython。
    // 与同源方法共用一把锁，避免正在调用时把实例 pop 掉。
    const key: string = this.safeKey();
    void this.withKeyLock(async (): Promise<void> => {
      await getPythonRuntime().exec(
        '__py_spiders.pop(' + pyLit(key) + ', None)\n' +
        '__py_instances.pop(' + pyLit(key) + ', None)\n' +
        'RESULT = "ok"', 'py_destroy');
    }).catch((_e: Object): void => {});
    this.loaded = false;
    super.destroy();
  }
}
