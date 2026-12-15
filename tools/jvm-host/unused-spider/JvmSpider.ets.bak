/**
 * JvmSpider - 用内嵌 JVM 跑真正的 Java 字节码 catvod spider（lmw-classes.jar）。
 *
 * 与 CspSpider(解 JS/dex)、XbpqSpider(规则) 不同：这里调用的是 TVBox 原生 jar 里的
 * Java spider 类，能力对齐 TVBox。JVM 由 libjvm_napi.so 提供（jreStart + call）。
 *
 * 只接管 api 以 csp_ 开头、且类名能在 lmw-classes.jar 里找到的源；其余仍走原分发。
 */
import { common } from '@kit.AbilityKit';
import { PlayInfo } from '../model/Movie';
import { SourceBean } from '../model/SourceBean';
import { Spider } from './Spider';

/** 显式类型（与 JvmBridge.JvmApi 对齐；ArkTS 不支持 utility types） */
class JvmApiType {
  jreStart(jreHome: string, jreDataHome: string, classPath: string,
    bundleCodeDir: string, useInterpreter: number, filesDir: string): string { return ''; }
  call(spiderClass: string, method: string, ext: string, arg1: string, arg2: string): string { return ''; }
}
/** 延迟加载的 jvm NAPI 对象（动态 import 普通 .ets 模块，ArkTS 支持；.so 不能直接动态 import） */
let jvmApi: JvmApiType | null = null;
async function getJvm(): Promise<JvmApiType | null> {
  if (jvmApi !== null) return jvmApi;
  try {
    const bridge = await import('./JvmBridge');
    jvmApi = bridge.getJvmApi() as JvmApiType;
    return jvmApi;
  } catch (e) {
    console.error('[JvmSpider] load JvmBridge failed: ' + JSON.stringify(e));
    return null;
  }
}

/** JVM 是否已启动（进程内一次） */
let jvmStarted: boolean = false;
/** 启动 JVM 所需的上下文（EntryAbility 只保存，不自动启动） */
let jvmCtx: common.UIAbilityContext | null = null;
/** 并发启动锁：空源检测会并发调多个 csp_ 源，必须只启动一次 JVM，否则重复初始化 fatal 闪退 */
let bootstrapPromise: Promise<boolean> | null = null;

/** 只保存 context，不在应用启动阶段启动 JVM（启动期 JVM fatal 会 _exit 闪退） */
export function setJvmContext(ctx: common.UIAbilityContext): void {
  jvmCtx = ctx;
}

/** 懒启动 JVM（首次真正调用 csp_ 源时触发，此时环境完全就绪；并发安全） */
async function bootstrapJvm(): Promise<boolean> {
  if (jvmStarted) return true;
  if (bootstrapPromise !== null) return await bootstrapPromise;
  bootstrapPromise = (async (): Promise<boolean> => {
    const ctx = jvmCtx;
    if (ctx === null) return false;
    const jvm = await getJvm();
    if (jvm === null) return false;
    try {
      const resfile: string = ctx.resourceDir;
    const host: string = resfile + '/jvm-host';
    const jars: string = host + '/lib/lmw-classes.jar:' + host + '/lib/json.jar:' +
      host + '/lib/gson.jar:' + host + '/lib/okhttp.jar:' + host + '/lib/okio.jar:' +
      host + '/lib/kotlin-stdlib.jar';
    const classPath: string = host + ':' + jars;
    const r: string = jvm.jreStart(resfile + '/jre', resfile + '/jre', classPath,
      ctx.bundleCodeDir, 0, ctx.filesDir);
    jvmStarted = r.indexOf('"ok":true') >= 0;
    if (!jvmStarted) console.error('[JvmSpider] jreStart failed: ' + r);
    return jvmStarted;
    } catch (e) {
      console.error('[JvmSpider] bootstrap exception: ' + JSON.stringify(e));
      return false;
    }
  })();
  return await bootstrapPromise;
}

export class JvmSpider extends Spider {
  private spiderClass: string = '';

  init(bean: SourceBean): void {
    super.init(bean);
    // csp_<类名> → com.github.catvod.spider.<类名>（与 CspSpider.classDesc 同口径）
    const api: string = bean.api;
    let name: string = api.startsWith('csp_') ? api.substring(4) : api;
    // 去掉可能的 ;md5 后缀
    const semi: number = name.indexOf(';');
    if (semi > 0) name = name.substring(0, semi);
    this.spiderClass = 'com.github.catvod.spider.' + name;
  }

  /** 确保 JVM 已启动（懒启动：首次调用才触发，此时环境完全就绪） */
  private async ensureJvm(): Promise<boolean> {
    if (jvmStarted) return true;
    return await bootstrapJvm();
  }

  /** 调用 JVM spider 方法，返回 JSON 字符串；失败返回空对象 JSON */
  private async call(method: string, arg1: string = '', arg2: string = ''): Promise<string> {
    if (!await this.ensureJvm()) return '{"list":[],"class":[],"filters":{}}';
    try {
      const jvm = await getJvm();
      if (jvm === null) return '{"list":[],"class":[],"filters":{}}';
      const ext: string = this.sourceBean !== null ? this.sourceBean.ext : '';
      const r: string = jvm.call(this.spiderClass, method, ext, arg1, arg2);
      if (r.length === 0) return '{"list":[],"class":[],"filters":{}}';
      // SpiderRunner.call 出错时返回 {"ok":false,"error":...}
      if (r.indexOf('"ok":false') >= 0) {
        console.warn('[JvmSpider] ' + this.spiderClass + '.' + method + ': ' + r);
        return '{"list":[],"class":[],"filters":{}}';
      }
      return r;
    } catch (e) {
      console.error('[JvmSpider] call exception: ' + JSON.stringify(e));
      return '{"list":[],"class":[],"filters":{}}';
    }
  }

  async homeContent(filter: boolean): Promise<string> {
    return await this.call('home');
  }

  async homeVideoContent(): Promise<string> {
    return await this.call('homeVideo');
  }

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
