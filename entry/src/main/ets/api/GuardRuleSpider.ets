/**
 * GuardRuleSpider —— 用数据规则驱动，在鸿蒙侧直接解析原来的 csp_*Guard 源
 *
 * 不需要 ART / DEX / 真机服务：Guard 源反编译出来的只是普通 HTTP 抓取逻辑，
 * 这里用一份解释器执行规则数据。
 *
 * 站点会换：site 失效时按 altDomains 依次探测并缓存命中的域名。
 */
import { Spider } from './Spider';
import { SourceBean } from '../model/SourceBean';
import { PlayInfo } from '../model/Movie';
import { formatError } from '../utils/HttpUtil';
import {
  GuardRule, GuardField, GuardVideo, GuardCategory, GuardListRule, GuardPlayRule,
  emptyField, pickField, parseCssList, parseCssCategories, parseJsonList,
  buildHomeJson, buildListJson, buildDetailJson, makeDetailVod, fillUrl, parsePlayListFromRoot
} from './GuardRule';
import { GUARD_RULES_JSON } from './GuardRulesData';
import { buildSiteFallbackRule } from './GuardSiteFallback';
import { HtmlNode, parseHtml, querySelector } from '../utils/HtmlDom';

const DEFAULT_UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36';

/** 规则表按 key 与 api 双索引 */
let rulesByKey: Map<string, GuardRule> | null = null;
let rulesByApi: Map<string, GuardRule> | null = null;
/** 已探测成功的域名缓存：api → base */
const resolvedBase: Map<string, string> = new Map();
/** 首页缓存：key → { at, json } */
interface HomeCache {
  at: number;
  json: string;
}
const homeCache: Map<string, HomeCache> = new Map();

const HOME_TTL_MS: number = 10 * 60 * 1000;

/** 运行时自动生成的规则（来自 GuardAutoRule，只补内置未覆盖的源） */
let runtimeRulesJson: string = '';

/** 外部规则文件（用户导入 / 公共目录），优先级最高，可覆盖前两者 */
let userRulesJson: string = '';

/**
 * 注册自动生成的规则。
 * 站点换域名/改版后，重新跑一遍 GuardAutoRule.generate 再调这里即可，
 * 不需要重新打包。
 */
/** 按 api 名判断是否已有规则（内置或运行时） */
export function hasGuardRuleByApi(api: string): boolean {
  ensureRulesLoaded();
  const m: Map<string, GuardRule> | null = rulesByApi;
  if (m === null) return false;
  return m.has(api);
}

export function registerRuntimeRules(json: string): number {
  if (!json || json.length === 0) return 0;
  runtimeRulesJson = json;
  // 强制重建索引
  rulesByKey = null;
  rulesByApi = null;
  const built: Map<string, GuardRule> = buildRuleIndex();
  rulesByKey = built;
  return built.size;
}

/**
 * 注册外部规则文件里的规则（来自 GuardRuleStore 读取的用户规则）。
 * 优先级最高：可覆盖内置预制规则与运行时自动生成的规则，
 * 这样用户只要更新规则文件就能修正失效站点、补充新站点，不用重新打包。
 */
export function registerUserRules(json: string): number {
  userRulesJson = json ? json : '';
  rulesByKey = null;
  rulesByApi = null;
  const built: Map<string, GuardRule> = buildRuleIndex();
  rulesByKey = built;
  return built.size;
}

/** 解析一段规则 JSON 并灌进指定索引 */
function fillIndex(raw: string, byKey: Map<string, GuardRule>, byApi: Map<string, GuardRule>,
  overwrite: boolean): void {
  if (!raw || raw.length === 0) return;
  let arr: Object[] = [];
  try {
    const parsed: Object = JSON.parse(raw) as Object;
    if (Array.isArray(parsed)) arr = parsed as Object[];
  } catch (_e) {
    return;
  }
  for (const o of arr) {
    const r = o as GuardRule;
    if (!r || !r.key) continue;
    // overwrite=false：内置规则优先，不覆盖手工核对过的
    if (!overwrite && byKey.has(r.key)) continue;
    byKey.set(r.key, r);
    if (r.api) byApi.set(r.api, r);
  }
}

