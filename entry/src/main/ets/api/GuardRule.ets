/**
 * GuardRule —— csp_*Guard 源的通用规则定义与执行引擎（纯逻辑，无 ArkUI 依赖）
 *
 * 背景：把 Guard 源反编译出的 Java spider 逻辑抽成数据规则，鸿蒙侧用一份代码解释执行。
 * 站点换域名/换新站时只改规则数据，不改代码。
 *
 * 两种模式：
 *   mode = 'css'  → 抓 HTML，用 CSS 选择器取字段（覆盖约 41% 的 Guard 源）
 *   mode = 'json' → 抓 JSON API，用点号路径取字段（覆盖约 38%）
 *
 * 多候选域名：altDomains 依次探测，命中即锁定并缓存，等价于原 spider 的 select site。
 */
import { HtmlNode, parseHtml, querySelector, querySelectorAll, getAttr, nodeText } from '../utils/HtmlDom';

/** 单个字段的取值规则 */
export interface GuardField {
  /** CSS 选择器（相对条目节点）；json 模式下为点号路径，如 list[].vod_name */
  sel: string;
  /** 取该属性值；空串表示取文本 */
  attr: string;
  /** 正则提取；空串表示不提取 */
  pattern: string;
  /** 正则捕获组序号（默认 1） */
  group: number;
  /** 替换表达式 a>>b#c>>d */
  replace: string;
  /** 结果前缀补全（处理相对 URL） */
  prefix: string;
}

/** 列表段规则 */
export interface GuardListRule {
  /** URL 模板，支持 {id} {pg} {wd} {cateId} {catePg} */
  url: string;
  /** 条目选择器（css）或数组路径（json） */
  item: string;
  id: GuardField;
  name: GuardField;
  pic: GuardField;
  remarks: GuardField;
}

/** 首页段（比列表多一个分类抽取） */
export interface GuardHomeRule {
  url: string;
  catItem: string;
  catId: GuardField;
  catName: GuardField;
  item: string;
  id: GuardField;
  name: GuardField;
  pic: GuardField;
  remarks: GuardField;
}

/** 详情段 */
export interface GuardDetailRule {
  url: string;
  name: GuardField;
  pic: GuardField;
  desc: GuardField;
  remarks: GuardField;
  year: GuardField;
  area: GuardField;
  director: GuardField;
  actor: GuardField;
}

/** 播放列表段（详情页里的线路与剧集） */
export interface GuardPlayRule {
  /** 线路名容器选择器 */
  fromItem: string;
  fromName: GuardField;
  /** 剧集链接选择器 */
  urlItem: string;
  urlName: GuardField;
  urlHref: GuardField;
}

/** 完整规则 */
export interface GuardRule {
  key: string;
  api: string;
  site: string;
  altDomains: string[];
  mode: string;
  ua: string;
  referer: string;
  home: GuardHomeRule;
  category: GuardListRule;
  search: GuardListRule;
  detail: GuardDetailRule;
  play: GuardPlayRule;
}

/** 输出视频条目 */
export interface GuardVideo {
  id: string;
  name: string;
  pic: string;
  remarks: string;
}

/** 输出分类 */
export interface GuardCategory {
  id: string;
  name: string;
}

interface VodOut {
  vod_id: string;
  vod_name: string;
  vod_pic: string;
  vod_remarks: string;
}

interface ClassOut {
  type_id: string;
  type_name: string;
}

interface HomeOut {
  class: ClassOut[];
  list: VodOut[];
}

interface ListOut {
  page: number;
  pagecount: number;
  limit: number;
  total: number;
  list: VodOut[];
}

export interface DetailVod {
  vod_id: string;
  vod_name: string;
  vod_pic: string;
  vod_remarks: string;
  vod_content: string;
  vod_year: string;
  vod_area: string;
  vod_director: string;
  vod_actor: string;
  vod_play_from: string;
  vod_play_url: string;
}

interface DetailOut {
  list: DetailVod[];
}

/** 构造空字段规则 */
/**
 * 规则正则缓存：pickField→postProcess 会对"每个字段 × 每个条目"编译一次，
 * 1000 条列表 × 4 字段就是 4000 次 new RegExp（含灾难性回溯模式的编译开销）。
 * 上限 200，超出整体清空（规则集通常几十条，不会真的到 200）。
 */
const REGEX_CACHE: Map<string, RegExp> = new Map();

