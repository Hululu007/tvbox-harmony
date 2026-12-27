/**
 * LineScanService —— 线路切换后的共享源检测 / 历史结果回放服务。
 *
 * 设置页与首页「线路切换」面板共用本服务，保证两条入口在
 * 「是否重新检测该线路」询问、全源检测、历史结果回放、
 * 白名单 / 最快源 / 耗时 / 检测记录落盘上的行为完全一致。
 */
import { promptAction } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import qjs from 'libqjs_napi.so';
import { getApiConfig, isPyApi } from '../api/ApiConfig';
import { SourceViewModel, HomeRecommendMode } from '../viewmodel/SourceViewModel';
import { SourceBean } from '../model/SourceBean';
import { HomeResult } from '../model/Movie';
import { SortData } from '../model/MovieSort';
import {
  ParseRecord, getSourceRecords, recordFail, decideHiddenKeys, restoreRecords
} from '../api/ParseDiagnostic';
import { deviceScanCapacity, engineWeightForApi, weightedSortKeys, WeightedSlotPool } from '../utils/SearchCapacity';
import { setDetectMode, resetHostBreakers, policySummary } from '../utils/SourceNetPolicy';
import { SourceStage } from '../api/SourceStage';
import { saveSourceScanCosts, replaceSourceScanCosts } from '../utils/SourceScanCost';
import {
  LineScanRecord, getLineScanRecord, putLineScanRecord, deleteLineScanRecord,
  loadSiteCooldowns, saveSiteCooldowns, formatScanTime, formatScanAge
} from '../utils/ConfigLineStore';
import { appendCrashLog } from '../utils/CrashLog';
import { formatError } from '../utils/HttpUtil';

export interface SiteBreakerState {
  timeouts: number;
  openUntil: number;
}

interface ToastOptions {
  message: string;
  duration?: number;
}

/** 设置页注入的 UI 同步回调；首页切换面板只需默认提示，无需注入 */
export interface LineScanUiHooks {
  syncState?: (svc: LineScanService) => void;
  refreshStatusListNow?: () => void;
  refreshOneStatus?: (key: string, forceOk: boolean | null) => void;
  onReplayDone?: () => void;
  onScanDone?: () => void;
}

export class LineScanService {
  private static instance: LineScanService = new LineScanService();

  static getInstance(): LineScanService {
    return LineScanService.instance;
  }

  statusBusy: boolean = false;
  statusStage: string = '';
  statusTotal: number = 0;
  statusDone: number = 0;
  statusOk: number = 0;
  statusFail: number = 0;
  scanGeneration: number = 0;
  historyScanTimeText: string = '';
  currentSourceKey: string = '';
  configUrl: string = '';
  pendingLineUrl: string = '';
  private siteBreakerState: Map<string, SiteBreakerState> = new Map<string, SiteBreakerState>();
  private hooks: LineScanUiHooks | null = null;

  setUiHooks(hooks: LineScanUiHooks | null): void {
    this.hooks = hooks;
  }

  /** 把本服务状态同步给设置页的 @State 镜像字段 */
  emitState(): void {
    if (this.hooks !== null && this.hooks.syncState !== undefined) {
      this.hooks.syncState(this);
    }
  }

  statusSummaryText(): string {
    const total: number = this.statusTotal > 0 ? this.statusTotal : getApiConfig().getSourceKeys().length;
    if (this.statusDone === 0) return '共 ' + total + ' 个源，尚未检测';
    return '共 ' + total + ' 个源，已检测 ' + this.statusDone +
      ' 个，成功 ' + this.statusOk + ' 个，失败 ' + this.statusFail + ' 个';
  }

  private refreshStatusListNow(): void {
    if (this.hooks !== null && this.hooks.refreshStatusListNow !== undefined) {
      this.hooks.refreshStatusListNow();
    }
  }

  private refreshOneStatus(key: string, forceOk: boolean | null = null): void {
    if (this.hooks !== null && this.hooks.refreshOneStatus !== undefined) {
      this.hooks.refreshOneStatus(key, forceOk);
    }
  }