/**
 * 建立索引，三层规则按优先级从低到高叠加：
 *   1) GUARD_RULES_JSON —— 编译期内置（手工核对过，作为兜底）
 *   2) runtimeRulesJson —— 运行时探测自动生成，只补内置没覆盖的源
 *   3) userRulesJson    —— 外部规则文件，可覆盖上面两层（改文件即生效）
 */
function buildRuleIndex(): Map<string, GuardRule> {
  const byKey: Map<string, GuardRule> = new Map();
  const byApi: Map<string, GuardRule> = new Map();
  fillIndex(GUARD_RULES_JSON, byKey, byApi, true);
  fillIndex(runtimeRulesJson, byKey, byApi, false);
  fillIndex(userRulesJson, byKey, byApi, true);
  rulesByApi = byApi;
  return byKey;
}

function ensureRulesLoaded(): void {
  if (rulesByKey !== null) return;
  rulesByKey = buildRuleIndex();
}

/** 按源查找规则：先按 key，再按 api */
export function findGuardRule(bean: SourceBean): GuardRule | null {
  // csp_XBPQ 是明文规则源，永远不该被 Guard 规则接管。
  // 规则 key 取的是 DEX 类短名，理论上可能和某个 XBPQ 源的 key 撞上，
  // 所以在入口处直接挡掉，避免它被 GuardRuleSpider 抢走。
  if (bean.api.trim().toUpperCase().startsWith('CSP_XBPQ')) return null;
  ensureRulesLoaded();
  // api 才是源的真正标识（不同配置里 key 可能重复、同一 key 可能指向不同站），
  // 必须先按 api 精确匹配；byKey 只作兜底。
  // 之前先按 key 命中导致：① 两条 key='SixV' 的规则互相遮蔽 ② 用户按 api 导入的
  // 覆盖规则因 key 不同而失效。
  const byApi = rulesByApi === null ? undefined : rulesByApi.get(bean.api);
  if (byApi !== undefined) return byApi;
  if (rulesByKey === null) return null;
  const byKey = rulesByKey.get(bean.key);
  // 兜底按 key 时仍要校验 api，避免同 key 不同 api 的规则串台
  if (byKey !== undefined && (!byKey.api || byKey.api === bean.api)) return byKey;
  // 没有精确规则时：ext 写了明确公开站点根的 csp_* 源，用通用 MacCMS 模板接管，
  // 避免 JVM 缺类后这批源直接变成空源。不会误伤网盘/API/代理类源。
  return buildSiteFallbackRule(bean);
}

/** 是否有该源的规则（供 ApiConfig 判断能否接管） */
export function hasGuardRule(bean: SourceBean): boolean {
  return findGuardRule(bean) !== null;
}

/** 规则里的字段可能是空对象，做一次安全填充 */
function field(f: GuardField | undefined | null): GuardField {
  return f === undefined || f === null ? emptyField() : f;
}

export class GuardRuleSpider extends Spider {
  private rule: GuardRule | null = null;
  private baseUrl: string = '';

  init(bean: SourceBean): void {
    super.init(bean);
    this.rule = findGuardRule(bean);
    if (this.rule !== null) {
      const cached = resolvedBase.get(this.rule.api.length > 0 ? this.rule.api : this.rule.key);
      this.baseUrl = cached === undefined ? this.rule.site : cached;
    }
  }

  private headers(): Map<string, string> {
    const h = new Map<string, string>();
    const ua = this.rule !== null && this.rule.ua.length > 0 ? this.rule.ua : DEFAULT_UA;
    h.set('User-Agent', ua);
    if (this.rule !== null && this.rule.referer.length > 0) {
      h.set('Referer', this.rule.referer);
    } else if (this.baseUrl.length > 0) {
      h.set('Referer', this.baseUrl + '/');
    }
    h.set('Accept', 'text/html,application/json,*/*');
    return h;
  }

  private cacheId(): string {
    if (this.rule === null) return '';
    return this.rule.api.length > 0 ? this.rule.api : this.rule.key;
  }

