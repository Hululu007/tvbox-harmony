/**
 * CspSpider - type 3 的 csp_ 源（jar 容器内放 JS spider）
 *
 * TVBox 配置里 api = "csp_类名"、jar = jar 包地址（http(s) 或本地路径）。
 * jar 在这里只当 zip 容器用：解出里面的 .js 源码后交给 native QuickJS 执行。
 * 不需要 JVM —— 因此 csp_ 类源可以支持；真正的 Java 字节码 spider 无法支持。
 *
 * 解压产物落在应用沙箱 filesDir（持久化，不被系统清理），按源 key 隔离；同名 jar 不重复下载。
 */
import { fileIo } from '@kit.CoreFileKit';
import zlib from '@ohos.zlib';
import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { JsSpider } from './JsSpider';
import { DexVmEngine, DexVmCallResult } from './DexVmEngine';
import { SourceBean } from '../model/SourceBean';
import { formatError, isPublicHttpUrl } from '../utils/HttpUtil';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { recordFail } from './ParseDiagnostic';


/** 简单稳定哈希（FNV-1a），用于把 jar URL 映射成缓存文件名 */
function shortHash(s: string): string {
  let h: number = 0x811c9dc5;
  for (let i = 0; i < s.length; i++) {
    h = h ^ s.charCodeAt(i);
    h = (h * 0x01000193) >>> 0;
  }
  return h.toString(16) + '_' + s.length.toString(16);
}

export class CspSpider extends JsSpider {
  /** 只在成功后标记，网络失败允许重试；最多尝试 3 次避免反复下载 */
  private jarTried: boolean = false;
  private jarAttempts: number = 0;
  /** jar 内是 Java 字节码（classes.dex）而非 JS 时的 dexvm 引擎 */
  private dexEngine: DexVmEngine | null = null;
  private useDexVm: boolean = false;
  private dexLoaded: boolean = false;

  protected async ensureLoaded(): Promise<boolean> {
    if (!this.jarTried && this.preloadedCode.length === 0 && this.jarAttempts < 3) {
      this.jarAttempts++;
      const code: string = await this.extractJsFromJar();
      if (code.length > 0) {
        this.preloadedCode = code;
        this.jarTried = true;
      } else {
        // jar 里是 Java 字节码，不是 JS —— 回退到 dexvm 执行 classes.dex
        console.info('[CspSpider] jar 内无 JS，尝试 dexvm: ' + this.siteApi);
        if (await this.loadDexFromJar()) {
          this.useDexVm = true;
          this.jarTried = true;
        } else {
          console.warn('[CspSpider] 无法从 jar 解出 JS 或 DEX: ' + this.siteApi + ' / ' +
            (this.sourceBean !== null ? this.sourceBean.jar : ''));
        }
      }
    }
    if (this.useDexVm) return this.dexLoaded;
    return await super.ensureLoaded();
  }