  private isSiteCooling(key: string): boolean {
    const st: SiteBreakerState | undefined = this.siteBreakerState.get(key);
    return st !== undefined && st.openUntil > Date.now();
  }

  private recordSiteSuccess(key: string): void {
    this.siteBreakerState.delete(key);
  }

  private recordSiteTimeout(key: string): void {
    const prev: SiteBreakerState | undefined = this.siteBreakerState.get(key);
    const count: number = (prev !== undefined ? prev.timeouts : 0) + 1;
    const st: SiteBreakerState = { timeouts: count, openUntil: count >= 2 ? Date.now() + 180000 : 0 };
    this.siteBreakerState.set(key, st);
  }

  private cooldownMap(): Map<string, number> {
    const out: Map<string, number> = new Map<string, number>();
    const now: number = Date.now();
    this.siteBreakerState.forEach((st: SiteBreakerState, k: string): void => {
      if (st.openUntil > now) out.set(k, st.openUntil);
    });
    return out;
  }

  /** force=true 为用户主动点「检测全部源」或选择重新检测：清空熔断强制重试 */
  async scanAllSources(force: boolean = false): Promise<void> {
    if (force) {
      await saveSiteCooldowns(new Map<string, number>());
      resetHostBreakers();
    }
    try {
      return await this.scanAllSourcesInner();
    } catch (e) {
      this.statusBusy = false;
      this.statusStage = '检测异常，已跳过';
      this.emitState();
      hilog.error(0x0001, 'YSC', 'scanAllSources fatal: %{public}s', String(e));
      appendCrashLog('scan', String(e));
      try { promptAction.showToast({ message: '检测出现异常，已跳过' } as ToastOptions); } catch (_e) {}
    }
  }

  private async scanAllSourcesInner(): Promise<void> {
    if (this.statusBusy) { return; }
    this.statusBusy = true;
    this.historyScanTimeText = '';
    this.statusDone = 0;
    this.statusTotal = 0;
    this.statusOk = 0;
    this.statusFail = 0;
    this.siteBreakerState.clear();
    // 恢复仍有效的超时熔断：冷启动/切线路后不重复打满慢源 15s×N；用户主动重新检测会清空
    loadSiteCooldowns().forEach((until: number, k: string): void => {
      this.siteBreakerState.set(k, { timeouts: 2, openUntil: until });
    });
    // 重新检测即清除当前线路的历史检测结果，避免下次切换时误用旧数据
    if (this.configUrl.length > 0) {
      await deleteLineScanRecord(this.configUrl).catch((_e: Object): void => {});
    }
    this.scanGeneration++;
    this.emitState();
    const keys: string[] = getApiConfig().getSourceKeys();
    if (keys.length === 0) {
      this.statusBusy = false;
      this.statusTotal = 0;
      this.emitState();
      return;
    }

    this.statusStage = '正在检测源';
    this.emitState();
    // 同步 QuickJS 调用跑在 ArkTS 主线程，检测期把上限收紧到 2.5s，结束后恢复长超时
    try { qjs.setTimeouts(2500, 2500); } catch (_e) {}
    setDetectMode(true);
    try {
      await this.scanKeys(keys, false);
    } finally {
      setDetectMode(false);
      try { qjs.setTimeouts(15000, 12000); } catch (_e) {}
      hilog.info(0x0001, 'YSC', 'source net policy: %{public}s', policySummary());
    }
  }

  /** Guard 规则就绪后的补测：只刷新状态，不改首页源、不重写空源集合 */
  async scanSupplement(keys: string[]): Promise<void> {
    await this.scanKeys(keys, true);
  }