  /**
   * 取可用的站点基址。site 失效时依次探测 altDomains，命中后缓存。
   * 探测用首页 URL，失败即换下一个候选。
   */
  private async resolveBase(): Promise<string> {
    if (this.rule === null) return '';
    const id = this.cacheId();
    const cached = resolvedBase.get(id);
    if (cached !== undefined) return cached;

    const candidates: string[] = [this.rule.site];
    for (const d of this.rule.altDomains) {
      if (d && d.length > 0 && candidates.indexOf(d) < 0) candidates.push(d);
    }
    for (const c of candidates) {
      try {
        const url = fillUrl(this.rule.home.url, c, '', 1, '');
        const body = await this.req(url, this.headers());
        if (body && body.length > 100) {
          resolvedBase.set(id, c);
          this.baseUrl = c;
          return c;
        }
      } catch (_e) {
        // 试下一个
      }
    }
    // 全失败：仍用首选，让上层给出明确错误
    this.baseUrl = this.rule.site;
    return this.rule.site;
  }

  private async fetch(url: string): Promise<string> {
    return await this.req(url, this.headers());
  }

  /** css/json 两种模式的列表解析 */
  private parseList(body: string, item: string, idF: GuardField, nameF: GuardField,
    picF: GuardField, remF: GuardField): GuardVideo[] {
    if (this.rule !== null && this.rule.mode === 'json') {
      return parseJsonList(body, item, idF, nameF, picF, remF);
    }
    return parseCssList(body, item, idF, nameF, picF, remF);
  }

  async homeContent(filter: boolean): Promise<string> {
    if (this.rule === null) return '{"class":[],"filters":{},"list":[]}';
    const ck = this.cacheId();
    const hit = homeCache.get(ck);
    if (hit !== undefined && Date.now() - hit.at < HOME_TTL_MS) return hit.json;

    const base = await this.resolveBase();
    const r = this.rule;
    const url = fillUrl(r.home.url, base, '', 1, '');
    let body = '';
    try {
      body = await this.fetch(url);
    } catch (e) {
      throw new Error('首页请求失败: ' + formatError(e as Object));
    }

    let cats: GuardCategory[] = [];
    if (r.mode === 'json') {
      // json 模式：分类常由规则另行给出，这里至少保底一个"全部"
    } else {
      cats = parseCssCategories(body, r.home.catItem, field(r.home.catId), field(r.home.catName));
    }
    const prefixFields = this.withPrefix(this.baseUrl, r.home.id, r.home.name, r.home.pic, r.home.remarks);
    const vids = this.parseList(body, r.home.item, prefixFields[0], prefixFields[1], prefixFields[2], prefixFields[3]);
    const json = buildHomeJson(cats, vids);
    // 上限 50，超出按插入顺序淘汰（首页缓存按站点 key，长期只增不减会跨配置累积）
    if (homeCache.size >= 50 && !homeCache.has(ck)) {
      const first = homeCache.keys().next().value as string | undefined;
      if (first !== undefined) homeCache.delete(first);
    }
    const now: number = Date.now();
    for (const k of Array.from(homeCache.keys())) {
      const v: HomeCache | undefined = homeCache.get(k);
      if (v !== undefined && now - v.at > HOME_TTL_MS) homeCache.delete(k);
    }
    homeCache.set(ck, { at: now, json: json });
    return json;
  }

  /** 给四个字段统一补 base 前缀（只对 id/pic 这类 URL 字段生效） */
  private withPrefix(base: string, idF: GuardField, nameF: GuardField,
    picF: GuardField, remF: GuardField): GuardField[] {
    const id2 = this.cloneWithPrefix(idF, '');
    const name2 = this.cloneWithPrefix(nameF, '');
    const pic2 = this.cloneWithPrefix(picF, base);
    const rem2 = this.cloneWithPrefix(remF, '');
    return [id2, name2, pic2, rem2];
  }

  private cloneWithPrefix(f: GuardField, prefix: string): GuardField {
    const c: GuardField = {
      sel: f.sel, attr: f.attr, pattern: f.pattern, group: f.group,
      replace: f.replace, prefix: f.prefix && f.prefix.length > 0 ? f.prefix : prefix
    };
    return c;
  }

