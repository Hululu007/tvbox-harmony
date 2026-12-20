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
  /** 规则首页 URL 的目录/站点根，用于把详情 id 与播放链接里的相对地址补全 */
  private baseUrl: string = '';
  private origin: string = '';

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
      // 详情 id / 播放链接经常是相对路径（/detail/1.html、./play.m3u8）。
      // 从规则里的主页/分类 URL 推出基准，避免内容列表能出、点进去却因非法地址被拒。
      const ruleUrl: string = this.rv(obj, ['主页url', '首页url', '分类url']);
      const om = /^(https?:\/\/[^\/]+)/.exec(ruleUrl);
      if (om !== null) this.origin = om[1];
      const clean: string = ruleUrl.split(/[?{}]/)[0];
      const slash: number = clean.lastIndexOf('/');
      this.baseUrl = slash > 7 ? clean.substring(0, slash + 1) : (this.origin.length > 0 ? this.origin + '/' : '');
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
      const vids: XbpqVideo[] = this.normalizePics(xbpqParseList(html, rule));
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
      const vids = this.normalizePics(xbpqParseList(html, this.rule));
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
      const vids = this.normalizePics(xbpqParseList(html, this.rule));
      recordOk(this.siteKey, 'search', t0);
      return xbpqListJson(vids, page);
    } catch (e) {
      recordFail(this.siteKey, 'search', String(e), t0, 0);
      return xbpqListJson([], page);
    }
  }

  /** 把详情页 id / 播放链接里的相对地址补成公网绝对 URL */
  private absolutize(raw: string): string {
    let u: string = raw.trim();
    if (u.length === 0) return '';
    if (u.startsWith('//')) return 'https:' + u;
    if (/^https?:\/\//i.test(u)) return u;
    if (u.startsWith('/')) return this.origin.length > 0 ? this.origin + u : '';
    // 归一化 ./ 与 ../，避免得到 .../vod/./play.m3u8 这种可被部分服务器/播放器拒绝的地址。
    let base: string = this.baseUrl;
    while (u.startsWith('./')) u = u.substring(2);
    while (u.startsWith('../')) {
      u = u.substring(3);
      const slash: number = base.length > 0 ? base.lastIndexOf('/', base.length - 2) : -1;
      base = slash >= 0 ? base.substring(0, slash + 1) : '';
    }
    return base.length > 0 ? base + u : '';
  }

  /** 列表封面常是相对路径/协议相对，补全后才可被 NetworkImage 加载 */
  private normalizePics(vids: XbpqVideo[]): XbpqVideo[] {
    for (const v of vids) {
      if (v.pic.length > 0) {
        const fixed: string = this.absolutize(v.pic);
        if (fixed.length > 0) v.pic = fixed;
      }
    }
    return vids;
  }

  async detailContent(ids: string[]): Promise<string> {
    const t0: number = Date.now();
    if (ids.length === 0) return '{"list":[]}';
    if (!await this.ensureLoaded() || this.rule === null) return '{"list":[]}';
    try {
      // ids[0] 来自规则抽取，可能是相对 href；先按规则基准 URL 补全，再做公网校验。
      const detailUrl: string = this.absolutize(ids[0]);
      if (detailUrl.length === 0 || !isPublicHttpUrl(detailUrl)) {
        console.error('[XbpqSpider] 详情页地址非法或指向内网: ' + ids[0]);
        return '{"list":[]}';
      }
      const html = await this.req(detailUrl);
      // 播放链接规则：先按 播放链接 / 链接 在详情 HTML 里抽取
      const expr = this.rv(this.rule, ['播放链接', '播放数组', '链接']);
      const raw = expr.length > 0 ? xbpqApply(html, expr) : '';
      const found: Set<string> = new Set<string>();
      const pushLine = (v: string): void => {
        const abs: string = this.absolutize(v);
        if (abs.length > 0) found.add(abs);
      };
      if (raw.length > 0) {
        // 规则可能直接返回 URL（裸链 / // 协议相对）；也可能返回带 href/src 的 HTML 片段。
        if (/^(?:https?:)?\/\//i.test(raw.trim())) {
          pushLine(raw.trim());
        } else {
          const re = /(?:href|src)=["']([^"']+)["']/g;
          let m: RegExpExecArray | null = null;
          while ((m = re.exec(raw)) !== null) pushLine(m[1]);
        }
      }
      if (found.size === 0) {
        // 嗅探词仅作提示；真正兜底是详情 HTML 里的直链（含 protocol-relative URL）。
        const re2 = /(?:(?:https?:)?\/\/[^"'\s<>]+?\.(?:m3u8|mp4|mkv|flv)[^"'\s<>]*)/g;
        let m2: RegExpExecArray | null = null;
        while ((m2 = re2.exec(html)) !== null) pushLine(m2[1]);
      }
      const lines: string[] = [];
      found.forEach((v: string): void => { lines.push(v); });
      const playFrom = lines.length > 0 ? 'XBPQ' : '';
      const playList = lines.join('#');
      const vid: XbpqDetailVod = {
        vod_id: detailUrl,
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