  private async scanKeys(keys: string[], isSupplement: boolean): Promise<void> {
    if (keys.length === 0) {
      if (!isSupplement) {
        this.statusBusy = false;
        this.emitState();
        promptAction.showToast({ message: '检测完成：本配置均为 Guard 源，正在后台准备规则' } as ToastOptions);
      }
      return;
    }
    this.statusTotal = keys.length;
    const scanStartTs: number = Date.now();
    const capacity = deviceScanCapacity();
    const CONCURRENCY: number = capacity.concurrency;
    hilog.info(0x0001, 'SettingsPage', 'scanKeys capacity: %{public}s', capacity.reason);
    const generation: number = this.scanGeneration;
    const cfgForWeight = getApiConfig();
    const weightOf = (key: string): number => {
      try {
        const sb: SourceBean | null = cfgForWeight.getSource(key);
        return sb !== null ? engineWeightForApi(sb.api) : 1;
      } catch (_e) { return 1; }
    };
    const scoreOf = (key: string): number => {
      const w: number = weightOf(key);
      const heavyPenalty: number = (w - 1) * 8000;
      try {
        const recs: ParseRecord[] = getSourceRecords(key, 1);
        if (recs.length > 0) {
          const r: ParseRecord = recs[0];
          return (r.ok ? r.costMs : 60000 + r.costMs) + heavyPenalty;
        }
      } catch (_e) {}
      return 8000 + heavyPenalty;
    };
    const orderedKeys: string[] = weightedSortKeys(keys, scoreOf);
    const isLongTail = (key: string): boolean => {
      try {
        const sb: SourceBean | null = getApiConfig().getSource(key);
        return sb !== null && (sb.api.startsWith('csp_') || isPyApi(sb.api));
      } catch (_e) { return false; }
    };
    const fastKeys: string[] = [];
    const longTailKeys: string[] = [];
    for (const k of orderedKeys) {
      if (isLongTail(k)) { longTailKeys.push(k); } else { fastKeys.push(k); }
    }
    let activeKeys: string[] = orderedKeys;
    let cursor: number = 0;
    const slots: WeightedSlotPool = new WeightedSlotPool(CONCURRENCY);
    const okKeys: string[] = [];
    const sourceCostMs: Map<string, number> = new Map<string, number>();
    const badKeys: string[] = [];
    const unverifiableKeys: string[] = [];
    const definiteDeadKeys: string[] = [];
    const worker = async (): Promise<void> => {
      while (true) {
        if (this.scanGeneration !== generation) { break; }
        const i: number = cursor++;
        if (i >= activeKeys.length) { break; }
        const key: string = activeKeys[i];
        let acquiredWeight: number = 0;
        if (this.isSiteCooling(key)) {
          this.statusDone++;
          this.statusFail++;
          SourceStage.clear(key);
          this.refreshOneStatus(key, false);
          this.emitState();
          continue;
        }
        acquiredWeight = weightOf(key);
        await slots.acquire(acquiredWeight);
        try {
          const t0: number = Date.now();
          SourceStage.set(key, '排队…');
          let videoCount: number = 0;
          let timedOut: boolean = false;
          let unverifiable: boolean = false;
          let homeP: Promise<HomeResult> | null = null;
          let isPySource: boolean = false;
          try {
            let TIMEOUT_MS: number = 15000;
            try {
              const sb: SourceBean | null = getApiConfig().getSource(key);
              if (sb !== null) {
                isPySource = isPyApi(sb.api);
                if (sb.api.startsWith('csp_')) { TIMEOUT_MS = 90000; }
                else if (isPySource) { TIMEOUT_MS = 75000; }
              }
            } catch (_e) {}
            let timerId: number = -1;
            const timeoutP: Promise<HomeResult> = new Promise<HomeResult>(
              (_resolve: (v: HomeResult) => void, reject: (e: Object) => void): void => {
                timerId = setTimeout((): void => {
                  timedOut = true;
                  reject(new Error('检测超时(' + TIMEOUT_MS / 1000 + 's)'));
                }, TIMEOUT_MS);
              });
            homeP = SourceViewModel.getHomeContent(key, 10000, 0, false, HomeRecommendMode.DETECT);
            homeP.then((): void => {}, (): void => {});
            let home: HomeResult | null = null;
            try {
              home = await Promise.race<HomeResult>([homeP, timeoutP]);
              videoCount = home && home.list ? home.list.videoList.length : 0;
            } finally {
              if (timerId >= 0) { clearTimeout(timerId); }
            }
            if (videoCount === 0 && home !== null && home.sort !== null &&
                home.sort.sortList.length > 0) {
              const cats: SortData[] = home.sort.sortList.slice(0, 2);
              const catBudgetMs: number = isPySource ? 12000 : 6000;
              const perCatTimeoutMs: number = isPySource ? 6000 : 3500;
              for (const sort of cats) {
                if (videoCount > 0 || Date.now() - t0 > catBudgetMs) break;
                try {
                  const cat = await SourceViewModel.getCategoryContent(key, sort.id, 1,
                    new Map<string, string>(), perCatTimeoutMs, 0, false);
                  videoCount = cat.videoList.length;
                } catch (_ce) {}
              }
            }
            if (videoCount === 0 && unverifiable === false) {
              const hasCategory: boolean = home !== null && home.sort !== null && home.sort.sortList.length > 0;
              if (!hasCategory) {
                try {
                  const sb: SourceBean | null = getApiConfig().getSource(key);
                  if (sb !== null && sb.searchable === 1) unverifiable = true;
                } catch (_se) {}
              }
            }
          } catch (e) {
            recordFail(key, 'home', formatError(e as Object), t0, 0);
            if (timedOut && !isPySource) this.recordSiteTimeout(key);
            if (timedOut && isPySource) unverifiable = true;
          }
          const hasOk: boolean = videoCount > 0;
          if (hasOk) {
            this.recordSiteSuccess(key);
            okKeys.push(key);
            try { await getApiConfig().addSourceWhitelist(key); } catch (_w) {}
            let cost: number = Date.now() - t0;
            try {
              const recs: ParseRecord[] = getSourceRecords(key, 1);
              if (recs.length > 0 && recs[0].ok && recs[0].method === 'home') cost = recs[0].costMs;
            } catch (_ce) {}
            sourceCostMs.set(key, cost);
          } else {
            if (unverifiable) {
              unverifiableKeys.push(key);
            } else {
              badKeys.push(key);
            }
            const recs: ParseRecord[] = getSourceRecords(key, 1);
            const last: ParseRecord | null = recs.length > 0 ? recs[0] : null;
            if (last !== null && !last.ok && (last.kind === 'http' || last.kind === 'format')) {
              definiteDeadKeys.push(key);
            }
          }
          this.statusDone++;
          if (hasOk) { this.statusOk++; } else { this.statusFail++; }
          SourceStage.clear(key);
          this.refreshOneStatus(key, hasOk);
          this.emitState();
          const releaseSpider = (): void => { try { getApiConfig().clearSpider(key); } catch (_ce) {} };
          if (timedOut && homeP !== null) {
            homeP.then(releaseSpider, releaseSpider);
          } else {
            releaseSpider();
          }
        } finally {
          if (acquiredWeight > 0) slots.release(acquiredWeight);
        }
      }
    };
    const safeWorker = async (): Promise<void> => {
      try { await worker(); } catch (e) {
        try {
          this.statusDone++;
          this.statusFail++;
          SourceStage.clear(activeKeys[Math.max(0, cursor - 1)] ?? '');
          this.emitState();
        } catch (_e2) {}
      }
    };
    const runBatch = async (batchKeys: string[]): Promise<void> => {
      if (batchKeys.length === 0) { return; }
      activeKeys = batchKeys;
      cursor = 0;
      const workers: Promise<void>[] = [];
      const count: number = Math.min(CONCURRENCY, batchKeys.length);
      for (let i: number = 0; i < count; i++) { workers.push(safeWorker()); }
      await Promise.all(workers);
    };
    await runBatch(fastKeys);
    if (this.scanGeneration !== generation) { return; }
    if (!isSupplement && longTailKeys.length > 0 && okKeys.length > 0) {
      const interimCfg = getApiConfig();
      const interimValid: string[] = okKeys.slice();
      for (const wk of interimCfg.getSourceWhitelist()) {
        if (interimValid.indexOf(wk) < 0) { interimValid.push(wk); }
      }
      await interimCfg.setSourceWhitelist(interimValid);
      let fastest: string = okKeys[0];
      let fastestMs: number = sourceCostMs.get(fastest) ?? Number.MAX_SAFE_INTEGER;
      for (const k of okKeys) {
        const c: number = sourceCostMs.get(k) ?? Number.MAX_SAFE_INTEGER;
        if (c < fastestMs) { fastest = k; fastestMs = c; }
      }
      if (!interimCfg.isHomeSourceUserPicked()) {
        await interimCfg.setHomeSource(fastest, false);
        this.currentSourceKey = fastest;
      } else {
        this.currentSourceKey = interimCfg.getHomeSourceKey();
      }
      this.refreshStatusListNow();
      this.statusStage = '正在检测重引擎源';
      this.emitState();
      hilog.info(0x0001, 'YSC', 'scanKeys: fast batch done ok=%{public}d, pending long-tail=%{public}d',
        okKeys.length, longTailKeys.length);
    }
    await runBatch(longTailKeys);
    if (this.scanGeneration !== generation) { return; }
    if (!isSupplement) {
      this.statusBusy = false;
      this.statusTotal = keys.length;
      const cfg = getApiConfig();
      const whiteKeys: string[] = cfg.getSourceWhitelist();
      const validKeys: string[] = okKeys.slice();
      for (const wk of whiteKeys) { if (validKeys.indexOf(wk) < 0) validKeys.push(wk); }
      const hiddenKeys: string[] = decideHiddenKeys(okKeys, badKeys, definiteDeadKeys, unverifiableKeys)
        .filter((k: string): boolean => cfg.isSourceWhitelisted(k) === false);
      if (validKeys.length > 0) {
        await cfg.setSourceWhitelist(validKeys);
        let fastest: string = validKeys[0];
        let fastestMs: number = sourceCostMs.get(fastest) ?? Number.MAX_SAFE_INTEGER;
        for (const k of validKeys) {
          const c: number = sourceCostMs.get(k) ?? Number.MAX_SAFE_INTEGER;
          if (c < fastestMs) { fastest = k; fastestMs = c; }
        }
        hilog.info(0x0001, 'YSC', 'scanAllSources: fastest source %{public}s costMs=%{public}d of %{public}d ok, userPicked=%{public}s',
          fastest, fastestMs, validKeys.length, cfg.isHomeSourceUserPicked() ? 'true' : 'false');
        if (!cfg.isHomeSourceUserPicked()) {
          await cfg.setHomeSource(fastest, false);
          this.currentSourceKey = fastest;
        } else {
          this.currentSourceKey = cfg.getHomeSourceKey();
        }
      } else {
        const kept: string[] = cfg.getSourceKeys().filter((k: string): boolean => definiteDeadKeys.indexOf(k) < 0);
        await cfg.setSourceWhitelist(kept);
      }
      this.refreshStatusListNow();
      this.statusStage = '检测完成';
      this.emitState();
      await saveSourceScanCosts(sourceCostMs);
      await saveSiteCooldowns(this.cooldownMap());
      try {
        const recs: ParseRecord[] = [];
        for (const k of keys) {
          const one: ParseRecord[] = getSourceRecords(k, 1);
          if (one.length > 0) { recs.push(one[0]); }
        }
        const costObj: Record<string, number> = {};
        sourceCostMs.forEach((v: number, k: string): void => { costObj[k] = v; });
        const lineRec: LineScanRecord = {
          scannedAt: Date.now(),
          total: keys.length,
          ok: okKeys.length,
          fail: keys.length - okKeys.length,
          homeSourceKey: cfg.getHomeSourceKey(),
          whitelist: cfg.getSourceWhitelist(),
          costMap: costObj,
          records: recs
        };
        const recKey: string = this.pendingLineUrl.length > 0 ? this.pendingLineUrl : this.configUrl;
        if (recKey.length > 0) {
          await putLineScanRecord(recKey, lineRec);
        }
        if (this.hooks !== null && this.hooks.onScanDone !== undefined) {
          this.hooks.onScanDone();
        }
      } catch (eRec) {
        hilog.warn(0x0001, 'YSC', 'putLineScanRecord failed: %{public}s', String(eRec));
      }
      const hiddenN: number = hiddenKeys.length;
      hilog.info(0x0001, 'YSC', 'scanKeys: done in %{public}dms total=%{public}d ok=%{public}d fail=%{public}d hidden=%{public}d',
        Date.now() - scanStartTs, keys.length, okKeys.length, keys.length - okKeys.length, hiddenN);
      // 检测完成通知首页/设置页刷新当前生效源
      AppStorage.setOrCreate<number>('runtime_version', Date.now());
      try {
        promptAction.showDialog({
          title: '源检测完成',
          message: this.statusSummaryText() + '。已隐藏失败源' +
            (okKeys.length > 0 && !cfg.isHomeSourceUserPicked() ? '，并打开最快可用源' : '') + '。',
          buttons: [{ text: '知道了', color: $r('app.color.brand') }]
        }).catch((_e: Error): void => {});
      } catch (_e) {
        promptAction.showToast({ message: '检测完成：' + this.statusSummaryText() } as ToastOptions);
      }
    } else if (okKeys.length > 0) {
      const cfg = getApiConfig();
      for (const k of okKeys) { await cfg.addSourceWhitelist(k); }
      promptAction.showToast({
        message: `Guard 规则就绪：${okKeys.length} 个源现已可用`
      } as ToastOptions);
    }
  }

