/**
 * 配置线路元数据与检测结果持久化
 *
 * 每条线路记录 url / name / kind：
 * - name 默认取地址最后一个文件名（不含后缀），配置地址时弹窗由用户命名；
 * - kind 区分 tvbox / catvod / hiker 三类，海阔线路独立切换，不与 TVBox 源列表混合；
 * - 不保存单仓/多仓与实际运行态，避免误导用户。
 *
 * 每条线路独立保存最近一次全源检测的结果（时间、汇总、逐源明细、白名单、耗时），
 * 供切换线路时提示上次检测时间，并在用户选择「不检测」时回放上次结果。
 *
 * 兼容旧版 config_history（string[]）与 config_history_names（Record<string,string>）：
 * 首次读取时自动迁移；之后每次写入都会同步旧键，保证 ApiConfig 的备用地址自动切换不受影响。
 */
import { PreferencesUtil } from './PreferencesUtil';
import { ParseRecord } from '../api/ParseDiagnostic';

export interface ConfigLine {
  url: string;
  name: string;
  kind: string;
}

export const LINE_KIND_AUTO: string = 'auto';
export const LINE_KIND_TVBOX: string = 'tvbox';
export const LINE_KIND_CATVOD: string = 'catvod';
export const LINE_KIND_HIKER: string = 'hiker';
export const LINE_KIND_PY: string = 'py';