  /** 下载 jar → 解压 → 读 classes.dex → dexvm 加载并 init */
  private async loadDexFromJar(): Promise<boolean> {
    const bean: SourceBean | null = this.sourceBean;
    if (bean === null || bean.jar.length === 0) return false;
    let cacheDir: string = '';
    try {
      cacheDir = (getContext() as common.UIAbilityContext).filesDir;
    } catch (e) {
      const err: string = formatError(e as Object);
      console.error('[CspSpider] dexvm 取 filesDir 失败: ' + err);
      recordFail(this.siteKey, 'dexvm', err, Date.now(), 0);
      return false;
    }
    const safeKey: string = this.safeName(this.siteKey);
    // 同一份 jar 被所有 csp_ 源共用（配置级 spider），按 URL 哈希命名才能复用；
    // 之前按源 key 命名，96 个源会把同一份 1MB jar 下载 96 次。
    const jarPath: string = cacheDir + '/cspjar_' + shortHash(bean.jar) + '.zip';
    const outDir: string = cacheDir + '/csp_' + safeKey;
    try {
      if (!await this.ensureJarFile(bean.jar, jarPath)) return false;
      fileIo.mkdirSync(outDir, true);
      await zlib.decompressFile(jarPath, outDir);
      const dexPath: string = outDir + '/classes.dex';
      fileIo.accessSync(dexPath);
      const dexFile = fileIo.openSync(dexPath, fileIo.OpenMode.READ_ONLY);
      const dexSize: number = fileIo.statSync(dexFile.fd).size;
      const dexBuf: ArrayBuffer = new ArrayBuffer(dexSize);
      fileIo.readSync(dexFile.fd, dexBuf);
      fileIo.closeSync(dexFile);
      const bytes: Uint8Array = new Uint8Array(dexBuf);
      this.dexEngine = new DexVmEngine();
      if (!await this.dexEngine.loadAsync(bytes)) {
        console.error('[CspSpider] dexvm loadDex 失败');
        recordFail(this.siteKey, 'dexvm', 'classes.dex 加载失败', Date.now(), 0);
        this.dexEngine.destroy();
        this.dexEngine = null;
        return false;
      }
      // CatVod spider init(Context, String) —— NAPI 只传基本类型，Context 用空串占位
      const ext: string = bean.ext.length > 0 ? bean.ext : '{}';
      const r: DexVmCallResult = await this.dexEngine.callAsync(this.classDesc(), 'init', [null, ext]);
      if (!r.ok) {
        const msg: string = r.error ?? 'unknown';
        console.error('[CspSpider] dexvm init 失败: ' + msg);
        recordFail(this.siteKey, 'dexvm', 'init: ' + msg, Date.now(), 0);
        this.dexEngine.destroy();
        this.dexEngine = null;
        return false;
      }
      this.dexLoaded = true;
      console.info('[CspSpider] dexvm 已加载: ' + this.siteApi + ' ' + this.classDesc());
      return true;
    } catch (e) {
      const ex: string = formatError(e as Object);
      console.error('[CspSpider] dexvm 加载异常: ' + ex);
      recordFail(this.siteKey, 'dexvm', ex, Date.now(), 0);
      this.dexEngine?.destroy();
      this.dexEngine = null;
      return false;
    }
  }

  private classDesc(): string {
    const api: string = this.siteApi.startsWith('csp_') ? this.siteApi.substring(4) : this.siteApi;
    return 'Lcom/github/catvod/spider/' + api + ';';
  }

  private async dexCall(method: string, args: Object[]): Promise<string> {
    if (this.dexEngine === null) return '';
    const r: DexVmCallResult = await this.dexEngine.callAsync(this.classDesc(), method, args);
    if (!r.ok) {
      recordFail(this.siteKey, method, r.error ?? 'dexvm call failed', Date.now(), 0);
      return '';
    }
    return r.value === undefined || r.value === null ? '' : String(r.value);
  }

  /**
   * 下载 jar → 解压到沙箱 → 读 .js → 返回 JS 源码。
   * 失败时返回空串，由 ensureLoaded 保持原行为（返回空列表，不崩溃）。
   */
  private async extractJsFromJar(): Promise<string> {
    const bean: SourceBean | null = this.sourceBean;
    if (bean === null || bean.jar.length === 0) {
      return '';
    }
    let cacheDir: string = '';
    try {
      cacheDir = (getContext() as common.UIAbilityContext).filesDir;
    } catch (e) {
      console.error('[CspSpider] 取 filesDir 失败: ' + formatError(e as Object));
      return '';
    }
    const safeKey: string = this.safeName(this.siteKey);
    // unzipFile 对后缀敏感，统一用 .zip
    // 同一份 jar 被所有 csp_ 源共用（配置级 spider），按 URL 哈希命名才能复用；
    // 之前按源 key 命名，96 个源会把同一份 1MB jar 下载 96 次。
    const jarPath: string = cacheDir + '/cspjar_' + shortHash(bean.jar) + '.zip';
    const outDir: string = cacheDir + '/csp_' + safeKey;

    try {
      if (!await this.ensureJarFile(bean.jar, jarPath)) {
        return '';
      }
      fileIo.mkdirSync(outDir, true);
      await zlib.decompressFile(jarPath, outDir);
      return await this.readSpiderJs(outDir, bean.api);
    } catch (e) {
      console.error('[CspSpider] 解包失败: ' + formatError(e as Object));
      return '';
    }
  }

