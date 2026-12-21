/**
 * CatVod Node 源适配器：把本地 Node 服务的 /spider/<key>/<type>/<action>
 * 映射成 Spider 接口（首页/分类/详情/搜索/播放），不影响现有 TVBox 源。
 */
import { PlayInfo } from '../model/Movie';
import { SourceBean } from '../model/SourceBean';
import { Spider } from './Spider';
import { httpPost, formatError } from '../utils/HttpUtil';
import { getCatVodNodeRuntime, resolveSavedCatVodMd5Url } from './CatVodNodeRuntime';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;

function asRecord(v: Object | null | undefined): Record<string, Object> {
  if (v !== null && v !== undefined && typeof v === 'object') {
    return v as Record<string, Object>;
  }
  return {};
}

function str(rec: Record<string, Object>, key: string): string {
  const v: Object | undefined = rec[key];
  return v === undefined || v === null ? '' : String(v);
}

export class CatVodNodeSpider extends Spider {
  private base: string = '';
  private md5Url: string = '';

  init(bean: SourceBean): void {
    super.init(bean);
    const api: string = bean.api;
    const marker: number = api.indexOf('/spider/');
    this.base = marker > 0 ? api.substring(0, marker) : '';
  }

  private actionUrl(action: string): string {
    return this.siteApi.replace(/\/$/, '') + '/' + action;
  }

  /** 是否指向本机内嵌 Node 服务 */
  private isLocalRuntime(): boolean {
    return this.base.indexOf('127.0.0.1') >= 0 || this.base.indexOf('localhost') >= 0;
  }

  /** 取数前确保 Node 运行时就绪（冷启动/后台进程被回收后自动拉起，single-flight） */
  private async ensureNodeReady(): Promise<boolean> {
    const rt = getCatVodNodeRuntime();
    if (rt.isStarted()) { return true; }
    let url: string = this.md5Url;
    if (url.length === 0) {
      try { url = await resolveSavedCatVodMd5Url(); } catch (_e) { url = ''; }
      this.md5Url = url;
    }
    if (url.length === 0) { return false; }
    try {
      await rt.ensure(url);
      return rt.isStarted();
    } catch (e) {
      hilog.warn(DOMAIN, 'CatVodSpider', 'ensure node failed: %{public}s', formatError(e));
      return false;
    }
  }

  private async postOnce(action: string, body: Record<string, Object>): Promise<string> {
    try {
      return await httpPost(this.actionUrl(action), JSON.stringify(body), undefined, 30000, 1);
    } catch (e) {
      hilog.warn(DOMAIN, 'CatVodSpider', 'post %{public}s failed: %{public}s', action, formatError(e));
      return '';
    }
  }

  private async post(action: string, body: Record<string, Object>): Promise<string> {
    const local: boolean = this.isLocalRuntime();
    if (local && !getCatVodNodeRuntime().isStarted()) {
      await this.ensureNodeReady();
    }
    const t0: number = Date.now();
    let out: string = await this.postOnce(action, body);
    if (out.length === 0 && local && Date.now() - t0 < 8000) {
      // Node 可能刚启动完成/连接短暂被拒：确保就绪后重试一次
      const ok: boolean = await this.ensureNodeReady();
      if (ok) { out = await this.postOnce(action, body); }
    }
    return out;
  }

  /** Node 运行时未就绪导致空响应：抛出明确错误，避免界面误显示为“暂无数据” */
  private runtimeDownError(out: string): void {
    if (out.length === 0 && this.isLocalRuntime() && !getCatVodNodeRuntime().isStarted()) {
      throw new Error('Node.js 运行环境未就绪，请稍候重试');
    }
  }

  async homeContent(filter: boolean): Promise<string> {
    const body: Record<string, Object> = { 'filter': filter };
    const out: string = await this.post('home', body);
    this.runtimeDownError(out);
    return out.length > 0 ? out : '{"class":[],"filters":{},"list":[]}';
  }

  async homeVideoContent(): Promise<string> {
    const out: string = await this.post('home', {});
    this.runtimeDownError(out);
    return out.length > 0 ? out : '{"list":[]}';
  }

  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    const filters: Record<string, Object> = {};
    extend.forEach((v: string, k: string): void => { filters[k] = v; });
    const body: Record<string, Object> = {
      'id': tid, 'tid': tid, 'page': pg, 'pg': pg, 'filters': filters, 'extend': filters
    };
    const out: string = await this.post('category', body);
    this.runtimeDownError(out);
    return out.length > 0 ? out : '{"list":[],"pagecount":0}';
  }

  async detailContent(ids: string[]): Promise<string> {
    const id: string = ids.length > 0 ? ids[0] : '';
    const body: Record<string, Object> = { 'id': id, 'ids': ids };
    const out: string = await this.post('detail', body);
    this.runtimeDownError(out);
    return out.length > 0 ? out : '{"list":[]}';
  }

  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    const body: Record<string, Object> = {
      'wd': key, 'key': key, 'page': pg ?? 1, 'pg': pg ?? 1, 'quick': quick
    };
    const out: string = await this.post('search', body);
    this.runtimeDownError(out);
    return out.length > 0 ? out : '{"list":[]}';
  }

  async playerContent(flag: string, id: string): Promise<PlayInfo | null> {
    const body: Record<string, Object> = { 'flag': flag, 'id': id };
    const out: string = await this.post('play', body);
    if (out.length === 0) { return null; }
    try {
      const rec: Record<string, Object> = asRecord(JSON.parse(out) as Object);
      const rawHeaders: Object | undefined = rec['header'] !== undefined ? rec['header'] : rec['headers'];
      const headerMap: Map<string, string> = new Map<string, string>();
      const hdr: Record<string, Object> = asRecord(rawHeaders);
      Object.keys(hdr).forEach((k: string): void => { headerMap.set(k, String(hdr[k])); });

      let playUrl: string = '';
      const rawUrl: Object | undefined = rec['url'];
      if (Array.isArray(rawUrl)) {
        const arr: Object[] = rawUrl as Object[];
        for (let i: number = 0; i < arr.length; i++) {
          const u: string = String(arr[i]);
          if (u.startsWith('http://') || u.startsWith('https://')) { playUrl = u; break; }
        }
      } else if (rawUrl !== undefined && rawUrl !== null) {
        const u: string = String(rawUrl);
        if (u.startsWith('http://') || u.startsWith('https://')) { playUrl = u; }
      }
      if (playUrl.length === 0) { return null; }
      return { url: playUrl, header: headerMap, parse: 0, jx: 0 };
    } catch (e) {
      hilog.warn(DOMAIN, 'CatVodSpider', 'parse play failed: %{public}s', formatError(e));
      return null;
    }
  }
}
