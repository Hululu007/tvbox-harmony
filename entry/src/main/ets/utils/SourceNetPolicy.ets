/**
 * 源站请求统一策略（阶段 1：仅控制面，不改传输层）
 *
 * 职责：
 *  - GitHub 镜像站点配置与候选生成（唯一真源，HttpUtil 委托本模块）
 *  - 镜像主机级熔断：连续失败的镜像节点短暂冷却，避免每轮下载重复撞死节点
 *  - 源站主机观测：记录失败次数供诊断，默认不阻断请求（避免共享 CDN 误杀）
 *  - 检测期超时预算状态：与 SettingsPage 的 qjs.setTimeouts 同步
 *  - 可选开关 mirror_race_for_all：非竞速入口是否也改用竞速（默认关闭，保持原行为）
 */
import { url } from '@kit.ArkTS';
import { PreferencesUtil } from './PreferencesUtil';

const MIRROR_ENABLED_KEY: string = 'mirror_enabled';
const MIRROR_SITES_KEY: string = 'mirror_sites';
const DEFAULT_MIRROR_SITES: string = 'https://gh-proxy.com/\nhttps://gitproxy.click/';
const MIRROR_RACE_ALL_KEY: string = 'mirror_race_for_all';

const GITHUB_HOSTS: string[] = [
  'raw.githubusercontent.com', 'github.com', 'gist.githubusercontent.com',
  'codeload.github.com', 'objects.githubusercontent.com',
  'githubusercontent.com', 'github.io'
];

/** 镜像主机连续失败达到阈值后熔断 */
const MIRROR_FAIL_THRESHOLD: number = 3;
const MIRROR_OPEN_MS: number = 120000;
/** 观测表上限，超出时先清理过期/成功项 */
const MAX_TRACKED_HOSTS: number = 512;

interface HostState {
  fails: number;
  openUntil: number;
  lastMs: number;
}

const mirrorStates: Map<string, HostState> = new Map();
const originStates: Map<string, HostState> = new Map();
let detectMode: boolean = false;

/** 是否为 GitHub 系域名（含子域） */
export function isGithubUrl(raw: string): boolean {
  try {
    const h: string = url.URL.parseURL(raw.trim()).hostname.toLowerCase();
    for (const host of GITHUB_HOSTS) {
      if (h === host || h.endsWith('.' + host)) return true;
    }
    return false;
  } catch (_e) {
    return false;
  }
}

/** 读取用户配置的镜像站点（一行一个），已开启时返回；未开启或空返回 [] */
export function getMirrorSites(): string[] {
  try {
    if (!PreferencesUtil.getBoolSync(MIRROR_ENABLED_KEY, true)) return [];
    const raw: string = PreferencesUtil.getSync(MIRROR_SITES_KEY, DEFAULT_MIRROR_SITES);
    const out: string[] = [];
    for (const line of raw.split(/[\r\n]+/)) {
      let s: string = line.trim();
      if (s.length === 0) continue;
      if (!s.startsWith('http://') && !s.startsWith('https://')) s = 'https://' + s;
      if (!s.endsWith('/')) s += '/';
      if (out.indexOf(s) < 0) out.push(s);
    }
    return out;
  } catch (_e) {
    return [];
  }
}

/** 为 GitHub URL 生成镜像地址（开关关闭时为空数组；不做熔断过滤，交由 downloadCandidates） */
export function mirrorCandidates(raw: string): string[] {
  if (!isGithubUrl(raw)) return [];
  return getMirrorSites().map((base: string): string => base + raw);
}

/** 提取 hostname，失败返回空串 */
export function hostOf(raw: string): string {
  try {
    return url.URL.parseURL(raw.trim()).hostname.toLowerCase();
  } catch (_e) {
    return '';
  }
}

function pruneIfNeeded(map: Map<string, HostState>): void {
  if (map.size <= MAX_TRACKED_HOSTS) return;
  const now: number = Date.now();
  for (const k of Array.from(map.keys())) {
    const st: HostState | undefined = map.get(k);
    if (st === undefined) continue;
    if (st.openUntil <= now && st.fails === 0) map.delete(k);
  }
  while (map.size > MAX_TRACKED_HOSTS) {
    const first: string | undefined = map.keys().next().value;
    if (first === undefined) break;
    map.delete(first);
  }
}