function getCachedRegExp(pattern: string): RegExp | undefined {
  const hit: RegExp | undefined = REGEX_CACHE.get(pattern);
  if (hit !== undefined) return hit;
  try {
    const re: RegExp = new RegExp(pattern);
    if (REGEX_CACHE.size >= 200) REGEX_CACHE.clear();
    REGEX_CACHE.set(pattern, re);
    return re;
  } catch (_eRe) {
    // 非法 pattern 直接返回 undefined，调用方按"不匹配"处理
    return undefined;
  }
}

export function emptyField(): GuardField {
  return { sel: '', attr: '', pattern: '', group: 1, replace: '', prefix: '' };
}

/** 构造空字段（供生成器使用） */
export function makeField(sel: string, attr?: string, pattern?: string, group?: number): GuardField {
  return {
    sel: sel,
    attr: attr ?? '',
    pattern: pattern ?? '',
    group: group ?? 1,
    replace: '',
    prefix: ''
  };
}

/**
 * 把字段规则应用到 HTML 节点。
 * - sel 为空：以当前节点为范围；可用 || 分隔多个候选选择器
 * - attr 为空：取文本；可用 | 分隔多个候选属性（取第一个非空且非占位图）
 * - pattern 非空：正则提取第 group 组
 */
export function pickField(node: HtmlNode | null, f: GuardField): string {
  if (f === undefined || f === null) return '';
  let scope: HtmlNode | null = node;
  if (f.sel && f.sel.length > 0) {
    scope = null;
    if (node !== null) {
      for (const one of f.sel.split('||')) {
        const s = querySelector(node, one.trim());
        if (s !== null) { scope = s; break; }
      }
    }
  }
  if (scope === null) return '';

  let v: string = '';
  if (f.attr && f.attr.length > 0) {
    // 多候选属性：data-original|data-src|src，跳过懒加载占位图
    for (const a of f.attr.split('|')) {
      const name = a.trim();
      if (name.length === 0) continue;
      const got = getAttr(scope, name);
      if (got.length > 0 && !isPlaceholder(got)) { v = got; break; }
    }
    // 兜底：sel 为空且自身没该属性（多为 href/url），item 常是 <div>，
    // 链接在子 <a> 上。自动退到第一个子 <a> 的同名属性，避免 id 抽不出
    // 导致整条视频被丢弃（extracted 规则大量是这种形态）。
    if (v.length === 0 && (!f.sel || f.sel.length === 0) && node !== null) {
      const a = querySelector(node, 'a');
      if (a !== null) {
        for (const attr of f.attr.split('|')) {
          const name = attr.trim();
          if (name.length === 0) continue;
          const got = getAttr(a, name);
          if (got.length > 0 && !isPlaceholder(got)) { v = got; break; }
        }
      }
    }
  } else {
    v = nodeText(scope);
  }
  const processed: string = postProcess(v, f);
  // URL 类字段（href/url/src）的 pattern 常写死 /(\d+)\.html，
  // 但真实链接是 /play/123、/voddetail/456/、/radios/789 等格式，
  // postProcess 会因不匹配而清空 → 整条视频被丢。这里用宽松数字兜底：
  // 取 URL 路径最后一段连续数字作为 id。
  if (processed.length === 0 && v.length > 0 && f.pattern && f.pattern.length > 0 &&
      f.attr && /\b(href|url|src)\b/i.test(f.attr)) {
    const nums: RegExpMatchArray | null = v.match(/\d+/g);
    if (nums !== null && nums.length > 0) {
      // 优先取最后一段数字（通常是视频 id），排除纯年份般过短值
      for (let i: number = nums.length - 1; i >= 0; i--) {
        if (nums[i].length >= 3) return nums[i];
      }
      return nums[nums.length - 1];
    }
  }
  return processed;
}

/** 懒加载占位图，不应作为封面 */
function isPlaceholder(v: string): boolean {
  if (v.length === 0) return true;
  // 无效属性值：站点常用 / # javascript: 做空链接占位
  if (v === '/' || v === '#' || v === '##' || v === '-') return true;
  const low = v.toLowerCase();
  if (low.indexOf('javascript:') === 0) return true;
  return low.indexOf('lazy.svg') >= 0 || low.indexOf('placeholder') >= 0 ||
    low.indexOf('loading.gif') >= 0 || low.indexOf('/blank.') >= 0 ||
    low.indexOf('default.jpg') >= 0 || low.indexOf('nopic') >= 0;
}

