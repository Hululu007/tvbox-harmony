/**
 * CatVod Node 源适配器：把本地 Node 服务的 /spider/<key>/<type>/<action>
 * 映射成 Spider 接口（首页/分类/详情/搜索/播放），不影响现有 TVBox 源。
 */
import { PlayInfo } from '../model/Movie';
import { SourceBean } from '../model/SourceBean';
import { Spider } from './Spider';
import { httpPost, formatError } from '../utils/HttpUtil';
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

  init(bean: SourceBean): void {
    super.init(bean);
    const api: string = bean.api;
    const marker: number = api.indexOf('/spider/');
    this.base = marker > 0 ? api.substring(0, marker) : '';
  }

  private actionUrl(action: string): string {
    return this.siteApi.replace(/\/$/, '') + '/' + action;
  }

  private async post(action: string, body: Record<string, Object>): Promise<string> {
    try {
      return await httpPost(this.actionUrl(action), JSON.stringify(body), undefined, 30000, 1);
    } catch (e) {
      hilog.warn(DOMAIN, 'CatVodSpider', 'post %{public}s failed: %{public}s', action, formatError(e));
      return '';
    }
  }

  async homeContent(filter: boolean): Promise<string> {
    const body: Record<string, Object> = { 'filter': filter };
    const out: string = await this.post('home', body);
    return out.length > 0 ? out : '{"class":[],"filters":{},"list":[]}';
  }

  async homeVideoContent(): Promise<string> {
    const out: string = await this.post('home', {});
    return out.length > 0 ? out : '{"list":[]}';
  }

  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    const filters: Record<string, Object> = {};
    extend.forEach((v: string, k: string): void => { filters[k] = v; });
    const body: Record<string, Object> = {
      'id': tid, 'tid': tid, 'page': pg, 'pg': pg, 'filters': filters, 'extend': filters
    };
    const out: string = await this.post('category', body);
    return out.length > 0 ? out : '{"list":[],"pagecount":0}';
  }

  async detailContent(ids: string[]): Promise<string> {
    const id: string = ids.length > 0 ? ids[0] : '';
    const body: Record<string, Object> = { 'id': id, 'ids': ids };
    const out: string = await this.post('detail', body);
    return out.length > 0 ? out : '{"list":[]}';
  }

  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    const body: Record<string, Object> = {
      'wd': key, 'key': key, 'page': pg ?? 1, 'pg': pg ?? 1, 'quick': quick
    };
    const out: string = await this.post('search', body);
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
