/**
 * 搜索页
 * 左侧: 按源分组的命中数栏，点击切换筛选
 * 右侧: 结果网格
 */
import { router } from '@kit.ArkUI';
import { getApiConfig } from '../api/ApiConfig';
import { SourceViewModel, RuleSite } from '../viewmodel/SourceViewModel';
import { AbsXml, VodItem, emptyAbsXml } from '../model/Movie';
import { VodCard } from '../components/VodCard';
import { VodItemDataSource } from '../components/ListDataSource';
import { LoadingIndicator } from '../components/LoadingIndicator';
import { EmptyState } from '../components/EmptyState';
import { SourceBean } from '../model/SourceBean';
import { formatError } from '../utils/HttpUtil';
import { VB_LG, VB_MD, VB_SM, getGridColumns, VerticalBreakpoint, getTopSafeAreaVp, getTopSafeAreaSync, getBottomSafeAreaVp, getLeftSafeAreaVp, getRightSafeAreaVp, getBreakpoint, Breakpoint, BP_SM, isWide } from '../utils/ScreenAdapter';
import { ResponsiveWindowObserver } from '../utils/ResponsiveWindowObserver';
import { DS } from '../utils/DesignSystem';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor } from '../utils/MaterialSpec';
import { display } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { HotSearchHelper } from '../utils/HotSearchHelper';
import { PageNav } from '../components/PageNav';
import { enrichSearchCovers, extractCoverQuery } from '../utils/SearchCoverEnricher';
import { isRelevantWithConfig, KEY_RELEVANCE_FILTER, KEY_RELEVANCE_SCORE, DEFAULT_MIN_SCORE, clampMinScore } from '../utils/SearchRelevance';
import { hilog } from '@kit.PerformanceAnalysisKit';

const ALL_SOURCE_KEY: string = '__ALL__';
/** 规则内站点虚拟来源前缀：与配置源并列显示在顶部来源栏，按站点按需加载内容 */
const RULE_SITE_PREFIX: string = '__rulesite__';

interface RuleSiteEntry {
  sourceKey: string;
  entryId: string;
  site: RuleSite;
}

interface PendingRuleEntry {
  sourceKey: string;
  entryId: string;
}

interface SiteQualityEntry {
  key: string;
  ts: number;
}

@Entry
@Component
struct SearchPage {
  @State keyword: string = '';
  @State searchResults: VodItem[] = [];
  @State filteredList: VodItem[] = [];
  private filteredDS: VodItemDataSource = new VodItemDataSource();
  @State loading: boolean = false;
  @State hasSearched: boolean = false;
  @State errorMsg: string = '';
  @State sourceKeys: string[] = [];
  @State visibleSourceKeys: string[] = [];
  @State sourceNames: Map<string, string> = new Map();
  @State hitCounts: Map<string, number> = new Map();
  @State filteredOutCount: number = 0;
  @State selectedSourceKey: string = ALL_SOURCE_KEY;
  /** 来源栏随选中源联动定位：宽屏左侧列表 / 窄屏顶部横向列表 */
  private sourceListScroller: ListScroller = new ListScroller();
  private sourceChipScroller: ListScroller = new ListScroller();
  private lastScrolledSourceKey: string = '';
  @State ruleSiteKeys: string[] = [];
  @State ruleSiteNames: Map<string, string> = new Map();
  @State ruleSiteResults: Map<string, VodItem[]> = new Map();
  private ruleSiteMeta: Map<string, RuleSiteEntry> = new Map();
  private ruleSiteGen: number = 0;
  /** 工具型规则（如磁力搜索）的「🔍 关键词」入口，配置源搜索完成后再展开规则站点 */
  private pendingRuleEntry: PendingRuleEntry | null = null;
  private coverEnrichGen: number = -1;
  private coverTimer: number = -1;
  /** 本轮搜索已尝试补封面的结果名：规则站点结果分批到达时只对新增条目再补，避免重复请求 */
  private coverEnrichAttempted: Set<string> = new Set<string>();
  /** 设置页「磁力引擎 - 搜索过滤」配置：是否开启关联度过滤与阈值（每次搜索前重新读取） */
  private relevanceFilterEnabled: boolean = true;
  private relevanceMinScore: number = DEFAULT_MIN_SCORE;
  /** 站点历史命中时间戳：同一规则反复搜索时优先扫描近期出结果的站点，降低上游抖动带来的空结果 */
  private siteGoodAt: Map<string, number> = new Map();
  /** 站点连续空结果冷却：死站 60s 内不再每轮重复耗时探测 */
  private siteBadAt: Map<string, number> = new Map();
  private static readonly SITE_BAD_COOLDOWN_MS: number = 60 * 1000;
  /** 跨进程记住「近期出结果站点」，避免每次冷启动都从死站开始串行试错 */
  private static readonly SITE_QUALITY_PREF_KEY: string = 'search_site_quality_v1';
  private static readonly SITE_QUALITY_TTL_MS: number = 7 * 24 * 3600 * 1000;
  private static readonly SITE_QUALITY_MAX_ENTRIES: number = 128;
  private siteQualityDirty: boolean = false;
  /** 本轮搜索已计入「已滤除」的规则站点，避免点击来源栏重拉时重复累加 */
  private countedRuleSiteKeys: Set<string> = new Set();
  @State searchHistory: string[] = [];
  @State hotWords: string[] = [];
  @State topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @State leftSafe: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightSafe: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  @State bottomSafe: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State bp: Breakpoint = BP_SM;
  @State vbp: VerticalBreakpoint = VB_LG;
  private responsiveObserver = new ResponsiveWindowObserver((bp: Breakpoint, _isLand: boolean, vbp: VerticalBreakpoint): void => {
    this.bp = bp;
    this.vbp = vbp;
});

  @StorageProp('isDarkMode') isDark: boolean = true;
    private foldListener: (s: display.FoldStatus) => void = (_s: display.FoldStatus): void => { this.displayListener(0); };
  private displayListener: (id: number) => void = (_id: number): void => {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    getLeftSafeAreaVp(ctx).then((v: number): void => { this.leftSafe = v + DS.cornerInset(this.bp); });
    getRightSafeAreaVp(ctx).then((v: number): void => { this.rightSafe = v + DS.cornerInset(this.bp); });
  };
  private searchGen: number = 0;
  /** 路由带入 keyword 时只自动发起一次跨源搜索，避免 aboutToAppear / onPageShow 重复触发 */
  private autoSearchHandled: boolean = false;
  /** avoidAreaChange 回调引用：匿名回调无法 off，会导致监听随进出页面累积并钉住整个页面实例 */
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;
  /** 注册监听时用的窗口实例，供 aboutToDisappear 里 off 用 */
  private avoidWin: window.Window | null = null;
  /** 搜索结果的合并刷新定时器：原来是局部变量，退页时无从清除 */
  private flushTimer: number = -1;