/** 对已取到的字符串做正则提取/替换/前缀补全 */
export function postProcess(v: string, f: GuardField): string {
  let s: string = v ?? '';
  if (f.pattern && f.pattern.length > 0 && s.length > 0) {
    try {
      const re: RegExp | undefined = getCachedRegExp(f.pattern);
      const m = re !== undefined ? re.exec(s) : null;
      if (m !== null) {
        const g = f.group > 0 ? f.group : 1;
        if (g < m.length && m[g] !== undefined) s = m[g];
      } else {
        s = '';
      }
    } catch (_e) {
      // 非法正则：保留原值
    }
  }
  if (f.replace && f.replace.length > 0) {
    for (const pair of f.replace.split('#')) {
      const kv = pair.split('>>');
      if (kv.length === 2) s = s.split(kv[0]).join(kv[1]);
    }
  }
  s = s.trim();
  if (f.prefix && f.prefix.length > 0 && s.length > 0 && !s.startsWith('http')) {
    if (s.startsWith('//')) s = 'https:' + s;
    else if (s.startsWith('/')) s = f.prefix + s;
    else s = f.prefix + '/' + s;
  }
  return s;
}

/** 从 HTML 里按列表规则抽条目（css 模式） */
export function parseCssList(html: string, itemSel: string, idF: GuardField, nameF: GuardField,
  picF: GuardField, remF: GuardField): GuardVideo[] {
  const out: GuardVideo[] = [];
  if (!html || html.length === 0) return out;
  const root = parseHtml(html);
  let nodes: HtmlNode[] = [];
  if (itemSel && itemSel.length > 0) {
    nodes = querySelectorAll(root, itemSel);
  }
  // 选择器命中不到时，退回常见的条目容器
  if (nodes.length === 0) {
    nodes = querySelectorAll(root, '.module-item, .module-poster-item, .module-card-item, .module-search-item');
  }
  for (const n of nodes) {
    const id = pickField(n, idF);
    const name = pickField(n, nameF);
    if (id.length === 0 || name.length === 0) continue;
    out.push({
      id: id,
      name: name,
      pic: pickField(n, picF),
      remarks: pickField(n, remF)
    });
  }
  return out;
}

/** 从 HTML 里按规则抽分类（css 模式） */
export function parseCssCategories(html: string, catItem: string, idF: GuardField, nameF: GuardField): GuardCategory[] {
  const out: GuardCategory[] = [];
  if (!html || html.length === 0) return out;
  const root = parseHtml(html);
  if (!catItem || catItem.length === 0) return out;
  for (const n of querySelectorAll(root, catItem)) {
    const id = pickField(n, idF);
    const name = pickField(n, nameF);
    if (id.length === 0 || name.length === 0) continue;
    // id=0 多是"全部"入口，用它拼分类 URL 会 404，直接跳过
    if (id === '0') continue;
    let dup = false;
    for (const o of out) if (o.id === id) { dup = true; break; }
    if (!dup) out.push({ id: id, name: name });
  }
  return out;
}

// ───────────────────────── JSON 模式 ─────────────────────────

