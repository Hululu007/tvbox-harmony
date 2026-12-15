/**
 * JvmSpider - 用内嵌 JVM 跑真正的 Java 字节码 catvod spider。
 *
 * 【关键设计】本类不启动 JVM！native 层 g_jvm 是全局单例，由 JvmBoot 首帧后启动。
 *
 * 两条路径（对齐 TVBox 的「内置 jar + 站点自带 jar」）：
 *  1) 内置 classpath（lmw-classes.jar，609 个 spider 类）—— 先试 jvm.call
 *  2) 站点自带 jar（bean.jar）：类不在内置 jar 时，下载 → 解出 classes.dex →
 *     内嵌 dex2jar 转 class jar（jvm.convert）→ child-first URLClassLoader 加载（jvm.callJar）
 *
 * 只接管 api 以 csp_ 开头、且类名符合 Java 命名的源。
 */
import jvm from 'libjvm_napi.so';
import { fileIo } from '@kit.CoreFileKit';
import zlib from '@ohos.zlib';
import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { PlayInfo } from '../model/Movie';
import { SourceBean } from '../model/SourceBean';
import { Spider } from './Spider';
import { formatError, isPublicHttpUrl } from '../utils/HttpUtil';

/** FNV-1a 哈希，把 jar URL 映射成缓存文件名 */
function shortHash(s: string): string {
  let h: number = 0x811c9dc5;
  for (let i = 0; i < s.length; i++) {
    h = h ^ s.charCodeAt(i);
    h = (h * 0x01000193) >>> 0;
  }
  return h.toString(16) + '_' + s.length.toString(16);
}

/**
 * 全模块共享：同一 jar URL 的「下载→解压→dex2jar 转换」任务去重。
 * 12 并发扫描时大量 csp_ 源共享同一个顶层 spider jar，不去重会重复转换 12 次（内存爆）。
 */
const jarTasks: Map<string, Promise<string>> = new Map();

export class JvmSpider extends Spider {
  private spiderClass: string = '';
  /** 站点自带 jar 转换后的 class jar 路径（空 = 未准备/失败） */
  private jarPath: string = '';
  private jarTried: boolean = false;
  private jarAttempts: number = 0;

  init(bean: SourceBean): void {
    super.init(bean);
    const api: string = bean.api;
    let name: string = api.startsWith('csp_') ? api.substring(4) : api;
    const semi: number = name.indexOf(';');
    if (semi > 0) name = name.substring(0, semi);
    this.spiderClass = 'com.github.catvod.spider.' + name;
  }

  /** 返回 true = 错误是「类/符号找不到」，值得尝试下载站点 jar 再试 */
  private needsJar(r: string): boolean {
    return r.indexOf('ClassNotFoundException') >= 0 || r.indexOf('NoClassDefFoundError') >= 0 ||
      r.indexOf('NoSuchMethodError') >= 0 || r.indexOf('NoSuchFieldError') >= 0 ||
      r.indexOf('IncompatibleClassChangeError') >= 0;
  }

  /** 下载站点 jar → 解 classes.dex → 内嵌 dex2jar 转 class jar（结果缓存到 filesDir） */
  private async ensureJar(): Promise<void> {
    if (this.jarTried) return;
    const bean: SourceBean | null = this.sourceBean;
    if (bean === null || bean.jar.length === 0) { this.jarTried = true; return; }
    if (this.jarAttempts >= 2) { this.jarTried = true; return; }
    this.jarAttempts++;
    try {
      let filesDir: string = '';
      try {
        filesDir = (getContext() as common.UIAbilityContext).filesDir;
      } catch (_e) {
        return;
      }
      const key: string = 'jvmjar_' + shortHash(bean.jar);
      const outJar: string = filesDir + '/' + key + '.jar';
      // 已转换过 → 直接用
      try {
        const st = fileIo.statSync(outJar);
        if (st && st.size > 0) {
          this.jarPath = outJar;
          this.jarTried = true;
          return;
        }
      } catch (_e) {}
      // 同 jar URL 的转换任务去重（并发扫描时共享同一个 Promise）
      let task: Promise<string> | undefined = jarTasks.get(key);
      if (task === undefined) {
        task = this.convertJar(key, bean.jar, filesDir, outJar);
        jarTasks.set(key, task);
      }
      const path: string = await task;
      if (path.length > 0) {
        this.jarPath = path;
        this.jarTried = true;
      }
    } catch (e) {
      console.error('[JvmSpider] ensureJar exception: ' + formatError(e as Object));
    }
  }

