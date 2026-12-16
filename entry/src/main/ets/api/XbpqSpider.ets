/**
 * XBPQ 规则源 Spider（csp_XBPQ，无 JAR）
 * ext 是明文规则 JSON（中文键名），按规则解析 HTML，不需要 ART/dexvm。
 */
import { Spider } from './Spider';
import { SourceBean } from '../model/SourceBean';
import { isPublicHttpUrl } from '../utils/HttpUtil';
import { recordFail, recordOk } from './ParseDiagnostic';
import {
  XbpqCategory, XbpqVideo,
  xbpqParseCategories, xbpqFill, xbpqApply, xbpqParseList,
  xbpqHomeJson, xbpqListJson
} from './XbpqRule';

interface XbpqDetailVod {
  vod_id: string;
  vod_name: string;
  vod_pic: string;
  vod_play_from: string;
  vod_play_url: string;
}

interface XbpqDetailOut {
  list: XbpqDetailVod[];
}

export class XbpqSpider extends Spider {
  private rule: Record<string, string> | null = null;
  private cats: XbpqCategory[] = [];
  private loaded: boolean = false;

  private rv(rule: Record<string, string>, names: string[]): string {
    for (const n of names) {
      const v = rule[n];
      if (v !== undefined && v !== null) return String(v);
    }
    return '';
  }

  private ctxOf(ext: Map<string, string> | null): Map<string, string> {
    const c = new Map<string, string>();
    c.set('cateId', '');
    c.set('catePg', '1');
    c.set('pg', '1');
    c.set('wd', '');
    c.set('year', '');
    c.set('area', '');
    c.set('by', '');
    c.set('class', '');
    c.set('id', '');
    if (ext) ext.forEach((v: string, k: string): void => { c.set(k, v); });
    return c;
  }

  private async ensureLoaded(): Promise<boolean> {
    if (this.loaded) return this.rule !== null;
    const bean: SourceBean | null = this.sourceBean;
    if (bean === null || bean.ext.length === 0) return false;
    let raw: string = bean.ext.trim();
    try {
      if (!raw.startsWith('{')) {
        raw = await this.req(raw);
      }
      if (raw.length === 0 || raw.startsWith('<')) return false;
      const obj = JSON.parse(raw) as Record<string, string>;
      this.rule = obj;
      this.cats = xbpqParseCategories(String(obj['分类'] ?? ''));
      this.loaded = true;
      return true;
    } catch (e) {
      console.error('[XbpqSpider] 规则加载失败 ' + this.siteKey + ': ' + String(e));
      recordFail(this.siteKey, 'xbpq_rule', String(e), Date.now(), 0);
      return false;
    }
  }

