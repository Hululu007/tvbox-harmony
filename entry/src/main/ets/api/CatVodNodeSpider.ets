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
  /** 已探测出的首页视频端点：siteApi -> action（home/homeVideo/homeVod） */
  private homeVideoActions: Map<string, string> = new Map();
  /** 已确认无视频列表的端点，避免同一源反复 404 / 超时 */
  private failedHomeActions: Set<string> = new Set();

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
      // 本地 127.0.0.1 服务不存在网络抖动，无需重试；检测/搜索期短超时由 requestTimeoutMs 透传，
      // 避免全源检测被固定 30s × 2 卡住。未指定时按动作给默认值：播放解析要略高于
      // SourceViewModel 的 22s 竞速上限，其余动作 20s（仍远小于旧的 30s×2）。
      const fallback: number = action === 'play' ? 25000 : 20000;
      const timeout: number = this.requestTimeoutMs > 0 ? this.requestTimeoutMs : fallback;
      const retries: number = this.requestRetries > 0 ? this.requestRetries : 0;
      return await httpPost(this.actionUrl(action), JSON.stringify(body), undefined, timeout, retries);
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

  /** 统计猫源响应里 list 数组长度；-1 表示响应不是合法 JSON 对象 */
  private static listLength(text: string, key: string): number {
    try {
      const rec: Record<string, Object> = asRecord(JSON.parse(text) as Object);
      const arr: Object | undefined = rec[key];
      return Array.isArray(arr) ? (arr as Object[]).length : 0;
    } catch (_e) {
      return -1;
    }
  }

  async homeContent(filter: boolean): Promise<string> {
    const body: Record<string, Object> = { 'filter': filter };
    const out: string = await this.post('home', body);
    this.runtimeDownError(out);
    if (out.length > 0) { return out; }
    // 少数站点未注册 /home（如 appv7 系列/采集源），退到 /homeVideo 或 /homeVod 取首页列表
    this.failedHomeActions.add(this.siteApi + '|home');
    const fallback: string = await this.homeVideoContent();
    const listLen: number = CatVodNodeSpider.listLength(fallback, 'list');
    if (listLen > 0) {
      try {
        const rec: Record<string, Object> = asRecord(JSON.parse(fallback) as Object);
        const merged: Record<string, Object> = {};
        const emptyClasses: Object[] = [];
        const emptyFilters: Record<string, Object> = {};
        merged['class'] = emptyClasses;
        merged['filters'] = emptyFilters;
        merged['list'] = rec['list'];
        return JSON.stringify(merged);
      } catch (_e) {}
    }
    return '{"class":[],"filters":{},"list":[]}';
  }

  async homeVideoContent(): Promise<string> {
    const api: string = this.siteApi;
    const cached: string | undefined = this.homeVideoActions.get(api);
    const candidates: string[] = cached !== undefined ? [cached] : ['home', 'homeVideo', 'homeVod'];
    for (let i: number = 0; i < candidates.length; i++) {
      const action: string = candidates[i];
      const failKey: string = api + '|' + action;
      if (this.failedHomeActions.has(failKey)) { continue; }
      const out: string = await this.post(action, {});
      this.runtimeDownError(out);
      // 很多站点的 /home 只给 class/filters，真正的推荐列表在 /homeVideo 或 /homeVod
      if (out.length > 0 && CatVodNodeSpider.listLength(out, 'list') > 0) {
        this.homeVideoActions.set(api, action);
        return out;
      }
      this.failedHomeActions.add(failKey);
    }
    return '{"list":[]}';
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

  private static toNum(v: Object | undefined): number {
    if (v === undefined || v === null) return 0;
    const n: number = Number(v);
    return Number.isFinite(n) ? n : 0;
  }

  /** 猫源 play.url 可能是字符串、["线路名","url",...] 或 [{name,url}]，取出首个 HTTP(S) 直链 */
  private static pickPlayUrl(raw: Object | undefined): string {
    if (raw === undefined || raw === null) return '';
    const isHttp = (u: string): boolean => u.startsWith('http://') || u.startsWith('https://');
    if (Array.isArray(raw)) {
      const arr: Object[] = raw as Object[];
      for (let i: number = 0; i < arr.length; i++) {
        const item: Object = arr[i];
        if (typeof item === 'string') {
          const u: string = (item as string).trim();
          if (isHttp(u)) return u;
        } else if (typeof item === 'object' && item !== null) {
          const u: string = str(asRecord(item), 'url').trim();
          if (isHttp(u)) return u;
        }
      }
      return '';
    }
    if (typeof raw === 'object') {
      const u: string = str(asRecord(raw), 'url').trim();
      return isHttp(u) ? u : '';
    }
    const u: string = String(raw).trim();
    return isHttp(u) ? u : '';
  }

  async playerContent(flag: string, id: string): Promise<PlayInfo | null> {
    const body: Record<string, Object> = { 'flag': flag, 'id': id };
    const out: string = await this.post('play', body);
    if (out.length === 0) { return null; }
    try {
      const rec: Record<string, Object> = asRecord(JSON.parse(out) as Object);
      const rawHeaders: Object | undefined = rec['header'] !== undefined ? rec['header'] : rec['headers'];
      const headerMap: Map<string, string> = new Map<string, string>();
      let hdr: Record<string, Object> = asRecord(rawHeaders);
      // 少数猫源把 header 序列化成 JSON 字符串，兼容解析以防 Referer/UA 丢失
      if (typeof rawHeaders === 'string' && (rawHeaders as string).trim().length > 0) {
        try { hdr = asRecord(JSON.parse(rawHeaders as string) as Object); } catch (_e) {}
      }
      Object.keys(hdr).forEach((k: string): void => { headerMap.set(k, String(hdr[k])); });

      const playUrl: string = CatVodNodeSpider.pickPlayUrl(rec['url']);
      if (playUrl.length === 0) { return null; }
      const rawCopy: Object | undefined = rec['copy'];
      const copy: boolean = rawCopy === true || rawCopy === 1
        || (typeof rawCopy === 'string' && (rawCopy as string).trim().toLowerCase() === 'true');
      return {
        url: playUrl,
        header: headerMap,
        parse: CatVodNodeSpider.toNum(rec['parse'] as Object | undefined),
        jx: CatVodNodeSpider.toNum(rec['jx'] as Object | undefined),
        copy: copy
      };
    } catch (e) {
      hilog.warn(DOMAIN, 'CatVodSpider', 'parse play failed: %{public}s', formatError(e));
      return null;
    }
  }
}
