/**
 * 详情页
 * 展示视频详情、播放线路、剧集列表
 */
import { router } from '@kit.ArkUI';
import { openMpvPlayer } from '../utils/MpvLaunchHelper';
import { VodItemDataSource } from '../components/ListDataSource';
import { promptAction } from '@kit.ArkUI';
import { display } from '@kit.ArkUI';
import { window } from '@kit.ArkUI';
import { common, Want } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { dispatchDownloads, DownloadItem } from '../utils/DownloadDispatcher';
import { MagnetTaskManager, MagnetPrepareProgress, MagnetVideoItem, MagnetMetadataResult } from '../service/MagnetTaskManager';
import { MagnetOpenStreamResult } from '../api/MagnetEngine';
import { parseMagnet } from '../api/MagnetEngine';
import { SourceViewModel } from '../viewmodel/SourceViewModel';
import { VodInfo, VodSeries, VodSeriesFlag, VodItem, AbsXml } from '../model/Movie';
import { getApiConfig } from '../api/ApiConfig';
import { SourceBean, isSearchable } from '../model/SourceBean';
import { VodCard } from '../components/VodCard';
import { NetworkImage } from '../components/NetworkImage';
import { LoadingIndicator } from '../components/LoadingIndicator';
import { EmptyState } from '../components/EmptyState';
import { SeriesDataSource } from '../components/SeriesDataSource';
import { CollectRepository, HistoryRepository, HistoryRecord } from '../data/Database';
import { formatError } from '../utils/HttpUtil';
import { getGridColumns as getGridColumnsImpl, VB_SM, VB_MD, VB_LG, VerticalBreakpoint, Breakpoint, BP_XS, BP_SM, BP_MD, BP_LG, BP_XL, getBreakpoint, isWide, getBottomSafeAreaVp, getTopSafeAreaVp, getTopSafeAreaSync, getLeftSafeAreaVp, getRightSafeAreaVp } from '../utils/ScreenAdapter';
import { ResponsiveWindowObserver } from '../utils/ResponsiveWindowObserver';
import { DS } from '../utils/DesignSystem';
import { Palette } from '../utils/ThemeManager';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { OrientationManager } from '../utils/OrientationManager';
import { DoubanRating } from '../utils/DoubanRating';
import { GlassScene, tintFor } from '../utils/MaterialSpec';
import { PageNav } from '../components/PageNav';
import { BottomSheet } from '../components/BottomSheet';
import { RichMediaMeta, RichCast, RichCompany, RichSimilar, RichParental, PersonDetail, CompanyDetail, fetchRichMediaMeta, fetchPersonDetail, fetchCompanyDetail, clearRichMetaCache } from '../utils/RichMediaMeta';
import { isUnsafePlaybackUrl, resolvePlaybackUrl } from '../utils/PlaybackUrlResolver';
import { isHikerApi, hikerRuleTypeForKey } from '../utils/HikerRuleStore';
import { extractCoverQuery, extractCoverYear } from '../utils/SearchCoverEnricher';

const AGG_ALL_SOURCES: string = '__ALL__';
/** 剧集分页：每页行数（列数按屏幕断点自动变化） */
const EP_ROWS_PER_PAGE: number = 6;
const EMPTY_HEADERS: Record<string, string> = {};

/**
 * 磁力载荷归一化：规则（如 MagnetSearch）详情用 Copy Magnet 条目把磁力包成
 * copy://magnet:?xt=...，Open Magnet 条目则是裸 magnet:?xt=...，统一还原为 magnet URI。
 * 非磁力的 copy:// 口令（迅雷/ed2k 等）返回空串，保持原有复制链路。
 */
function magnetTargetOf(raw: string): string {
  const s: string = (raw ?? '').trim();
  if (/^magnet:\?/i.test(s)) { return s; }
  if (/^copy:\/\/magnet:\?/i.test(s)) { return s.substring('copy://'.length); }
  return '';
}

/** 归一化后的「复制磁力链」按钮动作标记：只复制，不进入播放/下载链路 */
function isMagnetCopyAction(raw: string): boolean {
  return /^copy:\/\/magnet:\?/i.test((raw ?? '').trim());
}

interface DetailParams {
  vodId: string;
  sourceKey: string;
  name: string;
  pic?: string;
  /** 进入详情时首页选中的分类名（如「听书」），海阔规则本身 type=video/other 时用于识别听书 */
  categoryName?: string;
}

interface MpvEpisodeParam {
  name: string;
  url: string;
}

interface ResolvedDownload {
  url: string;
  headers: Record<string, string>;
}

/** 播放链路解析结果：命中磁力时自动转交磁力引擎，否则透传直链避免下游重复解析 */
interface ResolvedPlaybackEntry {
  magnet: string;
  url: string;
  headers: Record<string, string>;
  resolved: boolean;
}

/** 预解析后详情页「播放线路」中单个视频文件条目对应的种子任务与文件下标 */
interface MagnetDetailFileRef {
  taskId: number;
  magnet: string;
  fileIdx: number;
  size: number;
  fileName: string;
}

interface MagnetFlagGroup {
  flagName: string;
  magnets: string[];
}

function formatMagnetFileSize(bytes: number): string {
  if (bytes <= 0) return '';
  if (bytes < 1024) return String(bytes) + ' B';
  if (bytes < 1048576) return (bytes / 1024).toFixed(1) + ' KB';
  if (bytes < 1073741824) return (bytes / 1048576).toFixed(1) + ' MB';
  return (bytes / 1073741824).toFixed(2) + ' GB';
}

@Entry
@Component
struct DetailPage {
  @State vodId: string = '';
  @State sourceKey: string = '';
  @State name: string = '';
  @State pic: string = '';
  /** 首页传入的分类名（收藏/历史/搜索无此上下文，靠 URL 特征兜底判听书） */
  private categoryName: string = '';
  @State vodInfo: VodInfo | null = null;
  @State loading: boolean = false;
  @State hasError: boolean = false;
  @State errorMsg: string = '';
  @State doubanRating: string = '';
  @State currentFlagIndex: number = 0;
  @State isCollected: boolean = false;
  @State richMeta: RichMediaMeta | null = null;
  @State metaLoading: boolean = false;
  @State galleryTab: number = 0;
  // 演员详情弹窗
  @State showPersonSheet: boolean = false;
  @State personLoading: boolean = false;
  @State personDetail: PersonDetail | null = null;
  @State personName: string = '';
  @State personImage: string = '';
  @State personCharacter: string = '';
  @State personRole: string = '';
  private personReqSeq: number = 0;
  // 制作方详情弹窗
  @State showCompanySheet: boolean = false;
  @State companyLoading: boolean = false;
  @State companyDetail: CompanyDetail | null = null;
  @State companyName: string = '';
  @State companyLogo: string = '';
  private companyReqSeq: number = 0;
  @State summaryExpanded: boolean = false;
  private metaReqSeq: number = 0;
  @State downloading: boolean = false;
  @State showDownloadChoice: boolean = false;
  @State parsingDone: number = 0;
  @State parsingTotal: number = 0;
  private magnetHandledCount: number = 0;
  @State private magnetParsing: boolean = false;
  @State private magnetParseSeconds: number = 0;
  @State private magnetParsePeers: number = 0;
  @State private magnetParseHint: string = '';
  private magnetCanceled: boolean = false;
  /** 进入详情页展示前的种子元数据预解析状态（解析失败直接提示并返回列表，不展示详情） */
  @State private magnetPreDetail: boolean = false;
  @State private magnetParseIndex: number = 0;
  @State private magnetParseTotal: number = 0;
  @State private magnetVideoFlags: string[] = [];
  /** 视频文件 VodSeries 对象引用 → 种子 taskId + fileIdx（点击哪个文件播哪个） */
  private magnetFileRefs: Map<VodSeries, MagnetDetailFileRef> = new Map<VodSeries, MagnetDetailFileRef>();
  private pageDestroyed: boolean = false;
  private pendingDownloadFlag: VodSeriesFlag | null = null;
  private pendingDownloadSeries: VodSeries[] = [];
  private pendingDownloadTargetIndex: number = 0;
  @State watchedEps: Set<string> = new Set<string>();
  @State watchedCurrentEpIndex: number = -1;
  @State seriesResumeMs: number = 0;
  @State epProgress: Map<string, string> = new Map<string, string>();
  @State reverseSort: boolean = false;
  @State epPage: number = 0;
  // 聚合搜索（豆瓣等推荐源无播放源时，按片名跨源搜索可播放结果）
  @State aggregateMode: boolean = false;
  @State searching: boolean = false;
  @State searchResults: VodItem[] = [];
  @State searchDoneCount: number = 0;
  @State searchTotalCount: number = 0;
  @State aggregateFilteredList: VodItem[] = [];
  @State aggregateVisibleSourceKeys: string[] = [];
  @State aggregateSourceNames: Map<string, string> = new Map();
  @State aggregateHitCounts: Map<string, number> = new Map();
  @State aggregateSelectedSourceKey: string = AGG_ALL_SOURCES;
  @State breakpoint: Breakpoint = BP_SM;
  @State vbp: VerticalBreakpoint = VB_LG;
  private responsiveObserver = new ResponsiveWindowObserver((bp: Breakpoint, _isLand: boolean, vbp: VerticalBreakpoint): void => {
    this.breakpoint = bp;
    this.vbp = vbp;
});

  @StorageProp('isDarkMode') isDark: boolean = true;
  @State bottomInset: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  // 默认先留出状态栏高度，避免异步取 avoidArea 之前标题压到时钟/状态栏
  @State topInset: number = 38;
  @State leftInset: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightInset: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  /** 剧集 LazyForEach 数据源；状态变化时必须 setData */
  private seriesDS: SeriesDataSource = new SeriesDataSource();
  private aggregateFilteredDS: VodItemDataSource = new VodItemDataSource();
  private aggregateSourceOrder: string[] = [];
  /** 跨源搜索顶部来源栏滚动联动（与搜索页一致） */
  private aggregateChipScroller: ListScroller = new ListScroller();
  private lastAggScrolledSourceKey: string = '';
  /** 剧集数组缓存：倒序/切线路只算一次，避免每个 LazyForEach 单元格反复 slice().reverse() */
  private seriesCacheKey: string = '';
  private seriesCacheList: VodSeries[] = [];
  /** 聚合搜索代际：退页或重新搜索后丢弃旧 worker 的回调 */
  private aggregateGen: number = 0;
  private displayListener: ((id: number) => void) | null = null;
  private foldListener: ((s: display.FoldStatus) => void) | null = null;
  /** avoidAreaChange 回调引用：匿名回调无法 off，会导致监听随进出页面累积并钉住整个页面实例 */
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;
  /** 注册监听时用的窗口实例，供 aboutToDisappear 里 off 用 */
  private avoidWin: window.Window | null = null;
  private mpvLaunching: boolean = false;


  aboutToAppear() {
    this.pageDestroyed = false;
    try { this.responsiveObserver.attach(this.getUIContext().getHostContext() as common.UIAbilityContext); } catch (_eResp) {}
    const params = router.getParams() as DetailParams;
    if (params) {
      this.vodId = params.vodId;
      this.sourceKey = params.sourceKey;
      this.name = (params.name ?? '').trim();
      this.pic = params.pic !== undefined ? params.pic : '';
      this.categoryName = params.categoryName !== undefined ? params.categoryName : '';
    }
    this.initAdaptation();
    this.loadDetail();
    this.checkCollect();
    // 首次进入由紧随其后的 onPageShow 统一加载已看进度，避免首次进入读两次
  }