  /** 回放某线路上次检测结果：恢复逐源诊断、耗时表与白名单，并打开展示 */
  async replayLineScanRecord(record: LineScanRecord): Promise<void> {
    restoreRecords(record.records);
    await replaceSourceScanCosts(record.costMap);
    const cfg = getApiConfig();
    // 无条件恢复白名单：上次全失败时 whitelist 为空，也必须清掉上一条线路残留的白名单
    await cfg.setSourceWhitelist(record.whitelist);
    if (record.homeSourceKey.length > 0 && !cfg.isHomeSourceUserPicked()) {
      await cfg.setHomeSource(record.homeSourceKey, false);
      this.currentSourceKey = record.homeSourceKey;
    } else {
      this.currentSourceKey = cfg.getHomeSourceKey();
    }
    this.statusTotal = record.total;
    this.statusDone = record.total;
    this.statusOk = record.ok;
    this.statusFail = record.fail;
    this.statusStage = '历史检测结果';
    this.historyScanTimeText = '历史检测结果 · ' + formatScanTime(record.scannedAt) +
      '（' + formatScanAge(record.scannedAt) + '）';
    this.emitState();
    this.refreshStatusListNow();
    AppStorage.setOrCreate<number>('runtime_version', Date.now());
    if (this.hooks !== null && this.hooks.onReplayDone !== undefined) {
      this.hooks.onReplayDone();
    } else {
      promptAction.showToast({ message: '已加载配置，显示上次检测结果' } as ToastOptions);
    }
    hilog.info(0x0001, 'YSC', 'replayLineScanRecord at=%{public}d total=%{public}d ok=%{public}d',
      record.scannedAt, record.total, record.ok);
  }
}