  /** 下载远端 jar 到本地；本地路径直接使用 */
  private async ensureJarFile(jarUrlRaw: string, jarPath: string): Promise<boolean> {
    // bean.jar 是 `url;md5;hash` 三段格式，真正的下载地址只有第一段。
    // 直接把整串丢给服务器会 404（CDN 不认分号后缀），这是真机所有
    // csp_ 源报「下载 jar 失败 code=404」的原因。
    const jarUrl: string = jarUrlRaw.split(';')[0].trim();
    if (!jarUrl.startsWith('http://') && !jarUrl.startsWith('https://')) {
      try {
        fileIo.accessSync(jarUrl);
        return true;
      } catch (_e) {
        console.error('[CspSpider] 本地 jar 不存在: ' + jarUrl);
        return false;
      }
    }
    // 已缓存且大小正常（多源共用同一 jar）就直接用
    try {
      const st = fileIo.statSync(jarPath);
      if (st && st.size > 100000) return true;
    } catch (_e) {
      // 未缓存
    }
    // 远端 jar 地址由第三方配置提供，必须确认是公网 http(s)，
    // 否则配置作者可以让 App 去请求 127.0.0.1 / 内网路由器管理页
    if (!isPublicHttpUrl(jarUrl)) {
      console.error('[CspSpider] jar 地址非法或指向内网: ' + jarUrl);
      return false;
    }
    let req: http.HttpRequest | null = null;
    try {
      req = http.createHttp();
      const resp: http.HttpResponse = await req.request(jarUrl, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      if (resp.responseCode !== 200 || typeof resp.result === 'string') {
        console.error('[CspSpider] 下载 jar 失败 code=' + resp.responseCode);
        return false;
      }
      // open→write→close 必须成组：writeSync 抛错时 closeSync 走不到，fd 就漏了
      let file: fileIo.File | null = null;
      try {
        file = fileIo.openSync(jarPath,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.READ_WRITE);
        fileIo.writeSync(file.fd, resp.result as ArrayBuffer);
      } finally {
        if (file) {
          try { fileIo.closeSync(file); } catch (_eClose) {}
        }
      }
      return true;
    } catch (e) {
      console.error('[CspSpider] 下载 jar 异常: ' + formatError(e as Object));
      return false;
    } finally {
      // 原来只在两条成功支路 destroy，任何抛错（DNS/超时/写盘失败）都漏一个 http 客户端
      if (req) {
        try { req.destroy(); } catch (_eDestr) {}
      }
    }
  }

  /**
   * 递归找 .js：① 手动指定入口（PreferencesUtil csp_entry_<key>）
   * ② 文件名与 csp_ 类名完全相同 ③ 文件名含类名 ④ 含 spider ⑤ 第一个。
   * 匹配不到精确项时打印全部候选，便于从日志里定位入口该填什么。
   */
  private async readSpiderJs(outDir: string, api: string): Promise<string> {
    const names: string[] = fileIo.listFileSync(outDir, { recursion: true });
    const jsFiles: string[] = [];
    for (const n of names) {
      if (n.toLowerCase().endsWith('.js')) { jsFiles.push(n); }
    }
    if (jsFiles.length === 0) {
      return '';
    }

    const safeKey: string = this.safeName(this.siteKey);
    const manual: string = PreferencesUtil.getSync('csp_entry_' + safeKey, '');
    const wanted: string = api.startsWith('csp_') ? api.substring(4).toLowerCase() : '';
    let pick: string = '';

    if (manual.length > 0) {
      for (const f of jsFiles) {
        if (f.toLowerCase().indexOf(manual.toLowerCase()) >= 0) { pick = f; break; }
      }
    }
    if (pick.length === 0 && wanted.length > 0) {
      for (const f of jsFiles) {
        const base: string = f.substring(f.lastIndexOf('/') + 1).toLowerCase();
        const stem: string = base.endsWith('.js') ? base.substring(0, base.length - 3) : base;
        if (stem === wanted) { pick = f; break; }
      }
    }
    if (pick.length === 0 && wanted.length > 0) {
      for (const f of jsFiles) {
        if (f.toLowerCase().indexOf(wanted) >= 0) { pick = f; break; }
      }
    }
    if (pick.length === 0) {
      for (const f of jsFiles) {
        if (f.toLowerCase().indexOf('spider') >= 0) { pick = f; break; }
      }
    }
    if (pick.length === 0) { pick = jsFiles[0]; }

    if (pick === jsFiles[0] && manual.length === 0 && wanted.length > 0) {
      console.warn('[CspSpider] 入口 JS 未精确匹配，使用首个候选。wanted=' + wanted +
        ' 候选=' + JSON.stringify(jsFiles));
      recordFail(this.siteKey, 'csp_extract', '入口 JS 未精确匹配，使用首个候选', Date.now(), 0);
    }
    const fullPath: string = outDir + '/' + pick.replace(/^\/+/, '');
    return fileIo.readTextSync(fullPath);
  }

  /** 只保留安全字符，避免源 key 被拼进路径 */
  private safeName(key: string): string {
    let out: string = '';
    for (let i = 0; i < key.length; i++) {
      const c: string = key.charAt(i);
      if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
          (c >= '0' && c <= '9') || c === '_' || c === '-') {
        out += c;
      } else {
        out += '_';
      }
    }
    return out;
  }