/** 镜像主机是否处于熔断冷却中 */
export function isMirrorCooling(host: string): boolean {
  const h: string = host.trim().toLowerCase();
  if (h.length === 0) return false;
  const st: HostState | undefined = mirrorStates.get(h);
  if (st === undefined) return false;
  const now: number = Date.now();
  if (st.openUntil > now) return true;
  mirrorStates.delete(h);
  return false;
}

/** 记录镜像请求结果：成功清零，连续失败达到阈值后熔断 */
export function recordMirrorResult(urlOrHost: string, ok: boolean): void {
  const h: string = hostOf(urlOrHost) || urlOrHost.trim().toLowerCase();
  if (h.length === 0) return;
  if (ok) {
    mirrorStates.delete(h);
    return;
  }
  const now: number = Date.now();
  const prev: HostState | undefined = mirrorStates.get(h);
  const fails: number = (prev !== undefined && now - prev.lastMs < 60000 ? prev.fails : 0) + 1;
  const openUntil: number = fails >= MIRROR_FAIL_THRESHOLD ? now + MIRROR_OPEN_MS : 0;
  mirrorStates.set(h, { fails: fails, openUntil: openUntil, lastMs: now });
  pruneIfNeeded(mirrorStates);
}

/** 源站主机观测（默认不阻断请求，避免一个 CDN 下多源被误杀） */
export function recordOriginResult(urlOrHost: string, ok: boolean): void {
  const h: string = hostOf(urlOrHost) || urlOrHost.trim().toLowerCase();
  if (h.length === 0) return;
  if (ok) {
    originStates.delete(h);
    return;
  }
  const now: number = Date.now();
  const prev: HostState | undefined = originStates.get(h);
  originStates.set(h, {
    fails: (prev !== undefined && now - prev.lastMs < 60000 ? prev.fails : 0) + 1,
    openUntil: 0,
    lastMs: now
  });
  pruneIfNeeded(originStates);
}

/** 生成下载候选：过滤熔断中的镜像，直连始终保留兜底 */
export function downloadCandidates(raw: string): string[] {
  const mirrors: string[] = mirrorCandidates(raw);
  const out: string[] = [];
  for (const m of mirrors) {
    if (!isMirrorCooling(hostOf(m))) out.push(m);
  }
  out.push(raw);
  return out;
}

/** 清空熔断与观测状态（用户主动检测、修改镜像站点时调用） */
export function resetHostBreakers(): void {
  mirrorStates.clear();
  originStates.clear();
}

/** 检测期状态：与 SettingsPage 的 qjs.setTimeouts 同步 */
export function setDetectMode(active: boolean): void {
  detectMode = active;
}

export function isDetectMode(): boolean {
  return detectMode;
}

/** 检测期建议 HTTP 超时（毫秒），供策略诊断与后续阶段 2 使用 */
export function detectHttpTimeoutMs(): number {
  return detectMode ? 2500 : 12000;
}

/** 非竞速入口是否也走竞速（默认关闭，保持原有串行镜像回退行为） */
export function mirrorRaceForAll(): boolean {
  try {
    return PreferencesUtil.getBoolSync(MIRROR_RACE_ALL_KEY, false);
  } catch (_e) {
    return false;
  }
}

/** 诊断摘要：熔断中的镜像数 + 连续失败源主机 Top */
export function policySummary(): string {
  const cooling: string[] = [];
  mirrorStates.forEach((st: HostState, k: string): void => {
    if (st.openUntil > Date.now()) cooling.push(k + '(' + st.fails + ')');
  });
  const hot: string[] = [];
  originStates.forEach((st: HostState, k: string): void => {
    if (st.fails >= 3) hot.push(k + '(' + st.fails + ')');
  });
  return 'mirrorCooling=' + cooling.length + (cooling.length > 0 ? '[' + cooling.join(',') + ']' : '')
    + ' originFails=' + hot.length + (hot.length > 0 ? '[' + hot.join(',') + ']' : '');
}