  /** 多模板 URL（|| 分隔）：逐个尝试，返回首个解析出条目的结果；仅用于站点根兜底规则 */
  private async fetchListWithTemplates(tpl: string, base: string, tid: string, pg: number, wd: string,
    itemSel: string, pf: GuardField[]): Promise<GuardVideo[]> {
    const candidates: string[] = tpl.split('||')
      .map((s: string): string => s.trim())
      .filter((s: string): boolean => s.length > 0);
    let lastErr: string = '';
    for (const c of candidates) {
      const url = fillUrl(c, base, tid, pg, wd);
      let body = '';
      try {
        body = await this.fetch(url);
      } catch (e) {
        lastErr = formatError(e as Object);
        continue;
      }
      const vids = this.parseList(body, itemSel, pf[0], pf[1], pf[2], pf[3]);
      if (vids.length > 0) return vids;
    }
    if (lastErr.length > 0) throw new Error('列表请求失败: ' + lastErr);
    return [];
  }

  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    if (this.rule === null) return '{"list":[],"pagecount":0}';
    const base = await this.resolveBase();
    const r = this.rule;
    const pf = this.withPrefix(this.baseUrl, r.category.id, r.category.name, r.category.pic, r.category.remarks);
    let vids: GuardVideo[] = [];
    if (r.category.url.indexOf('||') >= 0) {
      vids = await this.fetchListWithTemplates(r.category.url, base, tid, pg, '', r.category.item, pf);
    } else {
      const url = fillUrl(r.category.url, base, tid, pg, '');
      let body = '';
      try {
        body = await this.fetch(url);
      } catch (e) {
        throw new Error('分类请求失败: ' + formatError(e as Object));
      }
      vids = this.parseList(body, r.category.item, pf[0], pf[1], pf[2], pf[3]);
    }
    return buildListJson(vids, pg);
  }

  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    if (this.rule === null) return '{"list":[],"pagecount":0}';
    const page = pg ?? 1;
    const base = await this.resolveBase();
    const r = this.rule;
    const pf = this.withPrefix(this.baseUrl, r.search.id, r.search.name, r.search.pic, r.search.remarks);
    let vids: GuardVideo[] = [];
    if (r.search.url.indexOf('||') >= 0) {
      vids = await this.fetchListWithTemplates(r.search.url, base, '', page, key, r.search.item, pf);
    } else {
      const url = fillUrl(r.search.url, base, '', page, key);
      let body = '';
      try {
        body = await this.fetch(url);
      } catch (e) {
        throw new Error('搜索请求失败: ' + formatError(e as Object));
      }
      vids = this.parseList(body, r.search.item, pf[0], pf[1], pf[2], pf[3]);
    }
    return buildListJson(vids, page);
  }

  async detailContent(ids: string[]): Promise<string> {
    if (this.rule === null) return '{"list":[]}';
    const id = ids.length > 0 ? ids[0] : '';
    if (id.length === 0) return '{"list":[]}';
    const base = await this.resolveBase();
    const r = this.rule;
    // 详情 id 可能是完整 URL（站点给出绝对链接）
    const url = id.startsWith('http') ? id : fillUrl(r.detail.url, base, id, 1, '');
    let body = '';
    try {
      body = await this.fetch(url);
    } catch (e) {
      throw new Error('详情请求失败: ' + formatError(e as Object));
    }

    const vod = makeDetailVod(id);
    if (r.mode === 'json') {
      // 整份 body 只 JSON.parse + stringify 一次，8 个字段复用同一份单条目 JSON
      let rootObj: Object | null = null;
      try { rootObj = JSON.parse(body) as Object; } catch (_e) { rootObj = null; }
      const oneItem: string = rootObj !== null ? '[' + JSON.stringify(rootObj) + ']' : '';
      vod.vod_name = postProcessJsonOnce(oneItem, r.detail.name);
      vod.vod_pic = postProcessJsonOnce(oneItem, r.detail.pic);
      vod.vod_content = postProcessJsonOnce(oneItem, r.detail.desc);
      vod.vod_remarks = postProcessJsonOnce(oneItem, r.detail.remarks);
      vod.vod_year = postProcessJsonOnce(oneItem, r.detail.year);
      vod.vod_area = postProcessJsonOnce(oneItem, r.detail.area);
      vod.vod_director = postProcessJsonOnce(oneItem, r.detail.director);
      vod.vod_actor = postProcessJsonOnce(oneItem, r.detail.actor);
    } else {
      // css 模式：整页 HTML 只 parseHtml 一次，8 个字段 + 播放列表复用同一个 root
      const root = parseHtml(body);
      vod.vod_name = pickHtmlFieldFromRoot(root, r.detail.name);
      vod.vod_pic = pickHtmlFieldPreFromRoot(root, r.detail.pic, this.baseUrl);
      vod.vod_content = pickHtmlFieldFromRoot(root, r.detail.desc);
      vod.vod_remarks = pickHtmlFieldFromRoot(root, r.detail.remarks);
      vod.vod_year = pickHtmlFieldFromRoot(root, r.detail.year);
      vod.vod_area = pickHtmlFieldFromRoot(root, r.detail.area);
      vod.vod_director = pickHtmlFieldFromRoot(root, r.detail.director);
      vod.vod_actor = pickHtmlFieldFromRoot(root, r.detail.actor);

      const play = parsePlayListFromRoot(root, r.play, this.baseUrl);
      if (play.length >= 2) {
        vod.vod_play_from = play[0];
        vod.vod_play_url = play[1];
      }
    }
    return buildDetailJson(vod);
  }

  async playerContent(flag: string, id: string): Promise<PlayInfo | null> {
    // Guard 源的播放地址多数是网盘分享或需要解析的页面 URL；
    // 沿用 Spider 基类的嗅探/解析链路，不在这里另做一套。
    return await super.playerContent(flag, id);
  }

  destroy(): void {
    // 原来是"保留 resolvedBase 与 homeCache 跨页面复用"，但换域名/换配置后
    // resolvedBase 会一直指向老域名，两个 Map 还只增不减（跨配置累积）。
    // 只有同一份配置内的页面复用才需要，切换时由 clearGuardSpiders 统一清。

  }
}

