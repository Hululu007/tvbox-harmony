/**
 * 配置线路元数据与检测结果持久化
 *
 * 每条线路记录 url / name：
 * - name 默认取地址最后一个文件名（不含后缀），配置地址时弹窗由用户命名；
 * - 不保存线路类型：无法从地址准确判定单仓/多仓与实际运行态，避免误导用户。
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

/** 默认名称：取地址最后一个文件名（不含后缀），去 query/fragment 并解码 URI */
export function defaultLineName(url: string): string {
  const trimmed: string = url.trim();
  if (trimmed.length === 0) return '未命名线路';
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

function makeLine(url: string, customName?: string): ConfigLine {
  const u: string = url.trim();
  const nm: string = customName !== undefined ? customName.trim() : '';
  return { url: u, name: nm.length > 0 ? nm : defaultLineName(u) };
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
        out.push(makeLine(u, String(item.name || '')));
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
        out.push(makeLine(t, String(names[t] || '')));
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
    const item: ConfigLine = makeLine(l.url, l.name);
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