/** 本地/沙箱 Python 源码线路（localpkg://files/x.py 或 /data/.../x.py） */
export function isLocalPyAddress(url: string): boolean {
  const t: string = url.trim().toLowerCase();
  if (!/\.py(?:[?#].*)?$/.test(t)) return false;
  return t.startsWith('localpkg://') || t.startsWith('/data/storage/') || t.startsWith('/data/app/');
}

/** 线路类型显示名 */
export function lineKindLabel(kind: string): string {
  if (kind === LINE_KIND_CATVOD) return '猫源';
  if (kind === LINE_KIND_HIKER) return '海阔';
  if (kind === LINE_KIND_PY) return 'Python';
  return 'TVBox';
}

export interface LineScanRecord {
  scannedAt: number;
  total: number;
  ok: number;
  fail: number;
  homeSourceKey: string;
  whitelist: string[];
  costMap: Record<string, number>;
  records: ParseRecord[];
}

const KEY_LINES: string = 'config_lines_v1';
const KEY_RECORDS: string = 'config_line_scan_records_v1';
const KEY_OLD_HISTORY: string = 'config_history';
const KEY_OLD_NAMES: string = 'config_history_names';
const KEY_COOLDOWN: string = 'source_scan_cooldown_v1';
const KEY_ACTIVE_KIND: string = 'active_line_kind_v1';
const KEY_ACTIVE_HIKER: string = 'active_hiker_key_v1';

/** 海阔 17 类 ￥xxx￥ 导入协议与官方源码扩展标识（全角 ￥ / 半角 $ 均兼容） */
const HIKER_IMPORT_MARKER_RE: RegExp =
  /[￥$](home_rule_url|home_rule_v2|home_rule|search_engine_url|search_engine_v2|js_url|ad_url_rule|ad_subscribe_url|ad_block_url|bookmark_url|bookmark|file_url|fast_play_urls|xt_dialog_rules|home_sub|publish_account|publish|page_detail|projection_screen|xiu_tan|require_url|web-proxy)[￥$]/;

/** 是否为海阔 ￥xxx￥ 导入协议或 @import=js: 剪贴板口令文本 */
export function isHikerProtocolText(text: string): boolean {
  return HIKER_IMPORT_MARKER_RE.test(text) || text.includes('@import=js:');
}

/** 根据地址形态推断线路类型；用户显式选择的类型优先 */
export function detectConfigLineKind(url: string): string {
  const t: string = url.trim();
  if (/^云[56]oooole\/[A-Za-z0-9]+/i.test(t)
    || /^https?:\/\/cmd\.im\/[A-Za-z0-9]+/i.test(t)
    || /^(https?:\/\/)?pasteme\.tyrantg\.com\/xxxxxx\/[A-Za-z0-9]+/i.test(t)
    || /^base64:\/\/@/i.test(t)
    || isHikerProtocolText(t)
    || /^hiker:[0-9a-f]{16}$/i.test(t)
    || /\.hkzip(\?.*)?$/i.test(t)
    || /\.hk小程序\.zip(\?.*)?$/i.test(t)) {
    return LINE_KIND_HIKER;
  }
  // 直接粘贴的海阔规则 JSON：含海阔专有字段
  if (t.startsWith('{') || t.startsWith('[')) {
    if (t.includes('"find_rule"') || t.includes('"searchFind"') || t.includes('"home_rule"')
      || t.includes('"class_name"') || t.includes('"detail_find_rule"')) {
      return LINE_KIND_HIKER;
    }
    return LINE_KIND_TVBOX;
  }
  if (/\.js\.md5(\?.*)?$/i.test(t) || /\.js(\?.*)?$/i.test(t)) return LINE_KIND_CATVOD;
  if (isLocalPyAddress(t)) return LINE_KIND_PY;
  return LINE_KIND_TVBOX;
}

/** 当前激活线路类型（tvbox / catvod / hiker） */
export function getActiveLineKind(): string {
  const k: string = PreferencesUtil.getSync(KEY_ACTIVE_KIND, LINE_KIND_TVBOX).trim();
  if (k === LINE_KIND_CATVOD || k === LINE_KIND_HIKER) return k;
  return LINE_KIND_TVBOX;
}

/** 当前激活的海阔规则 key（仅 kind=hiker 时有意义） */
export function getActiveHikerKey(): string {
  return PreferencesUtil.getSync(KEY_ACTIVE_HIKER, '').trim();
}

/** 设置激活线路；切回 TVBox/猫源时清空 hikerKey，保证互斥 */
export async function setActiveLine(kind: string, hikerKey: string = ''): Promise<void> {
  const k: string = kind === LINE_KIND_CATVOD || kind === LINE_KIND_HIKER ? kind : LINE_KIND_TVBOX;
  await PreferencesUtil.put(KEY_ACTIVE_KIND, k);
  await PreferencesUtil.put(KEY_ACTIVE_HIKER, k === LINE_KIND_HIKER ? hikerKey.trim() : '');
}

/** 默认名称：取地址最后一个文件名（不含后缀），去 query/fragment 并解码 URI */
export function defaultLineName(url: string): string {
  const trimmed: string = url.trim();
  if (trimmed.length === 0) return '未命名线路';
  if (/^hiker:[0-9a-f]{16}$/i.test(trimmed)) return '海阔规则';
  let s: string = trimmed.split('#')[0].split('?')[0];
  while (s.endsWith('/')) { s = s.substring(0, s.length - 1); }
  const parts: string[] = s.split('/');
  let last: string = parts.length > 0 ? parts[parts.length - 1] : trimmed;
  try { last = decodeURIComponent(last); } catch (_e) { /* keep raw */ }
  // .js.md5 是猫源整包入口，整段作为复合后缀去掉
  if (/\.js\.md5$/i.test(last)) {
    last = last.replace(/\.js\.md5$/i, '');
  } else {
    const dot: number = last.lastIndexOf('.');
    if (dot > 0 && dot < last.length - 1) { last = last.substring(0, dot); }
  }
  return last.length > 0 ? last : (parts.length >= 2 ? parts[parts.length - 2] : '未命名线路');
}

/** 说明性标题行：小程序：xxx、名称：xxx 等（分享文本整段粘贴时常跟在口令下一行） */
function isConfigCaptionLine(line: string): boolean {
  return /^(小程序|名称|备注|说明|标题|包名|来源|分组|频道)\s*[:：]/i.test(line);
}

/** 粗判是否像一条真实配置地址/口令，用于区分说明文字 */
function looksLikeConfigAddress(line: string): boolean {
  return line.startsWith('{') || line.startsWith('[')
    || line.indexOf('://') >= 0 || /^云[56]oooole\//i.test(line)
    || line.indexOf('￥') >= 0 || /^hiker:/i.test(line);
}

/**
 * 规范化用户粘贴的配置地址：剔除「小程序：xxx」等说明行。
 * 海阔两行式口令（第一行云口令、第二行小程序名称）只保留第一行做解析与记录。
 * 多行 TVBox / 猫源配置地址不受影响。
 */
export function normalizeConfigAddress(raw: string): string {
  const src: string = raw === undefined || raw === null ? '' : raw;
  // @import=js: 的 input 在标记前一行，必须保留原始换行与整段文本
  if (src.includes('@import=js:')) return src.trim();
  const lines: string[] = src.split(/\r?\n/).map((s: string): string => s.trim())
    .filter((s: string): boolean => s.length > 0);
  if (lines.length === 0) return '';
  const first: string = lines[0];
  const firstIsHiker: boolean = detectConfigLineKind(first) === LINE_KIND_HIKER;
  const kept: string[] = [first];
  for (let i = 1; i < lines.length; i++) {
    const t: string = lines[i];
    if (isConfigCaptionLine(t)) continue;
    if (firstIsHiker && !looksLikeConfigAddress(t)) continue;
    kept.push(t);
  }
  return kept.join('\n');
}

/** 构造一条线路：显式类型优先，否则按地址形态推断 */
export function createConfigLine(url: string, customName?: string, kind?: string): ConfigLine {
  const u: string = normalizeConfigAddress(url);
  const nm: string = customName !== undefined ? customName.trim() : '';
  let k: string = kind !== undefined ? kind.trim() : '';
  if (k === LINE_KIND_AUTO || (k !== LINE_KIND_CATVOD && k !== LINE_KIND_HIKER && k !== LINE_KIND_PY)) {
    k = detectConfigLineKind(u);
  }
  return { url: u, name: nm.length > 0 ? nm : defaultLineName(u), kind: k };
}

/** 读取线路列表；旧格式首次读取时自动迁移 */
export function loadConfigLines(): ConfigLine[] {
  const raw: string = PreferencesUtil.getSync(KEY_LINES, '');
  if (raw.length > 0) {
    try {
      const arr: ConfigLine[] = JSON.parse(raw) as ConfigLine[];
      const out: ConfigLine[] = [];
      for (const item of arr) {
        const u: string = String(item.url || '').trim();
        if (u.length === 0) continue;
        if (out.some((x: ConfigLine): boolean => x.url === u)) continue;
        out.push(createConfigLine(u, String(item.name || ''), String(item.kind || '')));
      }
      return out;
    } catch (_e) { /* 迁移旧格式 */ }
  }
  const out: ConfigLine[] = [];
  const oldRaw: string = PreferencesUtil.getSync(KEY_OLD_HISTORY, '');
  const namesRaw: string = PreferencesUtil.getSync(KEY_OLD_NAMES, '');
  let names: Record<string, string> = {};
  if (namesRaw.length > 0) {
    try { names = JSON.parse(namesRaw) as Record<string, string>; } catch (_e) { names = {}; }
  }
  if (oldRaw.length > 0) {
    try {
      const arr: string[] = JSON.parse(oldRaw) as string[];
      for (const u of arr) {
        const t: string = String(u ?? '').trim();
        if (t.length === 0 || out.some((x: ConfigLine): boolean => x.url === t)) continue;
        out.push(createConfigLine(t, String(names[t] || '')));
      }
    } catch (_e) { /* empty */ }
  }
  return out;
}

/** 写入线路列表，并同步旧键（ApiConfig 备用地址自动切换依赖 config_history） */
export async function saveConfigLines(lines: ConfigLine[]): Promise<void> {
  const out: ConfigLine[] = [];
  const urls: string[] = [];
  const names: Record<string, string> = {};
  for (const l of lines) {
    if (l.url.length === 0 || out.some((x: ConfigLine): boolean => x.url === l.url)) continue;
    const item: ConfigLine = createConfigLine(l.url, l.name, l.kind);
    out.push(item);
    urls.push(item.url);
    names[item.url] = item.name;
  }
  await PreferencesUtil.put(KEY_LINES, JSON.stringify(out));
  await PreferencesUtil.put(KEY_OLD_HISTORY, JSON.stringify(urls));
  await PreferencesUtil.put(KEY_OLD_NAMES, JSON.stringify(names));
}

/** 读取全部线路检测记录（按线路地址索引） */
export function loadLineScanRecords(): Record<string, LineScanRecord> {
  const raw: string = PreferencesUtil.getSync(KEY_RECORDS, '');
  if (raw.length === 0) return {};
  try { return JSON.parse(raw) as Record<string, LineScanRecord>; } catch (_e) { return {}; }
}

/** 取某线路最近一次检测结果；无记录返回 null */
export function getLineScanRecord(url: string): LineScanRecord | null {
  const all: Record<string, LineScanRecord> = loadLineScanRecords();
  const rec: LineScanRecord | undefined = all[url];
  return rec !== undefined && rec.scannedAt > 0 ? rec : null;
}

/** 保存某线路检测结果 */
export async function putLineScanRecord(url: string, rec: LineScanRecord): Promise<void> {
  const all: Record<string, LineScanRecord> = loadLineScanRecords();
  all[url] = rec;
  await PreferencesUtil.put(KEY_RECORDS, JSON.stringify(all));
}

/** 清除某线路历史检测结果（用户选择重新检测时调用） */
export async function deleteLineScanRecord(url: string): Promise<void> {
  const all: Record<string, LineScanRecord> = loadLineScanRecords();
  if (all[url] === undefined) return;
  const next: Record<string, LineScanRecord> = {};
  for (const k of Object.keys(all)) {
    if (k !== url) { next[k] = all[k]; }
  }
  await PreferencesUtil.put(KEY_RECORDS, JSON.stringify(next));
}

/** 读取仍有效的源超时熔断（sourceKey -> openUntil），跨轮检测/重启保留 */
export function loadSiteCooldowns(): Map<string, number> {
  const now: number = Date.now();
  const out: Map<string, number> = new Map<string, number>();
  try {
    const raw: string = PreferencesUtil.getSync(KEY_COOLDOWN, '');
    if (raw.length === 0) return out;
    const obj: Record<string, number> = JSON.parse(raw) as Record<string, number>;
    for (const k of Object.keys(obj)) {
      const until: number = Number(obj[k]);
      if (Number.isFinite(until) && until > now) out.set(k, until);
    }
  } catch (_e) {}
  return out;
}

/** 保存源超时熔断（丢弃已过期项） */
export async function saveSiteCooldowns(map: Map<string, number>): Promise<void> {
  const now: number = Date.now();
  const obj: Record<string, number> = {};
  map.forEach((until: number, k: string): void => {
    if (until > now) obj[k] = until;
  });
  try {
    await PreferencesUtil.put(KEY_COOLDOWN, JSON.stringify(obj));
  } catch (_e) {}
}

/** 格式化检测时间：YYYY-MM-DD HH:mm */
export function formatScanTime(ts: number): string {
  if (ts <= 0) return '未知时间';
  const d: Date = new Date(ts);
  const pad: (n: number) => string = (n: number): string => n < 10 ? '0' + n.toString() : n.toString();
  return d.getFullYear().toString() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()) +
    ' ' + pad(d.getHours()) + ':' + pad(d.getMinutes());
}

/** 格式化距今时距：刚刚 / X 分钟前 / X 小时前 / X 天前 */
export function formatScanAge(ts: number): string {
  const diff: number = Math.max(0, Date.now() - ts);
  const days: number = Math.floor(diff / 86400000);
  if (days >= 1) return days.toString() + ' 天前';
  const hours: number = Math.floor(diff / 3600000);
  if (hours >= 1) return hours.toString() + ' 小时前';
  const mins: number = Math.floor(diff / 60000);
  return mins >= 1 ? mins.toString() + ' 分钟前' : '刚刚';
}
