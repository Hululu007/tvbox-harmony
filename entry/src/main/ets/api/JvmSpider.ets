/**
 * JvmSpider - 用内嵌 JVM 跑真正的 Java 字节码 catvod spider（lmw-classes.jar）。
 *
 * 与 CspSpider(解 JS/dex)、XbpqSpider(规则) 不同：这里调用的是 TVBox 原生 jar 里的
 * Java spider 类，能力对齐 TVBox。JVM 由 libjvm_napi.so 提供（jreStart + call）。
 *
 * 只接管 api 以 csp_ 开头、且类名能在 lmw-classes.jar 里找到的源；其余仍走原分发。
 */
import jvm from 'libjvm_napi.so';
import { common } from '@kit.AbilityKit';
import { PlayInfo } from '../model/Movie';
import { SourceBean } from '../model/SourceBean';
import { Spider } from './Spider';

/** JVM 是否已启动（进程内一次） */
let jvmStarted: boolean = false;
/** 启动 JVM 所需的上下文参数（由 EntryAbility.onCreate 或 JvmTestPage 提供） */
let jvmCtx: common.UIAbilityContext | null = null;

/** 只保存 context（二分第3组）；JVM 不在启动期启动 */
export function setJvmContext(ctx: common.UIAbilityContext): void {
  jvmCtx = ctx;
}

/** 全局启动 JVM（幂等）。由 EntryAbility.onCreate 调用；也可由诊断页调用。 */
export function bootstrapJvm(ctx: common.UIAbilityContext): boolean {
  jvmCtx = ctx;
  if (jvmStarted) return true;
  try {
    const resfile: string = ctx.resourceDir;
    const host: string = resfile + '/jvm-host';
    const jars: string = host + '/lib/lmw-classes.jar:' + host + '/lib/json.jar:' +
      host + '/lib/gson.jar:' + host + '/lib/okhttp.jar:' + host + '/lib/okio.jar:' +
      host + '/lib/kotlin-stdlib.jar';
    const classPath: string = host + ':' + jars;
    // jreHome/jreDataHome 传 resfile/jre：native 用 /../ 拼 jvm-options.txt 路径；
    // 真正的 JRE 从 libs/<abi>/jre 由 native 自行定位（jadx 布局）。
    const r: string = jvm.jreStart(resfile + '/jre', resfile + '/jre', classPath,
      ctx.bundleCodeDir, 0, ctx.filesDir);
    jvmStarted = r.indexOf('"ok":true') >= 0;
    if (!jvmStarted) console.error('[JvmSpider] jreStart failed: ' + r);
    return jvmStarted;
  } catch (e) {
    console.error('[JvmSpider] bootstrap exception: ' + JSON.stringify(e));
    return false;
  }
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

  /** 确保 JVM 已启动（二分第3组：暂不启动，只测 setJvmContext 本身） */
  private ensureJvm(): boolean {
    return false;
  }

  /** 调用 JVM spider 方法，返回 JSON 字符串；失败返回空对象 JSON */
  private call(method: string, arg1: string = '', arg2: string = ''): string {
    if (!this.ensureJvm()) return '{"list":[],"class":[],"filters":{}}';
    try {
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
    return this.call('home');
  }

  async homeVideoContent(): Promise<string> {
    return this.call('homeVideo');
  }

  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    return this.call('category', tid, String(pg));
  }

  async detailContent(ids: string[]): Promise<string> {
    return this.call('detail', ids.length > 0 ? ids[0] : '');
  }

  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    return this.call('search', key, String(pg ?? 1));
  }

  async playerContent(flag: string, id: string): Promise<PlayInfo | null> {
    const r: string = this.call('play', flag, id);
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