  // ---- dexvm 模式：把 Spider 协议方法转发到 Java 字节码 ----
  async homeContent(filter: boolean): Promise<string> {
    if (this.useDexVm) {
      if (!this.dexLoaded) await this.ensureLoaded();
      return await this.dexCall('homeContent', [filter ? 'true' : 'false']);
    }
    return await super.homeContent(filter);
  }

  async homeVideoContent(): Promise<string> {
    if (this.useDexVm) return await this.dexCall('homeVideoContent', []);
    return await super.homeVideoContent();
  }

  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    if (this.useDexVm) {
      let extJson: string = '{}';
      if (extend.size > 0) {
        const obj: Record<string, string> = {};
        extend.forEach((v: string, k: string): void => { obj[k] = v; });
        extJson = JSON.stringify(obj);
      }
      return await this.dexCall('categoryContent', [tid, String(pg), extJson]);
    }
    return await super.categoryContent(tid, pg, extend);
  }

  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    if (this.useDexVm) {
      return await this.dexCall('searchContent', [key, quick ? 'true' : 'false', String(pg ?? 1)]);
    }
    return await super.searchContent(key, quick, pg);
  }

  async detailContent(ids: string[]): Promise<string> {
    if (this.useDexVm) {
      return await this.dexCall('detailContent', [ids.length > 0 ? ids[0] : '']);
    }
    return await super.detailContent(ids);
  }

  /**
   * 释放 dexvm 原生句柄。
   * dexEngine 持有 Rust 侧 VM 实例（DexVmEngine.loadDex 里创建），
   * 基类 Spider.destroy() 是空实现，不覆写这里的话每个 csp 源都会漏一个常驻 VM
   * —— 90+ 个 csp 源 = 90+ 个 VM，切配置也不回收。
   */
  destroy(): void {
    try {
      this.dexEngine?.destroy();
    } catch (_e) {
      // 释放失败不应阻断下一位源
    }
    this.dexEngine = null;
    super.destroy();
  }
}