  aboutToAppear() {
    try { this.responsiveObserver.attach(this.getUIContext().getHostContext() as common.UIAbilityContext); } catch (_eResp) {}
    const config = getApiConfig();
    // 搜索源栏显示全部可搜索源（home 探测为空的源也可能有搜索结果）
    const sources = config.getSearchableSources(true);
    this.sourceKeys = sources.map((s: SourceBean) => s.key);
    this.visibleSourceKeys = this.sourceKeys.slice();
    const nameMap: Map<string, string> = new Map();
    for (const s of sources) { nameMap.set(s.key, s.name.length > 0 ? s.name : s.key); }
    this.sourceNames = nameMap;
    this.initSafeArea();
    this.loadSearchHistory();
    this.loadHotWords();
    this.loadSiteQuality();
    // 从首页推荐（豆瓣条目）跳转过来时带 keyword，直接进入跨源搜索，无需再点一次搜索
    this.consumeRouteKeyword();
  }

  /** 异步恢复站点历史命中记录，失败静默降级为内存态排序 */
  private loadSiteQuality(): void {
    void PreferencesUtil.get(SearchPage.SITE_QUALITY_PREF_KEY, '{}').then((raw: string): void => {
      try {
        const obj: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
        const now: number = Date.now();
        for (const k of Object.keys(obj)) {
          const ts: number = Number(obj[k]);
          if (Number.isFinite(ts) && ts > 0 && now - ts < SearchPage.SITE_QUALITY_TTL_MS) {
            this.siteGoodAt.set(k, ts);
          }
        }
      } catch (_e) {}
    }).catch((): void => {});
  }

  /** 仅在有新增命中站点时批量落盘一次，避免每站 flush 放大磁盘写 */
  private saveSiteQuality(): void {
    if (!this.siteQualityDirty) return;
    this.siteQualityDirty = false;
    const now: number = Date.now();
    const fresh: SiteQualityEntry[] = [];
    this.siteGoodAt.forEach((ts: number, k: string): void => {
      if (now - ts < SearchPage.SITE_QUALITY_TTL_MS) fresh.push({ key: k, ts: ts });
    });
    if (fresh.length > SearchPage.SITE_QUALITY_MAX_ENTRIES) {
      fresh.sort((a: SiteQualityEntry, b: SiteQualityEntry): number => b.ts - a.ts);
      fresh.length = SearchPage.SITE_QUALITY_MAX_ENTRIES;
      this.siteGoodAt.clear();
      for (const item of fresh) { this.siteGoodAt.set(item.key, item.ts); }
    }
    const obj: Record<string, number> = {};
    for (const item of fresh) { obj[item.key] = item.ts; }
    void PreferencesUtil.put(SearchPage.SITE_QUALITY_PREF_KEY, JSON.stringify(obj));
  }

  /** 路由参数在 aboutToAppear 或 onPageShow 才就绪，两处兜底消费一次 */
  private consumeRouteKeyword(): void {
    if (this.autoSearchHandled) return;
    try {
      const params: Record<string, Object> | null = router.getParams() as Record<string, Object> | null;
      if (params === null || params === undefined) return;
      const kw: string = String(params['keyword'] ?? '').trim();
      if (kw.length === 0) return;
      this.autoSearchHandled = true;
      this.keyword = kw;
      this.doSearch();
    } catch (_e) {}
  }

  onPageShow(): void {
    this.consumeRouteKeyword();
  }

  /** 页面被覆盖（进详情/再进搜索）时立即作废在途 JVM 站点扫描，
   *  避免旧页面继续占用同一个 JVM 导致新页面 22s 超时或结果互相串。 */
  onPageHide(): void {
    this.searchGen = this.searchGen + 1;
    this.ruleSiteGen++;
    if (this.flushTimer !== -1) {
      clearTimeout(this.flushTimer);
      this.flushTimer = -1;
    }
    if (this.coverTimer !== -1) {
      clearTimeout(this.coverTimer);
      this.coverTimer = -1;
    }
  }

  private async loadHotWords(): Promise<void> {
    const cached: string[] = await HotSearchHelper.getCached();
    if (cached.length > 0) { this.hotWords = cached; }
    const fresh: string[] = await HotSearchHelper.getHotWords();
    if (fresh.length > 0) { this.hotWords = fresh; }
  }

  private async loadSearchHistory(): Promise<void> {
    const raw: string = await PreferencesUtil.get('search_history', '');
    if (raw.length === 0) { this.searchHistory = []; return; }
    try {
      const arr: string[] = JSON.parse(raw) as string[];
      this.searchHistory = Array.isArray(arr) ? arr.slice(0, 10) : [];
    } catch (_e) {
      this.searchHistory = [];
    }
  }

  private async saveSearchHistory(kw: string): Promise<void> {
    const trimmed: string = kw.trim();
    if (trimmed.length === 0) return;
    let list: string[] = this.searchHistory.slice();
    const idx: number = list.indexOf(trimmed);
    if (idx >= 0) list.splice(idx, 1);
    list.unshift(trimmed);
    if (list.length > 10) list = list.slice(0, 10);
    this.searchHistory = list;
    await PreferencesUtil.put('search_history', JSON.stringify(list));
  }

