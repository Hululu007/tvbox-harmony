/**
 * JvmSpider - 用内嵌 JVM 跑真正的 Java 字节码 catvod spider（lmw-classes.jar）。
 *
 * 【关键设计】本类不启动 JVM！native 层 g_jvm 是全局单例，用户在诊断页点一次
 * "启动 JVM + 跑花卷"后，JVM 在进程内常驻，本类直接 jvm.call 即可。
 * 这样 App 启动零 JVM 操作（实测启动期 import/初始化 JVM 会闪退）。
 *
 * 只接管 api 以 csp_ 开头、且类名符合 Java 命名的源。
 */
import jvm from 'libjvm_napi.so';
import { PlayInfo } from '../model/Movie';
import { SourceBean } from '../model/SourceBean';
import { Spider } from './Spider';

export class JvmSpider extends Spider {
  private spiderClass: string = '';

  init(bean: SourceBean): void {
    super.init(bean);
    const api: string = bean.api;
    let name: string = api.startsWith('csp_') ? api.substring(4) : api;
    const semi: number = name.indexOf(';');
    if (semi > 0) name = name.substring(0, semi);
    this.spiderClass = 'com.github.catvod.spider.' + name;
  }

  /** 调用 JVM spider 方法，返回 JSON 字符串；JVM 未启动/失败返回空对象 JSON */
  private call(method: string, arg1: string = '', arg2: string = ''): string {
    try {
      const ext: string = this.sourceBean !== null ? this.sourceBean.ext : '';
      const r: string = jvm.call(this.spiderClass, method, ext, arg1, arg2);
      if (r.length === 0 || r.indexOf('"ok":false') >= 0 || r.indexOf('JVM not started') >= 0) {
        return '{"list":[],"class":[],"filters":{}}';
      }
      return r;
    } catch (e) {
      console.error('[JvmSpider] call exception: ' + JSON.stringify(e));
      return '{"list":[],"class":[],"filters":{}}';
    }
  }

  async homeContent(filter: boolean): Promise<string> { return this.call('home'); }
  async homeVideoContent(): Promise<string> { return this.call('homeVideo'); }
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