function jsonGet(node: Object | null, path: string): Object | null {
  if (node === null || path.length === 0) return node;
  let cur: Object | null = node;
  for (const seg of path.split('.')) {
    if (cur === null) return null;
    const s = seg.trim();
    if (s.length === 0) continue;
    const arr = /^([^\[]*)\[(\d*)\]$/.exec(s);
    if (arr !== null) {
      const key = arr[1];
      let base: Object | null = cur;
      if (key.length > 0) base = jsonGet(cur, key);
      if (base === null || !Array.isArray(base)) return null;
      const idxStr = arr[2];
      const idx = idxStr.length === 0 ? 0 : Number(idxStr);
      const list = base as Object[];
      return idx >= 0 && idx < list.length ? list[idx] : null;
    }
    const rec = cur as Record<string, Object>;
    const nxt = rec[s];
    cur = nxt === undefined ? null : nxt;
  }
  return cur;
}

function jsonArray(node: Object | null, path: string): Object[] {
  if (node === null) return [];
  const v = path.length === 0 ? node : jsonGet(node, path);
  if (v === null) return [];
  if (Array.isArray(v)) return v as Object[];
  return [v];
}

function jsonScalar(node: Object | null, path: string): string {
  const v = jsonGet(node, path);
  if (v === null || v === undefined) return '';
  if (typeof v === 'string') return v as string;
  if (typeof v === 'number') return String(v as number);
  if (typeof v === 'boolean') return (v as boolean) ? 'true' : 'false';
  return '';
}

/** 从 JSON 里按规则抽条目（json 模式） */
export function parseJsonList(body: string, itemPath: string, idF: GuardField, nameF: GuardField,
  picF: GuardField, remF: GuardField): GuardVideo[] {
  const out: GuardVideo[] = [];
  if (!body || body.length === 0) return out;
  let root: Object | null = null;
  try {
    root = JSON.parse(body) as Object;
  } catch (_e) {
    return out;
  }
  for (const node of jsonArray(root, itemPath)) {
    const id = postProcess(jsonScalar(node, idF.sel), idF);
    const name = postProcess(jsonScalar(node, nameF.sel), nameF);
    if (id.length === 0 || name.length === 0) continue;
    out.push({
      id: id,
      name: name,
      pic: postProcess(jsonScalar(node, picF.sel), picF),
      remarks: postProcess(jsonScalar(node, remF.sel), remF)
    });
  }
  return out;
}

// ───────────────────────── 输出构造 ─────────────────────────

function toVodOut(list: GuardVideo[]): VodOut[] {
  const out: VodOut[] = [];
  for (const v of list) {
    out.push({ vod_id: v.id, vod_name: v.name, vod_pic: v.pic, vod_remarks: v.remarks });
  }
  return out;
}

export function buildHomeJson(cats: GuardCategory[], vids: GuardVideo[]): string {
  const cls: ClassOut[] = [];
  for (const c of cats) cls.push({ type_id: c.id, type_name: c.name });
  const out: HomeOut = { class: cls, list: toVodOut(vids) };
  return JSON.stringify(out);
}

export function buildListJson(vids: GuardVideo[], pg: number): string {
  const out: ListOut = {
    page: pg,
    pagecount: 9999,
    limit: vids.length,
    total: vids.length,
    list: toVodOut(vids)
  };
  return JSON.stringify(out);
}

export function buildDetailJson(vod: DetailVod): string {
  const out: DetailOut = { list: [vod] };
  return JSON.stringify(out);
}

export function makeDetailVod(id: string): DetailVod {
  return {
    vod_id: id,
    vod_name: '',
    vod_pic: '',
    vod_remarks: '',
    vod_content: '',
    vod_year: '',
    vod_area: '',
    vod_director: '',
    vod_actor: '',
    vod_play_from: '',
    vod_play_url: ''
  };
}

// ───────────────────────── URL 模板 ─────────────────────────

/** 填充 URL 模板占位符 */
export function fillUrl(tpl: string, site: string, id: string, pg: number, wd: string): string {
  let s = tpl;
  s = s.split('{id}').join(id);
  s = s.split('{cateId}').join(id);
  s = s.split('{pg}').join(String(pg));
  s = s.split('{catePg}').join(String(pg));
  s = s.split('{wd}').join(encodeURIComponent(wd));
  if (s.startsWith('http')) return s;
  if (s.startsWith('//')) return 'https:' + s;
  if (site.endsWith('/') && s.startsWith('/')) return site + s.substring(1);
  if (!site.endsWith('/') && !s.startsWith('/')) return site + '/' + s;
  return site + s;
}

/** 详情页里的播放列表解析：从 HTML 抽 vod_play_from / vod_play_url */
export function parsePlayList(html: string, rule: GuardPlayRule, base?: string): string[] {
  if (!html || html.length === 0) return [];
  return parsePlayListFromRoot(parseHtml(html), rule, base);
}

/** 复用调用方已解析的 root，避免同一详情 HTML 被重复 parseHtml */
export function parsePlayListFromRoot(root: HtmlNode, rule: GuardPlayRule, base?: string): string[] {
  const out: string[] = [];
  const froms: string[] = [];
  if (rule.fromItem && rule.fromItem.length > 0) {
    for (const n of querySelectorAll(root, rule.fromItem)) {
      const v = pickField(n, rule.fromName);
      if (v.length > 0 && froms.indexOf(v) < 0) froms.push(v);
    }
  }
  const eps: string[] = [];
  if (rule.urlItem && rule.urlItem.length > 0) {
    for (const n of querySelectorAll(root, rule.urlItem)) {
      const t = pickField(n, rule.urlName);
      let h = pickField(n, rule.urlHref);
      // 剧集链接常是相对路径（/vodplay/52-2-1.html），播放层不会拼 base，
      // 这里补全成绝对 URL，否则点播放拿相对路径去嗅探必定失败。
      if (h.length > 0 && base && base.length > 0 && !h.startsWith('http') && !h.startsWith('//')) {
        if (h.startsWith('/')) h = base.replace(/\/+$/, '') + h;
        else h = base.replace(/\/+$/, '') + '/' + h;
      }
      if (t.length > 0 && h.length > 0) eps.push(t + '$' + h);
    }
  }
  if (eps.length === 0) return out;
  const from = froms.length > 0 ? froms.join('$$$') : '线路1';
  out.push(from);
  out.push(eps.join('#'));
  return out;
}