  async onPageShow(): Promise<void> {
    this.mpvLaunching = false;
    // 从播放器返回时恢复「设置-通用」的全局方向，强制方向只作用于播放页
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await OrientationManager.resetToSystem(ctx);
    } catch (_e) {}
    // 每次回到详情页，刷新已看集数着色，并把正在播的集数翻到可见页
    await this.loadWatched();
    this.jumpToWatchedPage();
    this.refreshEpisodePage();
  }

  async loadWatched(): Promise<void> {
    try {
      const rec: HistoryRecord | null = await HistoryRepository.get(this.vodId, this.sourceKey);
      let resolved: HistoryRecord | null = rec;
      let byName: boolean = false;
      if (resolved === null && this.vodInfo !== null) {
        resolved = await HistoryRepository.getLatestByName(this.vodInfo.name);
        byName = resolved !== null;
      }
      // 记住剧名对应的最近播放集数与时间点；同剧名换源/换线路也能接着看
      this.seriesResumeMs = resolved !== null && resolved.position > 10000 ? resolved.position : 0;
      const set: Set<string> = new Set<string>();
      if (resolved) {
        // 播放记录里的 flag 优先：换源/换线路后也能定位到当时看的线路
        if (resolved.flag.length > 0 && this.vodInfo !== null) {
          const wantedFlag: string = resolved.flag;
          const idx: number = this.vodInfo.seriesFlags.findIndex((f: VodSeriesFlag): boolean => f.name === wantedFlag);
          if (idx >= 0) { this.currentFlagIndex = idx; }
        }
        // 记录里存的是原始集数下标，倒序显示时要换算成排序后的显示位
        this.watchedCurrentEpIndex = this.epRealToSorted(resolved.epIndex);
        const raw: string = resolved.watchedEps ?? '';
        if (raw.length > 0) {
          try {
            const arr: Object = JSON.parse(raw) as Object;
            if (Array.isArray(arr)) {
              const list: string[] = arr as string[];
              for (const it of list) { if (typeof it === 'string' && it.length > 0) set.add(it); }
            }
          } catch (_e) {}
        }
      } else {
        this.watchedCurrentEpIndex = -1;
      }
      this.watchedEps = set;
      // 解析每集播放进度
      const pmap: Map<string, string> = new Map<string, string>();
      if (resolved) {
        const rawP: string = resolved.epProgress ?? '';
        if (rawP.length > 0) {
          try {
            const obj: Object = JSON.parse(rawP) as Object;
            if (obj && typeof obj === 'object') {
              const dict: Record<string, string> = obj as Record<string, string>;
              for (const k of Object.keys(dict)) {
                const v: string = dict[k];
                if (typeof v === 'string' && v.length > 0) pmap.set(k, v);
              }
            }
          } catch (_e) {}
        }
      }
      this.epProgress = pmap;
    } catch (_e) {}
  }

  private getEpProgressFraction(realIndex: number): number {
    const info: VodInfo | null = this.vodInfo;
    if (!info || info.seriesFlags.length === 0) return 0;
    const flag: VodSeriesFlag | undefined = info.seriesFlags[this.currentFlagIndex];
    if (!flag) return 0;
    const raw: string | undefined = this.epProgress.get(flag.name + '|' + String(realIndex));
    if (!raw) return 0;
    const parts: string[] = raw.split('|');
    if (parts.length < 2) return 0;
    const p: number = Number.parseInt(parts[0], 10);
    const d: number = Number.parseInt(parts[1], 10);
    if (!isFinite(p) || !isFinite(d) || d <= 0) return 0;
    let frac: number = p / d;
    if (frac < 0.02) frac = 0.02;
    if (frac > 1) frac = 1;
    return frac;
  }

  private isWatchedEp(index: number): boolean {
    const info: VodInfo | null = this.vodInfo;
    if (!info || info.seriesFlags.length === 0) return false;
    const flag: VodSeriesFlag | undefined = info.seriesFlags[this.currentFlagIndex];
    if (!flag) return false;
    return this.watchedEps.has(flag.name + '|' + String(index));
  }

  aboutToDisappear() {
    this.pageDestroyed = true;
    this.magnetCanceled = true; // 离开详情页时中止后台磁力解析回调
    this.responsiveObserver.detach();
    this.aggregateGen++; // 丢弃仍在进行的聚合搜索回调（worker 内部自行结束，不再写已销毁页面）
    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_eOff) {}
      this.avoidCb = null;
      this.avoidWin = null;
    }

    if (this.displayListener) {
      try {
        display.off('change', this.displayListener);
      } catch (e) {
      }
      this.displayListener = null;
    }
    if (this.foldListener) {
      try {
        display.off('foldStatusChange', this.foldListener);
      } catch (e) {
      }
      this.foldListener = null;
    }
  }

  private async initAdaptation() {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 先把顶部状态栏高度同步式拿到（window.getWindowAvoidArea 同步 API），再取其余三边
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      const th: number = getTopSafeAreaSync(win);
      if (th > 0) this.topInset = th;
    } catch (_eTop) {}
    const topVp: number = await getTopSafeAreaVp(ctx);
    if (topVp > 0) this.topInset = topVp;
    this.bottomInset = await getBottomSafeAreaVp(ctx) + DS.cornerInset(this.breakpoint);
    this.leftInset = await getLeftSafeAreaVp(ctx) + DS.cornerInset(this.breakpoint);
    this.rightInset = await getRightSafeAreaVp(ctx) + DS.cornerInset(this.breakpoint);
    this.displayListener = (_id: number): void => {
      getBottomSafeAreaVp(ctx).then((v: number): void => { this.bottomInset = v + DS.cornerInset(this.breakpoint); });
      getTopSafeAreaVp(ctx).then((v: number): void => { if (v > 0) this.topInset = v; });
      getLeftSafeAreaVp(ctx).then((v: number): void => { this.leftInset = v + DS.cornerInset(this.breakpoint); });
      getRightSafeAreaVp(ctx).then((v: number): void => { this.rightInset = v + DS.cornerInset(this.breakpoint); });
    };
    this.foldListener = (_s: display.FoldStatus): void => {
      if (this.displayListener) {
        this.displayListener(0);
      }
    };
    try {
      display.on('change', this.displayListener);
      display.on('foldStatusChange', this.foldListener);
    } catch (e) {
    }
    // 监听安全区变化：状态栏/导航条高度就绪或横竖屏切换时动态更新，避免顶栏压住状态栏
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      this.avoidWin = win;
      this.avoidCb = (data): void => {
        if (data.type === window.AvoidAreaType.TYPE_SYSTEM || data.type === window.AvoidAreaType.TYPE_CUTOUT) {
          const th: number = getTopSafeAreaSync(win);
          if (th > 0) { this.topInset = th; }
        } else if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          const bh: number = data.area.bottomRect.height;
          if (bh > 0) { this.bottomInset = px2vp(bh) + DS.cornerInset(this.breakpoint); }
        }
      };
      win.on('avoidAreaChange', this.avoidCb);
    } catch (e) {
    }
  }

  private isMagnetVideoFlag(flagName: string): boolean {
    return this.magnetVideoFlags.indexOf(flagName) >= 0;
  }

  private isCurrentMagnetVideoFlag(): boolean {
    const info: VodInfo | null = this.vodInfo;
    if (info === null || info.seriesFlags.length === 0) return false;
    const flag: VodSeriesFlag | undefined = info.seriesFlags[this.currentFlagIndex];
    return flag !== undefined && this.isMagnetVideoFlag(flag.name);
  }

  /**
   * 进入详情页展示前先解析磁力元数据：
   * - 纯磁力线路（含 copy://magnet 与裸 magnet 混合去重）先逐个 prepareMetadata 解析种子元数据；
   * - 解析成功：把该线路的 seriesMap 替换为种子内全部视频文件（自然路径排序），
   *   VodSeries.url 保留真实 magnet URI（下载/复制兼容），点击时通过 magnetFileRefs 精确播对应文件；
   * - 解析失败/超时：prepareMetadata 内部已把无元数据任务自动移除，这里直接提示
   *   「没有可用种子，无法播放」并 router.back() 退回列表，不渲染详情内容；
   * - 若 vodId 本身就是磁力且源详情无线路，则合成一条磁力线路后走同一预解析流程。
   */
  private async preparseMagnetFlags(info: VodInfo): Promise<boolean> {
    this.magnetFileRefs.clear();
    this.magnetVideoFlags = [];
    const groups: MagnetFlagGroup[] = [];
    for (const flag of info.seriesFlags) {
      const list: VodSeries[] | undefined = info.seriesMap.get(flag.name);
      if (list === undefined || list.length === 0) { continue; }
      const magnets: string[] = [];
      const seen: Set<string> = new Set<string>();
      let hasNonMagnet: boolean = false;
      for (const ep of list) {
        const m: string = magnetTargetOf(ep.url);
        if (m.length === 0) { hasNonMagnet = true; break; }
        const parsed = parseMagnet(m);
        const key: string = parsed !== null ? parsed.infoHash : m;
        if (seen.has(key)) { continue; }
        seen.add(key);
        magnets.push(m);
      }
      if (!hasNonMagnet && magnets.length > 0) {
        groups.push({ flagName: flag.name, magnets: magnets });
      }
    }
    const directMagnet: string = magnetTargetOf(this.vodId);
    if (groups.length === 0 && directMagnet.length > 0) {
      groups.push({ flagName: '视频文件', magnets: [directMagnet] });
    }
    if (groups.length === 0) return true;

    let totalMagnets: number = 0;
    for (const g of groups) totalMagnets += g.magnets.length;
    this.magnetPreDetail = true;
    this.magnetParsing = true;
    this.magnetCanceled = false;
    this.magnetParseSeconds = 0;
    this.magnetParsePeers = 0;
    this.magnetParseIndex = 1;
    this.magnetParseTotal = totalMagnets;
    this.magnetParseHint = '正在连接种子节点并获取元数据…';
    const mgr: MagnetTaskManager = MagnetTaskManager.getInstance();
    const newVideoFlags: string[] = [];
    try {
      let doneMagnets: number = 0;
      for (const g of groups) {
        const fileSeries: VodSeries[] = [];
        for (let mi: number = 0; mi < g.magnets.length; mi++) {
          const magnet: string = g.magnets[mi];
          this.magnetParseIndex = doneMagnets + 1;
          this.magnetParseSeconds = 0;
          this.magnetParsePeers = 0;
          this.magnetParseHint = '正在通过 DHT / Tracker 获取种子元数据…';
          const meta: MagnetMetadataResult = await mgr.prepareMetadata(
            magnet,
            (p: MagnetPrepareProgress): void => {
              this.magnetParseSeconds = p.waitedSec;
              this.magnetParsePeers = p.peers;
              this.magnetParseHint = p.hasMeta
                ? '元数据已就绪，正在整理视频文件列表…'
                : (p.peers > 0
                  ? '已连接 ' + String(p.peers) + ' 个节点，正在交换元数据…'
                  : '正在通过 DHT / Tracker 寻找种子节点（冷启动可能需要 1~2 分钟）…');
            },
            (): boolean => this.magnetCanceled
          );
          doneMagnets++;
          if (!meta.ok) {
            this.magnetParsing = false;
            this.magnetPreDetail = false;
            // 页面已被用户手动退出（aboutToDisappear）：不再弹提示或重复返回
            if (this.pageDestroyed) return false;
            if (meta.reason !== '已取消解析') {
              let msg: string = '没有可用种子，无法播放';
              if (meta.reason === '磁力引擎初始化失败') {
                msg = '磁力引擎初始化失败';
              } else if (meta.reason === '未找到可播放的种子文件') {
                msg = '种子内没有可播放的视频文件';
              }
              promptAction.showToast({ message: msg, duration: 2200 });
            }
            router.back();
            return false;
          }
          for (const v of meta.videos) {
            const label: string = g.magnets.length > 1 ? ('磁力' + String(mi + 1) + ' · ' + v.name) : v.name;
            const item: VodSeries = { name: label, url: meta.magnet, selected: fileSeries.length === 0 };
            this.magnetFileRefs.set(item, {
              taskId: meta.taskId, magnet: meta.magnet, fileIdx: v.fileIdx, size: v.size, fileName: v.name
            });
            fileSeries.push(item);
          }
        }
        if (fileSeries.length > 0) {
          if (info.seriesMap.get(g.flagName) === undefined) {
            info.seriesFlags.push({ name: g.flagName, selected: info.seriesFlags.length === 0 });
          }
          info.seriesMap.set(g.flagName, fileSeries);
          newVideoFlags.push(g.flagName);
        }
      }
      if (info.seriesFlags.length === 0) {
        this.magnetParsing = false;
        this.magnetPreDetail = false;
        if (!this.pageDestroyed) {
          promptAction.showToast({ message: '没有可用种子，无法播放', duration: 2200 });
          router.back();
        }
        return false;
      }
      this.magnetVideoFlags = newVideoFlags;
      this.magnetParsing = false;
      this.magnetPreDetail = false;
      return true;
    } catch (_e) {
      this.magnetParsing = false;
      this.magnetPreDetail = false;
      if (this.pageDestroyed || this.magnetCanceled) {
        if (!this.pageDestroyed && this.magnetCanceled) router.back();
        return false;
      }
      promptAction.showToast({ message: '没有可用种子，无法播放', duration: 2200 });
      router.back();
      return false;
    }
  }

  /** 当前磁力线路对应的源磁力（供「复制磁力」按钮使用） */
  private currentMagnetUri(): string {
    const list: VodSeries[] = this.getCurrentSeries();
    for (const ep of list) {
      const ref: MagnetDetailFileRef | undefined = this.magnetFileRefs.get(ep);
      if (ref !== undefined) return ref.magnet;
    }
    if (list.length > 0) return magnetTargetOf(list[0].url);
    return '';
  }

  /** 复制磁力链接到系统剪贴板 */
  private copyMagnetLink(magnet: string): void {
    if (magnet.length === 0) { return; }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, magnet);
      pasteboard.getSystemPasteboard().setDataSync(data);
      promptAction.showToast({ message: '磁力链接已复制' });
    } catch (e) {
      promptAction.showToast({ message: '复制失败：' + formatError(e as Object) });
    }
  }

  /** 首个可播放条目下标（跳过「复制磁力链」动作条目） */
  private firstPlayableEpIndex(): number {
    const list: VodSeries[] = this.getCurrentSeries();
    for (let i: number = 0; i < list.length; i++) {
      if (!isMagnetCopyAction(list[i].url)) { return i; }
    }
    return -1;
  }

  /** 线路排序：直链优先、集数多的优先；播放失败过的靠后（PlayerPage 会记录到 AppStorage） */
  private rankFlags(info: VodInfo): void {
    const failedRaw: string = AppStorage.get<string>('line_failed_' + this.sourceKey + '_' + this.vodId) ?? '';
    const failed: string[] = failedRaw.length > 0 ? failedRaw.split('|') : [];
    const score = (f: VodSeriesFlag): number => {
      const list: VodSeries[] = info.seriesMap.get(f.name) ?? [];
      const first: string = list.length > 0 ? list[0].url : '';
      const direct: boolean = /\.(m3u8|mp4)(\?|$)/i.test(first);
      return (failed.indexOf(f.name) >= 0 ? 1000 : 0) + (direct ? 0 : 100) - Math.min(list.length, 500);
    };
    info.seriesFlags = info.seriesFlags.slice().sort((a: VodSeriesFlag, b: VodSeriesFlag): number => score(a) - score(b));
  }

  private async fetchDoubanRating(info: VodInfo): Promise<void> {
    this.doubanRating = '';
    const rawTitle: string = (info.name && info.name.trim().length > 0 && info.name !== '片名') ? info.name : this.name;
    const cleaned: string = extractCoverQuery(rawTitle);
    const title: string = cleaned.length > 0 ? cleaned : rawTitle.trim();
    const year: number = info.year > 0 ? info.year : extractCoverYear(rawTitle);
    const rate: string = await DoubanRating.getRating(title, year);
    this.doubanRating = rate;
  }

  async loadDetail() {
    this.loading = true;
    this.hasError = false;
    this.richMeta = null;
    this.magnetCanceled = false;
    this.seriesCacheKey = '';
    this.magnetFileRefs.clear();
    this.magnetVideoFlags = [];
    let startMeta: VodInfo | null = null;
    try {
      let info = await SourceViewModel.getDetailContent(this.sourceKey, [this.vodId]);
      // 直接以 magnet URI 作为 vodId 打开而源详情为空时，合成最小详情交给预解析流程
      if (info === null && magnetTargetOf(this.vodId).length > 0) {
        info = {
          last: '', id: this.vodId, tid: 0,
          name: this.name.length > 0 ? this.name : '磁力详情', type: '', dt: '',
          pic: this.pic, lang: '', area: '', year: 0, state: '', note: '',
          actor: '', director: '', des: '',
          seriesFlags: [], seriesMap: new Map<string, VodSeries[]>(), playFlag: '', playIndex: 0,
          playNote: '', sourceKey: this.sourceKey, playerCfg: '', reverseSort: false
        };
      }
      if (info) {
        // 部分源（XBPQ / Guard / 工具型磁力规则）详情解析不到标题、返回空白或只返回
        // "Size: ..." / "Hash: ..." 状态行：用列表页带来的 name/pic 兜底，保证标题是片名。
        if (DetailPage.isStatusLikeDetailName(info.name) && this.name.trim().length > 0) {
          info.name = this.name.trim();
        }
        if (info.pic.length === 0 && this.pic.length > 0) {
          info.pic = this.pic;
        }
      }
      if (info && (info.seriesFlags.length > 0 || magnetTargetOf(this.vodId).length > 0)) {
        // 进入详情页展示前先解析磁力元数据并把视频文件写入播放线路；失败已提示并返回列表
        const magnetOk: boolean = await this.preparseMagnetFlags(info);
        if (!magnetOk) { return; }
        this.seriesCacheKey = '';
        this.rankFlags(info);
        this.vodInfo = info;
        this.currentFlagIndex = 0;
        this.refreshEpisodePage();
        this.fetchDoubanRating(info).catch((): void => {});
        startMeta = info;
      } else {
        // 详情拿到了(info 有标题/图)但无播放线路：显示详情，不再自动跳聚合搜索。
        // 自动跳搜索会让用户以为"点详情变成搜索"，且搜索词固定来自列表页 name。
        if (info) {
          this.vodInfo = info;
          this.refreshEpisodePage();
          this.loading = false;
          this.fetchDoubanRating(info).catch((): void => {});
          startMeta = info;
        } else {
          // 详情为空：停留在错误态，由用户选择重试或手动跨源搜索，不自动进入聚合搜索。
          this.vodInfo = null;
          this.hasError = true;
          this.errorMsg = '未找到该影片详情（当前源可能不支持详情接口）';
        }
      }
    } catch (e) {
      // 详情请求异常：停留在错误态，由用户选择重试或手动跨源搜索，不自动进入聚合搜索。
      this.vodInfo = null;
      this.hasError = true;
      this.errorMsg = '详情加载失败：' + formatError(e);
    } finally {
      this.loading = false;
      if (startMeta !== null) {
        // 详情异步完成后再读一次播放记录：此时 vodInfo 已就位，能按线路/剧名定位续播集数
        await this.loadWatched();
        this.jumpToWatchedPage();
        this.refreshEpisodePage();
        this.loadRichMeta(startMeta);
      }
    }
  }

  private async loadRichMeta(info: VodInfo): Promise<void> {
    const seq: number = ++this.metaReqSeq;
    const rawTitle: string = (info.name && info.name.trim().length > 0 && info.name !== '片名') ? info.name : this.name;
    // 工具型规则（磁力等）详情标题可能是文件名，清洗后再查扩展资料，命中率更高
    const cleanTitle: string = extractCoverQuery(rawTitle);
    const title: string = cleanTitle.length > 0 ? cleanTitle : rawTitle.trim();
    // 磁力/文件名标题没有年份字段时从文件名里提取，减少同名影片误匹配
    const year: number = info.year > 0 ? info.year : extractCoverYear(rawTitle);
    if (title.trim().length === 0) { return; }
    this.metaLoading = true;
    try {
      const hint: string = info.des + ' ' + info.note + ' ' + info.name + ' ' + info.playNote;
      const meta: RichMediaMeta | null = await fetchRichMediaMeta(title, year, hint);
      if (seq !== this.metaReqSeq) { return; }
      this.richMeta = meta;
    } catch (_e) {
      if (seq === this.metaReqSeq) { this.richMeta = null; }
    } finally {
      if (seq === this.metaReqSeq) { this.metaLoading = false; }
    }
  }

  async reloadRichMeta(): Promise<void> {
    await clearRichMetaCache();
    const info: VodInfo | null = this.vodInfo;
    if (info !== null) { await this.loadRichMeta(info); }
  }

  private playTrailer(): void {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta === null || meta.trailerUrl.length === 0) { return; }
    const title: string = (this.metaTitle().length > 0 ? this.metaTitle() : '影片') + ' · 预告片';
    router.pushUrl({
      url: 'pages/PlayerPage',
      params: {
        vodId: '',
        sourceKey: '',
        name: title,
        flag: '',
        epIndex: 0,
        epName: '预告片',
        epUrl: meta.trailerUrl,
        directUrl: meta.trailerUrl,
        directTitle: title
      }
    }).catch((): void => {
      this.openExternalUrl(meta.trailerUrl);
    });
  }

  private openExternalUrl(url: string): void {
    if (url.length === 0) { return; }
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const want: Want = {
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: url
      };
      ctx.startAbility(want).catch((): void => {});
    } catch (_e) {
      promptAction.showToast({ message: '无法打开链接' });
    }
  }

  private static isStatusLikeDetailName(name: string): boolean {
    if (name === undefined || name === null) return true;
    const s: string = name.trim();
    return s.length === 0 || s === '片名'
      || /^(hash|size|filesize|md5|sha1|sha256|info|note|desc|备注|说明|大小|文件大小|哈希|校验|磁力|链接|编号)\s*[:：]/i.test(s);
  }

  private metaTitle(): string {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta !== null && meta.title.length > 0) { return meta.title; }
    if (this.vodInfo !== null && !DetailPage.isStatusLikeDetailName(this.vodInfo.name)) {
      return this.vodInfo.name;
    }
    return this.name;
  }

  /** 预告封面等横图位兜底：复用 DS 选图策略，强制横版背景优先 */
  private pickBackdrop(): string {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta !== null) {
      const picked: string = DS.pickHeroImage(this.breakpoint, meta.poster, meta.backdrop, meta.posters, 'image.tmdb.org', false);
      if (picked.length > 0) { return picked; }
    }
    return this.vodInfo !== null ? this.vodInfo.pic : '';
  }

  /**
   * 详情页顶部大图：选图策略委托给 DS.pickHeroImage（手机竖版海报 / 平板横版背景）。
   * Hero 容器高度固定(手机480vp/其他500vp)，宽度随设备变宽，具体比例分析见 DS 注释。
   */
  private metaHeroPoster(): string {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta !== null) {
      const picked: string = DS.pickHeroImage(this.breakpoint, meta.poster, meta.backdrop, meta.posters);
      if (picked.length > 0) { return picked; }
    }
    return this.vodInfo !== null ? this.vodInfo.pic : '';
  }

  private metaYear(): string {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta !== null && meta.year.length > 0) { return meta.year; }
    if (this.vodInfo !== null && this.vodInfo.year > 0) { return String(this.vodInfo.year); }
    return '';
  }

  private metaDuration(): string {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta !== null && meta.duration.length > 0) { return meta.duration; }
    if (this.vodInfo !== null && this.vodInfo.note.length > 0) { return this.vodInfo.note; }
    return '';
  }

  private metaGenres(): string[] {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta !== null && meta.genres.length > 0) { return meta.genres; }
    if (this.vodInfo !== null && this.vodInfo.type.length > 0) {
      const raw: string = this.vodInfo.type.split('/').join(' ').split('，').join(' ');
      return raw.split(' ').filter((x: string): boolean => x.trim().length > 0);
    }
    return [];
  }

  private metaRegion(): string {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta !== null && meta.region.length > 0) { return meta.region; }
    return this.vodInfo !== null ? this.vodInfo.area : '';
  }

  private metaSummary(): string {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta !== null && meta.summary.length > 0) { return meta.summary; }
    return this.vodInfo !== null ? this.vodInfo.des : '';
  }

  private metaDoubanRating(): string {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta !== null && meta.doubanRating.length > 0) { return meta.doubanRating; }
    return this.ratingText(this.doubanRating);
  }

  private ratingText(raw: string): string {
    const n: number = Number(raw);
    if (!isFinite(n) || n <= 0) { return raw; }
    return n.toFixed(1);
  }

  private metaTmdbRating(): string {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta === null || meta.tmdbRating.length === 0) { return ''; }
    return this.ratingText(meta.tmdbRating);
  }

  private metaVotesText(): string {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta === null) { return ''; }
    const parts: string[] = [];
    if (meta.doubanVotes.length > 0) parts.push('豆瓣 ' + this.compactNumber(meta.doubanVotes) + ' 人评价');
    if (meta.tmdbVotes.length > 0) parts.push('TMDB ' + this.compactNumber(meta.tmdbVotes) + ' 票');
    if (meta.bangumiVotes.length > 0) parts.push('Bangumi ' + this.compactNumber(meta.bangumiVotes) + ' 人评分');
    if (meta.imdbVotes.length > 0) parts.push('IMDb ' + this.compactNumber(meta.imdbVotes) + ' 票');
    if (meta.rtRating.length > 0) parts.push('烂番茄 ' + meta.rtRating);
    if (meta.metacriticRating.length > 0) parts.push('Metacritic ' + meta.metacriticRating);
    return parts.join(' · ');
  }

  private compactNumber(raw: string): string {
    const n: number = Number(raw);
    if (!isFinite(n) || n <= 0) return raw;
    if (n >= 100000000) return (n / 100000000).toFixed(1) + '亿';
    if (n >= 10000) return (n / 10000).toFixed(1) + '万';
    return String(Math.round(n));
  }

  private galleryImages(): string[] {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta === null) { return []; }
    if (this.galleryTab === 1) { return meta.posters; }
    if (this.galleryTab === 2) { return meta.logos; }
    return meta.backdrops;
  }

  private galleryTotal(): number {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta === null) { return 0; }
    return meta.backdrops.length + meta.posters.length + meta.logos.length;
  }

  private companyNames(): string[] {
    const meta: RichMediaMeta | null = this.richMeta;
    if (meta === null) { return []; }
    return meta.companies.map((c: RichCompany): string => c.name).filter((n: string): boolean => n.length > 0);
  }

  /** 打开相册查看页：跳转独立页面（弹窗式转场），支持缩放、左右滑动与点击空白返回 */
  private openGalleryViewer(img: string): void {
    const imgs: string[] = this.galleryImages();
    if (imgs.length === 0) { return; }
    const idx: number = imgs.indexOf(img);
    router.pushUrl({
      url: 'pages/ImageViewerPage',
      params: {
        images: imgs,
        index: idx >= 0 ? idx : 0
      }
    }).catch((): void => {
      promptAction.showToast({ message: '无法打开图片' });
    });
  }

  /** 打开演员详情：先展示本地已有信息，TMDB 数据返回后补充；失败则保持本地信息 */
  private openPersonDetail(person: RichCast): void {
    this.personReqSeq++;
    const seq: number = this.personReqSeq;
    this.personName = person.name;
    this.personImage = person.image;
    this.personCharacter = person.character;
    this.personRole = person.role;
    this.personDetail = null;
    this.personLoading = true;
    this.showPersonSheet = true;
    fetchPersonDetail(person.id, person.name).then((detail: PersonDetail | null): void => {
      if (seq !== this.personReqSeq) { return; }
      this.personDetail = detail;
      this.personLoading = false;
    }).catch((): void => {
      if (seq !== this.personReqSeq) { return; }
      this.personDetail = null;
      this.personLoading = false;
    });
  }

  private closePersonSheet(): void {
    this.personReqSeq++;
    this.showPersonSheet = false;
    this.personLoading = false;
  }

  /** 打开制作方详情：同上，无 TMDB 数据时降级显示本地 logo 与名称 */
  private openCompanyDetail(comp: RichCompany): void {
    this.companyReqSeq++;
    const seq: number = this.companyReqSeq;
    this.companyName = comp.name;
    this.companyLogo = comp.logo;
    this.companyDetail = null;
    this.companyLoading = true;
    this.showCompanySheet = true;
    fetchCompanyDetail(comp.id, comp.name).then((detail: CompanyDetail | null): void => {
      if (seq !== this.companyReqSeq) { return; }
      this.companyDetail = detail;
      this.companyLoading = false;
    }).catch((): void => {
      if (seq !== this.companyReqSeq) { return; }
      this.companyDetail = null;
      this.companyLoading = false;
    });
  }

  private closeCompanySheet(): void {
    this.companyReqSeq++;
    this.showCompanySheet = false;
    this.companyLoading = false;
  }

  private getSearchKeyword(): string {
    // 优先使用点击时传入的真实剧名(this.name)。豆瓣等推荐源的 detail() 常返回
    // 占位对象(name="片名")，不能用它作为搜索词。
    let kw: string = (this.name || '').trim();
    const placeholder: boolean = kw.length === 0 || kw === '片名';
    if (placeholder && this.vodInfo && this.vodInfo.name.length > 0 && this.vodInfo.name !== '片名') {
      kw = this.vodInfo.name.trim();
    }
    return kw;
  }

  private refreshAggregateFiltered(): void {
    if (this.aggregateSelectedSourceKey === AGG_ALL_SOURCES) {
      this.aggregateFilteredList = this.searchResults.slice();
    } else {
      const key: string = this.aggregateSelectedSourceKey;
      this.aggregateFilteredList = this.searchResults.filter((v: VodItem): boolean => v.sourceKey === key);
    }
    this.aggregateFilteredDS.setData(this.aggregateFilteredList);
  }

  private syncAggregateVisibleSources(): void {
    const out: string[] = [];
    for (const key of this.aggregateSourceOrder) {
      if ((this.aggregateHitCounts.get(key) ?? 0) > 0) out.push(key);
    }
    this.aggregateVisibleSourceKeys = out;
    if (this.aggregateSelectedSourceKey !== AGG_ALL_SOURCES && out.indexOf(this.aggregateSelectedSourceKey) < 0) {
      this.aggregateSelectedSourceKey = AGG_ALL_SOURCES;
      this.refreshAggregateFiltered();
    }
  }

  private aggregateCellCount(key: string): number {
    if (key === AGG_ALL_SOURCES) return this.searchResults.length;
    return this.aggregateHitCounts.get(key) ?? 0;
  }

  private aggregateSourceKeys(): string[] {
    return [AGG_ALL_SOURCES].concat(this.aggregateVisibleSourceKeys);
  }

  /** 点击/滑动来源：与搜索页一致，立即刷新结果并把顶部来源栏滚动到居中 */
  private selectAggregateSource(key: string): void {
    this.aggregateSelectedSourceKey = key;
    this.refreshAggregateFiltered();
    this.syncAggregateSourceBar();
  }

  private syncAggregateSourceBar(): void {
    const key: string = this.aggregateSelectedSourceKey;
    if (key === this.lastAggScrolledSourceKey) return;
    this.lastAggScrolledSourceKey = key;
    const idx: number = this.aggregateSourceKeys().indexOf(key);
    if (idx < 0) return;
    try {
      this.aggregateChipScroller.scrollToIndex(idx, false, ScrollAlign.CENTER);
    } catch (_e) {}
  }

  /** 结果区左右滑动切换来源：顺序与顶部来源栏一致，首尾循环 */
  private switchAggregateSourceBySwipe(delta: number): void {
    const keys: string[] = this.aggregateSourceKeys();
    if (keys.length < 2) return;
    const current: number = keys.indexOf(this.aggregateSelectedSourceKey);
    const next: number = current < 0 ? 0 : (current + delta + keys.length) % keys.length;
    this.selectAggregateSource(keys[next]);
  }

  private aggregateProgressText(): string {
    if (this.searching) {
      return '聚合搜索中 ' + this.searchDoneCount + '/' + this.searchTotalCount + ' · 已找到 ' + this.searchResults.length;
    }
    if (this.aggregateSelectedSourceKey === AGG_ALL_SOURCES) {
      return '共找到 ' + this.aggregateFilteredList.length + ' 个可播放资源';
    }
    const name: string = this.aggregateSourceNames.get(this.aggregateSelectedSourceKey) ?? this.aggregateSelectedSourceKey;
    return name + ': ' + this.aggregateFilteredList.length + ' 个可播放资源';
  }

  async startAggregateSearch() {
    const keyword = this.getSearchKeyword();
    if (keyword.length === 0) {
      this.hasError = true;
      this.errorMsg = '未找到详情';
      return;
    }
    const gen: number = ++this.aggregateGen;
    this.aggregateMode = true;
    this.searching = true;
    this.hasError = false;
    this.searchResults = [];
    this.aggregateFilteredList = [];
    this.aggregateFilteredDS.setData([]);
    this.searchDoneCount = 0;
    this.aggregateHitCounts = new Map();
    this.aggregateSelectedSourceKey = AGG_ALL_SOURCES;
    this.lastAggScrolledSourceKey = '';
    this.aggregateChipScroller = new ListScroller();

    const config = getApiConfig();
    const sources: SourceBean[] = config.getSearchableSources(true);
    const keys: string[] = [];
    const nameMap: Map<string, string> = new Map();
    for (const s of sources) {
      if (s.key !== this.sourceKey) {
        keys.push(s.key);
        nameMap.set(s.key, s.name.length > 0 ? s.name : s.key);
      }
    }
    this.aggregateSourceNames = nameMap;
    this.aggregateSourceOrder = keys.slice();
    this.aggregateVisibleSourceKeys = [];
    this.searchTotalCount = keys.length;

    const kwLower: string = keyword.toLowerCase();
    const kwNoSpace: string = kwLower.replace(/\s+/g, '');
    // 复用带 8 并发/10s 超时/每源 clearSpider 的流式搜索，避免 151 源同时建 QuickJS VM。
    // 结果过滤与搜索页一致（片名包含关键词），按 20 条批量合并。
    let pending: VodItem[] = [];
    let pendingCounts: Map<string, number> = new Map();
    const flush = (): void => {
      if (gen !== this.aggregateGen) return;
      if (pending.length === 0) return;
      this.searchResults = this.searchResults.concat(pending);
      const counts: Map<string, number> = new Map(this.aggregateHitCounts);
      pendingCounts.forEach((cnt: number, key: string): void => {
        counts.set(key, (counts.get(key) ?? 0) + cnt);
      });
      this.aggregateHitCounts = counts;
      this.refreshAggregateFiltered();
      this.syncAggregateVisibleSources();
      pending = [];
      pendingCounts = new Map();
    };
    SourceViewModel.multiSearchStream(keys, keyword, 10000,
      (key: string, xml: AbsXml, err: string): void => {
        if (gen !== this.aggregateGen) return;
        this.searchDoneCount++;
        if (err.length > 0 || xml === null) return;
        const list: VodItem[] = xml.videoList;
        if (!list || list.length === 0) return;
        let accepted: number = 0;
        for (const v of list) {
          const nm: string = (v.name || '').toString();
          if (nm.length === 0) continue;
          const nmLower: string = nm.toLowerCase();
          const nmNoSpace: string = nmLower.replace(/\s+/g, '');
          if (nmNoSpace.indexOf(kwNoSpace) >= 0 || nmLower.indexOf(kwLower) >= 0) {
            v.sourceKey = key;
            pending.push(v);
            accepted++;
          }
        }
        if (accepted > 0) {
          pendingCounts.set(key, (pendingCounts.get(key) ?? 0) + accepted);
          flush();
        }
      },
      (): void => {
        if (gen !== this.aggregateGen) return;
        flush();
        this.searching = false;
        if (this.searchResults.length === 0) {
          this.hasError = true;
          this.errorMsg = '未搜索到「' + keyword + '」的可播放资源';
        }
      }, (): boolean => gen !== this.aggregateGen);
  }

  goSearchResult(item: VodItem) {
    router.pushUrl({
      url: 'pages/DetailPage',
      params: {
        vodId: item.id,
        sourceKey: item.sourceKey,
        name: item.name,
        pic: item.pic,
        categoryName: item.type
      }
    });
  }

  async checkCollect() {
    this.isCollected = await CollectRepository.has(this.vodId, this.sourceKey);
  }

  async toggleCollect() {
    if (this.isCollected) {
      await CollectRepository.remove(this.vodId, this.sourceKey);
      this.isCollected = false;
      promptAction.showToast({ message: '已取消收藏' });
    } else {
      const info = this.vodInfo;
      if (info) {
        await CollectRepository.add({
          vodId: this.vodId,
          sourceKey: this.sourceKey,
          name: info.name,
          pic: info.pic,
          updateTime: Date.now()
        });
        this.isCollected = true;
        promptAction.showToast({ message: '已收藏' });
      }
    }
  }

  onFlagClick(index: number) {
    this.currentFlagIndex = index;
    // 换线路后旧记录属于另一条线路，不再套用当前线路集数
    this.watchedCurrentEpIndex = -1;
    this.seriesResumeMs = 0;
    this.epPage = 0;
    this.refreshEpisodePage();
  }

  toggleReverse() {
    const real: number = this.epSortedIndexToReal(this.watchedCurrentEpIndex);
    this.reverseSort = !this.reverseSort;
    this.watchedCurrentEpIndex = this.epRealToSorted(real);
    this.jumpToWatchedPage();
    this.refreshEpisodePage();
  }

  private async resolveDownloadEpisode(flagName: string, ep: VodSeries): Promise<ResolvedDownload | null> {
    // 「复制磁力链」按钮只写剪贴板，不参与播放/下载解析
    if (isMagnetCopyAction(ep.url)) { return null; }
    try {
      const playInfo = await SourceViewModel.getPlayContentWithPrefetch(this.sourceKey, flagName, ep.url);
      let targetUrl: string = ep.url;
      const headers: Record<string, string> = {};
      if (playInfo !== null && playInfo.url.length > 0) { targetUrl = playInfo.url; }
      if (playInfo !== null) {
        playInfo.header.forEach((v: string, k: string): void => { headers[k] = v; });
      }
      if (isUnsafePlaybackUrl(targetUrl)) {
        const normalized = await resolvePlaybackUrl(targetUrl, new Map<string, string>());
        targetUrl = normalized.url;
        normalized.headers.forEach((v: string, k: string): void => { headers[k] = v; });
      }
      if (/^magnet:\?/i.test(targetUrl.trim())) {
        this.magnetHandledCount++;
        const id: number = await MagnetTaskManager.getInstance().addMagnet(targetUrl.trim());
        if (id > 0) {
          promptAction.showToast({ message: '已添加到磁力任务 #' + id });
          router.pushUrl({ url: 'pages/MagnetTasksPage' }).catch((): void => {});
        } else {
          promptAction.showToast({ message: '磁力引擎初始化失败' });
        }
        return null;
      }
      if (!targetUrl.startsWith('http://') && !targetUrl.startsWith('https://')) { return null; }
      return { url: targetUrl, headers: headers };
    } catch (_e) {
      return null;
    }
  }

  private async downloadEpisodes(flag: VodSeriesFlag, series: VodSeries[], all: boolean,
    targetIndex: number): Promise<void> {
    const info = this.vodInfo;
    if (!info) { return; }
    // 预解析的磁力视频文件线路：直接按选中的文件下标设置种子优先级并跳转磁力任务页
    if (this.isMagnetVideoFlag(flag.name)) {
      const byTask: Map<number, number[]> = new Map<number, number[]>();
      for (let i: number = 0; i < series.length; i++) {
        if (!all && i !== targetIndex) continue;
        const r: MagnetDetailFileRef | undefined = this.magnetFileRefs.get(series[i]);
        if (r === undefined) continue;
        const arr: number[] = byTask.get(r.taskId) ?? [];
        arr.push(r.fileIdx);
        byTask.set(r.taskId, arr);
      }
      const mgr: MagnetTaskManager = MagnetTaskManager.getInstance();
      byTask.forEach((idxs: number[], tid: number): void => {
        mgr.setFilePriority(tid, idxs, 4);
      });
      promptAction.showToast({ message: all ? '已设置全部视频文件下载优先级' : '已设置该视频文件下载优先级' });
      router.pushUrl({ url: 'pages/MagnetTasksPage' }).catch((): void => {});
      return;
    }
    this.magnetHandledCount = 0;
    const resolvedList: (ResolvedDownload | null)[] = [];
    for (let i: number = 0; i < series.length; i++) { resolvedList.push(null); }
    if (!all) {
      resolvedList[targetIndex] = await this.resolveDownloadEpisode(flag.name, series[targetIndex]);
      this.parsingDone = 1;
    } else {
      const concurrency: number = 4;
      for (let start: number = 0; start < series.length; start += concurrency) {
        const end: number = Math.min(start + concurrency, series.length);
        const promises: Promise<ResolvedDownload | null>[] = [];
        for (let i: number = start; i < end; i++) {
          promises.push(this.resolveDownloadEpisode(flag.name, series[i]));
        }
        const results: (ResolvedDownload | null)[] = await Promise.all(promises);
        for (let i: number = 0; i < results.length; i++) {
          resolvedList[start + i] = results[i];
        }
        this.parsingDone = end;
      }
    }
    const items: DownloadItem[] = [];
    let headers: Record<string, string> = {};
    let failed: number = 0;
    const magnetHandled: number = this.magnetHandledCount;
    for (let i: number = 0; i < series.length; i++) {
      if (!all && i !== targetIndex) { continue; }
      const res: ResolvedDownload | null = resolvedList[i];
      if (res === null) { failed++; continue; }
      const epLabel: string = series[i].name.length > 0 ? series[i].name : ('第' + (i + 1) + '集');
      items.push({ url: res.url, name: info.name + '_' + epLabel });
      if (Object.keys(headers).length === 0) { headers = res.headers; }
    }
    if (items.length === 0) {
      if (magnetHandled > 0) {
        promptAction.showToast({ message: '已添加到磁力任务列表' });
      } else {
        promptAction.showToast({ message: '解析播放地址失败，未找到可下载的视频' });
      }
      return;
    }
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    const handledBy: string = await dispatchDownloads(ctx, items, headers);
    if (handledBy === 'OneDM') {
      if (items.length > 1) {
        promptAction.showToast({ message: '已交给 OneDM：' + String(items.length) + ' 集' });
      } else {
        promptAction.showToast({ message: '已交给 OneDM 下载' });
      }
      if (failed > magnetHandled) {
        promptAction.showToast({ message: '有 ' + String(failed - magnetHandled) + ' 集地址解析失败，已跳过' });
      }
    } else {
      promptAction.showToast({ message: '已交给' + handledBy });
    }
  }

  private async startDownloadChoice(flag: VodSeriesFlag, series: VodSeries[], all: boolean,
    targetIndex: number): Promise<void> {
    if (this.downloading) { return; }
    this.showDownloadChoice = false;
    this.downloading = true;
    this.parsingDone = 0;
    this.parsingTotal = all ? series.length : 1;
    try {
      await this.downloadEpisodes(flag, series, all, targetIndex);
    } catch (e) {
      promptAction.showToast({ message: '调用下载失败：' + formatError(e as Object) });
    } finally {
      this.downloading = false;
      this.parsingDone = 0;
      this.parsingTotal = 0;
    }
  }

  private cancelDownloadChoice(): void {
    this.showDownloadChoice = false;
    this.pendingDownloadFlag = null;
    this.pendingDownloadSeries = [];
  }

  private chooseCurrentEpisode(): void {
    const flag = this.pendingDownloadFlag;
    if (!flag || this.pendingDownloadSeries.length === 0) { return; }
    const series = this.pendingDownloadSeries;
    const idx = this.pendingDownloadTargetIndex;
    this.pendingDownloadFlag = null;
    this.pendingDownloadSeries = [];
    this.startDownloadChoice(flag, series, false, idx);
  }

  private chooseAllEpisodes(): void {
    const flag = this.pendingDownloadFlag;
    if (!flag || this.pendingDownloadSeries.length === 0) { return; }
    const series = this.pendingDownloadSeries;
    const idx = this.pendingDownloadTargetIndex;
    this.pendingDownloadFlag = null;
    this.pendingDownloadSeries = [];
    this.startDownloadChoice(flag, series, true, idx);
  }

  /** 点击下载：多集时显示主题化选择框；解析期间显示不可退出的进度遮罩 */
  async downloadCurrentVideo(): Promise<void> {
    if (this.downloading) { return; }
    const info = this.vodInfo;
    if (!info) { return; }
    const flag: VodSeriesFlag | undefined = info.seriesFlags[this.currentFlagIndex];
    if (!flag) {
      promptAction.showToast({ message: '当前没有可下载的视频' });
      return;
    }
    const series: VodSeries[] | undefined = info.seriesMap.get(flag.name);
    if (!series || series.length === 0) {
      promptAction.showToast({ message: '当前没有可下载的视频' });
      return;
    }
    const firstPlayable: number = this.firstPlayableEpIndex();
    if (firstPlayable < 0) {
      promptAction.showToast({ message: '当前没有可下载的视频' });
      return;
    }
    let targetIndex: number = firstPlayable;
    if (this.watchedCurrentEpIndex >= 0 && this.watchedCurrentEpIndex < series.length
      && !isMagnetCopyAction(series[this.watchedCurrentEpIndex].url)) {
      targetIndex = this.watchedCurrentEpIndex;
    }
    if (series.length > 1) {
      this.pendingDownloadFlag = flag;
      this.pendingDownloadSeries = series.slice();
      this.pendingDownloadTargetIndex = targetIndex;
      this.showDownloadChoice = true;
      return;
    }
    await this.startDownloadChoice(flag, series, false, targetIndex);
  }

  /**
   * 解析当前剧集的播放链路：
   * 1. ep.url 本身为磁力，直接命中；
   * 2. 否则走与下载一致的 SourceViewModel 解析入口，playInfo.url / 规范化结果若为磁力同样命中；
   * 3. 非磁力则把直链与请求头透传给下游播放器，避免二次解析；
   * 4. 解析异常不阻断原播放链路，交给播放器展示既有错误提示。
   */
  private async resolvePlaybackEntry(flagName: string, epUrl: string): Promise<ResolvedPlaybackEntry> {
    const raw: string = (epUrl ?? '').trim();
    const rawMagnet: string = magnetTargetOf(raw);
    if (rawMagnet.length > 0) {
      return { magnet: rawMagnet, url: rawMagnet, headers: {}, resolved: true };
    }
    try {
      const playInfo = await SourceViewModel.getPlayContentWithPrefetch(this.sourceKey, flagName, raw);
      let targetUrl: string = raw;
      const headers: Record<string, string> = {};
      const headerMap: Map<string, string> = new Map<string, string>();
      if (playInfo !== null && playInfo.url.length > 0) { targetUrl = playInfo.url.trim(); }
      if (playInfo !== null) {
        playInfo.header.forEach((v: string, k: string): void => {
          headers[k] = v;
          headerMap.set(k, v);
        });
      }
      const playMagnet: string = magnetTargetOf(targetUrl);
      if (playMagnet.length > 0) {
        return { magnet: playMagnet, url: playMagnet, headers: headers, resolved: true };
      }
      if (isUnsafePlaybackUrl(targetUrl)) {
        const normalized = await resolvePlaybackUrl(targetUrl, headerMap);
        targetUrl = normalized.url.trim();
        normalized.headers.forEach((v: string, k: string): void => {
          headers[k] = v;
        });
      }
      const normalizedMagnet: string = magnetTargetOf(targetUrl);
      if (normalizedMagnet.length > 0) {
        return { magnet: normalizedMagnet, url: normalizedMagnet, headers: headers, resolved: true };
      }
      return { magnet: '', url: targetUrl, headers: headers, resolved: true };
    } catch (_e) {
      return { magnet: '', url: raw, headers: {}, resolved: false };
    }
  }

  /** 统一拉起磁力本地 Range 流播放器（mpv 或系统 AVPlayer 边下边播） */
  private launchMagnetPlayer(streamUrl: string, taskId: number, epName: string, flagName: string,
    epIndex: number, resumeMs: number): void {
    const info = this.vodInfo;
    if (!info) return;
    const magnetEngine: string = PreferencesUtil.getSync('player_engine', 'mpv 内核');
    if (magnetEngine === 'mpv 内核') {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      openMpvPlayer(this.getUIContext().getRouter(), ctx, {
        bundleName: 'com.wyf.tvbox',
        abilityName: 'MpvPlayerAbility',
        parameters: {
          returnToApp: true,
          url: streamUrl,
          title: info.name + ' · ' + epName,
          headers: EMPTY_HEADERS,
          resolved: true,
          epIndex: 0,
          resumeMs: resumeMs,
          episodes: [],
          pic: info.pic,
          speed: Number(PreferencesUtil.getSync('default_play_speed', '1')) || 1
        }
      }).then((launched: boolean): void => {
        if (launched) return;
        promptAction.showToast({ message: '启动 mpv 失败，已改用系统播放器' });
        this.pushSystemPlayerWithMagnet(streamUrl, taskId, epName, flagName, epIndex, resumeMs);
      }).catch((_eMpv: Object): void => {
        promptAction.showToast({ message: '启动 mpv 失败，已改用系统播放器' });
        this.pushSystemPlayerWithMagnet(streamUrl, taskId, epName, flagName, epIndex, resumeMs);
      });
      return;
    }
    this.pushSystemPlayerWithMagnet(streamUrl, taskId, epName, flagName, epIndex, resumeMs);
  }

  private pushSystemPlayerWithMagnet(streamUrl: string, taskId: number, epName: string, flagName: string,
    epIndex: number, resumeMs: number): void {
    const info = this.vodInfo;
    if (!info) return;
    router.pushUrl({
      url: 'pages/PlayerPage',
      params: {
        vodId: this.vodId,
        sourceKey: this.sourceKey,
        name: info.name,
        flag: flagName,
        epIndex: epIndex,
        epName: epName,
        epUrl: '',
        pic: info.pic,
        resumeMs: resumeMs,
        directUrl: streamUrl,
        directHeaders: EMPTY_HEADERS,
        forceSystemEngine: true
      }
    }).catch((e: Object): void => {
      // 播放器未拉起：清理本次磁力播放任务（尚未下载数据则自动移除，不留在下载列表）
      MagnetTaskManager.getInstance().discardPlaybackTask(taskId);
      promptAction.showToast({ message: '打开播放器失败：' + formatError(e) });
    });
  }

  /** 播放预解析好的种子内指定视频文件：任务已有元数据时零等待直接开流；异常丢失时按 fileIdx 自动重解析恢复 */
  private async playMagnetFileRef(ref: MagnetDetailFileRef, epName: string, flagName: string,
    epIndex: number, resumeMs: number): Promise<void> {
    if (this.magnetParsing) return;
    const mgr: MagnetTaskManager = MagnetTaskManager.getInstance();
    const st = mgr.getTask(ref.taskId);
    if (st !== null && st.hasMeta) {
      const opened: MagnetOpenStreamResult = mgr.openVideoStream(ref.taskId, ref.fileIdx);
      if (opened.ok && opened.url !== undefined && opened.url.length > 0) {
        this.launchMagnetPlayer(opened.url, ref.taskId, epName, flagName, epIndex, resumeMs);
        return;
      }
    }
    // 兜底：详情页停留期间任务被外部移除时，重新拉元数据并精确打开用户点击的那个文件
    this.magnetPreDetail = false;
    this.magnetParsing = true;
    this.magnetCanceled = false;
    this.magnetParseSeconds = 0;
    this.magnetParsePeers = 0;
    this.magnetParseIndex = 1;
    this.magnetParseTotal = 1;
    this.magnetParseHint = '正在重新获取种子元数据…';
    const meta: MagnetMetadataResult = await mgr.prepareMetadata(
      ref.magnet,
      (p: MagnetPrepareProgress): void => {
        this.magnetParseSeconds = p.waitedSec;
        this.magnetParsePeers = p.peers;
        this.magnetParseHint = p.hasMeta ? '元数据已就绪，正在打开播放流…' : '正在重新连接种子节点…';
      },
      (): boolean => this.magnetCanceled
    );
    this.magnetParsing = false;
    if (this.pageDestroyed || !meta.ok) {
      if (!this.pageDestroyed && meta.reason !== '已取消解析') {
        promptAction.showToast({
          message: meta.reason === '未检测到种子元数据' ? '没有可用种子，无法播放' : meta.reason,
          duration: 2200
        });
      }
      return;
    }
    const found: MagnetVideoItem | undefined = meta.videos.find((v: MagnetVideoItem): boolean => v.fileIdx === ref.fileIdx);
    const targetIdx: number = found !== undefined ? found.fileIdx : meta.videos[0].fileIdx;
    const targetName: string = found !== undefined ? found.name : meta.videos[0].name;
    const opened: MagnetOpenStreamResult = mgr.openVideoStream(meta.taskId, targetIdx);
    if (opened.ok && opened.url !== undefined && opened.url.length > 0) {
      this.launchMagnetPlayer(opened.url, meta.taskId, targetName, flagName, epIndex, resumeMs);
    } else {
      promptAction.showToast({ message: '无法打开本地播放流', duration: 2200 });
    }
  }

  async goPlayer(epIndex: number, resumeMs: number = 0) {
    const info = this.vodInfo;
    if (!info || this.magnetParsing) return;
    const flag = info.seriesFlags[this.currentFlagIndex];
    if (!flag) return;
    const series = info.seriesMap.get(flag.name);
    if (!series || epIndex < 0 || epIndex >= series.length) return;
    const ep: VodSeries = series[epIndex];
    const fileRef: MagnetDetailFileRef | undefined = this.magnetFileRefs.get(ep);
    if (fileRef !== undefined) {
      await this.playMagnetFileRef(fileRef, fileRef.fileName, flag.name, epIndex, resumeMs);
      return;
    }
    if (isMagnetCopyAction(ep.url)) {
      this.copyMagnetLink(magnetTargetOf(ep.url));
      return;
    }

    // 兜底：混合线路里非直链的磁力条目仍走 prepareForPlayback（默认从第一个视频文件播起）
    const resolvedEntry: ResolvedPlaybackEntry = await this.resolvePlaybackEntry(flag.name, ep.url);
    if (resolvedEntry.magnet.length > 0) {
      if (this.magnetParsing) return;
      this.magnetPreDetail = false;
      this.magnetParsing = true;
      this.magnetCanceled = false;
      this.magnetParseSeconds = 0;
      this.magnetParsePeers = 0;
      this.magnetParseIndex = 1;
      this.magnetParseTotal = 1;
      this.magnetParseHint = '正在连接种子节点并获取元数据…';
      const prepare = await MagnetTaskManager.getInstance().prepareForPlayback(
        resolvedEntry.magnet,
        (p: MagnetPrepareProgress): void => {
          this.magnetParseSeconds = p.waitedSec;
          this.magnetParsePeers = p.peers;
          this.magnetParseHint = p.hasMeta
            ? '元数据已就绪，正在打开播放流…'
            : (p.peers > 0
              ? '已连接 ' + String(p.peers) + ' 个节点，正在交换元数据…'
              : '正在通过 DHT / Tracker 寻找种子节点（冷启动可能需要 1~2 分钟）…');
        },
        (): boolean => this.magnetCanceled
      );
      this.magnetParsing = false;
      if (!prepare.ok) {
        if (this.pageDestroyed) return;
        if (prepare.reason !== '已取消解析') {
          let msg: string = prepare.reason + '，已返回详情页';
          if (prepare.reason === '未检测到种子元数据') {
            msg = '没有可用种子，无法播放';
          } else if (prepare.reason === '未找到可播放的种子文件') {
            msg = '种子内未找到可播放的视频文件';
          }
          promptAction.showToast({ message: msg, duration: 2200 });
        }
        return;
      }
      this.launchMagnetPlayer(prepare.streamUrl, prepare.taskId, prepare.title.length > 0 ? prepare.title : series[epIndex].name,
        flag.name, epIndex, resumeMs);
      return;
    }

    const engine: string = PreferencesUtil.getSync('player_engine', 'mpv 内核');
    const episodes: MpvEpisodeParam[] = series.map((s: VodSeries): MpvEpisodeParam => ({ name: s.name, url: s.url }));
    // 登记票根失效自动刷新上下文（仅标量，不持有页面实例），供播放器解析失败时重拉详情换新鲜选集
    SourceViewModel.setTicketRefreshContext(
      this.sourceKey, this.vodId, flag.name, epIndex, series[epIndex].name);

    // 听书/音频内容：独立 AVPlayer 播放页（参考 legado 后台音频会话 + 顶部控制窗），不走 mpv/视频页
    if (this.isAudioPlaybackTarget(flag.name, series)) {
      if (!resolvedEntry.resolved) {
        SourceViewModel.prefetchPlayContent(this.sourceKey, flag.name, series[epIndex].url);
      }
      router.pushUrl({
        url: 'pages/AudioPlayerPage',
        params: {
          vodId: this.vodId,
          sourceKey: this.sourceKey,
          name: info.name,
          flag: flag.name,
          epIndex: epIndex,
          epName: series[epIndex].name,
          epUrl: series[epIndex].url,
          pic: info.pic,
          resumeMs: resumeMs,
          episodes: episodes
        }
      }).catch((e: Object): void => {
        promptAction.showToast({ message: '打开听书播放器失败：' + formatError(e) });
      });
      return;
    }

    if (engine === 'mpv 内核') {
      if (this.mpvLaunching) return;
      this.mpvLaunching = true;
      promptAction.showToast({ message: '正在启动 mpv…', duration: 1000 });
      // 详情页已完成播放链路解析时直接透传直链与请求头，避免 mpv 侧重复解析
      if (!resolvedEntry.resolved) {
        SourceViewModel.prefetchPlayContent(this.sourceKey, flag.name, ep.url);
      }
      try {
        const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
        openMpvPlayer(this.getUIContext().getRouter(), ctx, {
          bundleName: 'com.wyf.tvbox',
          abilityName: 'MpvPlayerAbility',
          parameters: {
            returnToApp: true,
            url: resolvedEntry.resolved ? resolvedEntry.url : ep.url,
            title: info.name + ' · ' + ep.name,
            headers: resolvedEntry.resolved ? resolvedEntry.headers : EMPTY_HEADERS,
            resolved: resolvedEntry.resolved,
            epIndex: epIndex,
            resumeMs: resumeMs,
            episodes: episodes,
            sourceKey: this.sourceKey,
            flag: flag.name,
            vodId: this.vodId,
            name: info.name,
            pic: info.pic,
            speed: Number(PreferencesUtil.getSync('default_play_speed', '1')) || 1
          }
        }).then((ok: boolean): void => {
          if (!ok) {
            this.mpvLaunching = false;
            promptAction.showToast({ message: '启动 mpv 失败，请重试' });
          } else {
            setTimeout((): void => { this.mpvLaunching = false; }, 1500);
          }
        }).catch((): void => {
          this.mpvLaunching = false;
          promptAction.showToast({ message: '启动 mpv 失败，请重试' });
        });
      } catch (e) {
        this.mpvLaunching = false;
        promptAction.showToast({ message: '启动 mpv 失败，请重试' });
      }
      return;
    }

    if (!resolvedEntry.resolved) {
      SourceViewModel.prefetchPlayContent(this.sourceKey, flag.name, series[epIndex].url);
    }
    router.pushUrl({
      url: 'pages/PlayerPage',
      params: {
        vodId: this.vodId,
        sourceKey: this.sourceKey,
        name: info.name,
        flag: flag.name,
        epIndex: epIndex,
        epName: series[epIndex].name,
        epUrl: series[epIndex].url,
        pic: info.pic,
        resumeMs: resumeMs,
        directUrl: resolvedEntry.resolved ? resolvedEntry.url : '',
        directHeaders: resolvedEntry.resolved ? resolvedEntry.headers : EMPTY_HEADERS
      }
    });
  }

  /**
   * 判断当前内容是否走听书独立 AVPlayer：
   * 1. 海阔规则自身 type=audio/music（规则级音频源）；
   * 2. 首页分类名 / 详情类型 / 线路名 / 源名称带听书、有声、评书、音频等语义；
   *    很多源（如红果短剧、275听书）自身只声明 type=video/other，没有音频类型，只能靠分类名或 URL 识别；
   * 3. 详情/选集 URL 带音频信号：isMusic=true / ignoreVideo=true / hiker://page/audio / hiker://page/aplay / 音频后缀；
   *    明确带 isVideo=true 或视频页特征的不按听书处理。
   * 不拿片名匹配（避免《音乐之声》这类电影误判），不使用 mpv。
   */
  private isAudioPlaybackTarget(flagName: string, series: VodSeries[]): boolean {
    // 选集明确标注 isVideo=true（如红果短剧 page/ep 剧集）一律按视频走原播放器
    if (series.length > 0 && this.hasExplicitVideoTag(series[0].url || '')) return false;
    const bean: SourceBean | null = getApiConfig().getSource(this.sourceKey);
    if (bean !== null && isHikerApi(bean.api)) {
      const rt: string = hikerRuleTypeForKey(this.sourceKey);
      if (rt === 'audio' || rt === 'music') return true;
    }
    // 首页分类名（听书 / 有声书 / 广播剧 …）
    if (this.isAudioSemanticText(this.categoryName)) return true;
    const typeText: string = this.vodInfo !== null ? this.vodInfo.type : '';
    const beanName: string = bean !== null ? bean.name : '';
    const combined: string = `${typeText} ${flagName} ${beanName}`;
    if (this.isAudioSemanticText(combined)) return true;
    // 详情 ID / 选集 URL 的音频页或 isMusic=true 信号
    if (this.hasAudioUrlSignal(this.vodId)) return true;
    if (series.length > 0) {
      if (this.hasAudioUrlSignal(series[0].url || '')) return true;
      const sampleCount: number = Math.min(series.length, 5);
      let audioCount: number = 0;
      for (let i: number = 1; i < sampleCount; i++) {
        if (this.hasAudioUrlSignal(series[i].url || '')) audioCount++;
      }
      if (audioCount * 2 >= sampleCount) return true;
    }
    return false;
  }

  /** 分类/类型/线路/源名里的听书语义（只认明确的音频分类词，不匹配普通短剧/漫剧） */
  private isAudioSemanticText(text: string): boolean {
    if (text.length === 0) return false;
    if (/听书|有声|评书|音频|广播剧|相声|播客|电台|有声书|戏曲|听剧|有声剧/.test(text)) return true;
    return /(^|[^a-z])(audio|music|audiobook|podcast)([^a-z]|$)/i.test(text);
  }

  /** 选集 URL 的明确视频标识 */
  private hasExplicitVideoTag(url: string): boolean {
    return url.toLowerCase().indexOf('isvideo=true') >= 0;
  }

  /** 详情/选集 URL 的音频信号：音频子页、isMusic=true、ignoreVideo=true、音频后缀 */
  private hasAudioUrlSignal(url: string): boolean {
    if (url.length === 0) return false;
    const u: string = url.toLowerCase();
    if (u.indexOf('isvideo=true') >= 0) return false;
    if (u.indexOf('ismusic=true') >= 0 || u.indexOf('ignorevideo=true') >= 0) return true;
    if (u.indexOf('hiker://page/audio') >= 0 || u.indexOf('hiker://page/aplay') >= 0) return true;
    return /\.(mp3|m4a|m4b|aac|flac|wav|ogg|opus)(\?|#|$)/i.test(u);
  }

  goBack() {
    router.back();
  }

  getCurrentSeries(): VodSeries[] {
    const info = this.vodInfo;
    if (!info || info.seriesFlags.length === 0) return [];
    const flag = info.seriesFlags[this.currentFlagIndex];
    if (!flag) return [];
    const key: string = info.id + '|' + flag.name + '|' + String(this.reverseSort) +
      '|' + String(info.seriesMap.get(flag.name)?.length ?? 0);
    if (key === this.seriesCacheKey) return this.seriesCacheList;
    let series: VodSeries[] = info.seriesMap.get(flag.name) || [];
    if (this.reverseSort) series = series.slice().reverse();
    this.seriesCacheKey = key;
    this.seriesCacheList = series;
    return series;
  }

  /** 当前页容量：列数 × 每页行数 */
  private epPageSize(): number {
    return this.getGridColumns() * EP_ROWS_PER_PAGE;
  }

  private epPageCount(): number {
    const total: number = this.getCurrentSeries().length;
    return Math.max(1, Math.ceil(total / this.epPageSize()));
  }

  private epPageStart(): number {
    return this.epPage * this.epPageSize();
  }

  /** 显示位（排序后下标）→ 播放记录里的真实下标 */
  private epSortedIndexToReal(index: number): number {
    if (index < 0) return -1;
    const len: number = this.getCurrentSeries().length;
    return this.reverseSort ? len - 1 - index : index;
  }

  /** 播放记录里的真实下标 → 显示位（排序后下标） */
  private epRealToSorted(index: number): number {
    if (index < 0) return -1;
    const len: number = this.getCurrentSeries().length;
    return this.reverseSort ? len - 1 - index : index;
  }

  private watchedRealEpIndex(): number {
    return this.epSortedIndexToReal(this.watchedCurrentEpIndex);
  }

  private canResume(): boolean {
    if (this.isCurrentMagnetVideoFlag()) return false;
    return this.watchedCurrentEpIndex >= 0 && this.seriesResumeMs > 0;
  }

  /** 主「播放/立即播放」按钮默认播放真实列表里的第一个条目（磁力线路即第一个视频文件） */
  private defaultFirstRealEpIndex(): number {
    const info: VodInfo | null = this.vodInfo;
    if (!info) return -1;
    const flag: VodSeriesFlag | undefined = info.seriesFlags[this.currentFlagIndex];
    if (!flag) return -1;
    const list: VodSeries[] = info.seriesMap.get(flag.name) ?? [];
    for (let i: number = 0; i < list.length; i++) {
      if (!isMagnetCopyAction(list[i].url)) return i;
    }
    return -1;
  }

  /** 把当前页数据交给 LazyForEach；页数越界时自动收敛 */
  private refreshEpisodePage(): void {
    const all: VodSeries[] = this.getCurrentSeries();
    const size: number = this.epPageSize();
    const count: number = Math.max(1, Math.ceil(all.length / size));
    if (this.epPage >= count) this.epPage = count - 1;
    if (this.epPage < 0) this.epPage = 0;
    const start: number = this.epPage * size;
    this.seriesDS.setData(all.slice(start, start + size));
  }

  private jumpToWatchedPage(): void {
    if (this.watchedCurrentEpIndex < 0) return;
    this.epPage = Math.floor(this.watchedCurrentEpIndex / this.epPageSize());
  }

  private changeEpPage(delta: number): void {
    const next: number = this.epPage + delta;
    if (next < 0 || next >= this.epPageCount()) return;
    this.epPage = next;
    this.refreshEpisodePage();
  }

  getSourceDisplayName(): string {
    const bean: SourceBean | null = getApiConfig().getSource(this.sourceKey);
    if (bean && bean.name.length > 0) return bean.name;
    return this.sourceKey || '-';
  }

  getPlayUrlPreview(): string {
    const list: VodSeries[] = this.getCurrentSeries();
    if (list.length === 0) return '';
    const url: string = list[0].url || '';
    return url;
  }

  private getGridColumns(): number {
    return getGridColumnsImpl(this.breakpoint, this.vbp);
  }

  private gridColumnsTemplate(): string {
    let t: string = '1fr';
    for (let i: number = 1; i < this.getGridColumns(); i++) { t += ' 1fr'; }
    return t;
  }

  private getGridHeight(): number {
    const total: number = this.getCurrentSeries().length;
    if (total === 0) return 0;
    const start: number = this.epPageStart();
    const count: number = Math.min(this.epPageSize(), total - start);
    if (count === 0) return 0;
    const cols: number = this.getGridColumns();
    const rows: number = Math.ceil(count / cols);
    const cellH: number = this.isCurrentMagnetVideoFlag() ? 64 : 50;
    const gap: number = 10;
    // 分页模式下必须让当前页所有行都完整显示，不能再按旧上限截断，
    // 否则最后一两行会压到翻页栏上。
    return 10 + rows * cellH + (rows - 1) * gap + 10;
  }

  @Builder
  AggregateSourceChip(label: string, key: string) {
    Text(label)
      .fontSize(13)
      .fontWeight(this.aggregateSelectedSourceKey === key ? FontWeight.Medium : FontWeight.Regular)
      .fontColor(this.aggregateSelectedSourceKey === key ? $r('app.color.font_on_brand') : Palette.textPrimary(this.isDark))
      .height(44)
      .padding({ left: 14, right: 14 })
      .borderRadius(22)
      .backgroundColor(this.aggregateSelectedSourceKey === key ? Palette.accentFill() : tintFor(GlassScene.FLOATING_PILL))
      .margin({ left: 4, right: 4 })
      .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
      .accessibilityDescription(label)
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .clickEffect({ level: ClickEffectLevel.LIGHT })
      .onClick(() => {
        this.selectAggregateSource(key);
      })
  }

  private aggregateChipLabel(key: string): string {
    const name: string = key === AGG_ALL_SOURCES ? '全部来源' : (this.aggregateSourceNames.get(key) ?? key);
    const count: number = this.aggregateCellCount(key);
    return count > 0 ? name + (count >= 10 ? ' · N' : ' · ' + count.toString()) : name;
  }

  @Builder
  AggregateSearchView() {
    Column() {
      // 顶部横向来源栏（与搜索页一致，横竖屏均在顶部，不再使用左侧来源栏）
      if (this.searchTotalCount > 0) {
        List({ scroller: this.aggregateChipScroller }) {
          ForEach(this.aggregateSourceKeys(), (key: string) => {
            ListItem() {
              this.AggregateSourceChip(this.aggregateChipLabel(key), key)
            }
          }, (key: string): string => 'agg_src_chip_' + key)
        }
        .listDirection(Axis.Horizontal)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .padding({ left: 8, right: 8 })
        .width('100%')
        .height(48)
        .border({ width: { bottom: 0.5 }, color: Palette.glassBorder(this.isDark) })
      }

      Column() {
        Row() {
          Text(this.aggregateProgressText())
            .fontSize(DS.smallFont(this.breakpoint) + 2)
            .fontColor(Palette.textSecondary(this.isDark))
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.searching) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color(Palette.textSecondary(this.isDark))
          }
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 4 })
        .alignItems(VerticalAlign.Center)

        if (this.aggregateFilteredList.length > 0) {
          Scroll() {
            GridRow({
              columns: { xs: 2, sm: 3, md: this.vbp === VB_MD ? 3 : 4, lg: this.vbp === VB_SM ? 6 : 5, xl: 6 },
              breakpoints: { value: ['320vp', '600vp', '840vp', '1440vp'], reference: BreakpointsReference.WindowSize },
              gutter: { x: 10, y: 12 }
            }) {
              LazyForEach(this.aggregateFilteredDS, (item: VodItem, index: number) => {
                GridCol({ span: 1 }) {
                  VodCard({
                    item: item,
                    pic: item.pic,
                    note: item.note,
                    title: item.name,
                    bp: this.breakpoint,
                    onItemClick: (vod: VodItem): void => { this.goSearchResult(vod) }
                  })
                }
              }, (item: VodItem, index: number): string => item.sourceKey + '_' + item.id + '_' + index)
            }
            .padding({ left: 12, right: 12, top: 4, bottom: 12 + this.bottomInset })
            .width('100%')
          }
          .width('100%')
          .constraintSize({ maxWidth: 1280 })
          .alignSelf(ItemAlign.Center)
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
          .align(Alignment.TopStart)
        } else if (!this.searching) {
          EmptyState({ text: this.errorMsg.length > 0 ? this.errorMsg : '未搜索到可播放资源', onRetry: (): void => { this.startAggregateSearch() } })
        } else {
          Column()
            .layoutWeight(1)
        }
      }
      .layoutWeight(1)
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Start)
      // 结果区左右滑动切换来源：顺序与顶部来源栏一致，首尾循环
      .gesture(
        PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 40 })
          .onActionEnd((event: GestureEvent): void => {
            if (event.offsetX <= -40) {
              this.switchAggregateSourceBySwipe(1);
            } else if (event.offsetX >= 40) {
              this.switchAggregateSourceBySwipe(-1);
            }
          })
      )
    }
    .width('100%')
    .layoutWeight(1)
    // PageNav 标题栏绝对定位在 y=0（高 topInset+56），内容必须避开它，
    // 否则"进度条/来源栏"被顶栏遮住。与 History/Favorite/Settings 同款处理。
    .padding({ top: Math.max(this.topInset, 38) + 56 })
  }

  @Builder
  PosterView() {
    Stack({ alignContent: Alignment.BottomStart }) {
      if (this.vodInfo && this.vodInfo.pic.length > 0) {
        Column() {
          NetworkImage({ imageUrl: this.vodInfo.pic, radius: 8, imageFit: ImageFit.Cover })
        }
        .width('100%')
        .height('100%')
        .borderRadius(8)
      } else {
        Column()
          .width('100%')
          .height('100%')
          .borderRadius(8)
      }

      // 仅保留"更新至XX集"角标
      if (this.vodInfo && this.vodInfo.note.length > 0) {
        Text(this.vodInfo.note)
          .fontSize(12)
          .fontColor($r('app.color.font_on_brand'))
          .backgroundColor($r('app.color.scrim'))
          .padding({ left: 6, right: 6, top: 3, bottom: 3 })
          .borderRadius(8)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ left: 6, bottom: 6 })
      }
    }
    .width(this.breakpoint === BP_SM ? 200 : 230)
    .height(this.breakpoint === BP_SM ? 280 : 300)
    .backgroundColor($r('app.color.comp_background_chip'))
    .borderRadius(8)
  }

  @Builder
  InfoView() {
    // 标题（兜底用列表页带入的名字，避免工具型规则详情返回空标题时只显示 Size 描述）
    Text(this.vodInfo && this.vodInfo.name.trim().length > 0 ? this.vodInfo.name : this.name)
      .fontSize(this.breakpoint === BP_SM ? 22 : 28)
      .fontColor(Palette.textPrimary(this.isDark))
      .fontWeight(FontWeight.Bold)
      .maxLines(this.breakpoint === BP_SM ? 2 : 1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .width('100%')
      .margin({ bottom: 5 })

    // 来源 + 年份（同一行）
    Row() {
      Text('来源：')
        .fontSize(this.breakpoint === BP_SM ? 13 : 15)
        .fontColor(Palette.textSecondary(this.isDark))
      Text(this.getSourceDisplayName())
        .fontSize(this.breakpoint === BP_SM ? 13 : 15)
        .fontColor(Palette.textPrimary(this.isDark))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: 220 })
        .margin({ right: 16 })

      if (this.vodInfo && this.vodInfo.year > 0) {
        Text('年份：')
          .fontSize(this.breakpoint === BP_SM ? 13 : 15)
          .fontColor(Palette.textSecondary(this.isDark))
        Text(this.vodInfo.year.toString())
          .fontSize(this.breakpoint === BP_SM ? 13 : 15)
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
      }
    }
    .width('100%')
    .margin({ top: 4 })
    .alignItems(VerticalAlign.Center)

    // 演员行
    if (this.vodInfo && this.vodInfo.actor.length > 0) {
      Row() {
        Text('演员：')
          .fontSize(this.breakpoint === BP_SM ? 13 : 15)
          .fontColor(Palette.textSecondary(this.isDark))
        Text(this.vodInfo.actor)
          .fontSize(this.breakpoint === BP_SM ? 13 : 15)
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: 6 })
    }

    // 导演行
    if (this.vodInfo && this.vodInfo.director.length > 0) {
      Row() {
        Text('导演：')
          .fontSize(this.breakpoint === BP_SM ? 13 : 15)
          .fontColor(Palette.textSecondary(this.isDark))
        Text(this.vodInfo.director)
          .fontSize(this.breakpoint === BP_SM ? 13 : 15)
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: 6 })
    }

    // 播放地址行
    if (this.getPlayUrlPreview().length > 0) {
      Row() {
        Text('播放地址：')
          .fontSize(this.breakpoint === BP_SM ? 13 : 15)
          .fontColor(Palette.textSecondary(this.isDark))
        Text(this.getPlayUrlPreview())
          .fontSize(this.breakpoint === BP_SM ? 13 : 15)
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: 6 })
    }

    // 豆瓣评分行：没有评分时明确显示「无评分」
    Row() {
      Text('豆瓣评分：')
        .fontSize(this.breakpoint === BP_SM ? 13 : 15)
        .fontColor(Palette.textSecondary(this.isDark))
      Text(this.doubanRating.length > 0 ? this.doubanRating : '无评分')
        .fontSize(this.breakpoint === BP_SM ? 14 : 16)
        .fontWeight(this.doubanRating.length > 0 ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.doubanRating.length > 0 ? $r('app.color.media_highlight') : Palette.textSecondary(this.isDark))
    }
    .width('100%')
    .margin({ top: 6 })

    // 内容简介
    if (this.vodInfo && this.vodInfo.des.length > 0) {
      Row() {
        Text('内容简介：')
          .fontSize(this.breakpoint === BP_SM ? 13 : 15)
          .fontColor(Palette.textSecondary(this.isDark))
          .alignSelf(ItemAlign.Start)
        Text(this.vodInfo.des)
          .fontSize(this.breakpoint === BP_SM ? 13 : 15)
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(4)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .lineHeight(this.breakpoint === BP_SM ? 20 : 22)
          .layoutWeight(1)
      }
      .width('100%')
      .margin({ top: 6 })
      .alignItems(VerticalAlign.Top)
    }

    // 宽屏时用 Blank 顶开按钮到底部；竖屏时用固定间距
    if (isWide(this.breakpoint)) {
      Blank()
    }

    // 底部按钮行
    Row({ space: 10 }) {
      Text('立即播放')
        .fontSize(this.breakpoint === BP_SM ? 16 : 20)
        .fontColor($r('app.color.font_on_brand'))
        .backgroundColor(Palette.accentFill())
        .borderRadius(8)
        .layoutWeight(1)
        .height(40)
        .textAlign(TextAlign.Center)
        .responseRegion({ x: 0, y: -2, width: '100%', height: 44 })
        .stateStyles({
          pressed: { opacity: 0.6 },
          disabled: { opacity: 0.4 }
        })
        .onClick(() => {
          const idx: number = this.defaultFirstRealEpIndex();
          if (idx >= 0) {
            this.goPlayer(idx);
          }
        })

      Row({ space: 6 }) {
        SymbolGlyph(this.isCollected ? $r('sys.symbol.star_fill') : $r('sys.symbol.star'))
          .fontSize(this.breakpoint === BP_SM ? 16 : 20)
          .fontColor([this.isCollected ? Palette.accent() : Palette.textPrimary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        Text(this.isCollected ? '已收藏' : '加入收藏')
          .fontSize(this.breakpoint === BP_SM ? 16 : 20)
          .fontColor(this.isCollected ? Palette.accent() : Palette.textPrimary(this.isDark))
      }
      .layoutWeight(1)
      .height(40)
      .borderRadius(8)
      .backgroundColor($r('app.color.comp_background_chip'))
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .responseRegion({ x: 0, y: -2, width: '100%', height: 44 })
      .stateStyles({
        pressed: { opacity: 0.6 },
        disabled: { opacity: 0.4 }
      })
      .onClick(() => this.toggleCollect())

      Row() {
        Text(this.downloading ? '解析中' : '下载')
          .fontSize(this.breakpoint === BP_SM ? 16 : 20)
          .fontColor(Palette.textPrimary(this.isDark))
      }
      .layoutWeight(1)
      .height(40)
      .borderRadius(8)
      .backgroundColor($r('app.color.comp_background_chip'))
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .responseRegion({ x: 0, y: -2, width: '100%', height: 44 })
      .stateStyles({
        pressed: { opacity: 0.6 },
        disabled: { opacity: 0.4 }
      })
      .onClick(() => { this.downloadCurrentVideo(); })
    }
    .width('100%')
    .margin({ top: this.breakpoint === BP_SM ? 14 : 10 })
  }

  onBackPress(): boolean {
    if (this.magnetPreDetail) {
      // 预解析阶段按返回键：中止元数据等待（内部自动清理无元数据任务）并立即退回列表
      this.magnetCanceled = true;
      return false;
    }
    if (this.downloading) {
      promptAction.showToast({ message: '正在解析播放地址，请稍候' });
      return true;
    }
    if (this.showDownloadChoice) {
      this.cancelDownloadChoice();
      return true;
    }
    return false;
  }

  @Builder
  private DownloadParsingOverlay() {
    Stack({ alignContent: Alignment.Center }) {
      Column() {}
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.media_overlay'))
      Column({ space: 14 }) {
        LoadingProgress()
          .width(42)
          .height(42)
          .color(Palette.accent())
        Text('正在解析播放地址')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(Palette.textPrimary(this.isDark))
        Text(this.parsingTotal > 1
          ? ('已解析 ' + String(this.parsingDone) + ' / ' + String(this.parsingTotal) + ' 集，请稍候…')
          : '请稍候，正在获取真实下载地址…')
          .fontSize(14)
          .fontColor(Palette.textSecondary(this.isDark))
          .textAlign(TextAlign.Center)
      }
      .width('78%')
      .constraintSize({ maxWidth: 360 })
      .padding({ left: 20, right: 20, top: 24, bottom: 24 })
      .backgroundColor(Palette.surface(this.isDark))
      .borderRadius(16)
      .border({ width: 1, color: Palette.border(this.isDark) })
      .shadow({ radius: 24, color: $r('app.color.media_overlay'), offsetX: 0, offsetY: 8 })
    }
    .width('100%')
    .height('100%')
    .zIndex(110)
  }

  /** 磁力链后台解析加载层：等待元数据，成功直跳播放器，失败留在详情页 */
  @Builder
  private MagnetParsingOverlay() {
    Stack({ alignContent: Alignment.Center }) {
      Column() {}
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.media_overlay'))
      Column({ space: 12 }) {
        LoadingProgress()
          .width(42)
          .height(42)
          .color(Palette.accent())
        Text(this.magnetPreDetail ? '正在解析种子元数据' : '正在解析磁力链接')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(Palette.textPrimary(this.isDark))
        Text((this.magnetParseTotal > 1 ? ('第 ' + String(this.magnetParseIndex) + '/' + String(this.magnetParseTotal) + ' 个 · ') : '')
          + '已等待 ' + String(this.magnetParseSeconds) + ' 秒 · Peers ' + String(this.magnetParsePeers))
          .fontSize(13)
          .fontColor(Palette.accent())
        Text(this.magnetParseHint)
          .fontSize(14)
          .fontColor(Palette.textSecondary(this.isDark))
          .textAlign(TextAlign.Center)
        Text(this.magnetPreDetail
          ? '解析成功后展示全部视频文件；无法解析将提示没有可用种子并返回'
          : '元数据就绪后直接打开播放器；无可用种子将提示并返回')
          .fontSize(12)
          .fontColor(Palette.textSecondary(this.isDark))
          .textAlign(TextAlign.Center)
        Button('取消解析')
          .fontSize(14)
          .fontColor(Palette.textSecondary(this.isDark))
          .backgroundColor(Palette.surface(this.isDark))
          .border({ width: 1, color: Palette.border(this.isDark) })
          .borderRadius(8)
          .height(36)
          .margin({ top: 6 })
          .onClick((): void => { this.magnetCanceled = true; })
      }
      .width('78%')
      .constraintSize({ maxWidth: 360 })
      .padding({ left: 20, right: 20, top: 24, bottom: 24 })
      .backgroundColor(Palette.surface(this.isDark))
      .borderRadius(16)
      .border({ width: 1, color: Palette.border(this.isDark) })
      .shadow({ radius: 24, color: $r('app.color.media_overlay'), offsetX: 0, offsetY: 8 })
    }
    .width('100%')
    .height('100%')
    .zIndex(120)
  }


  @Builder
  SectionTitle(title: string, trailing: string = '') {
    Row() {
      Text(title)
        .fontSize(17)
        .fontWeight(FontWeight.Bold)
        .fontColor(Palette.textPrimary(this.isDark))
        .layoutWeight(1)
      if (trailing.length > 0) {
        Text(trailing)
          .fontSize(12)
          .fontColor(Palette.textSecondary(this.isDark))
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 18, bottom: 10 })
  }

  @Builder
  HeroView() {
    Stack({ alignContent: Alignment.Top }) {
      if (this.metaHeroPoster().length > 0) {
        NetworkImage({
          imageUrl: this.metaHeroPoster(),
          radius: 0,
          imageFit: ImageFit.Cover,
          maxDecodeWidth: DS.heroDecodeWidth,
          maxDecodeHeight: DS.heroDecodeHeight
        })
          .width('100%')
          .height('100%')
      } else {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.comp_background_card'))
      }
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 180,
          colors: [[$r('app.color.transparent'), 0.15], [$r('app.color.scrim'), 1.0]]
        })
      Column() {
        Row() {
          Row() {
            SymbolGlyph($r('sys.symbol.chevron_left'))
              .fontSize(24)
              .fontColor([$r('app.color.media_text')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(48)
          .height(48)
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.media_overlay_strong'))
          .borderRadius(24)
          .accessibilityDescription('返回上一页')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .onClick(() => this.goBack())
          Blank()
          Text(this.isCollected ? '★' : '☆')
            .fontSize(20)
            .fontColor(this.isCollected ? Palette.accent() : $r('app.color.media_text'))
            .width(48)
            .height(48)
            .textAlign(TextAlign.Center)
            .backgroundColor($r('app.color.media_overlay_strong'))
            .borderRadius(24)
            .accessibilityDescription(this.isCollected ? '取消收藏' : '加入收藏')
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .margin({ right: 10 })
            .onClick(() => { this.toggleCollect().catch((): void => {}); })
          Row() {
            SymbolGlyph($r('sys.symbol.arrow_clockwise'))
              .fontSize(20)
              .fontColor([$r('app.color.media_text')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(48)
          .height(48)
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.media_overlay_strong'))
          .borderRadius(24)
          .accessibilityDescription('刷新影片信息')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .onClick(() => { this.reloadRichMeta().catch((): void => {}); })
        }
        .width('100%')
        .padding({
          left: 16 + this.leftInset,
          right: 16 + this.rightInset,
          top: this.topInset + 8
        })

        Column() {
          Text(this.metaTitle())
            .fontSize(this.breakpoint === BP_SM ? 26 : 34)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.media_text'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Row({ space: 8 }) {
            if (this.metaRegion().length > 0) {
              Text(this.metaRegion())
                .fontSize(13)
                .fontColor($r('app.color.media_text_secondary'))
                .maxLines(1)
            }
            if (this.metaGenres().length > 0) {
              Text('·')
                .fontSize(13)
                .fontColor($r('app.color.media_text_secondary'))
              Text(this.metaGenres().join(' · '))
                .fontSize(13)
                .fontColor($r('app.color.media_text_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            if (this.richMeta !== null && this.richMeta.certification.length > 0) {
              Text(this.richMeta.certification)
                .fontSize(11)
                .fontColor($r('app.color.media_text'))
                .border({ width: 1, color: $r('app.color.media_text_secondary') })
                .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                .borderRadius(3)
            }
          }
          .width('100%')
          .margin({ top: 8 })
          .alignItems(VerticalAlign.Center)

          // 播放/搜索/下载按钮已移至评分之下、团队之上，见 ActionButtonsSection()
          Row({ space: 10 }) {
            if (this.metaYear().length > 0) {
              Text(this.metaYear())
                .fontSize(13)
                .fontColor($r('app.color.media_text_secondary'))
            }
            if (this.metaDuration().length > 0) {
              Text('·')
                .fontSize(13)
                .fontColor($r('app.color.media_text_secondary'))
              Text(this.metaDuration())
                .fontSize(13)
                .fontColor($r('app.color.media_text_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
          }
          .width('100%')
          .margin({ top: 12 })

          if (this.metaSummary().length > 0) {
            Text(this.metaSummary())
              .fontSize(13)
              .fontColor($r('app.color.media_text_secondary'))
              .lineHeight(20)
              .maxLines(this.summaryExpanded ? 20 : 3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .margin({ top: 6 })
              .onClick(() => { this.summaryExpanded = !this.summaryExpanded; })
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 16 + this.leftInset, right: 16 + this.rightInset, bottom: 16 })
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.SpaceBetween)
    }
    .width('100%')
    .height(this.breakpoint === BP_SM ? 480 : 500)
    .backgroundColor($r('app.color.media_background'))
  }

  @Builder
  RatingSection() {
    if (this.metaDoubanRating().length > 0 || this.metaTmdbRating().length > 0 || this.metaVotesText().length > 0 ||
      (this.richMeta !== null && this.richMeta.bangumiRating.length > 0)) {
      Column() {
        Row({ space: 16 }) {
          if (this.metaDoubanRating().length > 0) {
            Row({ space: 6 }) {
              Text('豆')
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor(Color.White)
                .width(24)
                .height(24)
                .textAlign(TextAlign.Center)
                .backgroundColor($r('app.color.douban_green'))
                .borderRadius(6)
              Text(this.metaDoubanRating())
                .fontSize(20)
                .fontWeight(FontWeight.Bold)
                .fontColor(Palette.textPrimary(this.isDark))
              Text('豆瓣')
                .fontSize(12)
                .fontColor(Palette.textSecondary(this.isDark))
            }
            .alignItems(VerticalAlign.Center)
          }
          if (this.metaTmdbRating().length > 0) {
            Row({ space: 6 }) {
              Text('TM')
                .fontSize(11)
                .fontWeight(FontWeight.Bold)
                .fontColor(Color.White)
                .width(24)
                .height(24)
                .textAlign(TextAlign.Center)
                .backgroundColor('#01B4E4')
                .borderRadius(6)
              Text(this.metaTmdbRating())
                .fontSize(20)
                .fontWeight(FontWeight.Bold)
                .fontColor(Palette.textPrimary(this.isDark))
              Text('TMDB')
                .fontSize(12)
                .fontColor(Palette.textSecondary(this.isDark))
            }
            .alignItems(VerticalAlign.Center)
          }
          if (this.richMeta !== null && this.richMeta.imdbRating.length > 0) {
            Row({ space: 6 }) {
              Text('IM')
                .fontSize(11)
                .fontWeight(FontWeight.Bold)
                .fontColor('#1A1A1A')
                .width(24)
                .height(24)
                .textAlign(TextAlign.Center)
                .backgroundColor('#F5C518')
                .borderRadius(6)
              Text(this.richMeta.imdbRating)
                .fontSize(20)
                .fontWeight(FontWeight.Bold)
                .fontColor(Palette.textPrimary(this.isDark))
              Text('IMDb')
                .fontSize(12)
                .fontColor(Palette.textSecondary(this.isDark))
            }
            .alignItems(VerticalAlign.Center)
          }
          if (this.richMeta !== null && this.richMeta.bangumiRating.length > 0) {
            Row({ space: 6 }) {
              Text('番')
                .fontSize(12)
                .fontWeight(FontWeight.Bold)
                .fontColor(Color.White)
                .width(24)
                .height(24)
                .textAlign(TextAlign.Center)
                .backgroundColor('#F0913A')
                .borderRadius(6)
              Text(this.richMeta.bangumiRating)
                .fontSize(20)
                .fontWeight(FontWeight.Bold)
                .fontColor(Palette.textPrimary(this.isDark))
              Text('Bangumi')
                .fontSize(12)
                .fontColor(Palette.textSecondary(this.isDark))
            }
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
        if (this.metaVotesText().length > 0) {
          Text(this.metaVotesText())
            .fontSize(12)
            .fontColor(Palette.textSecondary(this.isDark))
            .width('100%')
            .margin({ top: 6 })
        }
        if (this.richMeta !== null && this.richMeta.shortComment.length > 0) {
          Text('“' + this.richMeta.shortComment + '”')
            .fontSize(12)
            .fontColor(Palette.textSecondary(this.isDark))
            .width('100%')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 8 })
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: 16, right: 16, top: 14, bottom: 4 })
    }
  }

  /** 播放/搜索/下载主操作区：位于评分之下、团队之上 */
  @Builder
  ActionButtonsSection() {
    Row({ space: 10 }) {
      Row({ space: 6 }) {
        Text('▶')
          .fontSize(15)
          .fontColor($r('app.color.font_on_brand'))
        Text(this.canResume() ? '继续播放' : '播放')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.font_on_brand'))
      }
      .height(42)
      .padding({ left: 18, right: 18 })
      .backgroundColor(Palette.accentFill())
      .borderRadius(21)
      .stateStyles({ pressed: { opacity: 0.7 } })
      .onClick(() => {
        const idx: number = this.defaultFirstRealEpIndex();
        if (idx >= 0) {
          const isMagFlag: boolean = this.isCurrentMagnetVideoFlag();
          const ep: number = (!isMagFlag && this.watchedCurrentEpIndex >= 0 && this.watchedCurrentEpIndex < this.getCurrentSeries().length)
            ? this.epSortedIndexToReal(this.watchedCurrentEpIndex) : idx;
          const resume: number = (!isMagFlag && ep === this.epSortedIndexToReal(this.watchedCurrentEpIndex)) ? this.seriesResumeMs : 0;
          this.goPlayer(ep, resume);
        } else {
          this.startAggregateSearch();
        }
      })

      Row({ space: 6 }) {
        Text('🔍')
          .fontSize(14)
          .fontColor($r('app.color.font_on_brand'))
        Text('搜索')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.font_on_brand'))
      }
      .height(42)
      .padding({ left: 18, right: 18 })
      .backgroundColor(Palette.accentFill())
      .borderRadius(21)
      .stateStyles({ pressed: { opacity: 0.7 } })
      .onClick(() => {
        router.pushUrl({ url: 'pages/SearchPage', params: { keyword: this.metaTitle() } });
      })

      Row({ space: 6 }) {
        Text(this.downloading ? '…' : '⬇')
          .fontSize(14)
          .fontColor($r('app.color.font_on_brand'))
        Text('下载')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.font_on_brand'))
      }
      .height(42)
      .padding({ left: 18, right: 18 })
      .backgroundColor(Palette.accentFill())
      .borderRadius(21)
      .stateStyles({ pressed: { opacity: 0.7 } })
      .onClick(() => { this.downloadCurrentVideo().catch((): void => {}); })
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .padding({ left: 16, right: 16 })
    .margin({ top: 12 })
  }

  @Builder
  CastSection() {
    if (this.richMeta !== null && this.richMeta.cast.length > 0) {
      this.SectionTitle('团队')
      Scroll() {
        Row({ space: 12 }) {
          ForEach(this.richMeta.cast, (person: RichCast, index: number) => {
            Column() {
              if (person.image.length > 0) {
                NetworkImage({ imageUrl: person.image, radius: 28, imageFit: ImageFit.Cover })
                  .width(56)
                  .height(56)
              } else {
                Text(person.name.length > 0 ? person.name.substring(0, 1) : '?')
                  .fontSize(20)
                  .fontColor(Palette.textSecondary(this.isDark))
                  .width(56)
                  .height(56)
                  .textAlign(TextAlign.Center)
                  .backgroundColor($r('app.color.comp_background_chip'))
                  .borderRadius(28)
              }
              Text(person.name)
                .fontSize(12)
                .fontColor(Palette.textPrimary(this.isDark))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .margin({ top: 6 })
                .width(72)
                .textAlign(TextAlign.Center)
              Text(person.character.length > 0 ? person.character : person.role)
                .fontSize(10)
                .fontColor(Palette.textSecondary(this.isDark))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width(72)
                .textAlign(TextAlign.Center)
            }
            .width(72)
            .alignItems(HorizontalAlign.Center)
            .stateStyles({ pressed: { opacity: 0.65 } })
            .onClick(() => { this.openPersonDetail(person); })
          }, (person: RichCast, index: number): string => person.name + index)
        }
        .padding({ left: 16, right: 16 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .width('100%')
    }
  }

  @Builder
  ParentalSection() {
    if (this.richMeta !== null && this.richMeta.parental.length > 0) {
      this.SectionTitle('家长指导')
      Scroll() {
        Row({ space: 10 }) {
          ForEach(this.richMeta.parental, (item: RichParental, index: number) => {
            Column() {
              Row() {
                Column()
                  .width(3)
                  .height(18)
                  .backgroundColor($r('app.color.star_gold'))
                  .borderRadius(2)
                  .margin({ right: 8 })
                Text(item.label)
                  .fontSize(13)
                  .fontColor(Palette.textPrimary(this.isDark))
              }
              .width('100%')
              Text(item.level)
                .fontSize(16)
                .fontWeight(FontWeight.Bold)
                .fontColor(Palette.textPrimary(this.isDark))
                .width('100%')
                .margin({ top: 10 })
              Text(item.detail)
                .fontSize(11)
                .fontColor(Palette.textSecondary(this.isDark))
                .width('100%')
                .margin({ top: 4 })
            }
            .width(150)
            .padding(12)
            .backgroundColor($r('app.color.comp_background_card'))
            .borderRadius(10)
            .alignItems(HorizontalAlign.Start)
          }, (item: RichParental, index: number): string => item.label + index)
        }
        .padding({ left: 16, right: 16 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .width('100%')
    }
  }

  @Builder
  GenreSection() {
    if (this.metaGenres().length > 0 || this.companyNames().length > 0) {
      Column() {
        if (this.metaGenres().length > 0) {
          this.SectionTitle('类型')
          Scroll() {
            Row({ space: 8 }) {
              ForEach(this.metaGenres(), (g: string, index: number) => {
                Text(g)
                  .fontSize(13)
                  .fontColor(Palette.textPrimary(this.isDark))
                  .backgroundColor($r('app.color.comp_background_chip'))
                  .borderRadius(16)
                  .padding({ left: 14, right: 14, top: 6, bottom: 6 })
              }, (g: string, index: number): string => g + index)
            }
            .padding({ left: 16, right: 16 })
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
          .width('100%')
        }
        if (this.companyNames().length > 0) {
          this.SectionTitle('制作方')
          Scroll() {
            Row({ space: 10 }) {
              ForEach(this.richMeta ? this.richMeta.companies : [], (comp: RichCompany, index: number) => {
                Column() {
                  if (comp.logo.length > 0) {
                    NetworkImage({ imageUrl: comp.logo, radius: 4, imageFit: ImageFit.Contain })
                      .width(90)
                      .height(36)
                  }
                  Text(comp.name)
                    .fontSize(11)
                    .fontColor(Palette.textSecondary(this.isDark))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width(110)
                    .textAlign(TextAlign.Center)
                    .margin({ top: 4 })
                }
                .width(110)
                .stateStyles({ pressed: { opacity: 0.65 } })
                .onClick(() => { this.openCompanyDetail(comp); })
              }, (comp: RichCompany, index: number): string => comp.name + index)
            }
            .padding({ left: 16, right: 16 })
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
          .width('100%')
        }
      }
      .width('100%')
    }
  }

  @Builder
  TrailerSection() {
    if (this.richMeta !== null && this.richMeta.trailerUrl.length > 0) {
      this.SectionTitle('预告片')
      Scroll() {
        Row() {
          Stack({ alignContent: Alignment.Center }) {
            NetworkImage({
              imageUrl: this.richMeta.trailerCover.length > 0
                ? this.richMeta.trailerCover
                : this.pickBackdrop(),
              radius: 10,
              imageFit: ImageFit.Cover,
              maxDecodeWidth: DS.galleryDecodeWidth,
              maxDecodeHeight: DS.galleryDecodeHeight
            })
              .width('100%')
              .height('100%')
            Text('▶')
              .fontSize(22)
              .fontColor($r('app.color.media_text'))
              .width(48)
              .height(48)
              .textAlign(TextAlign.Center)
              .backgroundColor($r('app.color.media_overlay_strong'))
              .borderRadius(24)
            Text('Trailer')
              .fontSize(11)
              .fontColor($r('app.color.media_text'))
              .position({ x: 12, y: 100 })
          }
          .width(250)
          .height(140)
          .borderRadius(10)
          .onClick(() => { this.playTrailer(); })
        }
        .padding({ left: 16, right: 16 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .width('100%')
    }
  }

  @Builder
  GallerySection() {
    if (this.richMeta !== null && this.galleryTotal() > 0) {
      Column() {
        Row() {
          Text('相册')
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor(Palette.textPrimary(this.isDark))
          Text(' ' + String(this.galleryTotal()))
            .fontSize(13)
            .fontColor(Palette.textSecondary(this.isDark))
          Blank()
          ForEach(['背景', '海报', 'Logo'], (label: string, index: number) => {
            Text(label)
              .fontSize(12)
              .fontColor(this.galleryTab === index ? Palette.accent() : Palette.textSecondary(this.isDark))
              .fontWeight(this.galleryTab === index ? FontWeight.Bold : FontWeight.Normal)
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .onClick(() => { this.galleryTab = index; })
          }, (label: string, index: number): string => label + index)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 18, bottom: 10 })

        Scroll() {
          Row({ space: 10 }) {
            ForEach(this.galleryImages(), (img: string, index: number) => {
              NetworkImage({
                imageUrl: img,
                radius: 8,
                imageFit: this.galleryTab === 2 ? ImageFit.Contain : ImageFit.Cover,
                // 相册是用户点开看大图的入口，用 DS 统一的中等上限兼顾清晰度与内存
                maxDecodeWidth: DS.galleryDecodeWidth,
                maxDecodeHeight: DS.galleryDecodeHeight
              })
                .width(this.galleryTab === 1 ? 110 : 250)
                .height(this.galleryTab === 1 ? 165 : (this.galleryTab === 2 ? 100 : 140))
                .backgroundColor($r('app.color.comp_background_chip'))
                .stateStyles({ pressed: { opacity: 0.7 } })
                .onClick(() => { this.openGalleryViewer(img); })
            }, (img: string, index: number): string => img + index)
          }
          .padding({ left: 16, right: 16 })
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .width('100%')
      }
      .width('100%')
    }
  }

  @Builder
  SimilarSection() {
    if (this.richMeta !== null && this.richMeta.similar.length > 0) {
      this.SectionTitle('相似作品')
      Scroll() {
        Row({ space: 12 }) {
          ForEach(this.richMeta.similar, (item: RichSimilar, index: number) => {
            Column() {
              NetworkImage({
                imageUrl: item.poster,
                radius: 8,
                imageFit: ImageFit.Cover
              })
                .width(116)
                .height(168)
              Text(item.title)
                .fontSize(13)
                .fontColor(Palette.textPrimary(this.isDark))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width(116)
                .margin({ top: 6 })
              Row() {
                if (item.year.length > 0) {
                  Text(item.year)
                    .fontSize(11)
                    .fontColor(Palette.textSecondary(this.isDark))
                }
                if (item.rating.length > 0) {
                  Text('★ ' + item.rating)
                    .fontSize(11)
                    .fontColor($r('app.color.star_gold'))
                    .margin({ left: 6 })
                }
              }
              .width(116)
              .margin({ top: 2 })
            }
            .width(116)
            .alignItems(HorizontalAlign.Start)
            .onClick(() => {
              router.pushUrl({ url: 'pages/SearchPage', params: { keyword: item.title } });
            })
          }, (item: RichSimilar, index: number): string => item.title + index)
        }
        .padding({ left: 16, right: 16 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .width('100%')
    }
  }

  @Builder
  FallbackInfoSection() {
    if (this.richMeta === null) {
      Column() {
        if (this.metaLoading) {
          Row({ space: 8 }) {
            LoadingProgress()
              .width(20)
              .height(20)
              .color(Palette.accent())
            Text('正在加载扩展资料…')
              .fontSize(12)
              .fontColor(Palette.textSecondary(this.isDark))
          }
          .width('100%')
          .margin({ bottom: 8 })
        }
        if (this.vodInfo !== null) {
          Text('来源：' + this.getSourceDisplayName() + (this.vodInfo.year > 0 ? '    年份：' + String(this.vodInfo.year) : ''))
            .fontSize(13)
            .fontColor(Palette.textSecondary(this.isDark))
            .width('100%')
          if (this.vodInfo.actor.length > 0) {
            Text('演员：' + this.vodInfo.actor)
              .fontSize(13)
              .fontColor(Palette.textSecondary(this.isDark))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .margin({ top: 6 })
          }
          if (this.vodInfo.director.length > 0) {
            Text('导演：' + this.vodInfo.director)
              .fontSize(13)
              .fontColor(Palette.textSecondary(this.isDark))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .margin({ top: 6 })
          }
          if (this.vodInfo.des.length > 0) {
            Text(this.vodInfo.des)
              .fontSize(13)
              .fontColor(Palette.textSecondary(this.isDark))
              .lineHeight(20)
              .maxLines(4)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .margin({ top: 8 })
          }
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: 16, right: 16, top: 14, bottom: 4 })
    }
  }

  @Builder
  PlaybackSection() {
    Column() {
      if (this.vodInfo !== null && this.vodInfo.seriesFlags.length > 0) {
        this.SectionTitle('播放线路')
        Row() {
          Scroll() {
            Row() {
              ForEach(this.vodInfo.seriesFlags, (flag: VodSeriesFlag, index: number) => {
                Text(flag.name)
                  .fontSize(DS.bodyFont(this.breakpoint))
                  .fontColor(index === this.currentFlagIndex ? Palette.accent() : Palette.textPrimary(this.isDark))
                  .fontWeight(index === this.currentFlagIndex ? FontWeight.Bold : FontWeight.Normal)
                  .backgroundColor($r('app.color.comp_background_chip'))
                  .borderRadius(8)
                  .height(36)
                  .padding({ left: 14, right: 14 })
                  .textAlign(TextAlign.Center)
                  .maxLines(1)
                  .margin({ right: 8 })
                  .responseRegion({ x: 0, y: -4, width: '100%', height: 44 })
                  .onClick(() => this.onFlagClick(index))
              }, (flag: VodSeriesFlag, index: number): string => flag.name + index)
            }
          }
          .align(Alignment.Start)
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .layoutWeight(1)

          if (this.isCurrentMagnetVideoFlag()) {
            Text('复制磁力')
              .fontSize(DS.bodyFont(this.breakpoint))
              .fontColor(Palette.accent())
              .backgroundColor($r('app.color.comp_background_chip'))
              .borderRadius(8)
              .height(36)
              .textAlign(TextAlign.Center)
              .padding({ left: 14, right: 14 })
              .margin({ left: 8 })
              .responseRegion({ x: 0, y: -4, width: '100%', height: 44 })
              .onClick(() => { this.copyMagnetLink(this.currentMagnetUri()); })
          } else {
            Text(this.reverseSort ? '倒序' : '正序')
              .fontSize(DS.bodyFont(this.breakpoint))
              .fontColor(Palette.textPrimary(this.isDark))
              .backgroundColor($r('app.color.comp_background_chip'))
              .borderRadius(8)
              .height(36)
              .textAlign(TextAlign.Center)
              .padding({ left: 14, right: 14 })
              .margin({ left: 8 })
              .onClick(() => this.toggleReverse())
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .padding({ left: 16, right: 16, top: 2, bottom: 4 })

        GridRow({
          columns: { xs: 2, sm: 3, md: this.vbp === VB_MD ? 3 : 4, lg: this.vbp === VB_SM ? 6 : 5, xl: 6 },
          breakpoints: { value: ['320vp', '600vp', '840vp', '1440vp'], reference: BreakpointsReference.WindowSize },
          gutter: { x: 10, y: 10 }
        }) {
          LazyForEach(this.seriesDS, (series: VodSeries, index: number) => {
            GridCol({ span: 1 }) {
              Stack({ alignContent: Alignment.Center }) {
                Row() {}
                  .width('100%')
                  .height('100%')
                  .backgroundColor($r('app.color.comp_background_chip'))
                  .borderRadius(8)
                if (this.getEpProgressFraction(this.epSortedIndexToReal(this.epPageStart() + index)) > 0) {
                  Row() {
                    Row()
                      .width((this.getEpProgressFraction(this.epSortedIndexToReal(this.epPageStart() + index)) * 100) + '%')
                      .height('100%')
                      .backgroundColor($r('app.color.brand_container'))
                      .borderRadius(8)
                  }
                  .width('100%')
                  .height('100%')
                  .justifyContent(FlexAlign.Start)
                }
                if (this.isCurrentMagnetVideoFlag()) {
                  Column({ space: 3 }) {
                    Text(series.name)
                      .fontSize(DS.smallFont(this.breakpoint))
                      .fontColor(Palette.textPrimary(this.isDark))
                      .textAlign(TextAlign.Center)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')
                    Text(formatMagnetFileSize(this.magnetFileRefs.get(series)?.size ?? 0))
                      .fontSize(11)
                      .fontColor(Palette.textSecondary(this.isDark))
                      .textAlign(TextAlign.Center)
                      .maxLines(1)
                      .width('100%')
                  }
                  .width('100%')
                  .padding({ left: 8, right: 8 })
                } else {
                  Text(series.name)
                    .fontSize(DS.smallFont(this.breakpoint))
                    .fontColor(this.isWatchedEp(this.epSortedIndexToReal(this.epPageStart() + index)) ? Palette.accent() : Palette.textPrimary(this.isDark))
                    .textAlign(TextAlign.Center)
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                    .padding({ left: 4, right: 4 })
                }
              }
              .width('100%')
              .height(this.isCurrentMagnetVideoFlag() ? 64 : 50)
              .borderRadius(8)
              .border(this.epPageStart() + index === this.watchedCurrentEpIndex
                ? { width: 2, color: Palette.accent() }
                : { width: 0, color: Color.Transparent })
              .clip(true)
              .onClick(() => {
                const realIndex = this.epSortedIndexToReal(this.epPageStart() + index);
                const target: VodSeries | undefined = this.getCurrentSeries()[realIndex];
                if (target !== undefined && isMagnetCopyAction(target.url)) {
                  this.copyMagnetLink(magnetTargetOf(target.url));
                  return;
                }
                this.goPlayer(realIndex, realIndex === this.watchedRealEpIndex() ? this.seriesResumeMs : 0);
              })
            }
          }, (series: VodSeries, index: number): string => series.name + index)
        }
        .padding({ left: 16, right: 16, top: 6, bottom: 10 })
        .height(this.getGridHeight())
        .width('100%')

        if (this.epPageCount() > 1) {
        Row({ space: 14 }) {
          Text('◀ 上一页')
            .fontSize(DS.smallFont(this.breakpoint))
            .fontColor(this.epPage > 0 ? Palette.accent() : Palette.textSecondary(this.isDark))
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor($r('app.color.comp_background_chip'))
            .borderRadius(8)
            .enabled(this.epPage > 0)
            .onClick(() => this.changeEpPage(-1))
          Text('第 ' + (this.epPage + 1) + ' / ' + this.epPageCount() + ' 页')
            .fontSize(DS.smallFont(this.breakpoint))
            .fontColor(Palette.textSecondary(this.isDark))
          Text('下一页 ▶')
            .fontSize(DS.smallFont(this.breakpoint))
            .fontColor(this.epPage < this.epPageCount() - 1 ? Palette.accent() : Palette.textSecondary(this.isDark))
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .backgroundColor($r('app.color.comp_background_chip'))
            .borderRadius(8)
            .enabled(this.epPage < this.epPageCount() - 1)
            .onClick(() => this.changeEpPage(1))
          Text('共 ' + this.getCurrentSeries().length + ' 集')
            .fontSize(DS.smallFont(this.breakpoint))
            .fontColor(Palette.textSecondary(this.isDark))
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .padding({ left: 16, right: 16, bottom: 12 })
        }
      }
      if (this.vodInfo !== null && this.vodInfo.seriesFlags.length === 0 && !this.aggregateMode) {
        Column() {
          Text('该源暂无播放线路')
            .fontSize(DS.bodyFont(this.breakpoint))
            .fontColor(Palette.textSecondary(this.isDark))
            .margin({ top: 18, bottom: 10 })
          Button('跨源搜索可播版本')
            .fontSize(DS.bodyFont(this.breakpoint))
            .fontColor($r('app.color.font_on_brand'))
            .backgroundColor(Palette.accentFill())
            .borderRadius(8)
            .height(40)
            .padding({ left: 20, right: 20 })
            .onClick(() => { this.startAggregateSearch(); })
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 16 })
      }
    }
    .width('100%')
  }

  /** 详情弹窗中的一行“标签 + 值”，值为空时不渲染 */
  @Builder
  InfoRow(label: string, value: string) {
    if (value.length > 0) {
      Row() {
        Text(label)
          .fontSize(13)
          .fontColor(Palette.textSecondary(this.isDark))
          .width(76)
        Text(value)
          .fontSize(13)
          .fontColor(Palette.textPrimary(this.isDark))
          .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)
      .margin({ top: 8 })
    }
  }

  private personBirthText(): string {
    const d: PersonDetail | null = this.personDetail;
    if (d === null) { return ''; }
    if (d.birthday.length > 0 && d.deathday.length > 0) { return d.birthday + ' - ' + d.deathday; }
    if (d.birthday.length > 0) { return d.birthday; }
    return d.deathday.length > 0 ? '卒于 ' + d.deathday : '';
  }

  /** 点击代表作：关闭演员弹窗并跳转搜索页，按作品名直接搜索 */
  private searchByWork(work: string): void {
    const kw: string = work.trim();
    if (kw.length === 0) { return; }
    this.closePersonSheet();
    router.pushUrl({ url: 'pages/SearchPage', params: { keyword: kw } }).catch((): void => {});
  }

  /** 代表作行：每个作品渲染为可点击链接，点击直接进入搜索页 */
  @Builder
  PersonWorksRow() {
    if (this.personDetail !== null && this.personDetail.knownFor.length > 0) {
      Row() {
        Text('代表作')
          .fontSize(13)
          .fontColor(Palette.textSecondary(this.isDark))
          .width(76)
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.personDetail.knownFor, (work: string, index: number) => {
            Text(work)
              .fontSize(13)
              .fontColor(Palette.accent())
              .decoration({ type: TextDecorationType.Underline, color: Palette.accent() })
              .backgroundColor($r('app.color.comp_background_chip'))
              .borderRadius(10)
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .margin({ right: 6, bottom: 6 })
              .stateStyles({ pressed: { opacity: 0.6 } })
              .onClick(() => { this.searchByWork(work); })
          }, (work: string, index: number): string => work + index)
        }
        .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)
      .margin({ top: 8 })
    }
  }

  /** 演员详情弹窗：本地信息立即可见，TMDB 资料异步补齐；失败时降级为本地信息 */
  @Builder
  PersonDetailSheet() {
    BottomSheet({
      show: true,
      title: this.personName.length > 0 ? this.personName : '演员资料',
      subtitle: this.personCharacter.length > 0 ? ('饰 ' + this.personCharacter) : this.personRole,
      sheetHeight: 520,
      onClose: (): void => { this.closePersonSheet(); }
    }) {
      Column() {
        Row() {
          if (this.personDetail !== null && this.personDetail.image.length > 0) {
            NetworkImage({ imageUrl: this.personDetail.image, radius: 36, imageFit: ImageFit.Cover })
              .width(72)
              .height(72)
          } else if (this.personImage.length > 0) {
            NetworkImage({ imageUrl: this.personImage, radius: 36, imageFit: ImageFit.Cover })
              .width(72)
              .height(72)
          } else {
            Text(this.personName.length > 0 ? this.personName.substring(0, 1) : '?')
              .fontSize(26)
              .fontColor(Palette.textSecondary(this.isDark))
              .width(72)
              .height(72)
              .textAlign(TextAlign.Center)
              .backgroundColor($r('app.color.comp_background_chip'))
              .borderRadius(36)
          }
          Column() {
            Text(this.personName)
              .fontSize(17)
              .fontWeight(FontWeight.Bold)
              .fontColor(Palette.textPrimary(this.isDark))
              .width('100%')
            if (this.personCharacter.length > 0) {
              Text('饰 ' + this.personCharacter)
                .fontSize(12)
                .fontColor(Palette.textSecondary(this.isDark))
                .width('100%')
                .margin({ top: 4 })
            }
            if (this.personDetail !== null && this.personDetail.department.length > 0) {
              Text('TMDB · ' + this.personDetail.department)
                .fontSize(11)
                .fontColor(Palette.textSecondary(this.isDark))
                .width('100%')
                .margin({ top: 4 })
            }
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          .margin({ left: 14 })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.personLoading) {
          Row({ space: 8 }) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color(Palette.textSecondary(this.isDark))
            Text('正在加载 TMDB 资料…')
              .fontSize(13)
              .fontColor(Palette.textSecondary(this.isDark))
          }
          .width('100%')
          .justifyContent(FlexAlign.Center)
          .margin({ top: 18 })
        } else if (this.personDetail !== null) {
          this.InfoRow('出生日期', this.personBirthText())
          this.InfoRow('出生地', this.personDetail.placeOfBirth)
          this.InfoRow('别名', this.personDetail.alsoKnownAs)
          this.PersonWorksRow()
          if (this.personDetail.biography.length > 0) {
            Text('简介')
              .fontSize(14)
              .fontWeight(FontWeight.Bold)
              .fontColor(Palette.textPrimary(this.isDark))
              .width('100%')
              .margin({ top: 16 })
            Text(this.personDetail.biography)
              .fontSize(13)
              .lineHeight(20)
              .fontColor(Palette.textSecondary(this.isDark))
              .width('100%')
              .margin({ top: 6 })
          }
        } else {
          Text('未配置 TMDB API Key 或网络不可用，当前仅显示本地信息。')
            .fontSize(12)
            .fontColor(Palette.textSecondary(this.isDark))
            .width('100%')
            .margin({ top: 16 })
        }
      }
      .width('100%')
    }
  }

  /** 制作方详情弹窗：同上，失败时降级为本地 logo 与名称 */
  @Builder
  CompanyDetailSheet() {
    BottomSheet({
      show: true,
      title: this.companyName.length > 0 ? this.companyName : '制作方资料',
      sheetHeight: 420,
      onClose: (): void => { this.closeCompanySheet(); }
    }) {
      Column() {
        if (this.companyDetail !== null && this.companyDetail.logo.length > 0) {
          NetworkImage({ imageUrl: this.companyDetail.logo, radius: 6, imageFit: ImageFit.Contain })
            .width(120)
            .height(56)
        } else if (this.companyLogo.length > 0) {
          NetworkImage({ imageUrl: this.companyLogo, radius: 6, imageFit: ImageFit.Contain })
            .width(120)
            .height(56)
        }
        if (this.companyLoading) {
          Row({ space: 8 }) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color(Palette.textSecondary(this.isDark))
            Text('正在加载 TMDB 资料…')
              .fontSize(13)
              .fontColor(Palette.textSecondary(this.isDark))
          }
          .width('100%')
          .justifyContent(FlexAlign.Center)
          .margin({ top: 18 })
        } else if (this.companyDetail !== null) {
          this.InfoRow('总部', this.companyDetail.headquarters)
          this.InfoRow('母公司', this.companyDetail.parentCompany)
          if (this.companyDetail.homepage.length > 0) {
            Row() {
              Text('官网')
                .fontSize(13)
                .fontColor(Palette.textSecondary(this.isDark))
                .width(76)
              Text(this.companyDetail.homepage)
                .fontSize(13)
                .fontColor(Palette.accent())
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .onClick(() => { this.openExternalUrl(this.companyDetail !== null ? this.companyDetail.homepage : ''); })
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
            .margin({ top: 8 })
          }
          if (this.companyDetail.description.length > 0) {
            Text('简介')
              .fontSize(14)
              .fontWeight(FontWeight.Bold)
              .fontColor(Palette.textPrimary(this.isDark))
              .width('100%')
              .margin({ top: 16 })
            Text(this.companyDetail.description)
              .fontSize(13)
              .lineHeight(20)
              .fontColor(Palette.textSecondary(this.isDark))
              .width('100%')
              .margin({ top: 6 })
          }
        } else {
          Text('未配置 TMDB API Key 或网络不可用，当前仅显示本地信息。')
            .fontSize(12)
            .fontColor(Palette.textSecondary(this.isDark))
            .width('100%')
            .margin({ top: 16 })
        }
      }
      .width('100%')
    }
  }

  @Builder
  FullDetailContent() {
    Column() {
      this.HeroView()
      this.RatingSection()
      this.ActionButtonsSection()
      this.CastSection()
      this.GenreSection()
      this.TrailerSection()
      this.GallerySection()
      this.PlaybackSection()
      this.SimilarSection()
      this.FallbackInfoSection()
      Column().width('100%').height(24 + this.bottomInset)
    }
    .width('100%')
    .constraintSize({ maxWidth: 1280 })
  }

  // 统一页面转场：淡入淡出替代系统默认滑动，消除大屏切换跳切感
  pageTransition() {
    PageTransitionEnter({ type: RouteType.None, duration: 150, curve: Curve.EaseOut })
      .opacity(0)
    PageTransitionExit({ type: RouteType.None, duration: 120, curve: Curve.EaseIn })
      .opacity(0)
  }

  build() {
    Stack() {
      PageNav({
        title: this.aggregateMode ? this.getSearchKeyword() : this.metaTitle(),
        showBack: this.aggregateMode || this.hasError,
        hideTitleBar: !this.aggregateMode && !this.hasError,
        topInset: (this.aggregateMode || this.hasError) ? Math.max(this.topInset, 38) : 0,
        isDark: this.isDark,
        onBack: () => { this.goBack(); }
      }) {
        Stack() {
          if (this.aggregateMode) {
            this.AggregateSearchView()
          } else if (this.loading) {
            LoadingIndicator()
              .layoutWeight(1)
          } else if (this.hasError) {
            Column() {
              EmptyState({
                text: this.errorMsg,
                hint: this.getSearchKeyword().trim().length > 0
                  ? '当前源无法加载详情，可重试或跨源搜索其他源'
                  : '当前源无法加载详情，请稍后重试',
                onRetry: (): void => { this.loadDetail(); },
                secondaryText: this.getSearchKeyword().trim().length > 0 ? '跨源搜索' : '',
                onSecondary: (): void => { this.startAggregateSearch(); }
              })
                .layoutWeight(1)
            }
            .width('100%')
            .height('100%')
            .padding({ top: Math.max(this.topInset, 38) + 56 })
          } else if (this.vodInfo) {
            Scroll() {
              this.FullDetailContent()
            }
            .scrollable(ScrollDirection.Vertical)
            .edgeEffect(EdgeEffect.Spring)
            .scrollBar(BarState.Off)
            .align(Alignment.TopStart)
            .width('100%')
            .height('100%')
          }
          if (this.showDownloadChoice) {
            BottomSheet({
              show: true,
              title: '下载视频',
              sheetHeight: 360,
              onClose: () => { if (!this.downloading) { this.cancelDownloadChoice(); } }
            }) {
              Column({ space: 14 }) {
                Text('当前线路共 ' + String(this.pendingDownloadSeries.length) + ' 集，选择下载范围')
                  .fontSize(14)
                  .fontColor(Palette.textSecondary(this.isDark))
                  .textAlign(TextAlign.Center)
                  .width('100%')
                Button('当前集')
                  .width('100%')
                  .height(44)
                  .fontSize(16)
                  .fontColor($r('app.color.font_on_brand'))
                  .backgroundColor(Palette.accentFill())
                  .borderRadius(8)
                  .onClick(() => { this.chooseCurrentEpisode(); })
                Button('全部 ' + String(this.pendingDownloadSeries.length) + ' 集')
                  .width('100%')
                  .height(44)
                  .fontSize(16)
                  .fontColor(Palette.textPrimary(this.isDark))
                  .backgroundColor($r('app.color.comp_background_chip'))
                  .borderRadius(8)
                  .onClick(() => { this.chooseAllEpisodes(); })
                Button('取消')
                  .width('100%')
                  .height(44)
                  .fontSize(16)
                  .fontColor(Palette.textSecondary(this.isDark))
                  .backgroundColor(Color.Transparent)
                  .borderRadius(8)
                  .onClick(() => { this.cancelDownloadChoice(); })
              }
              .width('100%')
            }
          }
          if (this.downloading) {
            this.DownloadParsingOverlay()
          }
          if (this.magnetParsing) {
            this.MagnetParsingOverlay()
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor(Palette.bg(this.isDark))
      }
      if (this.showPersonSheet) {
        this.PersonDetailSheet()
      }
      if (this.showCompanySheet) {
        this.CompanyDetailSheet()
      }
    }
    .width('100%')
    .height('100%')
  }
}