  /** 真正的转换流程：拿 jar → 解压 → dex2jar → outJar。返回 outJar 路径或 '' */
  private async convertJar(key: string, jarRaw: string, filesDir: string, outJar: string): Promise<string> {
    try {
      // 1) 拿到 jar 文件（http 下载 或 本地路径）
      const jarUrl: string = jarRaw.split(';')[0].trim();
      const zipPath: string = filesDir + '/' + key + '.zip';
      if (jarUrl.startsWith('http://') || jarUrl.startsWith('https://')) {
        if (!isPublicHttpUrl(jarUrl)) {
          console.error('[JvmSpider] jar 地址非法或内网: ' + jarUrl);
          return '';
        }
        if (!await this.downloadFile(jarUrl, zipPath)) return '';
      } else {
        // 本地 jar 路径：直接复制后解压
        try {
          fileIo.accessSync(jarUrl);
          fileIo.copyFileSync(jarUrl, zipPath);
        } catch (_e) {
          console.error('[JvmSpider] 本地 jar 不存在: ' + jarUrl);
          return '';
        }
      }
      // 2) 解压出 classes.dex
      const outDir: string = filesDir + '/' + key + '_x';
      fileIo.mkdirSync(outDir, true);
      await zlib.decompressFile(zipPath, outDir);
      const dexPath: string = outDir + '/classes.dex';
      fileIo.accessSync(dexPath);
      // 3) dex2jar 转换（内嵌 JRE + dex2jar jar）
      const r: string = jvm.convert(dexPath, outJar);
      if (r.indexOf('"ok":true') >= 0) {
        console.info('[JvmSpider] jar converted: ' + jarUrl + ' ' + r);
        return outJar;
      }
      console.error('[JvmSpider] convert failed: ' + r);
      return '';
    } catch (e) {
      console.error('[JvmSpider] convertJar exception: ' + formatError(e as Object));
      return '';
    }
  }

  private async downloadFile(url: string, dest: string): Promise<boolean> {
    let req: http.HttpRequest | null = null;
    try {
      req = http.createHttp();
      const resp: http.HttpResponse = await req.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 15000,
        readTimeout: 60000
      });
      if (resp.responseCode !== 200 || typeof resp.result === 'string') {
        console.error('[JvmSpider] 下载 jar 失败 code=' + resp.responseCode);
        return false;
      }
      let file: fileIo.File | null = null;
      try {
        file = fileIo.openSync(dest,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.READ_WRITE);
        fileIo.writeSync(file.fd, resp.result as ArrayBuffer);
      } finally {
        if (file) { try { fileIo.closeSync(file); } catch (_e) {} }
      }
      return true;
    } catch (e) {
      console.error('[JvmSpider] 下载 jar 异常: ' + formatError(e as Object));
      return false;
    } finally {
      if (req) { try { req.destroy(); } catch (_e) {} }
    }
  }

  /** 调用 JVM spider 方法：先走内置 classpath，类缺失时转站点 jar 再试 */
  private async call(method: string, arg1: string = '', arg2: string = ''): Promise<string> {
    try {
      const ext: string = this.sourceBean !== null ? this.sourceBean.ext : '';
      let r: string = '';
      if (this.jarPath.length > 0) {
        r = jvm.callJar(this.jarPath, this.spiderClass, method, ext, arg1, arg2);
      } else {
        r = jvm.call(this.spiderClass, method, ext, arg1, arg2);
        if (this.needsJar(r)) {
          await this.ensureJar();
          if (this.jarPath.length > 0) {
            r = jvm.callJar(this.jarPath, this.spiderClass, method, ext, arg1, arg2);
          }
        }
      }
      if (r.length === 0 || r.indexOf('"ok":false') >= 0 || r.indexOf('JVM not started') >= 0) {
        return '{"list":[],"class":[],"filters":{}}';
      }
      return r;
    } catch (e) {
      console.error('[JvmSpider] call exception: ' + JSON.stringify(e));
      return '{"list":[],"class":[],"filters":{}}';
    }
  }

  async homeContent(filter: boolean): Promise<string> { return await this.call('home'); }
  async homeVideoContent(): Promise<string> { return await this.call('homeVideo'); }
  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    return await this.call('category', tid, String(pg));
  }
  async detailContent(ids: string[]): Promise<string> {
    return await this.call('detail', ids.length > 0 ? ids[0] : '');
  }
  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    return await this.call('search', key, String(pg ?? 1));
  }
  async playerContent(flag: string, id: string): Promise<PlayInfo | null> {
    const r: string = await this.call('play', flag, id);
    if (r.length === 0 || r.indexOf('"ok":false') >= 0) return super.playerContent(flag, id);
    try {
      const parsed: Record<string, Object> = JSON.parse(r) as Record<string, Object>;
      const url: string = parsed['url'] !== undefined ? String(parsed['url']) : '';
      if (url.length === 0) return super.playerContent(flag, id);
      const headers: Map<string, string> = new Map();
      const h = parsed['header'];
      if (h !== undefined && h !== null) {
        const hr = h as Record<string, Object>;
        for (const k of Object.keys(hr)) headers.set(k, String(hr[k]));
      }
      const parse: number = parsed['parse'] !== undefined ? Number(parsed['parse']) : 0;
      const jx: number = parsed['jx'] !== undefined ? Number(parsed['jx']) : 0;
      return { url: url, header: headers, parse: parse, jx: jx };
    } catch (_e) {
      return super.playerContent(flag, id);
    }
  }
}
