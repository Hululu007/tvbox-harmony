/**
 * MagnetTrackerService.ets —— 磁力 Tracker 列表每日更新。
 *
 * 数据源：https://tracker.adysec.com/trackers_best.txt（公开活跃 tracker 列表）。
 * 策略：每天最多自动更新一次；手动更新随时可用；更新成功后落盘到
 *       filesDir/torrents/trackers.txt 并下发 native 引擎，新建任务与已有任务都会使用。
 */
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { buffer } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import { PreferencesUtil, getInjectedContext } from '../utils/PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';
import * as MagnetEngine from '../api/MagnetEngine';

export const TRACKER_SOURCE_URL: string = 'https://tracker.adysec.com/trackers_best.txt';
/**
 * 默认订阅源（多镜像并发，任一可访问即可完成更新）。
 * 国内网络下 GitHub raw / 境外 CDN 常不可达，因此优先放国内可直连的镜像：
 * - XIU2 每日精选 best.txt（国内维护、按可用性筛选）的 gitee / gitcode 镜像与官方 CDN
 * - adysec 列表作为兜底
 */
export const TRACKER_DEFAULT_SOURCES: string[] = [
  'https://gitee.com/bitcomet-post-bar/XIU2sTrackersList/raw/main/trackerlist/best.txt',
  'https://raw.gitcode.com/bitcomet-post-bar/XIU2sTrackersList/raw/main/trackerlist/best.txt',
  'https://cf.trackerslist.com/best.txt',
  TRACKER_SOURCE_URL
];
const PREF_LAST_SYNC: string = 'magnet_tracker_last_sync';
const PREF_COUNT: string = 'magnet_tracker_count';
const PREF_URLS: string = 'magnet_tracker_urls';
const TRACKER_FILE_NAME: string = 'trackers.txt';
const SYNC_INTERVAL_MS: number = 24 * 60 * 60 * 1000;
const RETRY_GUARD_MS: number = 10 * 60 * 1000;
const MIN_VALID_TRACKERS: number = 3;
/** 上限 200：源文件约 330 条（http/https 在前、udp 在后），优先保留前 200 条兼顾移动网络可用性 */
const MAX_TRACKERS: number = 200;
const MAX_SUBSCRIPTIONS: number = 8;
const REVISION_KEY: string = 'magnetTrackerRevision';
const USER_AGENT: string = 'Mozilla/5.0 (Linux; HarmonyOS) tvbox-harmony/magnet-tracker';

export interface MagnetTrackerStatus {
  count: number;
  lastSyncMs: number;
}

export interface MagnetTrackerUpdateResult {
  ok: boolean;
  count: number;
  message: string;
}

export interface TrackerSubscriptionParse {
  urls: string[];
  invalid: string[];
}

interface TrackerSourceResult {
  ok: boolean;
  list: string[];
  error: string;
}

const LOG_TAG: string = 'MagnetTracker';

export class MagnetTrackerService {
  private static instance: MagnetTrackerService | null = null;
  private updating: boolean = false;
  private lastAttemptMs: number = 0;

  static getInstance(): MagnetTrackerService {
    if (MagnetTrackerService.instance === null) {
      MagnetTrackerService.instance = new MagnetTrackerService();
    }
    return MagnetTrackerService.instance;
  }

  isUpdating(): boolean {
    return this.updating;
  }

  private resolveContext(ctx?: common.UIAbilityContext): common.UIAbilityContext | null {
    if (ctx !== undefined && ctx !== null) return ctx;
    const injected: common.UIAbilityContext | null = getInjectedContext();
    if (injected !== null) return injected;
    try {
      return getContext() as common.UIAbilityContext;
    } catch (_e) {
      return null;
    }
  }

  private rootDir(ctx?: common.UIAbilityContext): string {
    const c: common.UIAbilityContext | null = this.resolveContext(ctx);
    return c === null ? '' : c.filesDir + '/torrents';
  }

  private trackerPath(ctx?: common.UIAbilityContext): string {
    const dir: string = this.rootDir(ctx);
    return dir.length === 0 ? '' : dir + '/' + TRACKER_FILE_NAME;
  }