  async homeContent(filter: boolean): Promise<string> {
    const t0: number = Date.now();
    if (!await this.ensureLoaded() || this.rule === null) {
      return '{"class":[],"filters":{},"list":[]}';
    }
    const rule = this.rule;
    const ctx = this.ctxOf(null);
    if (this.cats.length > 0) {
      ctx.set('cateId', this.cats[0].id);
    }
    let url: string = this.rv(rule, ['主页url', '首页url']);
    if (url.length === 0) url = this.rv(rule, ['分类url']);
    if (url.length === 0) {
      recordFail(this.siteKey, 'home', '规则无 主页url/分类url', t0, 0);
      return xbpqHomeJson(this.cats, []);
    }
    url = xbpqFill(url, ctx);
    try {
      const html = await this.req(url);
      const vids: XbpqVideo[] = xbpqParseList(html, rule);
      recordOk(this.siteKey, 'home', t0);
      return xbpqHomeJson(this.cats, vids);
    } catch (e) {
      recordFail(this.siteKey, 'home', String(e), t0, 0);
      return xbpqHomeJson(this.cats, []);
    }
  }

  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    const t0: number = Date.now();
    if (!await this.ensureLoaded() || this.rule === null) return xbpqListJson([], pg);
    const ctx = this.ctxOf(extend);
    ctx.set('cateId', tid);
    ctx.set('catePg', String(pg));
    ctx.set('pg', String(pg));
    let tpl: string = this.rv(this.rule, ['分类url']);
    if (tpl.length === 0) return xbpqListJson([], pg);
    // 规则末尾的 ;;a / ;;z / ;;d 是排序后缀，先去掉
    const semi = tpl.indexOf(';;');
    if (semi > 0) tpl = tpl.substring(0, semi);
    const url = xbpqFill(tpl, ctx);
    try {
      const html = await this.req(url);
      const vids = xbpqParseList(html, this.rule);
      recordOk(this.siteKey, 'category', t0);
      return xbpqListJson(vids, pg);
    } catch (e) {
      recordFail(this.siteKey, 'category', String(e), t0, 0);
      return xbpqListJson([], pg);
    }
  }

  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    const t0: number = Date.now();
    const page: number = pg ?? 1;
    if (!await this.ensureLoaded() || this.rule === null) return xbpqListJson([], page);
    let tpl: string = this.rv(this.rule, ['搜索url']);
    if (tpl.length === 0) return xbpqListJson([], page);
    const semi = tpl.indexOf(';;');
    if (semi > 0) tpl = tpl.substring(0, semi);
    const ctx = this.ctxOf(null);
    ctx.set('wd', key);
    ctx.set('pg', String(page));
    ctx.set('catePg', String(page));
    // 搜索模式=1 表示 POST，但 httpGet 传参在 query 里通常也能工作；
    // 先按 GET，失败时记录错误供诊断面板查看。
    const url = xbpqFill(tpl, ctx);
    try {
      const html = await this.req(url);
      const vids = xbpqParseList(html, this.rule);
      recordOk(this.siteKey, 'search', t0);
      return xbpqListJson(vids, page);
    } catch (e) {
      recordFail(this.siteKey, 'search', String(e), t0, 0);
      return xbpqListJson([], page);
    }
  }

  async detailContent(ids: string[]): Promise<string> {
    const t0: number = Date.now();
    if (ids.length === 0) return '{"list":[]}';
    if (!await this.ensureLoaded() || this.rule === null) return '{"list":[]}';
    try {
      // ids[0] 来自规则抽取（可能是相对 href 甚至内网地址），必须校验协议与公网归属
      if (!isPublicHttpUrl(ids[0])) {
        console.error('[XbpqSpider] 详情页地址非法或指向内网: ' + ids[0]);
        return '{"list":[]}';
      }
      const html = await this.req(ids[0]);
      // 播放链接规则：先按 播放链接 / 链接 在详情 HTML 里抽取
      const expr = this.rv(this.rule, ['播放链接', '播放数组', '链接']);
      const raw = expr.length > 0 ? xbpqApply(html, expr) : '';
      const lines: string[] = [];
      if (raw.length > 0) {
        const re = /(?:href|src)=["']([^"']+)["']/g;
        let m: RegExpExecArray | null = null;
        while ((m = re.exec(raw)) !== null) lines.push(m[1]);
      }
      if (lines.length === 0) {
        const sniff = this.rv(this.rule, ['嗅探词']);
        const re2 = /(https?:\/\/[^"'\s<>]+?\.(?:m3u8|mp4|mkv|flv)[^"'\s<>]*)/g;
        let m2: RegExpExecArray | null = null;
        while ((m2 = re2.exec(html)) !== null) lines.push(m2[1]);
      }
      const playFrom = lines.length > 0 ? 'XBPQ' : '';
      const playList = lines.join('#');
      const vid: XbpqDetailVod = {
        vod_id: ids[0],
        vod_name: '',
        vod_pic: '',
        vod_play_from: playFrom,
        vod_play_url: playList
      };
      recordOk(this.siteKey, 'detail', t0);
      const out: XbpqDetailOut = { list: [vid] };
      return JSON.stringify(out);
    } catch (e) {
      recordFail(this.siteKey, 'detail', String(e), t0, 0);
      return '{"list":[]}';
    }
  }
}