/** 与设置页 selectHistoryUrl 完全一致的「是否重新检测该线路」询问 */
export async function askLineRescanDecision(url: string): Promise<'rescan' | 'replay' | 'cancel'> {
  const record: LineScanRecord | null = getLineScanRecord(url);
  if (record === null) {
    await deleteLineScanRecord(url);
    return 'rescan';
  }
  const ageText: string = formatScanAge(record.scannedAt);
  const stale: boolean = Date.now() - record.scannedAt > 3 * 86400000;
  let msg: string = '上次检测：' + formatScanTime(record.scannedAt) + '（' + ageText + '）\n' +
    '结果：共 ' + record.total + ' 个源，成功 ' + record.ok + ' 个，失败 ' + record.fail + ' 个。';
  if (stale) {
    msg += '\n\n已超过 3 天，建议重新检测以便优选线路。';
  }
  msg += '\n\n选择「不检测」将显示上次检测结果；选择「重新检测」将清除历史记录并重新检测。';
  const choice = await promptAction.showDialog({
    title: '是否重新检测该线路',
    message: msg,
    alignment: DialogAlignment.Center,
    buttons: [
      { text: '不检测', color: $r('app.color.font_secondary') },
      { text: '重新检测', color: $r('app.color.brand') }
    ]
  }).catch((): undefined => undefined);
  if (choice !== undefined && choice.index === 0) return 'replay';
  if (choice !== undefined && choice.index === 1) return 'rescan';
  return 'cancel';
}