  private async clearSearchHistory(): Promise<void> {
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.searchHistory = []; });
    await PreferencesUtil.put('search_history', '');
  }

  aboutToDisappear(): void {
    this.responsiveObserver.detach();
    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_eOff) {}
      this.avoidCb = null;
      this.avoidWin = null;
    }

    try { display.off('change', this.displayListener); display.off('foldStatusChange', this.foldListener); } catch (e) {}

    // 退页时作废在途搜索 + 清掉合并刷新定时器：原来是局部变量，退页无从清除，
    // 它们会继续对已销毁页面写 searchResults，闭包还把整页钉在内存里。
    this.searchGen = this.searchGen + 1;
    this.ruleSiteGen++;
    if (this.flushTimer !== -1) {
      clearTimeout(this.flushTimer);
      this.flushTimer = -1;
    }
    if (this.coverTimer !== -1) {
      clearTimeout(this.coverTimer);
      this.coverTimer = -1;
    }
  }

  private async initSafeArea() {
    try { display.on('change', this.displayListener); display.on('foldStatusChange', this.foldListener); } catch (e) {}
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.topSafe = await getTopSafeAreaVp(ctx);
    this.leftSafe = await getLeftSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    this.rightSafe = await getRightSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    this.bottomSafe = await getBottomSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      this.avoidWin = win;
      this.avoidCb = (data): void => {
        if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          const h: number = data.area.bottomRect.height;
          if (h > 0) { this.bottomSafe = px2vp(h) + DS.cornerInset(this.bp); }
        } else if (data.type === window.AvoidAreaType.TYPE_SYSTEM || data.type === window.AvoidAreaType.TYPE_CUTOUT) {
          const th: number = getTopSafeAreaSync(win);
          if (th > 0) { this.topSafe = th; }
          if (data.type === window.AvoidAreaType.TYPE_SYSTEM) {
            const bh: number = data.area.bottomRect.height;
            if (bh > 0) { this.bottomSafe = Math.max(this.bottomSafe, px2vp(bh) + DS.cornerInset(this.bp)); }
          }
        }
      };
      win.on('avoidAreaChange', this.avoidCb);
    } catch (e) {}
  }

  async doSearch() {
    const kw = this.keyword.trim();
    if (kw.length === 0) return;
    try { this.getUIContext().getFocusController().clearFocus(); } catch (e) {}
    await this.loadRelevanceConfig();
    if (this.sourceKeys.length === 0) {
      this.saveSearchHistory(kw).then((): void => {}).catch((): void => {});
      this.errorMsg = '暂无可用的搜索源';
      this.hasSearched = true;
      this.searchResults = [];
      this.refreshFiltered();
      this.hitCounts = new Map();
      return;
    }
    // 先给 UI 反馈（点击立即有响应），历史写入异步进行，不阻塞搜索
    // 这是清空/加载状态切换，不需要补间动画；直接更新避免给整个 Grid 包动画
    this.loading = true;
    this.hasSearched = true;
    this.searchResults = [];
    this.refreshFiltered();
    this.hitCounts = new Map();
    this.filteredOutCount = 0;
    this.countedRuleSiteKeys.clear();
    this.selectedSourceKey = ALL_SOURCE_KEY;
    this.lastScrolledSourceKey = '';
    this.ruleSiteKeys = [];
    this.ruleSiteNames = new Map();
    this.ruleSiteResults = new Map();
    this.ruleSiteMeta.clear();
    this.pendingRuleEntry = null;
    this.coverEnrichGen = -1;
    this.coverEnrichAttempted = new Set<string>();
    this.ruleSiteGen++;
    this.syncVisibleSourceKeys();
    this.syncSourceBarSelection();
    this.saveSearchHistory(kw).then((): void => {}).catch((): void => {});
    this.errorMsg = '';
    const gen: number = ++this.searchGen;
    let pendingResults: VodItem[] = [];
    let pendingCounts: Map<string, number> = new Map();
    let pendingDropped: number = 0;
    this.flushTimer = -1;
    let isFirstBatch: boolean = true;
    const flush = (): void => {
      if (gen !== this.searchGen) { this.flushTimer = -1; return; }
      if (pendingResults.length > 0) {
        const merged: VodItem[] = this.searchResults.slice();
        for (const v of pendingResults) { merged.push(v); }
        this.searchResults = merged;
        this.refreshFiltered();
        const counts: Map<string, number> = new Map(this.hitCounts);
        pendingCounts.forEach((v: number, k: string): void => { counts.set(k, v); });
        this.hitCounts = counts;
        this.syncVisibleSourceKeys();
        this.scheduleCoverEnrich(gen);
        pendingResults = [];
        pendingCounts = new Map();
      }
      // 即使某个配置源的全部结果都被关联度过滤，也要如实计入「已滤除」
      if (pendingDropped > 0) {
        this.filteredOutCount += pendingDropped;
        pendingDropped = 0;
      }
      this.flushTimer = -1;
    };
    SourceViewModel.multiSearchStream(this.sourceKeys, kw, 7000,
      (key: string, xml: AbsXml, err: string): void => {
        if (gen !== this.searchGen) return;
        if (err.length > 0) {
          hilog.warn(0x0001, 'SearchPage', 'source search failed key=%{public}s kw=%{public}s err=%{public}s',
            key, kw.substring(0, 40), err.substring(0, 120));
        }
        const rawList: VodItem[] = xml.videoList;
        const list: VodItem[] = [];
        let gatewayEntryId: string = '';
        for (const v of rawList) {
          const nm: string = (v.name || '').toString();
          if (nm.length === 0) { continue; }
          // 工具型规则（如磁力搜索）的「🔍 关键词」入口只是规则站点网关，
          // 不作为结果展示、不计入命中数，避免顶部来源栏出现规则名（如 MagnetSearch）；
          // 仅记住入口 ID，配置源结束后据此展开规则内站点。
          if (nm.startsWith('🔍') && nm.length > 1 && v.id.length > 0) {
            if (gatewayEntryId.length === 0) gatewayEntryId = v.id;
            continue;
          }
          // 其余结果一律过通用关联度算法，滤掉广告引流与长句埋词。
          if (!this.isKeptResult(nm, kw)) {
            pendingDropped++;
            continue;
          }
          // 标记命中的源，来源筛选按此字段过滤右侧结果
          v.sourceKey = key;
          list.push(v);
        }
        if (gatewayEntryId.length > 0 && this.pendingRuleEntry === null) {
          this.pendingRuleEntry = { sourceKey: key, entryId: gatewayEntryId };
        }
        if (list.length > 0) {
          for (const v of list) { pendingResults.push(v); }
          pendingCounts.set(key, list.length);
          if (isFirstBatch) {
            isFirstBatch = false;
            flush();
          } else if (this.flushTimer === -1) {
            this.flushTimer = setTimeout(flush, 150);
          }
        } else if (pendingDropped > 0 && this.flushTimer === -1) {
          this.flushTimer = setTimeout(flush, 150);
        }
      },
      (): void => {
        if (gen !== this.searchGen) return;
        if (this.flushTimer !== -1) { clearTimeout(this.flushTimer); }
        flush();
        const ruleEntry: PendingRuleEntry | null = this.pendingRuleEntry;
        if (ruleEntry !== null) {
          // 规则站点加载中保持 loading，由 loadRuleSitesAndResults 收尾
          void this.loadRuleSitesAndResults(ruleEntry.sourceKey, ruleEntry.entryId, gen);
          return;
        }
        this.loading = false;
        if (this.searchResults.length === 0 && this.errorMsg.length === 0) {
          this.errorMsg = '未找到相关内容';
        }
        this.scheduleCoverEnrich(gen);
      }, (): boolean => gen !== this.searchGen);
  }

  /** 规则站点每轮搜索只计一次滤除数，避免点击来源栏重拉时重复累加 */
  private countDropped(siteKey: string, dropped: number): void {
    if (dropped <= 0 || this.countedRuleSiteKeys.has(siteKey)) return;
    this.countedRuleSiteKeys.add(siteKey);
    this.filteredOutCount += dropped;
  }

  /** 加载工具型规则暴露的站点，并将各站实际命中结果流式聚合进「全部来源」 */
  private async loadRuleSitesAndResults(sourceKey: string, entryId: string, gen: number): Promise<void> {
    let sites: RuleSite[] = [];
    try {
      sites = await SourceViewModel.getRuleSites(sourceKey, entryId, this.keyword.trim());
    } catch (e) {
      console.error('[SearchPage] loadRuleSites failed source=' + sourceKey + ' err=' + formatError(e));
    }
    if (gen !== this.searchGen) return;
    if (sites.length === 0) {
      this.loading = false;
      if (this.searchResults.length === 0 && this.errorMsg.length === 0) this.errorMsg = '未找到相关内容';
      return;
    }
    const keys: string[] = [];
    const names: Map<string, string> = new Map();
    const meta: Map<string, RuleSiteEntry> = new Map();
    for (const s of sites) {
      const vk: string = RULE_SITE_PREFIX + sourceKey + '|' + s.value;
      keys.push(vk);
      names.set(vk, s.label);
      meta.set(vk, { sourceKey: sourceKey, entryId: entryId, site: s });
    }
    this.ruleSiteKeys = keys;
    this.ruleSiteNames = names;
    this.ruleSiteMeta = meta;
    this.ruleSiteResults = new Map();
    this.syncVisibleSourceKeys();

    const kw: string = this.keyword.trim();
    // 近期出过结果的站点优先；同关键词连续空结果的站点后置并短时冷却，
    // 换关键词仍会重新尝试，避免把死站误判为永久不可用。
    keys.sort((a: string, b: string): number => {
      const ga: number = this.siteGoodAt.get(a) ?? 0;
      const gb: number = this.siteGoodAt.get(b) ?? 0;
      if (ga !== gb) return gb - ga;
      const ba: number = this.siteBadAt.get(a + '|' + kw) ?? 0;
      const bb: number = this.siteBadAt.get(b + '|' + kw) ?? 0;
      return ba - bb;
    });

    // 严格串行逐站加载：同一规则源底层是同一个 JVM，任一时刻只允许一个 native 调用在途，
    // 否则会触发 JVM SIGSEGV（真机实测）。单站宿主预算 3.5s、整体 20s，并支持达标提前收尾；
    // 仅保留关联度达标的结果，无结果/超时站点始终不显示。
    const deadline: number = Date.now() + 20000;
    let goodSites: number = 0;
    let consecutiveEmpty: number = 0;
    let totalRelevant: number = 0;
    for (const vk of keys) {
      if (gen !== this.searchGen || Date.now() > deadline) break;
      if (goodSites >= 4 && totalRelevant >= 40) break;
      if (consecutiveEmpty >= 4 && totalRelevant > 0) break;
      const badAt: number = this.siteBadAt.get(vk + '|' + kw) ?? 0;
      if (badAt > 0 && Date.now() - badAt < SearchPage.SITE_BAD_COOLDOWN_MS) continue;
      const item: RuleSiteEntry | undefined = meta.get(vk);
      if (item === undefined) continue;
      try {
        hilog.info(0x0001, 'SearchPage', 'rule site load begin label=%{public}s value=%{public}s',
          item.site.label, item.site.value);
        const rawItems: VodItem[] = await SourceViewModel.getRuleSiteItems(
          item.sourceKey, item.entryId, item.site, vk, kw);
        if (gen !== this.searchGen) return;
        const items: VodItem[] = [];
        let dropped: number = 0;
        for (const v of rawItems) {
          if (this.isKeptResult(v.name, kw)) items.push(v);
          else dropped++;
        }
        hilog.info(0x0001, 'SearchPage', 'rule site load done label=%{public}s count=%{public}d dropped=%{public}d',
          item.site.label, items.length, dropped);
        if (items.length === 0) {
          consecutiveEmpty++;
          this.siteBadAt.set(vk + '|' + kw, Date.now());
          this.countDropped(vk, dropped);
          continue;
        }
        consecutiveEmpty = 0;
        goodSites++;
        totalRelevant += items.length;
        this.siteGoodAt.set(vk, Date.now());
        this.siteQualityDirty = true;
        this.siteBadAt.delete(vk + '|' + kw);
        const results: Map<string, VodItem[]> = new Map(this.ruleSiteResults);
        results.set(vk, items);
        this.ruleSiteResults = results;
        const counts: Map<string, number> = new Map(this.hitCounts);
        counts.set(vk, items.length);
        this.hitCounts = counts;
        this.countDropped(vk, dropped);
        const merged: VodItem[] = this.searchResults.slice();
        for (const v of items) { v.sourceKey = vk; merged.push(v); }
        this.searchResults = merged;
        this.refreshFiltered();
        this.syncVisibleSourceKeys();
        this.scheduleCoverEnrich(gen);
      } catch (e) {
        console.error('[SearchPage] loadRuleSiteResult failed key=' + vk + ' err=' + formatError(e));
        this.siteBadAt.set(vk + '|' + kw, Date.now());
      }
    }
    if (gen !== this.searchGen) return;
    this.loading = false;
    this.saveSiteQuality();
    if (this.searchResults.length === 0 && this.errorMsg.length === 0) {
      this.errorMsg = '未找到相关内容';
    }
    this.scheduleCoverEnrich(gen);
  }

  /** 读取设置页「磁力引擎 - 搜索过滤」的开关与阈值；读取失败按默认（开启、标准阈值）处理 */
  private async loadRelevanceConfig(): Promise<void> {
    try {
      this.relevanceFilterEnabled = await PreferencesUtil.getBool(KEY_RELEVANCE_FILTER, true);
      this.relevanceMinScore = clampMinScore(
        await PreferencesUtil.getInt(KEY_RELEVANCE_SCORE, DEFAULT_MIN_SCORE));
    } catch (_e) {
      this.relevanceFilterEnabled = true;
      this.relevanceMinScore = DEFAULT_MIN_SCORE;
    }
  }

  /** 是否保留该结果：关闭关联度过滤时全部保留，开启时按用户阈值过滤 */
  private isKeptResult(rawTitle: string, kw: string): boolean {
    return isRelevantWithConfig(rawTitle, kw, this.relevanceFilterEnabled, this.relevanceMinScore);
  }

  /** 异步后补结果封面：受设置页「联网获取扩展信息」开关控制，不阻塞搜索。
   *  规则站点结果是分批串行追加的，不能每个 searchGen 只补一次：
   *  每次有新结果都重新防抖触发，并对本轮已尝试过的结果名去重，只补新增条目。 */
  private scheduleCoverEnrich(gen: number): void {
    if (gen !== this.searchGen) return;
    if (this.coverEnrichGen !== gen) {
      this.coverEnrichGen = gen;
      this.coverEnrichAttempted = new Set<string>();
    }
    if (this.coverTimer !== -1) clearTimeout(this.coverTimer);
    this.coverTimer = setTimeout((): void => {
      this.coverTimer = -1;
      if (gen !== this.searchGen) return;
      const pending: VodItem[] = this.searchResults.filter((v: VodItem): boolean => {
        if (v.pic.length > 0) return false;
        return !this.coverEnrichAttempted.has(v.name);
      });
      if (pending.length === 0) return;
      for (const v of pending) this.coverEnrichAttempted.add(v.name);
      void enrichSearchCovers(gen, pending, this.keyword.trim(),
        (g: number): boolean => g === this.searchGen,
        (g: number, map: Map<string, string>): void => { this.applyCoverMap(g, map); });
    }, 600);
  }

  private static withPic(v: VodItem, pic: string): VodItem {
    return {
      id: v.id, tid: v.tid, name: v.name, type: v.type, pic: pic, lang: v.lang, area: v.area, year: v.year,
      state: v.state, note: v.note, actor: v.actor, director: v.director, des: v.des, sourceKey: v.sourceKey,
      tag: v.tag, action: v.action, last: v.last
    };
  }

  private coverFor(v: VodItem, map: Map<string, string>, kw: string): string {
    const q: string = extractCoverQuery(v.name);
    return (q.length > 0 ? map.get(q) : '') || (kw.length > 0 ? map.get(kw) : '') || '';
  }

  private applyCoverMap(gen: number, map: Map<string, string>): void {
    if (gen !== this.searchGen || map.size === 0) return;
    const kw: string = this.keyword.trim();
    let changed: boolean = false;
    const updated: VodItem[] = [];
    for (const v of this.searchResults) {
      if (v.pic.length === 0) {
        const pic: string = this.coverFor(v, map, kw);
        if (pic.length > 0) { updated.push(SearchPage.withPic(v, pic)); changed = true; continue; }
      }
      updated.push(v);
    }
    if (changed) this.searchResults = updated;
    const siteMap: Map<string, VodItem[]> = new Map();
    this.ruleSiteResults.forEach((arr: VodItem[], key: string): void => {
      siteMap.set(key, arr.map((v: VodItem): VodItem => {
        if (v.pic.length > 0) return v;
        const pic: string = this.coverFor(v, map, kw);
        if (pic.length === 0) return v;
        changed = true;
        return SearchPage.withPic(v, pic);
      }));
    });
    if (changed) {
      this.ruleSiteResults = siteMap;
      this.refreshFiltered();
    }
  }

  /** 点击来源：规则站点按需加载，配置源直接过滤已返回结果 */
  private onSelectSource(key: string): void {
    this.selectedSourceKey = key;
    if (key.startsWith(RULE_SITE_PREFIX) && !this.ruleSiteResults.has(key)) {
      this.loadRuleSiteResult(key);
    }
    this.refreshFiltered();
    this.syncSourceBarSelection();
  }

  /** 来源栏与当前选中源联动：宽屏左侧列表、窄屏顶部来源栏均滚动到选中项居中 */
  private syncSourceBarSelection(): void {
    const key: string = this.selectedSourceKey;
    if (key === this.lastScrolledSourceKey) return;
    this.lastScrolledSourceKey = key;
    const wide: boolean = isWide(this.bp);
    const idx: number = wide ? this.sourceListIndex(key) : this.narrowSourceKeys().indexOf(key);
    const scroller: ListScroller = wide ? this.sourceListScroller : this.sourceChipScroller;
    if (idx < 0) return;
    try {
      scroller.scrollToIndex(idx, false, ScrollAlign.CENTER);
    } catch (_e) {}
  }

  /** 宽屏来源列表索引（含「规则站点」分组标题占位） */
  private sourceListIndex(key: string): number {
    if (key === ALL_SOURCE_KEY) return 0;
    const cfg: string[] = this.visibleConfigKeys();
    const ci: number = cfg.indexOf(key);
    if (ci >= 0) return 1 + ci;
    const rs: string[] = this.visibleRuleSiteKeys();
    const ri: number = rs.indexOf(key);
    if (ri >= 0) return 1 + cfg.length + (rs.length > 0 ? 1 : 0) + ri;
    return -1;
  }

  /** 结果区左右滑动切换来源：顺序与来源栏一致，首尾循环；规则站点同样按需加载 */
  private switchSourceBySwipe(delta: number): void {
    if (!this.hasSearched) return;
    const keys: string[] = this.narrowSourceKeys();
    if (keys.length < 2) return;
    const current: number = keys.indexOf(this.selectedSourceKey);
    const next: number = current < 0 ? 0 : (current + delta + keys.length) % keys.length;
    const key: string = keys[next];
    if (key === this.selectedSourceKey) return;
    hilog.info(0x0001, 'YSC', 'swipeSource: %{public}s -> %{public}s', this.selectedSourceKey, key);
    this.onSelectSource(key);
  }

  private async loadRuleSiteResult(key: string): Promise<void> {
    const meta: RuleSiteEntry | undefined = this.ruleSiteMeta.get(key);
    if (meta === undefined) return;
    const gen: number = ++this.ruleSiteGen;
    this.loading = true;
    this.errorMsg = '';
    const kw: string = this.keyword.trim();
    try {
      const rawItems: VodItem[] = await SourceViewModel.getRuleSiteItems(
        meta.sourceKey, meta.entryId, meta.site, key, kw);
      if (gen !== this.ruleSiteGen) return;
      const items: VodItem[] = [];
      let dropped: number = 0;
      for (const v of rawItems) {
        if (this.isKeptResult(v.name, kw)) items.push(v);
        else dropped++;
      }
      this.countDropped(key, dropped);
      const m: Map<string, VodItem[]> = new Map(this.ruleSiteResults);
      m.set(key, items);
      this.ruleSiteResults = m;
      const counts: Map<string, number> = new Map(this.hitCounts);
      if (items.length > 0) {
        this.siteGoodAt.set(key, Date.now());
        this.siteQualityDirty = true;
        counts.set(key, items.length);
        this.hitCounts = counts;
        const merged: VodItem[] = this.searchResults.slice();
        for (const v of items) { v.sourceKey = key; merged.push(v); }
        this.searchResults = merged;
        this.scheduleCoverEnrich(this.searchGen);
      } else {
        counts.delete(key);
        this.hitCounts = counts;
      }
      this.syncVisibleSourceKeys();
    } catch (e) {
      if (gen !== this.ruleSiteGen) return;
      console.error('[SearchPage] loadRuleSiteResult failed key=' + key + ' err=' + formatError(e));
      const counts: Map<string, number> = new Map(this.hitCounts);
      counts.delete(key);
      this.hitCounts = counts;
      this.syncVisibleSourceKeys();
      this.errorMsg = '站点加载失败：' + formatError(e);
    } finally {
      if (gen === this.ruleSiteGen) {
        this.loading = false;
        this.saveSiteQuality();
      }
    }
    this.refreshFiltered();
  }

  /** 过滤后的结果必须是 @State：普通私有字段变化不会触发 Grid 重绘，
   *  之前在 build 里惰性刷缓存，标题条数更新了但卡片只画一部分。 */
  private refreshFiltered(): void {
    if (this.selectedSourceKey.startsWith(RULE_SITE_PREFIX)) {
      this.filteredList = this.ruleSiteResults.get(this.selectedSourceKey) ?? [];
    } else if (this.selectedSourceKey === ALL_SOURCE_KEY) {
      this.filteredList = this.searchResults.slice();
    } else {
      const key: string = this.selectedSourceKey;
      this.filteredList = this.searchResults.filter((v: VodItem): boolean => v.sourceKey === key);
    }
    this.filteredDS.setData(this.filteredList);
  }

  totalHits(): number { return this.searchResults.length; }

  goDetail(item: VodItem) {
    let sk: string = item.sourceKey;
    if (sk.startsWith(RULE_SITE_PREFIX)) {
      const meta: RuleSiteEntry | undefined = this.ruleSiteMeta.get(sk);
      if (meta !== undefined) sk = meta.sourceKey;
    }
    router.pushUrl({ url: 'pages/DetailPage', params: { vodId: item.id, sourceKey: sk, name: item.name, pic: item.pic } });
  }

  goBack() { router.back(); }

  @Builder
  SourceCell(label: string, key: string) {
    Row() {
      Text(label)
        .fontSize(14)
        .fontWeight(this.selectedSourceKey === key ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(this.selectedSourceKey === key ? Palette.textPrimary(this.isDark) : Palette.textSecondary(this.isDark))
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      // 结果数量徽标：直接从 state 读取以保持响应式；0 不显示；>=10 显示 N
      if (this.cellCount(key) > 0) {
        Text(this.cellCount(key) >= 10 ? 'N' : this.cellCount(key).toString())
          .fontSize(12)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.font_on_brand'))
          .backgroundColor(Palette.accentFill())
          .width(18)
          .height(18)
          .borderRadius(999)
          .textAlign(TextAlign.Center)
          .margin({ left: 6 })
          .animation({ duration: 180, curve: Curve.EaseOut })
      }
    }
    .width('100%')
    .padding({ left: 10, right: 10, top: 8, bottom: 8 })
    .backgroundColor(this.selectedSourceKey === key ? (this.isDark ? $r('app.color.interactive_select') : $r('app.color.interactive_select')) : Color.Transparent)
    .borderRadius(8)
    .margin({ bottom: 4 })
    .animation({ duration: 180, curve: Curve.EaseOut })
    .clickEffect({ level: ClickEffectLevel.LIGHT })
    .onClick(() => {
      // 切源筛选是直接替换数据集，不把整个 Grid 包进 animateTo
      this.onSelectSource(key);
    })
  }

  /** 来源栏统一按「有搜索结果」过滤：配置源与规则站点一视同仁，无结果不显示 */
  private syncVisibleSourceKeys(): void {
    if (!this.hasSearched) {
      this.visibleSourceKeys = this.sourceKeys.slice();
      return;
    }
    const configOut: string[] = [];
    for (const key of this.sourceKeys) {
      if ((this.hitCounts.get(key) ?? 0) > 0) configOut.push(key);
    }
    const ruleOut: string[] = [];
    for (const key of this.ruleSiteKeys) {
      if ((this.hitCounts.get(key) ?? 0) > 0) ruleOut.push(key);
    }
    this.visibleSourceKeys = configOut.concat(ruleOut);
    // 当前选中的源如果没结果被移除，回到"全部来源"
    if (this.selectedSourceKey !== ALL_SOURCE_KEY
      && (this.hitCounts.get(this.selectedSourceKey) ?? 0) <= 0) {
      this.selectedSourceKey = ALL_SOURCE_KEY;
      this.refreshFiltered();
      this.syncSourceBarSelection();
    }
  }

  /** 宽屏来源列表中：仅有结果的配置源 */
  private visibleConfigKeys(): string[] {
    return this.visibleSourceKeys.filter((k: string): boolean => !k.startsWith(RULE_SITE_PREFIX));
  }

  /** 宽屏来源列表中：仅有结果的规则站点 */
  private visibleRuleSiteKeys(): string[] {
    return this.visibleSourceKeys.filter((k: string): boolean => k.startsWith(RULE_SITE_PREFIX));
  }

  /** 响应式获取某个源当前的搜索结果数量（key=ALL_SOURCE_KEY 时返回全部）*/
  private cellCount(key: string): number {
    if (key === ALL_SOURCE_KEY) return this.searchResults.length;
    if (key.startsWith(RULE_SITE_PREFIX)) return (this.ruleSiteResults.get(key) ?? []).length;
    return this.hitCounts.get(key) ?? 0;
  }

  // 统一页面转场：淡入淡出替代系统默认滑动，消除大屏切换跳切感
  pageTransition() {
    PageTransitionEnter({ type: RouteType.None, duration: 150, curve: Curve.EaseOut })
      .opacity(0)
    PageTransitionExit({ type: RouteType.None, duration: 120, curve: Curve.EaseIn })
      .opacity(0)
  }

  @Builder
  SourceChip(label: string, key: string) {
    Text(label)
      .fontSize(13)
      .fontWeight(this.selectedSourceKey === key ? FontWeight.Medium : FontWeight.Regular)
      .fontColor(this.selectedSourceKey === key ? $r('app.color.font_on_brand') : Palette.textPrimary(this.isDark))
      .height(44)
      .padding({ left: 14, right: 14 })
      .borderRadius(22)
      .backgroundColor(this.selectedSourceKey === key ? Palette.accentFill() : tintFor(GlassScene.FLOATING_PILL))
      .margin({ left: 4, right: 4 })
      .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
      .accessibilityDescription(label)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .clickEffect({ level: ClickEffectLevel.LIGHT })
      .onClick(() => {
        // 与宽屏 SourceCell 一致：切换选中源后必须立即刷新 @State 数据集，LazyForEach 才会重绘
        this.onSelectSource(key);
      })
  }

  private sourceLabel(key: string): string {
    if (key === ALL_SOURCE_KEY) return '全部来源';
    if (key.startsWith(RULE_SITE_PREFIX)) return this.ruleSiteNames.get(key) ?? key;
    return this.sourceNames.get(key) ?? key;
  }

  private narrowSourceKeys(): string[] {
    return [ALL_SOURCE_KEY].concat(this.visibleSourceKeys);
  }

  build() {
    Stack() {
      PageNav({ hideTitleBar: true, showBack: false, isDark: this.isDark }) {
        Column() {
          Column().width('100%').height(this.topSafe)

          Row() {
            if (this.hasSearched && (this.sourceKeys.length > 0 || this.ruleSiteKeys.length > 0) && isWide(this.bp)) {
              Column() {
                Text('搜索来源')
                  .fontSize(12)
                  .fontColor(Palette.textSecondary(this.isDark))
                  .padding({ left: 10, top: 6, bottom: 6 })
                List({ scroller: this.sourceListScroller }) {
                  ListItem() { this.SourceCell('全部来源', ALL_SOURCE_KEY) }
                  ForEach(this.visibleConfigKeys(), (key: string) => {
                    ListItem() {
                      this.SourceCell(this.sourceNames.get(key) ?? key, key)
                    }
                  }, (key: string): string => 'src_' + key)
                  if (this.visibleRuleSiteKeys().length > 0) {
                    ListItem() {
                      Text('规则站点')
                        .fontSize(11)
                        .fontColor(Palette.textSecondary(this.isDark))
                        .padding({ left: 10, top: 8, bottom: 4 })
                    }
                  }
                  ForEach(this.visibleRuleSiteKeys(), (key: string) => {
                    ListItem() {
                      this.SourceCell(this.sourceLabel(key), key)
                    }
                  }, (key: string): string => 'rs_' + key)
                }
                .width('100%')
                .layoutWeight(1)
                .scrollBar(BarState.Off)
                .edgeEffect(EdgeEffect.Spring)
              }
              .width(140)
              .height('100%')
              .padding({ top: 8, bottom: 8, left: 6, right: 4 })
              .backgroundColor(tintFor(GlassScene.PANEL))
              .backgroundBlurStyle(blurStyleFor(GlassScene.PANEL), blurOptions(this.isDark))
              .border({ width: { right: 0.5 }, color: Palette.glassBorder(this.isDark) })
              .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ x: -20 })).animation({ duration: 220, curve: Curve.EaseOut }))
            }

            Column() {
              if (this.hasSearched && (this.sourceKeys.length > 0 || this.ruleSiteKeys.length > 0) && !isWide(this.bp)) {
                List({ scroller: this.sourceChipScroller }) {
                  ForEach(this.narrowSourceKeys(), (key: string) => {
                    ListItem() {
                      this.SourceChip(this.sourceLabel(key), key)
                    }
                  }, (key: string): string => 'src_chip_' + key)
                }
                .listDirection(Axis.Horizontal)
                .scrollBar(BarState.Off)
                .edgeEffect(EdgeEffect.Spring)
                .padding({ left: 8, right: 8 })
                .width('100%')
                .height(48)
                .border({ width: { bottom: 0.5 }, color: Palette.glassBorder(this.isDark) })
              }
              if (this.loading && this.searchResults.length === 0) {
                LoadingIndicator()
              } else if (this.hasSearched && this.filteredList.length === 0) {
                EmptyState({ text: this.errorMsg.length > 0 ? this.errorMsg : '未找到相关内容', onRetry: (): void => { this.doSearch() } })
              } else if (this.filteredList.length > 0) {
                Column() {
                  Row() {
                    Text(this.selectedSourceKey === ALL_SOURCE_KEY
                      ? '搜索结果: ' + this.filteredList.length + ' 条'
                        + (this.filteredOutCount > 0 ? '  ·  已滤除 ' + this.filteredOutCount + ' 条低相关' : '')
                      : this.sourceLabel(this.selectedSourceKey) + ': ' + this.filteredList.length + ' 条')
                      .fontSize(12)
                      .fontColor(Palette.textSecondary(this.isDark))
                      .layoutWeight(1)
                    if (this.loading) {
                      Text('搜索中...')
                        .fontSize(12)
                        .fontColor(Palette.textSecondary(this.isDark))
                        .margin({ left: 8 })
                    }
                    if (this.narrowSourceKeys().length > 1) {
                      Text((this.narrowSourceKeys().indexOf(this.selectedSourceKey) + 1)
                        + '/' + this.narrowSourceKeys().length + ' · 滑动切源')
                        .fontSize(11)
                        .fontColor(Palette.textTertiary(this.isDark))
                        .margin({ left: 8 })
                    }
                  }
                  .width('100%')
                  .padding({ left: 12, right: 12, top: 8, bottom: 4 })

                  Scroll() {
                    GridRow({
                      columns: { xs: 2, sm: 3, md: this.vbp === VB_MD ? 3 : 4, lg: this.vbp === VB_SM ? 6 : 5, xl: 6 },
                      breakpoints: { value: ['320vp', '600vp', '840vp', '1440vp'], reference: BreakpointsReference.WindowSize },
                      gutter: { x: 10, y: 12 }
                    }) {
                      LazyForEach(this.filteredDS, (item: VodItem, index: number) => {
                        GridCol({ span: 1 }) {
                          VodCard({ item: item, pic: item.pic, note: item.note, title: item.name, bp: this.bp, onItemClick: (vod: VodItem): void => { this.goDetail(vod) } })
                        }
                      }, (item: VodItem, index: number): string => item.sourceKey + '_' + item.id + '_' + index + '_' + item.pic.length)
                    }
                    .padding(12)
                    .width('100%')
                  }
                  .width('100%')
                  .constraintSize({ maxWidth: 1280 })
                  .alignSelf(ItemAlign.Center)
                  .layoutWeight(1)
                  .scrollBar(BarState.Off)
                  .edgeEffect(EdgeEffect.Spring)
                  .align(Alignment.TopStart)
                }
                .layoutWeight(1)
              } else {
                Column() {
                  Text('输入关键词开始搜索')
                    .fontSize(16)
                    .fontColor(Palette.textSecondary(this.isDark))
                }
                .width('100%')
                .layoutWeight(1)
                .justifyContent(FlexAlign.Center)
                .alignItems(HorizontalAlign.Center)
              }
            }
            .layoutWeight(1)
            .height('100%')
            // 结果区左右滑动切换来源：顶部来源 chips 的横向 Scroll 优先消费，纵向结果滚动不受影响
            .gesture(
              PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 40 })
                .onActionEnd((event: GestureEvent): void => {
                  if (event.offsetX <= -40) {
                    this.switchSourceBySwipe(1);
                  } else if (event.offsetX >= 40) {
                    this.switchSourceBySwipe(-1);
                  }
                })
            )
          }
          .width('100%')
          .layoutWeight(1)
          .alignItems(VerticalAlign.Top)

          Column() {
            // 热门搜索（豆瓣热榜，6 小时缓存，横向可拖动）
            if (this.hotWords.length > 0) {
              Row() {
                Text('热搜')
                  .fontSize(12)
                  .fontColor(Palette.accent())
                  .fontWeight(FontWeight.Medium)
                  .margin({ right: 8 })
                Scroll() {
                  Row({ space: 8 }) {
                    ForEach(this.hotWords, (kw: string, idx: number) => {
                      Text(kw)
                        .fontSize(14)
                        .fontColor(Palette.textPrimary(this.isDark))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ maxWidth: 160 })
                        .height(44)
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .accessibilityDescription('搜索热词：' + kw)
                        .accessibilityRole(AccessibilityRoleType.BUTTON)
                        .padding({ left: 12, right: 12 })
                        .backgroundColor(tintFor(GlassScene.FLOATING_PILL))
                        .backgroundBlurStyle(blurStyleFor(GlassScene.FLOATING_PILL), blurOptions(this.isDark))
                        .borderRadius(999)
                        .border({ width: 1, color: Palette.glassBorder(this.isDark) })
                        .textAlign(TextAlign.Center)
                        .animation({ duration: 180, curve: Curve.EaseOut })
                        .clickEffect({ level: ClickEffectLevel.LIGHT })
                        .onClick(() => { this.keyword = kw; this.doSearch(); })
                    }, (kw: string, idx: number): string => 'hot_' + idx + '_' + kw)
                  }
                  .padding({ right: 8 })
                }
                .scrollable(ScrollDirection.Horizontal)
                .scrollBar(BarState.Off)
                .layoutWeight(1)
                .height(44)
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
              .margin({ bottom: 8 })
              .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -10 })).animation({ duration: 220, curve: Curve.EaseOut }))
            }

            // 搜索历史（横向可滚动，最多 10 条，右侧固定清除按钮）
            if (this.searchHistory.length > 0) {
              Row() {
                Text('搜索历史')
                  .fontSize(12)
                  .fontColor(Palette.accent())
                  .fontWeight(FontWeight.Medium)
                  .margin({ right: 8 })
                Scroll() {
                  Row({ space: 8 }) {
                    ForEach(this.searchHistory, (kw: string, idx: number) => {
                      Text(kw)
                        .fontSize(14)
                        .fontColor(Palette.textPrimary(this.isDark))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ maxWidth: 140 })
                        .height(44)
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .accessibilityDescription('搜索历史：' + kw)
                        .accessibilityRole(AccessibilityRoleType.BUTTON)
                        .padding({ left: 12, right: 12 })
                        .backgroundColor(tintFor(GlassScene.FLOATING_PILL))
                        .backgroundBlurStyle(blurStyleFor(GlassScene.FLOATING_PILL), blurOptions(this.isDark))
                        .borderRadius(22)
                        .border({ width: 1, color: Palette.glassBorder(this.isDark) })
                        .textAlign(TextAlign.Center)
                        .animation({ duration: 180, curve: Curve.EaseOut })
                        .clickEffect({ level: ClickEffectLevel.LIGHT })
                        .onClick(() => { this.keyword = kw; this.doSearch(); })
                    }, (kw: string, idx: number): string => 'sh_' + idx + '_' + kw)
                  }
                  .padding({ right: 8 })
                }
                .scrollable(ScrollDirection.Horizontal)
                .scrollBar(BarState.Off)
                .layoutWeight(1)
                .height(44)

                Row() {
                  SymbolGlyph($r('sys.symbol.trash'))
                    .fontSize(16)
                    .fontColor([Palette.textSecondary(this.isDark)])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                }
                .width(48)
                .height(48)
                .justifyContent(FlexAlign.Center)
                .alignItems(VerticalAlign.Center)
                .backgroundColor(tintFor(GlassScene.FLOATING_PILL))
                .backgroundBlurStyle(blurStyleFor(GlassScene.FLOATING_PILL), blurOptions(this.isDark))
                .borderRadius(24)
                .border({ width: 1, color: Palette.glassBorder(this.isDark) })
                .accessibilityDescription('清空搜索历史')
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .margin({ left: 8 })
                .clickEffect({ level: ClickEffectLevel.LIGHT })
                .onClick(() => this.clearSearchHistory())
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
              .margin({ bottom: 8 })
              .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -10 })).animation({ duration: 220, curve: Curve.EaseOut }))
            }

            Row() {
              Row() {
                SymbolGlyph($r('sys.symbol.chevron_left'))
                  .fontSize(24)
                  .fontColor([Palette.textPrimary(this.isDark)])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(48)
              .height(48)
              .justifyContent(FlexAlign.Center)
              .alignItems(VerticalAlign.Center)
              .backgroundColor(tintFor(GlassScene.FLOATING_PILL))
              .backgroundBlurStyle(blurStyleFor(GlassScene.FLOATING_PILL), blurOptions(this.isDark))
              .borderRadius(999)
              .border({ width: 1, color: Palette.glassBorder(this.isDark) })
              .shadow({ radius: 24, color: $r('app.color.shadow_soft'), offsetX: 0, offsetY: 8 })
              .accessibilityDescription('返回上一页')
              .accessibilityRole(AccessibilityRoleType.BUTTON)
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => this.goBack())

              TextInput({ text: this.keyword, placeholder: '输入关键词搜索' })
                .fontSize(16)
                .fontColor(Palette.textPrimary(this.isDark))
                .placeholderColor(Palette.textSecondary(this.isDark))
                .backgroundColor(tintFor(GlassScene.FLOATING_PILL))
                .backgroundBlurStyle(blurStyleFor(GlassScene.FLOATING_PILL), blurOptions(this.isDark))
                .borderRadius(999)
                .border({ width: 1, color: Palette.glassBorder(this.isDark) })
                .shadow({ radius: 24, color: $r('app.color.shadow_soft'), offsetX: 0, offsetY: 8 })
                .height(48)
                .padding({ left: 18, right: 18 })
                .layoutWeight(1)
                .margin({ left: 10, right: 10 })
                .copyOption(CopyOptions.LocalDevice)
                .onChange((value: string) => { this.keyword = value })
                .onSubmit(() => this.doSearch())

              Row() {
                SymbolGlyph($r('sys.symbol.magnifyingglass'))
                  .fontSize(24)
                  .fontColor([Palette.textPrimary(this.isDark)])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(48)
              .height(48)
              .justifyContent(FlexAlign.Center)
              .alignItems(VerticalAlign.Center)
              .backgroundColor(tintFor(GlassScene.FLOATING_PILL))
              .backgroundBlurStyle(blurStyleFor(GlassScene.FLOATING_PILL), blurOptions(this.isDark))
              .borderRadius(999)
              .border({ width: 1, color: Palette.glassBorder(this.isDark) })
              .shadow({ radius: 24, color: $r('app.color.shadow_soft'), offsetX: 0, offsetY: 8 })
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => this.doSearch())
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
          .width('100%')
          .padding({ left: DS.hPadding(this.bp) + this.leftSafe, right: DS.hPadding(this.bp) + this.rightSafe, top: 8, bottom: Math.max(28, 8 + this.bottomSafe) })
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .height('100%')
        .backgroundColor(Palette.bg(this.isDark))
      }
    }
    .width('100%')
    .height('100%')
  }
}