  /**
   * 按协议/域名类型分层抽样，避免源文件把 http 排在前面导致前 200 条全是裸 IP HTTP、完全没有 UDP/HTTPS。
   * 四个桶（https、域名 http、udp、裸 IP http）每轮各取 1 条轮询合并，保持 200 条总数上限。
   */
  private parseTrackers(text: string): string[] {
    const https: string[] = [];
    const httpDomain: string[] = [];
    const udp: string[] = [];
    const httpIp: string[] = [];
    const seen: Set<string> = new Set<string>();
    const tokens: string[] = (text ?? '').replace(/\r/g, '\n').split(/[\n,;\t ]+/);
    for (const raw of tokens) {
      const line: string = raw.trim();
      if (line.length < 10 || line.length > 512 || line.startsWith('#')) continue;
      if (!/^(udp|https?):\/\/\S+$/i.test(line)) continue;
      if (seen.has(line)) continue;
      seen.add(line);
      if (/^https:\/\//i.test(line)) https.push(line);
      else if (/^udp:\/\//i.test(line)) udp.push(line);
      else if (/^http:\/\/\d+\.\d+\.\d+\.\d+/i.test(line)) httpIp.push(line);
      else httpDomain.push(line);
    }
    const buckets: string[][] = [https, httpDomain, udp, httpIp];
    const idx: number[] = [0, 0, 0, 0];
    const out: string[] = [];
    let anyProgress: boolean = true;
    while (anyProgress && out.length < MAX_TRACKERS) {
      anyProgress = false;
      for (let b: number = 0; b < buckets.length && out.length < MAX_TRACKERS; b++) {
        const list: string[] = buckets[b];
        if (idx[b] < list.length) {
          out.push(list[idx[b]]);
          idx[b]++;
          anyProgress = true;
        }
      }
    }
    return out;
  }

  private readSavedTrackers(ctx?: common.UIAbilityContext): string[] {
    const path: string = this.trackerPath(ctx);
    if (path.length === 0) return [];
    try {
      if (!fileIo.accessSync(path)) return [];
      const text: string = fileIo.readTextSync(path);
      return this.parseTrackers(text);
    } catch (_e) {
      return [];
    }
  }

  private writeSavedTrackers(ctx: common.UIAbilityContext | null, list: string[]): boolean {
    if (ctx === null) return false;
    const dir: string = ctx.filesDir + '/torrents';
    const path: string = dir + '/' + TRACKER_FILE_NAME;
    const tmpPath: string = path + '.tmp';
    try {
      if (!fileIo.accessSync(dir)) fileIo.mkdirSync(dir, true);
      const text: string = list.join('\n') + '\n';
      const f: fileIo.File = fileIo.openSync(tmpPath,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, buffer.from(text, 'utf8').buffer);
      } finally {
        fileIo.closeSync(f);
      }
      // 先写临时文件再重命名，避免写一半被杀留下空/半截 trackers.txt
      try {
        fileIo.renameSync(tmpPath, path);
      } catch (_eRename) {
        try { fileIo.unlinkSync(tmpPath); } catch (_eUnlink) {}
        return false;
      }
      return true;
    } catch (_e) {
      try { if (fileIo.accessSync(tmpPath)) fileIo.unlinkSync(tmpPath); } catch (_eTmp) {}
      return false;
    }
  }

  /**
   * 清除磁力数据时重置 Tracker 状态：清掉同步时间/数量（可选清订阅源），
   * 避免 24h 内误判“已同步”而不再拉取活跃 Tracker。
   */
  async resetForClear(includeUrls: boolean): Promise<void> {
    const keys: string[] = [PREF_LAST_SYNC, PREF_COUNT];
    if (includeUrls) keys.push(PREF_URLS);
    try {
      await PreferencesUtil.deleteKeys(keys);
    } catch (_ePref) {}
    try {
      AppStorage.setOrCreate<number>(REVISION_KEY, Date.now());
    } catch (_eRev) {}
  }

  /** 解析用户填写的订阅地址文本（每行一个 http/https 地址） */
  parseSubscriptionInput(text: string): TrackerSubscriptionParse {
    const urls: string[] = [];
    const invalid: string[] = [];
    const seen: Set<string> = new Set<string>();
    const lines: string[] = (text ?? '').replace(/\r/g, '\n').split('\n');
    for (const raw of lines) {
      const line: string = raw.trim();
      if (line.length === 0 || line.startsWith('#')) continue;
      if (line.length > 512 || !/^https?:\/\/\S+$/i.test(line)) {
        invalid.push(line);
        continue;
      }
      if (seen.has(line)) continue;
      seen.add(line);
      urls.push(line);
      if (urls.length >= MAX_SUBSCRIPTIONS) break;
    }
    return { urls: urls, invalid: invalid };
  }

  /** 当前生效的订阅源列表；未配置或留空时使用默认多镜像订阅源 */
  getSubscriptionUrls(): string[] {
    try {
      const raw: string = PreferencesUtil.getSync(PREF_URLS, '');
      const parsed: TrackerSubscriptionParse = this.parseSubscriptionInput(raw);
      if (parsed.urls.length > 0) return parsed.urls;
    } catch (_e) {}
    return TRACKER_DEFAULT_SOURCES.slice();
  }

  /** 保存订阅源；传入空数组或与默认源完全一致时恢复为默认订阅源 */
  async setSubscriptionUrls(urls: string[]): Promise<boolean> {
    try {
      const isDefault: boolean = urls.length === 0 ||
        (urls.length === TRACKER_DEFAULT_SOURCES.length &&
          urls.every((u: string, i: number): boolean => u === TRACKER_DEFAULT_SOURCES[i]));
      return await PreferencesUtil.put(PREF_URLS, isDefault ? '' : urls.join('\n'));
    } catch (_e) {
      return false;
    }
  }

  /** 读取本地缓存的 tracker 列表并同步到 native（引擎初始化时、发起任务前调用） */
  applySavedToEngine(ctx?: common.UIAbilityContext): number {
    const list: string[] = this.readSavedTrackers(ctx);
    if (list.length === 0) return 0;
    return MagnetEngine.setTrackers(list.join('\n'));
  }

  status(ctx?: common.UIAbilityContext): MagnetTrackerStatus {
    const lastSyncMs: number = Number(PreferencesUtil.getSync(PREF_LAST_SYNC, '0')) || 0;
    let count: number = Number(PreferencesUtil.getSync(PREF_COUNT, '0')) || 0;
    if (count <= 0) count = this.readSavedTrackers(ctx).length;
    return { count: count, lastSyncMs: lastSyncMs };
  }

  private async fetchText(url: string): Promise<string> {
    const req: http.HttpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await req.request(url, {
        method: http.RequestMethod.GET,
        header: { 'User-Agent': USER_AGENT, 'Accept': 'text/plain,*/*' },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 10000,
        readTimeout: 25000,
        usingCache: false
      });
      if (resp.responseCode !== 200) {
        throw new Error('HTTP ' + resp.responseCode);
      }
      if (typeof resp.result !== 'string') {
        throw new Error('响应格式异常');
      }
      return resp.result as string;
    } finally {
      req.destroy();
    }
  }