/** 详情字段（css 模式，整页作为查询根） */
function pickHtmlField(html: string, f: GuardField): string {
  if (!f || !f.sel || f.sel.length === 0) return '';
  return pickHtmlFieldFromRoot(parseHtml(html), f);
}

function pickHtmlFieldFromRoot(root: HtmlNode, f: GuardField): string {
  if (!f || !f.sel || f.sel.length === 0) return '';
  // 注意：把 root 传给 pickField，由它内部按 f.sel 查询；
  // 不能先 querySelector 拿到节点再传（那样会在该节点内再查一次同名选择器，永远查不到）。
  return pickField(root, f);
}

function pickHtmlFieldPre(html: string, f: GuardField, base: string): string {
  return pickHtmlFieldPreFromRoot(parseHtml(html), f, base);
}

function pickHtmlFieldPreFromRoot(root: HtmlNode, f: GuardField, base: string): string {
  const v = pickHtmlFieldFromRoot(root, f);
  if (v.length === 0) return '';
  if (v.startsWith('http')) return v;
  if (v.startsWith('//')) return 'https:' + v;
  if (v.startsWith('/')) return base + v;
  return base + '/' + v;
}

/** 详情字段（json 模式） */
function postProcessJson(body: string, f: GuardField): string {
  if (!f || !f.sel || f.sel.length === 0) return '';
  let rootObj: Object | null = null;
  try { rootObj = JSON.parse(body) as Object; } catch (_e) { return ''; }
  return postProcessJsonOnce('[' + JSON.stringify(rootObj) + ']', f);
}

function postProcessJsonOnce(oneItemJson: string, f: GuardField): string {
  if (!f || !f.sel || f.sel.length === 0 || oneItemJson.length === 0) return '';
  const single = parseJsonList(oneItemJson, '', f, emptyField(), emptyField(), emptyField());
  return single.length > 0 ? single[0].id : '';
}

/** 配置切换 / 配置重载时清掉站点基准域名与首页缓存（destroy 只释放单实例，管不到这两个模块级 Map） */
export function clearGuardSpiders(): void {
  resolvedBase.clear();
  homeCache.clear();
}