  /** 合并多个订阅源的 tracker：按来源轮询取条目并去重，避免第一个源占满全部配额 */
  private mergeSources(lists: string[][]): string[] {
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    let maxLen: number = 0;
    for (const list of lists) {
      if (list.length > maxLen) maxLen = list.length;
    }
    let idx: number = 0;
    while (idx < maxLen && out.length < MAX_TRACKERS) {
      let progressed: boolean = false;
      for (const list of lists) {
        if (idx >= list.length) continue;
        progressed = true;
        const item: string = list[idx];
        if (!seen.has(item)) {
          seen.add(item);
          out.push(item);
          if (out.length >= MAX_TRACKERS) break;
        }
      }
      if (!progressed) break;
      idx++;
    }
    return out;
  }

  /** 拉取单个订阅源并解析；订阅源响应可能较慢或被限流，失败时自动重试一次 */
  private async fetchSource(url: string): Promise<TrackerSourceResult> {
    let lastErr: string = '';
    for (let attempt: number = 0; attempt < 2; attempt++) {
      if (attempt > 0) {
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, 1000);
        });
      }
      try {
        const text: string = await this.fetchText(url);
        const list: string[] = this.parseTrackers(text);
        if (list.length < MIN_VALID_TRACKERS) {
          lastErr = '可用 Tracker 过少';
          continue;
        }
        return { ok: true, list: list, error: '' };
      } catch (e) {
        lastErr = e instanceof Error ? e.message : '网络异常';
      }
    }
    hilog.warn(0x0007, LOG_TAG, 'fetch source failed: %{public}s', lastErr);
    return { ok: false, list: [], error: lastErr.length > 0 ? lastErr : '网络异常' };
  }

  /** 立即从所有订阅源并发拉取活跃 tracker，保存并应用到 native 引擎 */
  async updateNow(ctx?: common.UIAbilityContext): Promise<MagnetTrackerUpdateResult> {
    const c: common.UIAbilityContext | null = this.resolveContext(ctx);
    if (this.updating) {
      return { ok: false, count: this.status(c === null ? undefined : c).count, message: '正在更新中，请稍候' };
    }
    if (c === null) {
      return { ok: false, count: 0, message: '无法获取应用目录' };
    }
    this.updating = true;
    this.lastAttemptMs = Date.now();
    try {
      const sources: string[] = this.getSubscriptionUrls();
      const jobs: Promise<TrackerSourceResult>[] = [];
      for (const url of sources) {
        jobs.push(this.fetchSource(url));
      }
      const results: TrackerSourceResult[] = await Promise.all(jobs);
      const lists: string[][] = [];
      let firstErr: string = '';
      let failedSources: number = 0;
      for (const r of results) {
        if (r.ok && r.list.length > 0) {
          lists.push(r.list);
        } else {
          failedSources++;
          if (firstErr.length === 0) firstErr = r.error;
        }
      }
      if (lists.length === 0) {
        throw new Error(firstErr.length > 0 ? firstErr : '未获取到有效 Tracker');
      }
      const merged: string[] = this.mergeSources(lists);
      if (merged.length < MIN_VALID_TRACKERS) {
        throw new Error('返回的可用 Tracker 过少');
      }
      const applied: number = MagnetEngine.setTrackers(merged.join('\n'));
      const saved: boolean = this.writeSavedTrackers(c, merged);
      if (!saved && applied <= 0) {
        throw new Error('保存 Tracker 列表失败');
      }
      const now: number = Date.now();
      PreferencesUtil.put(PREF_LAST_SYNC, String(now)).catch((): void => {});
      PreferencesUtil.put(PREF_COUNT, String(merged.length)).catch((): void => {});
      AppStorage.setOrCreate<number>(REVISION_KEY, now);
      hilog.info(0x0007, LOG_TAG, 'tracker update ok count=%{public}d failedSources=%{public}d', merged.length, failedSources);
      let msg: string = '已更新 ' + merged.length + ' 个活跃 Tracker';
      if (failedSources > 0) msg += '（' + failedSources + ' 个订阅源失败）';
      return { ok: true, count: merged.length, message: msg };
    } catch (e) {
      const msg: string = e instanceof Error ? e.message : '网络异常';
      hilog.warn(0x0007, LOG_TAG, 'tracker update failed: %{public}s', msg);
      return { ok: false, count: this.status(c).count, message: 'Tracker 更新失败：' + msg };
    } finally {
      this.updating = false;
    }
  }

  /** 每天自动更新一次；失败后 10 分钟内不重复尝试，避免频繁联网 */
  async maybeAutoUpdate(ctx?: common.UIAbilityContext): Promise<boolean> {
    if (this.updating) return false;
    const c: common.UIAbilityContext | null = this.resolveContext(ctx);
    if (c === null) return false;
    const st: MagnetTrackerStatus = this.status(c);
    const now: number = Date.now();
    if (st.lastSyncMs > 0 && now - st.lastSyncMs < SYNC_INTERVAL_MS) return false;
    if (this.lastAttemptMs > 0 && now - this.lastAttemptMs < RETRY_GUARD_MS) return false;
    const res: MagnetTrackerUpdateResult = await this.updateNow(c);
    return res.ok;
  }
}
