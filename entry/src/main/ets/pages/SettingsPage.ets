/**
 * 设置页 * 单列可滚动设置项列表，每行：左侧标签 + 右侧 ">" 箭头，点击弹出对话框或切换设置 */
import qjs from 'libqjs_napi.so';
import { launchMpvPlayer } from '../utils/MpvLaunchHelper';
import { MpvPlayerHolder } from '../utils/MpvPlayerHolder';
import { router, promptAction } from '@kit.ArkUI';
import { ObjectDataSource } from '../components/ListDataSource';
import { getApiConfig, isPyApi } from '../api/ApiConfig';
import { clearPlaybackTokenCache } from '../utils/PlaybackUrlResolver';
import { getLocalPackageManager } from '../utils/LocalPackageManager';
import { regenerateAllGuardRules } from '../api/GuardAutoRule';
import {
  loadUserRules, saveUserRules, clearUserRules, exportUserRules, getRuleSummary,
  readRuleTextFromUri, writeRuleTextToUri, GuardRuleStoreResult, GuardRuleSummary
} from '../api/GuardRuleStore';
import { picker } from '@kit.CoreFileKit';
import { SourceBean } from '../model/SourceBean';
import { HomeResult } from '../model/Movie';
import { ParseBean } from '../model/ParseBean';
import { formatError } from '../utils/HttpUtil';
import { findFastestGhProxies, GhProxyResult } from '../utils/GhProxySpeedTest';
import { saveSourceScanCosts, replaceSourceScanCosts } from '../utils/SourceScanCost';
import { probeMetaNetworks, MetaProbeResult, META_DOH } from '../utils/MetaNetworkProbe';
import { clearEngineCaches, collectEngineDiagnostics } from '../utils/EngineCacheUtil';
import { DataCache, CACHE_TIER_OFF, CACHE_TIER_LIGHT, CACHE_TIER_STANDARD, CACHE_TIER_WIDE, DataCacheStats } from '../utils/DataCache';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { DoubanRecommend, PREF_HOME_DOUBAN, PREF_HOME_TMDB } from '../utils/DoubanRecommend';
import { DanmakuService, DEFAULT_DANMAKU_API } from '../utils/DanmakuService';
import { BackupService, BackupStatus, BackupTarget } from '../utils/BackupService';
import { BackupRestorePanel } from '../components/BackupRestorePanel';
import { SourceViewModel, HomeRecommendMode } from '../viewmodel/SourceViewModel';
import { SortData, applyCustomOrder } from '../model/MovieSort';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VerticalBreakpoint, getTopSafeAreaVp, getTopSafeAreaSync, getBottomSafeAreaVp, getLeftSafeAreaVp, getRightSafeAreaVp, getTopCutoutVp, getBreakpoint, Breakpoint, BP_SM, isWide } from '../utils/ScreenAdapter';
import { ResponsiveWindowObserver } from '../utils/ResponsiveWindowObserver';
import { DS, Motion } from '../utils/DesignSystem';
import { ThemeManager, ThemeMode, Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor, ImmersiveMaterialConfig, MaterialGlobalConfig } from '../utils/MaterialSpec';
import { MaterialPrefs } from '../utils/MaterialPrefs';
import { OrientationManager, OrientMode } from '../utils/OrientationManager';
import { display } from '@kit.ArkUI';
import { common, bundleManager, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { ParseRecord, getSourceRecords, summarize, kindLabel, clearRecords, recordFail, decideHiddenKeys, restoreRecords } from '../api/ParseDiagnostic';
import { deviceScanCapacity, engineWeightForApi, weightedSortKeys, WeightedSlotPool } from '../utils/SearchCapacity';
import { setDetectMode, resetHostBreakers, policySummary } from '../utils/SourceNetPolicy';
import {
  ConfigLine, LineScanRecord, loadConfigLines, saveConfigLines, defaultLineName, createConfigLine,
  detectConfigLineKind, normalizeConfigAddress, getActiveHikerKey, getActiveLineKind, lineKindLabel, setActiveLine,
  LINE_KIND_AUTO, LINE_KIND_CATVOD, LINE_KIND_HIKER, LINE_KIND_TVBOX,
  loadLineScanRecords, getLineScanRecord, putLineScanRecord, deleteLineScanRecord,
  loadSiteCooldowns, saveSiteCooldowns, formatScanTime, formatScanAge
} from '../utils/ConfigLineStore';
import { SourceStage } from '../api/SourceStage';
import { LanConfigServer, getLanIp } from '../utils/LanConfigServer';
import { appendCrashLog } from '../utils/CrashLog';
import { FIRST_LICENSE_NOTICE, releaseNotesFor, allReleaseNotes } from '../utils/ReleaseNotes';
import { showTextDialog } from '../utils/LaunchNotice';
import { QuietStartUpdate } from '../utils/QuietStartUpdate';
import { getRecordedJvmMode, setRecordedJvmMode, markJvmRestartExpected, isJvmStarted } from '../api/JvmBoot';
import { getNodeRunMode, saveNodeRunMode, getCatVodNodeRuntime } from '../api/CatVodNodeRuntime';
import { isPythonNativeStarted, pythonModeLabel } from '../api/PythonRuntime';
import { APP_ICONS, applyAppIcon, getIconById, isAlternateIconSupported, DEFAULT_ICON_ID, IconItem } from '../utils/AppIconManager';
import { resetAppDataSelective } from '../utils/AppReset';
import {
  HikerImportResult, HikerIndexEntry, HikerBatchImportResult, deleteHikerRule,
  importHikerCloudCode, importHikerRuleText, loadHikerIndex, detectHikerImportProtocol,
  extractHikerImportEntries, batchImportHikerCloudCodes, loadSupportedHikerEntries,
  isHikerRuleKeySupported
} from '../utils/HikerRuleStore';
import { PageNav } from '../components/PageNav';
import { MagnetEntryCard } from '../components/MagnetEntryCard';
import { MagnetTrackerService } from '../service/MagnetTrackerService';
import { FloatingTabBar } from '../components/FloatingTabBar';
import { BottomSheet } from '../components/BottomSheet';
import {
  KEY_DOUBANINFO, KEY_TMDB, KEY_OMDB, KEY_BANGUMI,
  KEY_META_FETCH, KEY_SRC_DOUBANINFO, KEY_SRC_TMDB,
  KEY_SRC_OMDB, KEY_SRC_BANGUMI, clearRichMetaCache, checkMetaKey
} from '../utils/RichMediaMeta';
interface LineSwitchTabItem {
  key: string;
  label: string;
  count: number;
}

interface LineSwitchGroup {
  key: string;
  title: string;
  lines: ConfigLine[];
  /** 列表版本签名：线路增删改名后变化，驱动外层 ForEach 重建分组内容 */
  sig: string;
}

interface SiteBreakerState {
  timeouts: number;
  openUntil: number;
}

interface SourceStatusItem {
  key: string;
  name: string;
  api: string;
  status: string;
  kind: string;
  message: string;
  costMs: number;
  /** 检测中的实时阶段（下载 jar…/dex2jar 转换…/加载+测试…），空=已结束 */
  stage: string;
}

interface ToastOptions {
  message: string;
  duration?: number;
  bottom?: string;
}


interface NavRowParam {
  label: string;
  subtitle: string;
  value: string;
  isPill: boolean;
  action: () => void;
}

interface ToggleRowParam {
  label: string;
  subtitle: string;
  isOn: boolean;
  onChange: (v: boolean) => void;
}

interface SelectRowParam {
  label: string;
  subtitle: string;
  value: string;
  options: string[];
  onSelect: (index: number) => void;
}

const PROJECT_URL: string = 'https://github.com/Wyf841015/tvbox-harmony';
/** 上游原项目（本项目 fork 自它） */
const UPSTREAM_URL: string = 'https://github.com/yuppiesnotzhuhao/TvBoxHarmony';
const ISSUES_URL: string = PROJECT_URL + '/issues';
const QQ_GROUP: string = '745565752';
const MAIL: string = 'wyf1015@qq.com';

const DOMAIN: number = 0x0007;
const TAG: string = 'SettingsPage';

/** 设置页标签顺序：通用 / 播放 / 播放源 / 拓展 / 网络 / 备份 / 赞助 / 调试 / 关于 */
const SETTINGS_TABS: string[] = ['通用', '播放', '播放源', '拓展', '磁力引擎', '网络', '备份', '赞助', '调试', '关于'];
const SETTINGS_TAB_MAX: number = SETTINGS_TABS.length - 1;
/** 标签宽度：左对齐排列，仅在窄屏标签超出可视区时按需滚动 */

@Extend(Button)
function btnPrimarySettings(bp: Breakpoint) {
  .fontSize(DS.smallFont(bp))
  .fontWeight(FontWeight.Medium)
  .fontColor($r('app.color.font_on_brand'))
  .backgroundColor(Palette.accentFill())
  .borderRadius(10)
  .height(40)
}

@Extend(Button)
function btnSecondarySettings(bp: Breakpoint, isDark: boolean) {
  .fontSize(DS.smallFont(bp))
  .fontColor(Palette.textPrimary(isDark))
  .backgroundColor($r('app.color.comp_background_chip'))
  .borderRadius(10)
  .height(40)
}

@Extend(Button)
function btnDangerSettings(bp: Breakpoint) {
  .fontSize(DS.smallFont(bp))
  .fontWeight(FontWeight.Medium)
  .fontColor($r('app.color.warning'))
  .backgroundColor($r('app.color.warning_container'))
  .borderRadius(10)
  .height(40)
}

@Entry
@Component
struct SettingsPage {
  @State settingsTab: number = 0;
  private settingsTabScroller: Scroller = new Scroller();
  @State scrollY: number = 0;
  @State private navTouching: boolean = false;
  @State swipeDx: number = 0;  // 0通用 1播放 2播放源 3拓展 4网络 5备份 6赞助 7调试 8关于
  @State quietStartAppId: string = '774';
  private updates: QuietStartUpdate = new QuietStartUpdate();
  @State sponsorTab: number = 0;   // 0支付宝 1微信
  @State sponsorPreview: boolean = false;  // 赞助二维码全屏预览：点击放大，再点击收回
  @State showClearDataDialog: boolean = false;
  @State clearingData: boolean = false;
  // 清除数据对话框：用户勾选要清除的类别
  @State clearSubscription: boolean = true;
  @State clearJvmMode: boolean = true;
  @State clearPrefs: boolean = true;
  @State clearHistory: boolean = true;
  @State clearCollect: boolean = true;
  @State clearFiles: boolean = true;
  @State clearCache: boolean = true;
  @State clearMagnet: boolean = true;
  @State showDiagDialog: boolean = false;
  @State diagSourceKey: string = '';
  @State diagRecords: ParseRecord[] = [];
  @State diagSummary: string = '未检测';
  @State guardRegenBusy: boolean = false;
  @State guardRuleInfo: string = '';
  @State guardRuleBusy: boolean = false;
  @StorageProp('guardRulePreparing') @Watch('onGuardPreparing') guardRulePreparing: boolean = false;
  @State guardPrepareMsg: string = '';
  @State guardRegenMsg: string = '';
  @State diagBusy: boolean = false;
  @State cspEntry: string = '';
  @State isCspSource: boolean = false;
  @State showStatusDialog: boolean = false;
  @State statusItems: SourceStatusItem[] = [];
  private statusDS: ObjectDataSource = new ObjectDataSource();
  @State statusBusy: boolean = false;
  @State statusOnlyFail: boolean = false;
  @State statusOnlySuccess: boolean = false;
  /** 检测状态列表节流刷新定时器：LazyForEach 增量 update 在真机不刷新行，改为节流 setData */
  private statusRefreshTimer: number = -1;
  @State statusDone: number = 0;
  @State statusOk: number = 0;
  @State statusFail: number = 0;
  /** 当前检测阶段文案（准备规则 / 检测源 / 完成），面板顶部显示 */
  @State statusStage: string = '';
  /** 本轮检测总数（statusItems 在 onlyFail 时会被裁剪，不能当分母） */
  @State statusTotal: number = 0;
  /** 换配置/重新扫描时递增，旧扫描 worker 每源校验后自行退出，避免写回覆盖新配置 */
  private scanGeneration: number = 0;
  /** 加载配置后延迟检测的定时器，换配置时清掉避免排多个扫描 */
  private scanTimerId: number = -1;
  @State guardPrepareText: string = '';
  @State guardPreparing: boolean = false;
  @State configUrl: string = '';
  @State failedConfigUrls: string[] = [];
  @State topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @State topCutout: number = 0;
  @State bottomSafe: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State leftSafe: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightSafe: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  @State bp: Breakpoint = BP_SM;
  @State isLand: boolean = false;
  private responsiveObserver = new ResponsiveWindowObserver((bp: Breakpoint, isLand: boolean, _vbp: VerticalBreakpoint): void => {
    this.bp = bp;
    this.isLand = isLand;
});

    private foldListener: (s: display.FoldStatus) => void = (_s: display.FoldStatus): void => { this.displayListener(0); };
  private displayListener: (id: number) => void = (_id: number): void => {
    // 旋转/挖孔位置变化时，重新读取左右安全区，避免横屏返回键被摄像头遮挡
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    getLeftSafeAreaVp(ctx).then((v: number): void => { this.leftSafe = v + DS.cornerInset(this.bp); });
    getRightSafeAreaVp(ctx).then((v: number): void => { this.rightSafe = v + DS.cornerInset(this.bp); });
    getTopCutoutVp(ctx).then((v: number): void => { this.topCutout = v; });
  };
  @State currentSourceKey: string = '';
  @StorageProp('isDarkMode') isDark: boolean = true;
  @StorageProp('materialRevision') materialRevision: number = 0;
  @StorageProp('emptyProbing') emptyProbing: boolean = false;
  @StorageProp('emptyProbeDone') emptyProbeDone: number = 0;
  @StorageProp('emptyProbeTotal') emptyProbeTotal: number = 0;
  @StorageProp('emptyProbeFound') emptyProbeFound: number = 0;
  @StorageProp('emptyProbeShowResult') emptyProbeShowResult: boolean = false;
  @State themeMode: ThemeMode = 'system';
  @State orientMode: OrientMode = 'system';
  @State materialEnabled: boolean = true;
  @State materialShift: number = 0;
  @State materialDarkGlass: boolean = true;
  @State materialLowPower: boolean = false;
  @State materialDiag: string = '';
  @State mpvFallback: boolean = false;
  @State mpvHwdec: boolean = true;
  @State panLocalProxy: boolean = false;
  @State panBoostEnabled: boolean = true;
  @State playerEngine: string = 'mpv 内核';
  @State defaultSpeed: number = 1.0;
  @State floatPlayEnabled: boolean = false;
  // GitHub 镜像加速：代理开关打开时优先经镜像下载，失败回落直连（仅 GitHub 域名生效）
  @State mirrorEnabled: boolean = true;
  @State mirrorSites: string = 'https://gh-proxy.com/\nhttps://gitproxy.click/';
  @State mirrorSitesInput: string = 'https://gh-proxy.com/\nhttps://gitproxy.click/';
  @State showMirrorDialog: boolean = false;
  @State ghProxyTesting: boolean = false;
  @State ghProxyTestProgress: string = '';
  // 海阔规则已正式支持：统一从「配置地址」导入与批量导入
  @State hikerRuleCount: number = 0;
  /** 配置地址弹窗中用户显式选择的源类型（自动识别 / TVBox / 猫源 / 海阔） */
  @State inputConfigKind: string = LINE_KIND_AUTO;
  /** 当前激活线路类型与海阔规则 key（供线路切换列表高亮） */
  @State activeLineKind: string = LINE_KIND_TVBOX;
  @State activeHikerKey: string = '';
  @State cacheTier: string = CACHE_TIER_STANDARD;
  @State cacheUsageLabel: string = '0 项 / 0 KB';
  @State audioEffectEnabled: boolean = true;
  @State danmakuEnabled: boolean = false;
  @State danmakuAuto: boolean = false;
  @State danmakuApiUrl: string = DEFAULT_DANMAKU_API;
  @State danmakuLocalPath: string = '';
  @State danmakuFontSize: number = 25;
  @State danmakuFontSizeInput: string = '25';
  @State danmakuRandomColor: boolean = false;
  @State danmakuOpacity: number = 1;
  @State danmakuSpeed: number = 1;
  @State danmakuArea: number = 0.75;
  @State doubaninfoKey: string = '';
  @State tmdbKey: string = '';
  @State homeDoubanRecommend: boolean = true;
  @State homeTmdbRecommend: boolean = false;
  @State omdbKey: string = '';
  @State bangumiToken: string = '';
  @State metaFetchEnabled: boolean = false;
  @State srcDoubaninfoEnabled: boolean = false;
  @State srcTmdbEnabled: boolean = false;
  @State srcOmdbEnabled: boolean = false;
  @State srcBangumiEnabled: boolean = false;
  @State showMetaKeyDialog: boolean = false;
  @State metaKeyTarget: string = 'douban';
  @State inputMetaKey: string = '';
  @State metaKeyChecking: boolean = false;
  @State metaKeyCheckMsg: string = '';
  @State metaProbeRunning: boolean = false;
  @State metaProbeText: string = '';
  @State metaProbeDone: number = 0;
  @State metaProbeTotal: number = 0;
  @State metaProbeLines: string[] = [];
  @State backupScheduleEnabled: boolean = false;
  @State backupIntervalHours: number = 24;
  @State backupExitEnabled: boolean = false;
  @State backupTarget: string = 'local';
  @State filterNonVideo: boolean = false;
  @State filterNonVideoCategories: boolean = true;
  @State sourceFilterKeywords: string = '';
  @State showSourceFilterDialog: boolean = false;
  @State inputSourceFilterKeywords: string = '';
  @State inputFilterNonVideo: boolean = false;
  @State inputFilterNonVideoCategories: boolean = true;
  @State hideEmptySources: boolean = false;
  @State showEmptySourceDialog: boolean = false;
  @State emptyKeysCount: number = 0;
  @State probing: boolean = false;
  @State probeDone: number = 0;
  @State probeTotal: number = 0;
  @State probeFoundEmpty: number = 0;
  @State sourceList: SourceBean[] = [];
  @State parseList: ParseBean[] = [];
  @State liveUrl: string = '';
  @State showNetSpeed: boolean = true;
  /** 已记录的 JVM 运行模式：'jit' / 'interp' / ''（未选择）；切换后需重新进入应用生效 */
  @State jvmMode: string = '';
  /** 已记录的 Node.js 运行模式：'jit' / 'nojit'；切换后下次启动猫源生效 */
  @State nodeMode: string = 'jit';
  /** 当前应用图标 id，与 AppStorage 双向同步；切换后首页图标即时刷新 */
  @StorageLink('appIconId') appIconId: string = DEFAULT_ICON_ID;
  @State showIconPicker: boolean = false;
  @State loading: boolean = false;
  /** 加载配置的实时进度文案（对话框内显示，避免只转圈让用户以为卡死） */
  @State loadHint: string = '';
  @State showRuntimeDialog: boolean = false;
  @State waitingText: string = '正在载入配置源并检测环境，请稍候…';
  /** 加载配置已等待秒数（对话框内实时刷新，避免看起来卡死） */
  @State loadElapsedSec: number = 0;
  private loadTickTimer: number = -1;
  private loadStartTs: number = 0;
  /** 配置地址输入的即时校验提示 */
  @State inputUrlHint: string = '';
  @State localImportHint: string = '';
  /** 本轮加载最近一次失败原因（用于失败时给出可操作提示） */
  private lastLoadErr: string = '';
  /** 慢站熔断：连续超时 2 次冷却 3 分钟，避免死站反复占满扫描 worker */
  private siteBreakerState: Map<string, SiteBreakerState> = new Map();

  // 弹窗显隐控制
  @State showConfigUrlDialog: boolean = false;
  @State lanIp: string = '';
  @State showLanQr: boolean = false;
  private lanServer: LanConfigServer | null = null;
  @State showHistoryDialog: boolean = false;
  @State showWarehouseDialog: boolean = false;
  @State warehouseLines: Object[] = [];
  @State showSourceDialog: boolean = false;
  @State showLiveDialog: boolean = false;
  @State showParseDialog: boolean = false;

  // 弹窗内输入临时值
  @State inputConfigUrl: string = '';
  @State hikerBatchImporting: boolean = false;
  @State hikerBatchProgress: string = '';
  @State inputLiveUrl: string = '';
  @State liveHistoryList: string[] = [];
  @State historyList: string[] = [];
  @State configLines: ConfigLine[] = [];
  /** 线路切换弹窗分区列表：由 configLines 同步，避免在 UI 更新函数中调用 class getter */
  @State hikerLines: ConfigLine[] = [];
  @State configLinesOnly: ConfigLine[] = [];
  /** 线路切换弹窗：当前类型 TAB（all / tvbox / catvod / hiker） */
  @State lineSwitchTab: string = LINE_KIND_TVBOX;
  /** 线路切换弹窗：按线路名称或地址过滤的关键字 */
  @State lineSwitchKeyword: string = '';
  /** 线路切换弹窗：TAB 与搜索过滤后的分组列表 */
  @State lineSwitchGroups: LineSwitchGroup[] = [];
  /** 线路切换列表版本号：删除/改名后递增，驱动 ForEach 键变化以刷新列表与 TAB 计数 */
  private lineSwitchRev: number = 0;
  /** 线路切换弹窗：各类型线路数量（TAB 角标） */
  @State lineSwitchTabs: LineSwitchTabItem[] = [];
  @State lineRecordMap: Record<string, LineScanRecord> = {};
  @State lineNameMap: Record<string, string> = {};
  @State showEditLineDialog: boolean = false;
  @State editingLineIndex: number = -1;
  @State editLineName: string = '';
  @State showNameLinesDialog: boolean = false;
  @State namingLines: ConfigLine[] = [];
  @State namingExisting: Record<string, boolean> = {};
  @State namingTitle: string = '线路命名';
  @State historyScanTimeText: string = '';
  /** 切换线路时决定加载配置后是否自动全源检测；其余入口保持 true */
  private pendingAutoScan: boolean = true;
  /** 当前正在切换的目标线路地址（用于加载后回放历史检测记录） */
  private pendingLineUrl: string = '';
  /** 用户通过「配置地址」发起加载时，先弹命名对话框确认各线路名称 */
  private pendingNaming: boolean = false;
  /** 命名确认后恢复加载时跳过重复弹窗 */
  private namingDone: boolean = false;
  /** 命名确认后后续动作：load / warehouse */
  private pendingNamingMode: string = '';
  /** 命名确认后要恢复加载的配置地址（多行以 \n 分隔） */
  private pendingNamingUrls: string[] = [];
  @State historyEditList: string[] = [];
  @State editingHistoryIndex: number = -1;
  @State editingLiveIndex: number = -1;
  @State dragHistoryIndex: number = -1;
  @State dragHistoryHover: number = -1;
  @State dragHistoryOffset: number = 0;
  @State dragSortIndex: number = -1;
  @State dragSortHover: number = -1;
  @State dragSortOffset: number = 0;
  @State historyAutoSwitch: boolean = false;
  @State keyboardHeight: number = 0;

  @State showSortDialog: boolean = false;
  @State sortCategories: SortData[] = [];
  @State sortLoading: boolean = false;

  // 弹窗组件引用


  @State appVersion: string = '1.0.1';
  @State releaseNote: string = '';
  @State aboutDiag: string = '';
  /** avoidAreaChange 回调引用：匿名回调无法 off，会导致监听随进出页面累积并钉住整个页面实例 */
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;
  /** 注册监听时用的窗口实例，供 aboutToDisappear 里 off 用 */
  private avoidWin: window.Window | null = null;
  /** keyboardHeightChange 回调引用，同上：匿名回调无法 off */
  private kbCb: ((h: number) => void) | null = null;
  private kbWin: window.Window | null = null;
  /** 从首页左上角 APP 图标进入：数据加载完成后自动弹出「线路切换」菜单 */
  private pendingOpenLineSwitch: boolean = false;



  aboutToAppear(): void {
    // 真机自动化入口：--ps poc ghproxy 启动后自动跑一次最佳节点测速
    if (AppStorage.get<boolean>('poc_auto_ghproxy') === true) {
      AppStorage.setOrCreate('poc_auto_ghproxy', false);
      setTimeout((): void => { this.autoDetectBestProxies().catch((): void => {}); }, 600);
    }
    // 真机自动化入口：--ps poc scan 启动后自动跑一次全源检测（验证耗时落盘）
    if (AppStorage.get<boolean>('poc_auto_scan') === true) {
      AppStorage.setOrCreate('poc_auto_scan', false);
      setTimeout((): void => { this.scanAllSources().catch((): void => {}); }, 600);
    }
    try { this.responsiveObserver.attach(this.getUIContext().getHostContext() as common.UIAbilityContext); } catch (_eResp) {}
    // 每天自动更新一次磁力 Tracker（已更新则直接跳过，不阻塞设置页）
    try {
      const trackerCtx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      MagnetTrackerService.getInstance().maybeAutoUpdate(trackerCtx).catch((): void => {});
    } catch (_eTrackerAuto) {}
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.appVersion = info.versionName;
      this.releaseNote = releaseNotesFor(info.versionName);
    } catch (_e) {
      this.releaseNote = releaseNotesFor(this.appVersion);
    }
    try {
      const params: Record<string, Object> = router.getParams() as Record<string, Object>;
      if (params !== null && params !== undefined) {
        const tab = params['tab'] as number;
        if (tab >= 0 && tab <= SETTINGS_TAB_MAX) this.settingsTab = tab;
        if (params['openLineSwitch'] === true) this.pendingOpenLineSwitch = true;
      }
    } catch (_e) {}
    setTimeout((): void => { this.ensureSettingsTabVisible(this.settingsTab); }, 120);
    this.quietStartAppId = PreferencesUtil.getSync('quietstart_app_id', '774');
    if (this.quietStartAppId.length === 0 || this.quietStartAppId === '0') this.quietStartAppId = '774';
    this.themeMode = ThemeManager.getSavedMode();
    this.orientMode = OrientationManager.getSavedMode();
    PreferencesUtil.getBool('player_mpv_fallback', false).then((v: boolean): void => { this.mpvFallback = v; }).catch((): void => {});
    this.mpvHwdec = MpvPlayerHolder.hwdecEnabled();
    PreferencesUtil.getBool('pan_local_proxy', false).then((v: boolean): void => { this.panLocalProxy = v; }).catch((): void => {});
    PreferencesUtil.getBool('pan_boost_enabled', true).then((v: boolean): void => { this.panBoostEnabled = v; }).catch((): void => {});
    this.cacheTier = DataCache.getTier();
    DataCache.loadTier();
    this.refreshCacheUsage();
    PreferencesUtil.getBool('mirror_enabled', true).then((v: boolean): void => { this.mirrorEnabled = v; }).catch((): void => {});
    PreferencesUtil.get('mirror_sites', 'https://gh-proxy.com/\nhttps://gitproxy.click/').then((v: string): void => {
      const val: string = v.trim().length > 0 ? v : 'https://gh-proxy.com/\nhttps://gitproxy.click/';
      this.mirrorSites = val;
      this.mirrorSitesInput = val;
      if (v.trim().length === 0) {
        PreferencesUtil.put('mirror_sites', val).catch((): void => {});
      }
    }).catch((): void => {});
    PreferencesUtil.get('player_engine', 'mpv 内核').then((v: string): void => { this.playerEngine = v; }).catch((): void => {});
    PreferencesUtil.get('default_play_speed', '1').then((v: string): void => { this.defaultSpeed = Number(v) || 1; }).catch((): void => {});
    PreferencesUtil.getBool('float_play_enabled', true).then((v: boolean): void => { this.floatPlayEnabled = v; }).catch((): void => {});
    PreferencesUtil.getBool('audio_effect_enabled', true).then((v: boolean): void => { this.audioEffectEnabled = v; }).catch((): void => {});
    PreferencesUtil.getBool('danmaku_enabled', false).then((v: boolean): void => { this.danmakuEnabled = v; }).catch((): void => {});
    PreferencesUtil.getBool('danmaku_auto', false).then((v: boolean): void => { this.danmakuAuto = v; }).catch((): void => {});
    PreferencesUtil.get('danmaku_api_url', DEFAULT_DANMAKU_API).then((v: string): void => {
      this.danmakuApiUrl = v.trim().length > 0 ? v : DEFAULT_DANMAKU_API;
      if (v.trim().length === 0) { PreferencesUtil.put('danmaku_api_url', DEFAULT_DANMAKU_API).catch((): void => {}); }
    }).catch((): void => {});
    PreferencesUtil.get('danmaku_local_path', '').then((v: string): void => { this.danmakuLocalPath = v; }).catch((): void => {});
    PreferencesUtil.get('danmaku_font_size', '25').then((v: string): void => {
      const n: number = Number(v);
      this.danmakuFontSize = n >= 12 && n <= 72 ? n : 25;
      this.danmakuFontSizeInput = String(this.danmakuFontSize);
    }).catch((): void => {});
    PreferencesUtil.getBool('danmaku_random_color', false).then((v: boolean): void => { this.danmakuRandomColor = v; }).catch((): void => {});
    PreferencesUtil.get('danmaku_opacity', '1').then((v: string): void => { this.danmakuOpacity = Number(v) || 1; }).catch((): void => {});
    PreferencesUtil.get('danmaku_speed', '1').then((v: string): void => { this.danmakuSpeed = Number(v) || 1; }).catch((): void => {});
    PreferencesUtil.get('danmaku_area', '0.75').then((v: string): void => { this.danmakuArea = Number(v) || 0.75; }).catch((): void => {});
    PreferencesUtil.get(KEY_DOUBANINFO, '').then((v: string): void => { this.doubaninfoKey = v; }).catch((): void => {});
    PreferencesUtil.get(KEY_TMDB, '').then((v: string): void => { this.tmdbKey = v; }).catch((): void => {});
    this.homeDoubanRecommend = PreferencesUtil.getBoolSync(PREF_HOME_DOUBAN, true);
    this.homeTmdbRecommend = PreferencesUtil.getBoolSync(PREF_HOME_TMDB, false);
    PreferencesUtil.get(KEY_OMDB, '').then((v: string): void => { this.omdbKey = v; }).catch((): void => {});
    PreferencesUtil.get(KEY_BANGUMI, '').then((v: string): void => { this.bangumiToken = v; }).catch((): void => {});
    PreferencesUtil.getBool(KEY_META_FETCH, false).then((v: boolean): void => { this.metaFetchEnabled = v; }).catch((): void => {});
    PreferencesUtil.getBool(KEY_SRC_DOUBANINFO, false).then((v: boolean): void => { this.srcDoubaninfoEnabled = v; }).catch((): void => {});
    PreferencesUtil.getBool(KEY_SRC_TMDB, false).then((v: boolean): void => { this.srcTmdbEnabled = v; }).catch((): void => {});
    PreferencesUtil.getBool(KEY_SRC_OMDB, false).then((v: boolean): void => { this.srcOmdbEnabled = v; }).catch((): void => {});
    PreferencesUtil.getBool(KEY_SRC_BANGUMI, false).then((v: boolean): void => { this.srcBangumiEnabled = v; }).catch((): void => {});
    BackupService.getBackupStatus().then((s: BackupStatus): void => {
      this.backupScheduleEnabled = s.scheduleEnabled;
      this.backupIntervalHours = s.intervalHours;
      this.backupExitEnabled = s.exitEnabled;
      this.backupTarget = s.target;
    }).catch((): void => {});
    const mc: MaterialGlobalConfig = MaterialPrefs.current();
    this.materialEnabled = mc.enabled;
    this.materialShift = mc.intensityShift;
    this.materialDarkGlass = mc.darkGlassEnabled;
    this.materialLowPower = mc.allowOnLowPower;
    this.materialDiag = ImmersiveMaterialConfig.diagnoseSummary();
    try { display.on('change', this.displayListener); display.on('foldStatusChange', this.foldListener); } catch (e) {}
    this.loadData();
    this.refreshGuardRuleInfo();
    this.initSafeArea();
    // 检测中的每源阶段实时刷新（下载 jar → 解密 → dex2jar → 加载+测试）
    SourceStage.setListener((key: string, stage: string): void => {
      this.onSourceStageUpdate(key, stage);
    });
  }

  aboutToDisappear(): void {
    this.responsiveObserver.detach();
    // 退页立即取消全源扫描：递增代际让 worker 退出，并清掉待触发的延时扫描，
    // 避免后台继续 12 路请求 + 对已销毁页面写 @State。
    this.scanGeneration++;
    if (this.scanTimerId >= 0) { clearTimeout(this.scanTimerId); this.scanTimerId = -1; }
    if (this.statusRefreshTimer >= 0) { clearTimeout(this.statusRefreshTimer); this.statusRefreshTimer = -1; }
    this.stopLoadTicker();
    SourceStage.setListener(null);
    this.stopLanConfig();
    if (this.kbWin && this.kbCb) {
      try { this.kbWin.off('keyboardHeightChange', this.kbCb); } catch (_eOffKb) {}
      this.kbCb = null;
      this.kbWin = null;
    }

    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_eOff) {}
      this.avoidCb = null;
      this.avoidWin = null;
    }

    try { display.off('change', this.displayListener); display.off('foldStatusChange', this.foldListener); } catch (e) {}
  }

  private async initSafeArea(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.topSafe = await getTopSafeAreaVp(ctx);
    this.topCutout = await getTopCutoutVp(ctx);
    this.bottomSafe = await getBottomSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    this.leftSafe = await getLeftSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    this.rightSafe = await getRightSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      this.avoidWin = win;
      this.avoidCb = (data): void => {
        if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          const h: number = data.area.bottomRect.height;
          if (h > 0) { this.bottomSafe = px2vp(h) + DS.cornerInset(this.bp); }
        } else if (data.type === window.AvoidAreaType.TYPE_SYSTEM) {
          const th: number = getTopSafeAreaSync(win);
          if (th > 0) { this.topSafe = th; }
        } else if (data.type === window.AvoidAreaType.TYPE_CUTOUT) {
          const ch: number = data.area.topRect.height;
          this.topCutout = ch > 0 ? px2vp(ch) : 0;
          this.topSafe = getTopSafeAreaSync(win);
          // 横屏时挖孔从 topRect 转到 left/right Rect，需要同步更新左右安全区
          const lw: number = data.area.leftRect.width;
          const rw: number = data.area.rightRect.width;
          this.leftSafe = (lw > 0 ? px2vp(lw) : 0) + DS.cornerInset(this.bp);
          this.rightSafe = (rw > 0 ? px2vp(rw) : 0) + DS.cornerInset(this.bp);
        } else if (data.type === window.AvoidAreaType.TYPE_KEYBOARD) {
          const kh: number = data.area.bottomRect.height;
          this.keyboardHeight = kh > 0 ? px2vp(kh) : 0;
        }
      };
      win.on('avoidAreaChange', this.avoidCb);
      try {
        this.kbWin = win;
      this.kbCb = (h: number): void => {
          this.keyboardHeight = h > 0 ? px2vp(h) : 0;
        };
      win.on('keyboardHeightChange', this.kbCb);
      } catch (_e) {}
    } catch (e) {
    }
  }

  async loadData(): Promise<void> {
    try {
      const config = getApiConfig();
      this.configUrl = await config.getSavedConfigUrl();
      this.inputConfigUrl = this.configUrl;
      const failedRaw: string = await PreferencesUtil.get('failed_config_urls', '');
      if (failedRaw.length > 0) {
        try { this.failedConfigUrls = JSON.parse(failedRaw) as string[]; } catch (_e) { this.failedConfigUrls = []; }
      } else { this.failedConfigUrls = []; }
      this.liveUrl = await PreferencesUtil.get('live_url', '');
    this.showNetSpeed = PreferencesUtil.getBoolSync('show_net_speed', true);
      try { this.jvmMode = await getRecordedJvmMode(); } catch (_eJvm) { this.jvmMode = ''; }
      try { this.nodeMode = await getNodeRunMode(); } catch (_eNode) { this.nodeMode = 'jit'; }
      this.inputLiveUrl = this.liveUrl;
      this.sourceList = config.getSources();
      this.currentSourceKey = config.getHomeSourceKey();
        this.filterNonVideo = config.isFilterNonVideo();
        this.filterNonVideoCategories = config.isFilterNonVideoCategories();
      this.sourceFilterKeywords = config.getSourceFilterKeywordsRaw();
      this.hideEmptySources = config.isHideEmptySources();
      this.emptyKeysCount = config.getEmptySourceKeys().length;
      this.parseList = config.getParseBeanList();
      this.refreshAboutDiag();
      // 默认选中自动解析
      for (let i = 0; i < this.parseList.length; i++) {
        if (this.parseList[i].type === -1) {
          this.parseList[i].isDefault = true;
        }
      }
      await this.loadHistory();
      await this.loadLiveHistory();
      this.activeLineKind = getActiveLineKind();
      this.activeHikerKey = getActiveHikerKey();
      // 海阔独立线路重启后仍生效：配置地址显示当前激活的规则 key，而非底层订阅 URL
      if (this.activeLineKind === LINE_KIND_HIKER && this.activeHikerKey.length > 0) {
        this.configUrl = this.activeHikerKey;
        this.inputConfigUrl = this.activeHikerKey;
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'loadData failed: %{public}s', formatError(e));
    }
    if (this.pendingOpenLineSwitch) {
      this.pendingOpenLineSwitch = false;
      setTimeout((): void => { this.openHistoryDialog(); }, 180);
    }
  }

  async loadHistory(): Promise<void> {
    // 结构化线路（名称/类型）为主数据源，首次读取自动迁移旧版 config_history；
    // 已导入的海阔规则合并为独立线路，与 TVBox/猫源地址在同一弹窗中分区展示
    const lines: ConfigLine[] = this.mergeHikerLines(loadConfigLines());
    this.setConfigLines(lines);
    this.lineRecordMap = loadLineScanRecords();
    this.historyList = lines.map((l: ConfigLine): string => l.url);
    const names: Record<string, string> = {};
    for (const l of lines) { names[l.url] = l.name; }
    this.lineNameMap = names;
    this.historyEditList = this.historyList.slice();
    this.historyAutoSwitch = await PreferencesUtil.getBool('history_auto_switch', false);
  }

  /** 将已导入的海阔规则映射为线路切换中的独立海阔线路（仅视频/音频类，非视频类线路不写入） */
  private mergeHikerLines(lines: ConfigLine[]): ConfigLine[] {
    const out: ConfigLine[] = lines.filter((l: ConfigLine): boolean => l.kind !== LINE_KIND_HIKER);
    const entries: HikerIndexEntry[] = loadSupportedHikerEntries();
    for (const e of entries) {
      if (!e.enabled) continue;
      const old: ConfigLine | undefined = lines.find(
        (l: ConfigLine): boolean => l.url === e.key && l.kind === LINE_KIND_HIKER);
      out.push(createConfigLine(e.key,
        old !== undefined && old.name.length > 0 ? old.name : e.name, LINE_KIND_HIKER));
    }
    this.hikerRuleCount = loadHikerIndex().length;
    return out;
  }

  /** 统一更新线路列表并同步分区，确保 UI 观测到的派生数组始终有效 */
  private setConfigLines(lines: ConfigLine[]): void {
    this.configLines = lines;
    this.hikerLines = lines.filter((l: ConfigLine): boolean => l.kind === LINE_KIND_HIKER);
    this.configLinesOnly = lines.filter((l: ConfigLine): boolean => l.kind !== LINE_KIND_HIKER);
    this.refreshLineSwitchList();
  }

  private lineKindGroupKey(kind: string): string {
    if (kind === LINE_KIND_CATVOD || kind === LINE_KIND_HIKER) return kind;
    return LINE_KIND_TVBOX;
  }

  /** 线路切换弹窗：按类型 TAB 与关键字刷新分组列表，「全部」下当前激活类型排最前 */
  private refreshLineSwitchList(): void {
    const counts: Record<string, number> = {};
    counts[LINE_KIND_TVBOX] = 0;
    counts[LINE_KIND_CATVOD] = 0;
    counts[LINE_KIND_HIKER] = 0;
    for (const l of this.configLines) {
      const k: string = this.lineKindGroupKey(l.kind);
      counts[k] = (counts[k] ?? 0) + 1;
    }
    this.lineSwitchTabs = [
      { key: 'all', label: '全部', count: this.configLines.length },
      { key: LINE_KIND_TVBOX, label: 'TVBox', count: counts[LINE_KIND_TVBOX] },
      { key: LINE_KIND_CATVOD, label: '猫源', count: counts[LINE_KIND_CATVOD] },
      { key: LINE_KIND_HIKER, label: '海阔', count: counts[LINE_KIND_HIKER] }
    ];

    let keys: string[] = [LINE_KIND_TVBOX, LINE_KIND_CATVOD, LINE_KIND_HIKER];
    if (this.lineSwitchTab === 'all') {
      const activeKind: string = this.lineKindGroupKey(this.activeLineKind);
      keys = [activeKind].concat(keys.filter((k: string): boolean => k !== activeKind));
    } else if (keys.indexOf(this.lineSwitchTab) >= 0) {
      keys = [this.lineSwitchTab];
    }
    const titles: Record<string, string> = {};
    titles[LINE_KIND_TVBOX] = 'TVBox 配置线路';
    titles[LINE_KIND_CATVOD] = '猫源配置线路';
    titles[LINE_KIND_HIKER] = '海阔独立线路（仅显示该规则源，不与其他线路混合）';

    const kw: string = this.lineSwitchKeyword.trim().toLowerCase();
    const groups: LineSwitchGroup[] = [];
    for (const k of keys) {
      const lines: ConfigLine[] = [];
      for (const l of this.configLines) {
        if (this.lineKindGroupKey(l.kind) !== k) continue;
        if (kw.length > 0 && l.name.toLowerCase().indexOf(kw) < 0
          && l.url.toLowerCase().indexOf(kw) < 0
          && lineKindLabel(l.kind).toLowerCase().indexOf(kw) < 0) continue;
        lines.push(l);
      }
      if (lines.length > 0) groups.push({ key: k, title: titles[k], lines: lines, sig: '' });
    }
    this.lineSwitchRev++;
    const sig: string = String(this.lineSwitchRev);
    for (const g of groups) g.sig = sig;
    this.lineSwitchGroups = groups;
  }

  private isLineActive(item: ConfigLine): boolean {
    if (item.kind === LINE_KIND_HIKER) {
      return this.activeLineKind === LINE_KIND_HIKER && this.activeHikerKey === item.url;
    }
    return this.activeLineKind !== LINE_KIND_HIKER && item.url === this.configUrl;
  }

  private syncLinesFromUrls(urls: string[]): void {
    const out: ConfigLine[] = [];
    for (const u of urls) {
      if (out.some((l: ConfigLine): boolean => l.url === u)) continue;
      const existing: ConfigLine | undefined = this.configLines.find((l: ConfigLine): boolean => l.url === u);
      out.push(existing !== undefined ? existing : createConfigLine(u));
    }
    this.setConfigLines(this.mergeHikerLines(out));
    this.historyList = this.configLines.map((l: ConfigLine): string => l.url);
    const names: Record<string, string> = {};
    for (const l of this.configLines) { names[l.url] = l.name; }
    this.lineNameMap = names;
  }

  async toggleHistoryAutoSwitch(v: boolean): Promise<void> {
    this.historyAutoSwitch = v;
    await PreferencesUtil.putBool('history_auto_switch', v);
  }

  private refreshLineRecordMap(): void {
    this.lineRecordMap = loadLineScanRecords();
  }

  async persistHistoryList(list: string[]): Promise<void> {
    this.syncLinesFromUrls(list);
    this.historyEditList = list.slice();
    await saveConfigLines(this.configLines);
  }

  moveHistoryItem(index: number, delta: number): void {
    const target: number = index + delta;
    if (target < 0 || target >= this.historyEditList.length) return;
    const arr: string[] = this.historyEditList.slice();
    const tmp: string = arr[index];
    arr[index] = arr[target];
    arr[target] = tmp;
    this.historyEditList = arr;
  }

  private readonly HIST_ROW_H: number = 52;
  private readonly SORT_ROW_H: number = 44;

  startHistoryDrag(index: number): void {
    if (this.editingHistoryIndex === index) return;
    if (index < 0 || index >= this.historyEditList.length) return;
    this.dragHistoryIndex = index;
    this.dragHistoryHover = index;
    this.dragHistoryOffset = 0;
  }

  commitHistoryPan(offsetY: number): void {
    if (this.dragHistoryIndex < 0) return;
    this.dragHistoryOffset = offsetY;
    const len: number = this.historyEditList.length;
    let hover: number = this.dragHistoryIndex + Math.round(offsetY / this.HIST_ROW_H);
    if (hover < 0) hover = 0;
    if (hover > len - 1) hover = len - 1;
    if (hover !== this.dragHistoryHover) this.dragHistoryHover = hover;
  }

  endHistoryDrag(): void {
    const from: number = this.dragHistoryIndex;
    const to: number = this.dragHistoryHover;
    if (from >= 0 && to >= 0 && from !== to && from < this.historyEditList.length && to < this.historyEditList.length) {
      const arr: string[] = this.historyEditList.slice();
      const moved: string = arr[from];
      arr.splice(from, 1);
      arr.splice(to, 0, moved);
      this.historyEditList = arr;
    }
    this.dragHistoryIndex = -1;
    this.dragHistoryHover = -1;
    this.dragHistoryOffset = 0;
  }

  historyRowShift(index: number): number {
    const from: number = this.dragHistoryIndex;
    const hover: number = this.dragHistoryHover;
    if (from < 0 || hover < 0 || from === hover) return 0;
    if (index === from) return 0;
    if (from < hover) {
      if (index > from && index <= hover) return -this.HIST_ROW_H;
    } else {
      if (index >= hover && index < from) return this.HIST_ROW_H;
    }
    return 0;
  }

  startSortDrag(index: number): void {
    if (index < 0 || index >= this.sortCategories.length) return;
    this.dragSortIndex = index;
    this.dragSortHover = index;
    this.dragSortOffset = 0;
  }

  commitSortPan(offsetY: number): void {
    if (this.dragSortIndex < 0) return;
    this.dragSortOffset = offsetY;
    const len: number = this.sortCategories.length;
    let hover: number = this.dragSortIndex + Math.round(offsetY / this.SORT_ROW_H);
    if (hover < 0) hover = 0;
    if (hover > len - 1) hover = len - 1;
    if (hover !== this.dragSortHover) this.dragSortHover = hover;
  }

  endSortDrag(): void {
    const from: number = this.dragSortIndex;
    const to: number = this.dragSortHover;
    if (from >= 0 && to >= 0 && from !== to && from < this.sortCategories.length && to < this.sortCategories.length) {
      const arr: SortData[] = this.sortCategories.slice();
      const moved: SortData = arr[from];
      arr.splice(from, 1);
      arr.splice(to, 0, moved);
      this.sortCategories = arr;
    }
    this.dragSortIndex = -1;
    this.dragSortHover = -1;
    this.dragSortOffset = 0;
  }

  sortRowShift(index: number): number {
    const from: number = this.dragSortIndex;
    const hover: number = this.dragSortHover;
    if (from < 0 || hover < 0 || from === hover) return 0;
    if (index === from) return 0;
    if (from < hover) {
      if (index > from && index <= hover) return -this.SORT_ROW_H;
    } else {
      if (index >= hover && index < from) return this.SORT_ROW_H;
    }
    return 0;
  }

  updateHistoryItem(index: number, val: string): void {
    const arr: string[] = this.historyEditList.slice();
    arr[index] = val;
    this.historyEditList = arr;
  }

  async removeHistoryItem(index: number): Promise<void> {
    const arr: string[] = this.historyEditList.slice();
    arr.splice(index, 1);
    await this.persistHistoryList(arr);
  }

  /** 按地址构造待命名线路：自动与已存线路核对，去掉重复，已存在则沿用原名称 */
  private buildNamingLines(urls: string[]): ConfigLine[] {
    const out: ConfigLine[] = [];
    for (const raw of urls) {
      const u: string = raw.trim();
      if (u.length === 0 || out.some((l: ConfigLine): boolean => l.url === u)) continue;
      const found: ConfigLine | undefined = this.configLines.find((l: ConfigLine): boolean => l.url === u);
      const k: string = this.inputConfigKind === LINE_KIND_AUTO
        ? (found !== undefined ? found.kind : detectConfigLineKind(u))
        : this.inputConfigKind;
      out.push(createConfigLine(u, found !== undefined ? found.name : '', k));
    }
    return out;
  }

  /** 打开线路命名对话框：单仓一条、多仓多条；与已存线路去重 */
  private openNamingDialog(urls: string[], title: string, mode: string, resumeUrls: string[] = []): void {
    const items: ConfigLine[] = this.buildNamingLines(urls);
    if (items.length === 0) return;
    this.namingLines = items;
    const existing: Record<string, boolean> = {};
    for (const l of this.configLines) { existing[l.url] = true; }
    this.namingExisting = existing;
    this.namingTitle = title;
    this.pendingNamingMode = mode;
    this.pendingNamingUrls = resumeUrls.slice();
    this.showRuntimeDialog = false;
    this.showConfigUrlDialog = false;
    this.loading = false;
    this.stopLoadTicker();
    this.showNameLinesDialog = true;
    hilog.info(0x0001, 'YSC', 'openNamingDialog title=%{public}s mode=%{public}s count=%{public}d',
      title, mode, items.length);
  }

  /** 取消命名：回到配置地址对话框，不写入任何线路 */
  cancelNamingLines(): void {
    this.showNameLinesDialog = false;
    this.pendingNaming = false;
    this.namingDone = false;
    this.pendingNamingMode = '';
    this.pendingNamingUrls = [];
    this.showConfigUrlDialog = true;
  }

  /** 提取多仓容器中的全部子线路地址（去重） */
  private warehouseLineUrls(lines: Object[]): string[] {
    const out: string[] = [];
    for (const item of lines) {
      const rec: Record<string, Object> = item as Record<string, Object>;
      const u: string = String(rec['url'] || '').trim();
      if (u.length > 0 && out.indexOf(u) < 0) out.push(u);
    }
    return out;
  }

  /** 提交通道命名：与已存线路核对，重复地址只更新名称、不重复添加 */
  async commitNamingLines(): Promise<void> {
    const out: ConfigLine[] = this.configLines.slice();
    for (const item of this.namingLines) {
      const u: string = item.url.trim();
      if (u.length === 0) continue;
      const name: string = item.name.trim().length > 0 ? item.name.trim() : defaultLineName(u);
      const idx: number = out.findIndex((l: ConfigLine): boolean => l.url === u);
      const kind: string = this.inputConfigKind !== LINE_KIND_AUTO
        ? this.inputConfigKind
        : (idx >= 0 ? out[idx].kind : (item.kind.length > 0 ? item.kind : detectConfigLineKind(u)));
      const line: ConfigLine = createConfigLine(u, name, kind);
      if (idx >= 0) {
        out[idx] = line;
      } else {
        out.push(line);
      }
    }
    this.setConfigLines(this.mergeHikerLines(out));
    await saveConfigLines(out);
    this.syncLinesFromUrls(out.map((l: ConfigLine): string => l.url));
    this.historyEditList = this.historyList.slice();
    const mode: string = this.pendingNamingMode;
    const resumeUrls: string[] = this.pendingNamingUrls.slice();
    this.pendingNamingMode = '';
    this.pendingNamingUrls = [];
    this.pendingNaming = false;
    this.namingDone = false;
    this.showNameLinesDialog = false;
    hilog.info(0x0001, 'YSC', 'commitNamingLines mode=%{public}s count=%{public}d', mode, this.configLines.length);
    if (mode === 'warehouse') {
      this.openWarehouseDialog();
    } else if (mode === 'load') {
      const url: string = resumeUrls.join('\n');
      this.inputConfigUrl = url;
      const firstUrl: string = resumeUrls.length > 0 ? resumeUrls[0] : '';
      const kind: string = this.inputConfigKind === LINE_KIND_AUTO
        ? detectConfigLineKind(firstUrl) : this.inputConfigKind;
      await this.loadConfig(url, kind);
    }
  }

  /** 从「线路切换」删除一条线路（同时清除该线路的检测记录，不影响已加载的配置） */
  async removeHistoryLine(line: string): Promise<void> {
    const found: ConfigLine | undefined = this.configLines.find((l: ConfigLine): boolean => l.url === line);
    if (found !== undefined && found.kind === LINE_KIND_HIKER) {
      deleteHikerRule(line);
      if (this.activeHikerKey === line) {
        this.activeHikerKey = '';
        this.activeLineKind = LINE_KIND_TVBOX;
        // 删除的是当前激活海阔线路：持久化重置为 TVBox，避免重启后仍指向已删除规则
        await setActiveLine(LINE_KIND_TVBOX, '');
      }
    }
    this.setConfigLines(this.configLines.filter((l: ConfigLine): boolean => l.url !== line));
    await deleteLineScanRecord(line);
    this.refreshLineRecordMap();
    await saveConfigLines(this.configLines);
    this.syncLinesFromUrls(this.configLines.map((l: ConfigLine): string => l.url));
    this.historyEditList = this.historyList.slice();
    promptAction.showToast({ message: '已删除线路' } as ToastOptions);
  }

  private lineDisplayName(line: string): string {
    const found: ConfigLine | undefined = this.configLines.find((l: ConfigLine): boolean => l.url === line);
    return found !== undefined && found.name.length > 0 ? found.name : defaultLineName(line);
  }

  /** 打开线路名称编辑弹窗 */
  openEditLineDialog(index: number): void {
    if (index < 0 || index >= this.configLines.length) return;
    const line: ConfigLine = this.configLines[index];
    this.editingLineIndex = index;
    this.editLineName = line.name;
    this.showHistoryDialog = false;
    this.showEditLineDialog = true;
  }

  async commitEditLine(): Promise<void> {
    const idx: number = this.editingLineIndex;
    if (idx < 0 || idx >= this.configLines.length) {
      this.showEditLineDialog = false;
      return;
    }
    const out: ConfigLine[] = this.configLines.slice();
    const old: ConfigLine = out[idx];
    out[idx] = createConfigLine(old.url,
      this.editLineName.trim().length > 0 ? this.editLineName.trim() : defaultLineName(old.url), old.kind);
    this.setConfigLines(out);
    await saveConfigLines(out);
    this.syncLinesFromUrls(out.map((l: ConfigLine): string => l.url));
    this.showEditLineDialog = false;
    this.openHistoryDialog();
    promptAction.showToast({ message: '线路名称已保存' } as ToastOptions);
  }

  async saveHistory(url: string): Promise<void> {
    const trimmed: string = url.trim();
    if (trimmed.length === 0) return;
    const out: ConfigLine[] = this.configLines.filter((l: ConfigLine): boolean => l.url !== trimmed);
    const found: ConfigLine | undefined = this.configLines.find((l: ConfigLine): boolean => l.url === trimmed);
    out.unshift(found !== undefined ? found : createConfigLine(trimmed));
    this.setConfigLines(out);
    await saveConfigLines(out);
    this.syncLinesFromUrls(out.map((l: ConfigLine): string => l.url));
    this.historyEditList = this.historyList.slice();
  }

  async loadLiveHistory(): Promise<void> {
    const raw: string = await PreferencesUtil.get('live_history', '');
    if (raw.length > 0) {
      try {
        const arr: string[] = JSON.parse(raw) as string[];
        this.liveHistoryList = arr.slice(0, 5);
      } catch (_e) {
        this.liveHistoryList = [];
      }
    } else {
      this.liveHistoryList = [];
    }
  }

  async saveLiveHistory(url: string): Promise<void> {
    const trimmed: string = url.trim();
    if (trimmed.length === 0) return;
    let list: string[] = this.liveHistoryList.slice();
    const idx: number = list.indexOf(trimmed);
    if (idx >= 0) {
      list.splice(idx, 1);
    }
    list.unshift(trimmed);
    if (list.length > 5) {
      list = list.slice(0, 5);
    }
    this.liveHistoryList = list;
    await PreferencesUtil.put('live_history', JSON.stringify(list));
  }

  async removeLiveHistoryItem(index: number): Promise<void> {
    const arr: string[] = this.liveHistoryList.slice();
    if (index < 0 || index >= arr.length) return;
    arr.splice(index, 1);
    this.liveHistoryList = arr;
    // 使用：立即应用该直播地址并关闭弹窗
    if (this.editingLiveIndex === index) this.editingLiveIndex = -1;
    else if (this.editingLiveIndex > index) this.editingLiveIndex = this.editingLiveIndex - 1;
    await PreferencesUtil.put('live_history', JSON.stringify(arr));
  }

  updateLiveHistoryItem(index: number, url: string): void {
    const arr: string[] = this.liveHistoryList.slice();
    if (index < 0 || index >= arr.length) return;
    arr[index] = url;
    this.liveHistoryList = arr;
  }

  async commitLiveHistoryEdit(): Promise<void> {
    // 提交编辑：把当前列表写回偏好
    await PreferencesUtil.put('live_history', JSON.stringify(this.liveHistoryList));
    this.editingLiveIndex = -1;
  }

  async selectLiveHistoryUrl(url: string): Promise<void> {
    // 使用：立即应用该直播地址并关闭弹窗
    this.inputLiveUrl = url;
    this.liveUrl = url;
    await PreferencesUtil.put('live_url', url);
    await PreferencesUtil.putInt('live_group_index', 0);
    await PreferencesUtil.putInt('live_channel_index', 0);
    await PreferencesUtil.put('live_last_url_for_index', url);
    await this.saveLiveHistory(url);
    getApiConfig().setLiveUrl(url);
    this.showLiveDialog = false;
    promptAction.showToast({ message: '直播地址已启用' } as ToastOptions);
  }

  getCurrentSourceName(): string {
    for (const s of this.sourceList) {
      if (s.key === this.currentSourceKey) {
        return s.name;
      }
    }
    return '未选择';
  }

  getCurrentParseName(): string {
    for (const p of this.parseList) {
      if (p.isDefault) {
        return p.type === -1 ? '自动解析' : p.name;
      }
    }
    return '直连';
  }

  getConfigUrlDisplay(): string {
    if (this.configUrl.length === 0) return '未配置';
    // 多配置聚合：换行分隔的多地址显示为“聚合配置(N个)”
    if (this.configUrl.includes('\n')) {
      const parts: string[] = this.configUrl.split('\n');
      let count: number = 0;
      for (const p of parts) {
        if (p.trim().length > 0) count++;
      }
      if (count > 1) {
        const failedCount: number = this.failedConfigUrls.length;
        if (failedCount > 0) {
          return '聚合配置(' + count + '个，' + failedCount + '个失效)';
        }
        return '聚合配置(' + count + '个)';
      }
      const single: string = parts.length > 0 ? parts[0].trim() : '';
      if (single.length > 40) return single.substring(0, 40) + '...';
      return single.length > 0 ? single : '未配置';
    }
    if (this.configUrl.length > 40) {
      return this.configUrl.substring(0, 40) + '...';
    }
    return this.configUrl;
  }

  private isFailedUrl(url: string): boolean {
    return this.failedConfigUrls.indexOf(url) >= 0;
  }

  private getConfigUrlLines(): string[] {
    const parts: string[] = normalizeConfigAddress(this.inputConfigUrl).split('\n');
    const urls: string[] = [];
    for (const p of parts) {
      const t: string = p.trim();
      if (t.length > 0) urls.push(t);
    }
    return urls;
  }

  private removeFailedUrls(): void {
    const lines: string[] = this.inputConfigUrl.split('\n');
    const kept: string[] = [];
    for (const line of lines) {
      const t: string = line.trim();
      if (t.length === 0 || !this.isFailedUrl(t)) {
        kept.push(line);
      }
    }
    this.inputConfigUrl = kept.join('\n');
    this.failedConfigUrls = [];
    PreferencesUtil.put('failed_config_urls', '[]').catch((): void => {});
    try {
      promptAction.showToast({ message: '已删除失效地址' } as ToastOptions);
    } catch (_e) {}
  }

  getLiveUrlDisplay(): string {
    if (this.liveUrl.length === 0) return '未配置';
    if (this.liveUrl.length > 40) {
      return this.liveUrl.substring(0, 40) + '...';
    }
    return this.liveUrl;
  }

    closeOtherPopups(keep: string = ''): void {
    if (keep !== 'configUrl' && this.showConfigUrlDialog) this.showConfigUrlDialog = false;
    if (keep !== 'history' && this.showHistoryDialog) this.showHistoryDialog = false;
    if (keep !== 'warehouse' && this.showWarehouseDialog) this.showWarehouseDialog = false;
    if (keep !== 'source' && this.showSourceDialog) this.showSourceDialog = false;
    if (keep !== 'sourceFilter' && this.showSourceFilterDialog) this.showSourceFilterDialog = false;
    if (keep !== 'emptySource' && this.showEmptySourceDialog) this.showEmptySourceDialog = false;
    if (keep !== 'live' && this.showLiveDialog) this.showLiveDialog = false;
    if (keep !== 'parse' && this.showParseDialog) this.showParseDialog = false;
    if (keep !== 'sort' && this.showSortDialog) this.showSortDialog = false;
    if (keep !== 'metaKey' && this.showMetaKeyDialog) this.showMetaKeyDialog = false;
    if (keep !== 'editLine' && this.showEditLineDialog) this.showEditLineDialog = false;
    if (keep !== 'nameLines' && this.showNameLinesDialog) this.showNameLinesDialog = false;
  }

  /** 启动局域网配置服务，返回二维码地址（失败返回空串） */
  async startLanConfig(): Promise<string> {
    if (!this.lanServer) {
      this.lanServer = new LanConfigServer((url: string): void => {
        // 手机网页推送来的地址填入输入框；用户仍需在电视上点"加载"确认
        this.inputConfigUrl = url;
        promptAction.showToast({ message: '收到配置地址，请点"加载"' } as ToastOptions);
      });
    }
    const ok = await this.lanServer.start();
    if (!ok) {
      promptAction.showToast({ message: '局域网服务启动失败（端口被占用？）' } as ToastOptions);
      return '';
    }
    const ip = await getLanIp();
    this.lanIp = ip;
    this.showLanQr = true;
    return ip.length > 0 ? `http://${ip}:9978/` : '';
  }

  /** 关闭局域网配置服务 */
  async stopLanConfig(): Promise<void> {
    this.showLanQr = false;
    if (this.lanServer) await this.lanServer.stop();
  }

  /** 从系统文件选择器导入本地配置 / 本地包，并立即加载 */
  private async importLocalConfigFromPicker(zip: boolean): Promise<void> {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const dp = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.fileSuffixFilters = zip ? ['.zip'] : ['.json', '.txt'];
      const uris: string[] = await dp.select(opt);
      if (uris.length === 0) return;
      const manager = getLocalPackageManager();
      const ref = zip ? await manager.importPackageZip(uris[0]) : manager.importConfigFile(uris[0]);
      this.inputConfigUrl = ref.address;
      this.inputUrlHint = '';
      this.localImportHint = '已导入：' + ref.name + (zip ? '（本地包已解压到应用私有目录）' : '（本地配置文件）');
      promptAction.showToast({ message: '已导入 ' + ref.name });
      await this.loadConfig();
    } catch (e) {
      promptAction.showToast({ message: '导入本地包失败：' + formatError(e as Object) });
    }
  }

  private saveMetaToggle(key: string, value: boolean): void {
    PreferencesUtil.putBool(key, value).catch((): void => {});
    clearRichMetaCache().catch((): void => {});
  }

  private metaKeyDisplay(value: string): string {
    return value.trim().length > 0 ? '已设置' : '未设置';
  }

  private metaKeyPref(target: string): string {
    switch (target) {
      case 'douban': return KEY_DOUBANINFO;
      case 'tmdb': return KEY_TMDB;
      case 'omdb': return KEY_OMDB;
      case 'bangumi': return KEY_BANGUMI;
      default: return KEY_DOUBANINFO;
    }
  }

  private metaKeyTitle(target: string): string {
    switch (target) {
      case 'douban': return '豆瓣信息 API Key';
      case 'tmdb': return 'TMDB API Key';
      case 'omdb': return 'OMDb API Key';
      case 'bangumi': return 'Bangumi Access Token（可选）';
      default: return 'API Key';
    }
  }

  private metaKeyHint(target: string): string {
    switch (target) {
      case 'douban': return '在 doubaninfo.com 用户中心申请 API Key';
      case 'tmdb': return '在 themoviedb.org 账户设置中获取 API Key (v3 auth)';
      case 'omdb': return '在 omdbapi.com/apikey.aspx 免费申请，每日 1000 次';
      case 'bangumi': return 'bgm.tv 登录后可在个人设置/API 页面获取 Access Token；留空可匿名搜索';
      default: return '';
    }
  }

  private metaKeyValue(target: string): string {
    switch (target) {
      case 'douban': return this.doubaninfoKey;
      case 'tmdb': return this.tmdbKey;
      case 'omdb': return this.omdbKey;
      case 'bangumi': return this.bangumiToken;
      default: return '';
    }
  }

  private openMetaKeyDialog(target: string): void {
    this.closeOtherPopups('metaKey');
    this.metaKeyTarget = target;
    this.inputMetaKey = this.metaKeyValue(target);
    this.metaKeyCheckMsg = '';
    this.metaKeyChecking = false;
    this.showMetaKeyDialog = true;
  }

  /** 并发探测各影片信息源域名，按可用性/延迟排序并保存最优域名 */
  private async runMetaProbe(): Promise<void> {
    if (this.metaProbeRunning) return;
    this.metaProbeRunning = true;
    this.metaProbeDone = 0;
    this.metaProbeTotal = 0;
    this.metaProbeLines = [];
    // 先让进度对话框渲染出来，再开始并发探测
    await new Promise<void>((resolve: () => void): void => { setTimeout((): void => { resolve(); }, 50); });
    try {
      const results: MetaProbeResult[] = await probeMetaNetworks(
        (done: number, total: number, r: MetaProbeResult): void => {
          this.metaProbeDone = done;
          this.metaProbeTotal = total;
          const line: string = (r.ok ? '✓ 可用' : '✗ 不可用') + ' · ' + r.source + ' · ' + r.ms + 'ms · ' + r.endpoint;
          this.metaProbeLines = this.metaProbeLines.concat([line]);
        });
      const lines: string[] = ['DNS：DoH（' + META_DOH + '）', ''];
      for (const r of results) {
        lines.push((r.ok ? '可用' : '不可用') + ' · ' + r.source + ' · ' + r.ms + 'ms · ' + r.endpoint +
          (r.ok ? '' : ' · ' + r.message));
      }
      const okCount: number = results.filter((r: MetaProbeResult): boolean => r.ok).length;
      lines.push('', '已记录每个源延迟最低的可用域名，详情页会优先使用。');
      this.metaProbeText = lines.join('\n');
      this.metaProbeRunning = false;
      showTextDialog(this.getUIContext(), '影片信息源网络检测（' + okCount + '/' + results.length + ' 可用）',
        this.metaProbeText, true);
    } catch (e) {
      this.metaProbeRunning = false;
      showTextDialog(this.getUIContext(), '影片信息源网络检测', '检测失败：' + formatError(e), true);
    } finally {
      this.metaProbeRunning = false;
    }
  }

  @Builder
  RuntimeSwitchDialog() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.media_overlay'))
      Column({ space: 14 }) {
        LoadingProgress()
          .width(34)
          .height(34)
          .color($r('app.color.brand'))
        Text(this.waitingText)
          .fontSize(15)
          .fontColor($r('app.color.font_primary'))
          .textAlign(TextAlign.Center)
      }
      .padding({ left: 28, right: 28, top: 24, bottom: 24 })
      .backgroundColor($r('app.color.background_secondary'))
      .borderRadius(16)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  MetaProbeDialog() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.media_overlay'))
      Column({ space: 12 }) {
        Row({ space: 10 }) {
          LoadingProgress()
            .width(22)
            .height(22)
            .color($r('app.color.brand'))
          Text('正在检测影片信息源网络')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor(Palette.textPrimary(this.isDark))
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        Text(this.metaProbeTotal > 0
          ? ('已完成 ' + this.metaProbeDone + ' / ' + this.metaProbeTotal + ' 个地址，请稍候…')
          : '正在准备探测地址…')
          .fontSize(13)
          .fontColor(Palette.textSecondary(this.isDark))
          .width('100%')
        Scroll() {
          Column({ space: 6 }) {
            ForEach(this.metaProbeLines, (line: string, idx: number) => {
              Text(line)
                .fontSize(12)
                .fontColor(Palette.textSecondary(this.isDark))
                .width('100%')
                .textAlign(TextAlign.Start)
            }, (line: string, idx: number): string => idx + '_' + line)
          }
          .width('100%')
        }
        .width('100%')
        .constraintSize({ maxHeight: 260 })
        .align(Alignment.TopStart)
      }
      .width('88%')
      .constraintSize({ maxWidth: 560 })
      .padding(20)
      .backgroundColor($r('app.color.comp_background_card'))
      .borderRadius(20)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .zIndex(1000)
  }

  private async saveMetaKeyDialog(): Promise<void> {
    if (this.metaKeyChecking) return;
    const value: string = this.inputMetaKey.trim();
    if (value.length > 0) {
      this.metaKeyChecking = true;
      this.metaKeyCheckMsg = '正在验证 Key…';
      const err: string = await checkMetaKey(this.metaKeyTarget, value);
      this.metaKeyChecking = false;
      if (err.length > 0) {
        this.metaKeyCheckMsg = '不可用：' + err;
        promptAction.showToast({ message: 'Key 不可用，未保存' } as ToastOptions);
        return;
      }
    }
    await PreferencesUtil.put(this.metaKeyPref(this.metaKeyTarget), value);
    await clearRichMetaCache();
    switch (this.metaKeyTarget) {
      case 'douban': this.doubaninfoKey = value; break;
      case 'tmdb': this.tmdbKey = value; break;
      case 'omdb': this.omdbKey = value; break;
      case 'bangumi': this.bangumiToken = value; break;
      default: break;
    }
    this.showMetaKeyDialog = false;
    this.metaKeyCheckMsg = '';
    promptAction.showToast({ message: value.length > 0 ? 'Key 验证通过，已保存' : 'API Key 已清空' } as ToastOptions);
  }

  private configKindLabel(): string {
    if (this.inputConfigKind === LINE_KIND_TVBOX) return 'TVBox';
    if (this.inputConfigKind === LINE_KIND_CATVOD) return '猫源';
    if (this.inputConfigKind === LINE_KIND_HIKER) return '海阔';
    return '自动识别';
  }

  private configInputPlaceholder(): string {
    if (this.inputConfigKind === LINE_KIND_HIKER) {
      return '粘贴海阔口令：云5oooole/<id>、云6oooole/xxxxxx/<id>、￥home_rule_url￥http://... 合集、￥home_sub￥订阅、￥home_rule￥JSON、base64 口令或 rule.json（可多行批量）；点「批量导入海阔口令」一次全部加入线路';
    }
    if (this.inputConfigKind === LINE_KIND_CATVOD) {
      return '输入猫源地址（.js.md5 或 .js），将启动猫源 Node 运行时（最多 10 条）';
    }
    if (this.inputConfigKind === LINE_KIND_TVBOX) {
      return '输入 TVBox JSON 配置地址（最多 10 行，每行一个），按 TVBox 配置解析';
    }
    return '可输入多个配置地址，每行一个（最多 10 条），自动识别 TVBox / 猫源 / 海阔';
  }

  openConfigUrlDialog(): void {
    this.closeOtherPopups('configUrl');
    this.inputConfigUrl = this.configUrl;
    this.inputUrlHint = this.validateConfigInput(this.inputConfigUrl);
    this.showConfigUrlDialog = true;
  }

  openHistoryDialog(): void {
    this.closeOtherPopups('history');
    // 默认落在当前激活线路所属类型 TAB，先显示自己类型的线路
    this.lineSwitchTab = this.activeLineKind === LINE_KIND_HIKER ? LINE_KIND_HIKER
      : this.activeLineKind === LINE_KIND_CATVOD ? LINE_KIND_CATVOD : LINE_KIND_TVBOX;
    this.lineSwitchKeyword = '';
    this.refreshLineSwitchList();
    this.showHistoryDialog = true;
  }

  openWarehouseDialog(): void {
    this.closeOtherPopups('warehouse');
    this.showWarehouseDialog = true;
  }

  async selectWarehouseLine(lineUrl: string): Promise<void> {
    this.showWarehouseDialog = false;
    this.inputConfigUrl = lineUrl;
    this.configUrl = lineUrl;
    // 子线路已在命名对话框中确认过，不再重复弹命名
    this.pendingNaming = false;
    this.namingDone = true;
    await this.loadConfig(lineUrl, this.inputConfigKind === LINE_KIND_AUTO
      ? detectConfigLineKind(lineUrl) : this.inputConfigKind);
  }

  /** 切换线路：海阔规则走独立线路；其余按类型加载并提示是否重新检测 */
  async selectHistoryUrl(url: string): Promise<void> {
    const line: ConfigLine | undefined = this.configLines.find((l: ConfigLine): boolean => l.url === url);
    if (line !== undefined && line.kind === LINE_KIND_HIKER) {
      await this.activateHikerLine(url);
      return;
    }
    if (line !== undefined) {
      await setActiveLine(line.kind, '');
    }
    const record: LineScanRecord | null = getLineScanRecord(url);
    if (record === null) {
      await deleteLineScanRecord(url);
      this.refreshLineRecordMap();
      await this.loadLineWithScanDecision(url, true, null, line !== undefined ? line.kind : '');
      return;
    }
    const ageText: string = formatScanAge(record.scannedAt);
    const stale: boolean = Date.now() - record.scannedAt > 3 * 86400000;
    let msg: string = '上次检测：' + formatScanTime(record.scannedAt) + '（' + ageText + '）\n' +
      '结果：共 ' + record.total + ' 个源，成功 ' + record.ok + ' 个，失败 ' + record.fail + ' 个。';
    if (stale) {
      msg += '\n\n已超过 3 天，建议重新检测以便优选线路。';
    }
    msg += '\n\n选择「不检测」将显示上次检测结果；选择「重新检测」将清除历史记录并重新检测。';
    const choice = await this.getUIContext().getPromptAction().showDialog({
      title: '是否重新检测该线路',
      message: msg,
      alignment: DialogAlignment.Center,
      buttons: [
        { text: '不检测', color: $r('app.color.font_secondary') },
        { text: '重新检测', color: $r('app.color.brand') }
      ]
    }).catch((): undefined => undefined);
    if (choice !== undefined && choice.index === 0) {
      await this.loadLineWithScanDecision(url, false, record, line !== undefined ? line.kind : '');
    } else if (choice !== undefined && choice.index === 1) {
      await deleteLineScanRecord(url);
      this.refreshLineRecordMap();
      await this.loadLineWithScanDecision(url, true, null, line !== undefined ? line.kind : '');
    }
  }

  private async loadLineWithScanDecision(url: string, doScan: boolean, record: LineScanRecord | null,
    kind: string = ''): Promise<void> {
    this.configUrl = url;
    this.inputConfigUrl = url;
    this.pendingAutoScan = doScan;
    this.pendingLineUrl = url;
    this.historyScanTimeText = record !== null ? ('历史检测结果 · ' + formatScanTime(record.scannedAt)) : '';
    this.pendingNaming = false;
    this.namingDone = true;
    await this.loadConfig(url, kind);
  }

  /** 回放某线路上次检测结果：恢复逐源诊断、耗时表与白名单，并打开展示 */
  private async replayLineScanRecord(record: LineScanRecord): Promise<void> {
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
    this.sourceList = cfg.getSources();
    this.filterNonVideo = cfg.isFilterNonVideo();
    this.filterNonVideoCategories = cfg.isFilterNonVideoCategories();
    this.statusTotal = record.total;
    this.statusDone = record.total;
    this.statusOk = record.ok;
    this.statusFail = record.fail;
    this.statusStage = '历史检测结果';
    this.historyScanTimeText = '历史检测结果 · ' + formatScanTime(record.scannedAt) + '（' + formatScanAge(record.scannedAt) + '）';
    this.openStatus();
    hilog.info(0x0001, 'YSC', 'replayLineScanRecord at=%{public}d total=%{public}d ok=%{public}d',
      record.scannedAt, record.total, record.ok);
  }

    async toggleFilterNonVideo(): Promise<void> {
    const config = getApiConfig();
    const next: boolean = !this.filterNonVideo;
    await config.setFilterNonVideo(next);
    this.filterNonVideo = next;
    this.sourceList = config.getSources();
    this.currentSourceKey = config.getHomeSourceKey();
    promptAction.showToast({ message: next ? '已开启：过滤小说/听书等非视频' : '已关闭：显示全部' } as ToastOptions);
  }

  async setFilterNonVideo(next: boolean): Promise<void> {
    const config = getApiConfig();
    await config.setFilterNonVideo(next);
    this.filterNonVideo = next;
    this.sourceList = config.getSources();
    this.currentSourceKey = config.getHomeSourceKey();
    promptAction.showToast({ message: next ? '已开启：过滤小说/听书等非视频' : '已关闭：显示全部' } as ToastOptions);
  }

  openSourceDialog(): void {
    this.closeOtherPopups('source');
    this.showSourceDialog = true;
  }

  getSourceFilterSubtitle(): string {
    const kws: string[] = getApiConfig().getSourceFilterKeywords();
    if (!this.filterNonVideo) return '按关键字过滤，未开启';
    if (kws.length === 0) return '已开启，未设置关键字';
    return '已开启：' + kws.join(' ');
  }

  openSourceFilterDialog(): void {
    this.closeOtherPopups('sourceFilter');
    this.inputFilterNonVideo = this.filterNonVideo;
    this.inputFilterNonVideoCategories = this.filterNonVideoCategories;
    this.inputSourceFilterKeywords = this.sourceFilterKeywords;
    this.showSourceFilterDialog = true;
  }

  async saveSourceFilterDialog(): Promise<void> {
    const config = getApiConfig();
    const kwText: string = this.inputSourceFilterKeywords.trim();
    await config.setSourceFilterKeywords(kwText);
    this.sourceFilterKeywords = kwText;
    if (this.filterNonVideo !== this.inputFilterNonVideo) {
      await config.setFilterNonVideo(this.inputFilterNonVideo);
      this.filterNonVideo = this.inputFilterNonVideo;
    }
    if (this.filterNonVideoCategories !== this.inputFilterNonVideoCategories) {
      await config.setFilterNonVideoCategories(this.inputFilterNonVideoCategories);
      this.filterNonVideoCategories = this.inputFilterNonVideoCategories;
    }
    this.sourceList = config.getSources();
    this.currentSourceKey = config.getHomeSourceKey();
    this.showSourceFilterDialog = false;
    promptAction.showToast({ message: this.filterNonVideo ? (kwText.length > 0 ? '源过滤已开启' : '已开启，未设置关键字') : '源过滤已关闭' } as ToastOptions);
  }

  /** 空源过滤 */
  getEmptySourceSubtitle(): string {
    if (!this.hideEmptySources) return '一键检测并隐藏无资源的';
    if (this.emptyKeysCount === 0) return '未检测，点击弹窗立即检测';
    return '已隐藏' + this.emptyKeysCount + ' 个空源';
  }

  openEmptySourceDialog(): void {
    this.closeOtherPopups('emptySource');
    const cfg = getApiConfig();
    this.hideEmptySources = cfg.isHideEmptySources();
    this.emptyKeysCount = cfg.getEmptySourceKeys().length;
    this.probing = false;
    this.probeDone = 0;
    this.probeTotal = 0;
    this.probeFoundEmpty = 0;
    this.showEmptySourceDialog = true;
  }

  async toggleHideEmptySources(on: boolean): Promise<void> {
    const cfg = getApiConfig();
    await cfg.setHideEmptySources(on);
    this.hideEmptySources = on;
    this.sourceList = cfg.getSources();
    this.currentSourceKey = cfg.getHomeSourceKey();
  }

  async runProbeEmptySources(): Promise<void> {
    // 统一走新的全源检测链路（带 UI 逐源刷新 + 实际 videoList 判定），
    // 不再调用旧的 probeEmptySources（判定粗糙且与 scanAllSources 分头覆盖 emptySourceKeys）
    this.openStatus();
    await this.scanAllSources();
  }

  async clearEmptySourceCache(): Promise<void> {
    const cfg = getApiConfig();
    await cfg.clearSourceWhitelist();
    this.emptyKeysCount = 0;
    this.sourceList = cfg.getSources();
    promptAction.showToast({ message: '已清除空源标记' } as ToastOptions);
  }

  openLiveDialog(): void {
    this.closeOtherPopups('live');
    this.inputLiveUrl = this.liveUrl;
    this.editingLiveIndex = -1;
    this.showLiveDialog = true;
  }

  openParseDialog(): void {
    this.closeOtherPopups('parse');
    this.showParseDialog = true;
  }

  async openSortDialog(): Promise<void> {
    this.closeOtherPopups('sort');
    this.showSortDialog = true;
    this.sortLoading = true;
    this.sortCategories = [];
    try {
      const homeKey: string = getApiConfig().getHomeSourceKey();
      const result = await SourceViewModel.getHomeContent(homeKey);
      const all: SortData[] = result.sort.sortList;
      // 首个分类(推荐/豆瓣)不参与排序
      let rest: SortData[] = all.length > 1 ? all.slice(1) : [];
      const orderStr: string = PreferencesUtil.getSync('home_sort_' + homeKey, '');
      if (orderStr.length > 0 && rest.length > 1) {
        const orderIds: string[] = orderStr.split(',');
        rest = applyCustomOrder(rest, orderIds);
      }
      this.sortCategories = rest;
    } catch (e) {
      promptAction.showToast({ message: '加载分类失败: ' + formatError(e) } as ToastOptions);
    }
    this.sortLoading = false;
  }

  moveSortItem(index: number, delta: number): void {
    const target: number = index + delta;
    if (target < 0 || target >= this.sortCategories.length) {
      return;
    }
    const arr: SortData[] = this.sortCategories.slice();
    const tmp: SortData = arr[index];
    arr[index] = arr[target];
    arr[target] = tmp;
    this.sortCategories = arr;
  }

  async saveSortOrder(): Promise<void> {
    const homeKey: string = getApiConfig().getHomeSourceKey();
    const ids: string[] = this.sortCategories.map((sd: SortData): string => sd.id);
    await PreferencesUtil.put('home_sort_' + homeKey, ids.join(','));
    await PreferencesUtil.put('home_sort_dirty_' + homeKey, '1');
    this.showSortDialog = false;
    promptAction.showToast({ message: '已保存，返回首页即生效' } as ToastOptions);
  }

  /** 把底层错误翻译成用户能看懂、且知道下一步怎么做的话 */
  private friendlyLoadError(err: string): string {
    const e: string = err.toLowerCase();
    if (e.includes('timeout') || e.includes('超时')) {
      return '连接超时——换个网络试试，或换一个配置地址';
    }
    if (e.includes('http 404') || e.includes('http 403') || e.includes('http 410')) {
      return '地址失效或被拒绝（' + err + '）——请更换配置地址';
    }
    if (e.includes('http 4') || e.includes('http 5')) {
      return '服务器返回错误（' + err + '）——稍后重试或换个地址';
    }
    if (e.includes('json') || e.includes('格式') || e.includes('unexpected token')) {
      return '配置内容格式不对——确认粘贴的是订阅地址，不是网页或空文件';
    }
    if (e.includes('dns') || e.includes('enotfound') || e.includes('连接') || e.includes('socket')) {
      return '连不上服务器——检查网络，或确认地址能否在浏览器打开';
    }
    return err.length > 0 ? err : '未知错误，请检查地址后重试';
  }

  /** 输入即时校验：返回提示文字；空串表示看起来正常 */
  private validateConfigInput(raw: string): string {
    if (raw.includes('@import=js:')) return '';
    const parts: string[] = normalizeConfigAddress(raw).split('\n').map((s: string): string => s.trim()).filter((s: string): boolean => s.length > 0);
    if (parts.length === 0) return '';
    const hikerCodes: number = extractHikerImportEntries(raw).length;
    if (hikerCodes > 1 && this.inputConfigKind !== LINE_KIND_TVBOX && this.inputConfigKind !== LINE_KIND_CATVOD) {
      return '检测到 ' + hikerCodes + ' 条海阔口令，请点「批量导入海阔口令」一次全部加入线路';
    }
    if (parts.length > 10) return '最多 10 条地址，当前 ' + parts.length + ' 条';
    for (let i = 0; i < parts.length; i++) {
      const u: string = parts[i];
      const kind: string = this.inputConfigKind === LINE_KIND_AUTO
        ? detectConfigLineKind(u) : this.inputConfigKind;
      // 海阔口令 / 规则 JSON 走独立导入，不做 URL 形态校验
      if (kind === LINE_KIND_HIKER) continue;
      const isUrl: boolean = u.startsWith('http://') || u.startsWith('https://');
      const isLocal: boolean = u.startsWith('localpkg://') ||
        u.startsWith('/data/storage/') || u.startsWith('/data/app/');
      const isJson: boolean = u.startsWith('{') || u.startsWith('[');
      if (!isUrl && !isLocal && !isJson) {
        return '第 ' + (i + 1) + ' 行不像地址（应以 http://、localpkg:// 开头，或直接粘贴 JSON）';
      }
      if (/\s/.test(u)) return '第 ' + (i + 1) + ' 行含空格，请检查是否粘贴完整';
    }
    return '';
  }

  /** 尝试加载单个 URL。不额外重试：底层 httpGet 已内置 3 次×20s 重试，
   *  这里再套 3 次会把单 URL 拖到 190s，用户以为卡死。返回 '' 表示成功，否则为错误原因。 */
  private async tryLoadOnce(url: string, kind: string = ''): Promise<string> {
    this.loadHint = '正在下载配置…（约几秒到几十秒，请勿退出）';
    try {
      const ok: boolean = await getApiConfig().loadConfig(url, kind);
      return ok ? '' : '配置返回空内容';
    } catch (e) {
      return formatError(e as Object);
    }
  }

  /** 备份恢复后：用恢复出的配置地址重新加载，多仓时弹线路选择，加载后自动检测 */
  async afterBackupRestore(): Promise<void> {
    const url: string = await PreferencesUtil.get('config_url', '');
    if (url.length === 0) {
      promptAction.showToast({ message: '备份中没有配置地址，跳过线路选择' } as ToastOptions);
      return;
    }
    this.configUrl = url;
    this.inputConfigUrl = url;
    await this.loadConfig(url);
  }

  /** 【P1-4】UI 层配置加载防重入：递归调用走 _loadConfigInner，不触碰此守卫 */
  private loadingConfig: boolean = false;

  /** 启动加载计时：对话框内显示“已等待 N 秒”，让长耗时阶段有明确反馈 */
  private startLoadTicker(): void {
    this.stopLoadTicker();
    this.loadStartTs = Date.now();
    this.loadElapsedSec = 0;
    this.loadTickTimer = setInterval((): void => {
      this.loadElapsedSec = Math.floor((Date.now() - this.loadStartTs) / 1000);
    }, 1000);
  }

  private stopLoadTicker(): void {
    if (this.loadTickTimer !== -1) {
      clearInterval(this.loadTickTimer);
      this.loadTickTimer = -1;
    }
  }

  async loadConfig(explicitUrl?: string, forcedKind: string = ''): Promise<void> {
    if (this.loadingConfig) {
      hilog.info(0x0001, 'YSC', 'loadConfig: ignored, another config load in progress');
      return;
    }
    this.loadingConfig = true;
    this.pendingConfigKind = forcedKind;
    // 切换配置线路时令牌换链缓存失效，避免复用旧线路的直链
    clearPlaybackTokenCache();
    const cfgApi = getApiConfig();
    // 用户手动切换配置：先置切换屏障（挡住旧配置的新 spider 调用，drain 不会被续期），
    // 并通知后台自动刷新让路/丢弃过期结果，整个加载流程结束再放行。
    cfgApi.markUserConfigLoadStart();
    cfgApi.beginConfigSwitch();
    try {
      await this._loadConfigInner(explicitUrl);
    } finally {
      cfgApi.endConfigSwitch();
      cfgApi.markUserConfigLoadEnd();
      this.loadingConfig = false;
    }
  }

  /** 本次配置加载显式指定的类型（'' 表示按弹窗选择或自动识别） */
  private pendingConfigKind: string = '';

  /** 加载配置（内部实现，允许递归调用） */
  private async _loadConfigInner(explicitUrl?: string): Promise<void> {
    const tPageStart: number = Date.now();
    this.scanGeneration++; // 换配置：让正在跑的旧扫描 worker 退出，不写回覆盖新配置
    if (this.scanTimerId >= 0) { clearTimeout(this.scanTimerId); this.scanTimerId = -1; }
    const rawInput: string = (explicitUrl !== undefined ? explicitUrl : this.inputConfigUrl);
    const raw: string = normalizeConfigAddress(rawInput);
    // 两行式云口令（第二行「小程序：xxx」）自动去掉说明行，输入框与解析记录只保留第一行
    if (explicitUrl === undefined && raw !== rawInput) this.inputConfigUrl = raw;
    // 按换行拆分为多个配置地址；@import=js: 的 input 在标记前一行，整段作为一条处理
    const rawParts: string[] = raw.includes('@import=js:') ? [raw] : raw.split('\n');
    const urls: string[] = [];
    for (const p of rawParts) {
      const t: string = p.trim();
      if (t.length > 0 && urls.indexOf(t) < 0) urls.push(t);
    }
    const checkHint: string = this.validateConfigInput(raw);
    if (checkHint.length > 0 && checkHint.indexOf('最多') < 0) {
      promptAction.showToast({ message: checkHint } as ToastOptions);
      return;
    }
    if (urls.length === 0) {
      promptAction.showToast({ message: '请输入配置地址' } as ToastOptions);
      return;
    }
    if (urls.length > 10) {
      promptAction.showToast({ message: '配置地址最多 10 条，当前 ' + urls.length + ' 条，请删除多余地址' } as ToastOptions);
      return;
    }
    // 按用户选择的源类型（或自动识别）决定加载方式；海阔按独立线路导入，不与其它类型混填
    const effectiveKinds: string[] = [];
    for (const u of urls) {
      effectiveKinds.push(this.inputConfigKind === LINE_KIND_AUTO
        ? detectConfigLineKind(u) : this.inputConfigKind);
    }
    if (effectiveKinds.indexOf(LINE_KIND_HIKER) >= 0) {
      if (urls.length > 1 || effectiveKinds.some((k: string): boolean => k !== LINE_KIND_HIKER)) {
        const nCodes: number = extractHikerImportEntries(raw).length;
        promptAction.showToast({ message: nCodes > 1
          ? ('检测到 ' + nCodes + ' 条海阔口令，请点「批量导入海阔口令」一次全部加入线路')
          : '海阔规则需单独输入并作为独立线路，请勿与 TVBox / 猫源地址混填' } as ToastOptions);
        return;
      }
      const hr: HikerImportResult = await this.importHikerInput(urls[0]);
      if (!hr.ok) {
        const failMsg: string = hr.unsupported !== undefined && hr.unsupported.length > 0
          ? this.unsupportedLineHint(hr.unsupported) : ('海阔规则导入失败：' + hr.error);
        promptAction.showToast({ message: failMsg, duration: 4000 } as ToastOptions);
        return;
      }
      if (hr.keys === undefined || hr.keys.length === 0) {
        this.inputUrlHint = '海阔口令已处理：' + hr.imported.join('、') + '（未生成视频规则线路）';
        promptAction.showToast({ message: this.inputUrlHint } as ToastOptions);
        return;
      }
      this.setConfigLines(this.mergeHikerLines(this.configLines));
      await saveConfigLines(this.configLines);
      this.historyList = this.configLines.map((l: ConfigLine): string => l.url);
      this.historyEditList = this.historyList.slice();
      const hikerKey: string = hr.keys[0];
      await this.activateHikerLine(hikerKey);
      const unsupported: string[] = hr.unsupported !== undefined ? hr.unsupported : [];
      if (unsupported.length > 0) {
        promptAction.showToast({ message: this.unsupportedLineHint(unsupported), duration: 4000 } as ToastOptions);
      }
      return;
    }
    const configKind: string = this.pendingConfigKind.length > 0
      ? this.pendingConfigKind
      : (effectiveKinds.length > 0 ? effectiveKinds[0] : LINE_KIND_TVBOX);
    // 点击加载后立刻进入加载态：对话框内显示转圈 + 阶段文案 + 已等待秒数，
    // 按钮同步置灰，避免 drain / 解析地址等长耗时阶段界面看起来没反应。
    this.loading = true;
    this.lastLoadErr = '';
    this.loadHint = '正在准备加载配置…';
    this.showRuntimeDialog = true;
    this.waitingText = '正在载入配置源并检测环境，请稍候…';
    this.startLoadTicker();
    // 遮罩已显示后再 drain：Promise.race 超时后底层扫描仍在跑，
    // drain 可能等 15s（csp 源 240s）。先给界面反馈，避免用户以为点击无响应。
    // 【方案2】切换前先等在途 spider native 调用全部结束，避免随后 ApiConfig
    // 的 resetConfigData 销毁 handle 时与在途调用交错（猫源↔TVBox 切换 SIGSEGV）。
    this.loadHint = '正在等待当前任务结束…';
    const tDrain: number = Date.now();
    try {
      await getApiConfig().drainAllSpiderOps();
      hilog.info(0x0001, 'YSC', 'loadConfigPage: drained in %{public}dms', Date.now() - tDrain);
    } catch (_e) {
      hilog.warn(0x0001, 'YSC', 'loadConfig: drain spider ops failed: %{public}s', formatError(_e as Object));
    }
    // 多仓配置：先把所有线路列出来让用户选，选中后只解析那一条，不合并全部源。
    if (urls.length === 1) {
      this.loadHint = '正在解析配置地址…';
      let lines: Object[] = [];
      const tWh: number = Date.now();
      try {
        lines = await getApiConfig().getWarehouseLines(urls[0]);
      } catch (eWh) {
        hilog.warn(0x0001, 'YSC', 'getWarehouseLines failed: %{public}s', formatError(eWh as Object));
        lines = [];
      }
      hilog.info(0x0001, 'YSC', 'loadConfigPage: warehouse check in %{public}dms lines=%{public}d', Date.now() - tWh, lines.length);
      if (lines.length > 0) {
        const subUrls: string[] = this.warehouseLineUrls(lines);
        if (subUrls.length > 1) {
          // 多仓容器：先为全部子线路命名（与已存线路核对、去重），确认后再选一条加载
          this.warehouseLines = lines;
          this.openNamingDialog(subUrls, '多仓线路命名（' + subUrls.length + ' 条）', 'warehouse');
          return;
        }
        if (subUrls.length === 1 && subUrls[0] !== urls[0]) {
          // 单线路容器：直接替换为实际线路地址继续走下面的加载流程（不递归，避免重复校验与计时重置）
          this.inputConfigUrl = subUrls[0];
          this.configUrl = subUrls[0];
          urls.length = 0;
          urls.push(subUrls[0]);
        }
      }
    }
    // 用户通过「配置地址」发起加载：先弹命名对话框并核对已存线路，确认后再加载
    if (this.pendingNaming && !this.namingDone) {
      const title: string = urls.length > 1 ? '配置线路命名（' + urls.length + ' 条）' : '线路命名';
      this.openNamingDialog(urls, title, 'load', urls);
      return;
    }
    this.loadHint = urls.length > 1
      ? '正在加载第 1/' + urls.length + ' 个配置地址…'
      : '正在连接配置地址…';
    const tLoad: number = Date.now();
    let holdDialog: boolean = false;
    try {
      let successUrl: string = '';
      if (urls.length > 1) {
        // 多配置聚合模式
        const ok: boolean = await getApiConfig().loadConfigs(urls, false, configKind);
        if (ok) {
          successUrl = urls.join('\n');
          this.failedConfigUrls = getApiConfig().getLastFailedConfigUrls();
          await PreferencesUtil.put('failed_config_urls', JSON.stringify(this.failedConfigUrls));
        } else {
          this.lastLoadErr = '全部 ' + urls.length + ' 个地址都加载失败';
        }
      } else {
        // 单配置模式：备选队列 + 失效自动切换
        const single: string = urls[0];
        const queue: string[] = [single];
        if (this.historyAutoSwitch) {
          for (const h of this.historyList) {
            if (h !== single && queue.indexOf(h) < 0) queue.push(h);
          }
        }
        const failedInSingle: string[] = [];
        for (let qi = 0; qi < queue.length; qi++) {
          const candidate: string = queue[qi];
          if (qi === 0) {
            this.loadHint = '正在下载配置…（若较慢请稍候，勿退出）';
          } else {
            this.loadHint = '主地址不可用，正在尝试备用地址（' + (qi + 1) + '/' + queue.length + '）…';
          }
          const err: string = await this.tryLoadOnce(candidate, configKind);
          if (err.length === 0) { successUrl = candidate; break; }
          this.lastLoadErr = err;
          failedInSingle.push(candidate);
        }
        if (successUrl.length > 0) {
          this.failedConfigUrls = failedInSingle;
          await PreferencesUtil.put('failed_config_urls', JSON.stringify(this.failedConfigUrls));
        }
      }
      if (successUrl.length > 0) {
        const config = getApiConfig();
        this.configUrl = successUrl;
        this.inputConfigUrl = successUrl;
        await PreferencesUtil.put('config_url', successUrl);
        // 多配置时为每个地址保存历史
        if (urls.length > 1) {
          for (const u of urls) {
            await this.saveHistory(u);
          }
        } else {
          await this.saveHistory(successUrl);
        }
        this.sourceList = config.getSources();
        this.currentSourceKey = config.getHomeSourceKey();
        this.activeLineKind = getActiveLineKind();
        this.activeHikerKey = '';
        this.filterNonVideo = config.isFilterNonVideo();
        this.filterNonVideoCategories = config.isFilterNonVideoCategories();
        this.sourceFilterKeywords = config.getSourceFilterKeywordsRaw();
        this.parseList = config.getParseBeanList();
        // 默认选中自动解析
        for (let i = 0; i < this.parseList.length; i++) {
          if (this.parseList[i].type === -1) {
            this.parseList[i].isDefault = true;
          }
        }
        const liveFromConfig: string = config.getLiveUrl();
        if (liveFromConfig.length > 0) {
          this.liveUrl = liveFromConfig;
          this.inputLiveUrl = liveFromConfig;
          await PreferencesUtil.put('live_url', liveFromConfig);
          await this.saveLiveHistory(liveFromConfig);
        }
        this.showConfigUrlDialog = false;
        this.showHistoryDialog = false;
        AppStorage.setOrCreate<number>('runtime_version', Date.now());
        const doScan: boolean = this.pendingAutoScan;
        const replayKey: string = this.pendingLineUrl.length > 0 ? this.pendingLineUrl : successUrl;
        const replay: LineScanRecord | null = doScan ? null : getLineScanRecord(replayKey);
        this.pendingAutoScan = true;
        this.pendingLineUrl = '';
        holdDialog = true;
        hilog.info(0x0001, 'YSC', 'loadConfigPage: loaded in %{public}dms, total %{public}dms autoScan=%{public}s',
          Date.now() - tLoad, Date.now() - tPageStart, String(doScan));
        this.scanTimerId = setTimeout((): void => {
          this.scanTimerId = -1;
          this.showRuntimeDialog = false;
          if (doScan) {
            this.loadHint = '配置加载成功，正在检测可用源…';
            this.waitingText = '正在载入配置源并检测环境，请稍候…';
            promptAction.showToast({ message: '配置加载成功，正在检测可用源' } as ToastOptions);
            this.openStatus();
            this.scanAllSources();
          } else if (replay !== null) {
            this.loadHint = '配置加载成功，正在恢复上次检测结果…';
            this.waitingText = '正在载入配置源并恢复上次检测结果，请稍候…';
            promptAction.showToast({ message: '已加载配置，显示上次检测结果' } as ToastOptions);
            this.replayLineScanRecord(replay).catch((_e: Object): void => { this.openStatus(); });
          } else {
            this.openStatus();
          }
        }, 16);
      } else {
        // 失败时保留对话框、保留用户输入，给出可操作的具体原因
        this.loadHint = '';
        promptAction.showToast({ message: this.friendlyLoadError(this.lastLoadErr) } as ToastOptions);
      }
    } catch (e) {
      const emsg: string = formatError(e);
      this.loadHint = '';
      this.lastLoadErr = emsg;
      promptAction.showToast({ message: this.friendlyLoadError(emsg) } as ToastOptions);
      hilog.error(DOMAIN, TAG, 'loadConfig failed: %{public}s', emsg);
    } finally {
      this.loading = false;
      this.stopLoadTicker();
      if (!holdDialog) { this.showRuntimeDialog = false; }
    }
  }

  /** 保存直播地址 */
  async saveLiveUrl(): Promise<void> {
    const url: string = this.inputLiveUrl.trim();
    this.liveUrl = url;
    await PreferencesUtil.put('live_url', url);
    // 换直播源时清空上次频道位置
    await PreferencesUtil.putInt('live_group_index', 0);
    await PreferencesUtil.putInt('live_channel_index', 0);
    await PreferencesUtil.put('live_last_url_for_index', url);
    await this.saveLiveHistory(url);
    const config = getApiConfig();
    config.setLiveUrl(url);
    this.showLiveDialog = false;
    promptAction.showToast({ message: '直播地址已保存' } as ToastOptions);
  }

  /** 选择源 */
  async selectSource(key: string): Promise<void> {
    const config = getApiConfig();
    await config.setHomeSource(key);
    config.clearSpider(key);
    this.currentSourceKey = key;
    this.showSourceDialog = false;
    promptAction.showToast({ message: '已切换源' } as ToastOptions);
  }

  /** 选择解析接口 */
  selectParse(name: string): void {
    for (const pb of this.parseList as ParseBean[]) {
      pb.isDefault = pb.name === name;
    }
    this.parseList = this.parseList.slice();
    this.showParseDialog = false;
    getApiConfig().setDefaultParseByName(name).then((): void => {}).catch((): void => {});
    promptAction.showToast({ message: '已切换解析' } as ToastOptions);
  }

  /** 返回主页 */
  goHome(): void {
    router.back();
  }

  private async cycleTheme(): Promise<void> {
    const order: ThemeMode[] = ['system', 'light', 'dark'];
    const next: ThemeMode = order[(order.indexOf(this.themeMode) + 1) % order.length];
    this.themeMode = next;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    await ThemeManager.applyMode(ctx, next);
  }

  private async cycleOrient(): Promise<void> {
    const order: OrientMode[] = ['system', 'landscape', 'portrait'];
    const next: OrientMode = order[(order.indexOf(this.orientMode) + 1) % order.length];
    this.orientMode = next;
    await OrientationManager.saveMode(next);
  }

  private async setThemeByIndex(index: number): Promise<void> {
    const order: ThemeMode[] = ['system', 'light', 'dark'];
    if (index < 0 || index >= order.length) { return; }
    const next: ThemeMode = order[index];
    this.themeMode = next;
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    await ThemeManager.applyMode(ctx, next);
  }

  private async setOrientByIndex(index: number): Promise<void> {
    const order: OrientMode[] = ['system', 'landscape', 'portrait'];
    if (index < 0 || index >= order.length) { return; }
    const next: OrientMode = order[index];
    this.orientMode = next;
    await OrientationManager.saveMode(next);
  }

  private jvmModeLabel(): string {
    if (this.jvmMode === 'jit') { return 'JIT 模式'; }
    if (this.jvmMode === 'interp') { return '解释模式'; }
    return '未选择';
  }

  private nodeModeLabel(): string {
    return this.nodeMode === 'nojit' ? '无 JIT 模式' : 'JIT 模式';
  }

  /** 设置页切换 Node.js 运行模式：写记录即可，Node 为懒加载，下次启动猫源生效（已启动则需重启应用） */
  private async onSelectNodeMode(index: number): Promise<void> {
    const target: string = index === 0 ? 'jit' : 'nojit';
    const label: string = this.nodeModeLabel();
    if (this.nodeMode === target) {
      promptAction.showToast({ message: '当前已是' + label } as ToastOptions);
      return;
    }
    const ok: boolean = await saveNodeRunMode(target);
    if (!ok) {
      promptAction.showToast({ message: 'Node.js 运行模式保存失败，请重试' } as ToastOptions);
      return;
    }
    this.nodeMode = target;
    this.refreshAboutDiag();
    const nodeRunning: boolean = getCatVodNodeRuntime().isStarted();
    const message: string = nodeRunning
      ? '已切换为' + this.nodeModeLabel() + '。Node.js 已在运行，需重启应用后生效。'
      : '已切换为' + this.nodeModeLabel() + '，下次启动猫源时生效。';
    promptAction.showToast({ message: message, duration: 3000 } as ToastOptions);
  }

  /** 设置页切换 JVM 运行模式：写记录后自动重启；JIT 试用崩溃时下次启动自动回落解释模式 */
  private async onSelectJvmMode(index: number): Promise<void> {
    const target: string = index === 0 ? 'jit' : 'interp';
    const label: string = target === 'jit' ? 'JIT 模式' : '解释模式';
    if (this.jvmMode === target) {
      promptAction.showToast({ message: '当前已是' + label } as ToastOptions);
      return;
    }
    const ok: boolean = await setRecordedJvmMode(target);
    if (!ok) {
      promptAction.showToast({ message: '运行模式保存失败，请重试' } as ToastOptions);
      return;
    }
    this.jvmMode = target;
    const message: string = target === 'jit'
      ? '已切换为 JIT 模式，应用即将自动重启生效。\n如果闪退，下次启动会自动切回解释模式；也可在启动弹窗选择「解释模式」。'
      : '已切换为解释模式，应用即将自动重启生效。';
    promptAction.showToast({ message: message, duration: 3000 } as ToastOptions);
    // 标记为预期重启，避免新进程把这次主动重启误判为 JIT 闪退
    await markJvmRestartExpected();
    // 留出提示时间后自动重启，JVM 是进程级单例，必须重建进程才能切换启动参数
    setTimeout((): void => { this.restartAppForModeSwitch(); }, 2500);
  }

  /** 复用清数据流程的重启方式，切换运行模式后重建进程 */
  private restartAppForModeSwitch(): void {
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const want: Want = {
        bundleName: ctx.abilityInfo.bundleName,
        abilityName: ctx.abilityInfo.name
      };
      ctx.getApplicationContext().restartApp(want);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'restartApp(mode switch) failed: %{public}s', formatError(e));
      try {
        (this.getUIContext().getHostContext() as common.UIAbilityContext).terminateSelf();
      } catch (_eTerm) {}
    }
  }

  private applyDanmakuFontSize(): void {
    const n: number = Number(this.danmakuFontSizeInput.trim());
    if (!(n >= 12 && n <= 72)) {
      promptAction.showToast({ message: '请输入 12-72 之间的数字' });
      return;
    }
    this.danmakuFontSize = Math.round(n);
    this.danmakuFontSizeInput = String(this.danmakuFontSize);
    PreferencesUtil.put('danmaku_font_size', this.danmakuFontSizeInput).catch((): void => {});
    promptAction.showToast({ message: '弹幕字号已保存' });
  }

  private danmakuOpacityLabel(): string {
    return Math.round(this.danmakuOpacity * 100) + '%';
  }

  private danmakuSpeedLabel(): string {
    if (this.danmakuSpeed < 0.9) return '慢';
    if (this.danmakuSpeed > 1.1) return '快';
    return '标准';
  }

  private danmakuAreaLabel(): string {
    const labels: string[] = ['1/4', '1/3', '1/2', '3/4', '全部'];
    const vals: number[] = [0.25, 0.33, 0.5, 0.75, 1];
    let best: number = 0;
    for (let i: number = 1; i < vals.length; i++) {
      if (Math.abs(vals[i] - this.danmakuArea) < Math.abs(vals[best] - this.danmakuArea)) best = i;
    }
    return labels[best];
  }

  private materialShiftLabel(): string {
    if (this.materialShift > 0) { return '更厚'; }
    if (this.materialShift < 0) { return '更薄'; }
    return '标准';
  }

  private materialShiftIndex(): number {
    return this.materialShift + 1;
  }

  private async setMaterialShiftByIndex(index: number): Promise<void> {
    this.materialShift = index - 1;
    await this.saveMaterialConfig();
  }

  private async saveMaterialConfig(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const cfg: MaterialGlobalConfig = new MaterialGlobalConfig(
      this.materialEnabled, this.materialShift, this.materialDarkGlass, this.materialLowPower);
    await MaterialPrefs.save(ctx, cfg);
    this.materialDiag = ImmersiveMaterialConfig.diagnoseSummary();
  }

  /** 保存 GitHub 镜像站点列表（一行一个，过滤空行与重复） */
  private saveMirrorSites(): void {
    const kept: string[] = [];
    for (const line of this.mirrorSitesInput.split(/[\r\n]+/)) {
      const s: string = line.trim();
      if (s.length === 0) continue;
      if (kept.indexOf(s) < 0) kept.push(s);
    }
    const value: string = kept.join('\n');
    this.mirrorSites = value;
    this.mirrorSitesInput = value;
    PreferencesUtil.put('mirror_sites', value).then((): void => {
      resetHostBreakers();
      getCatVodNodeRuntime().writeMirrorConfig();
    }).catch((): void => {});
    this.showMirrorDialog = false;
    promptAction.showToast({ message: '已保存 ' + kept.length + ' 个镜像站点' } as ToastOptions);
  }

  /** 非视频类线路不支持提示文案（最多列出前 3 条名称） */
  private unsupportedLineHint(names: string[]): string {
    if (names.length === 0) return '';
    const shown: string[] = names.slice(0, 3);
    const more: string = names.length > 3 ? ' 等 ' + names.length + ' 条' : '';
    return '非视频类线路不支持，已跳过：' + shown.join('、') + more;
  }

  /** 统一解析海阔输入：云口令 / base64 口令 / 全部 ￥xxx￥ 导入协议 / rule.json / 已导入的 hiker:<key> */
  private async importHikerInput(text: string): Promise<HikerImportResult> {
    const input: string = normalizeConfigAddress(text);
    // 云口令与全部 ￥xxx￥ / @import=js: 导入协议统一走 importHikerCloudCode：
    // URL 型口令先拉取，合集索引再逐个展开，非规则协议明确提示原因
    if (/^云[56]oooole\//i.test(input) || detectHikerImportProtocol(input).kind.length > 0) {
      return await importHikerCloudCode(input);
    }
    if (/^hiker:[0-9a-f]{16}$/i.test(input)) {
      const found: HikerIndexEntry | undefined = loadHikerIndex().find(
        (e: HikerIndexEntry): boolean => e.key === input.toLowerCase());
      if (found === undefined) {
        return { ok: false, imported: [], skipped: 0, error: '未找到该海阔规则，请先导入云口令或 rule.json' };
      }
      if (!isHikerRuleKeySupported(found.key)) {
        return {
          ok: false, imported: [], skipped: 0, unsupported: [found.name],
          error: '非视频类线路不支持（仅支持视频/音频类海阔规则）：' + found.name
        };
      }
      return { ok: true, imported: [found.name], keys: [found.key], skipped: 0, error: '' };
    }
    return importHikerRuleText(input);
  }

  /** 激活独立海阔线路：仅呈现该规则源，不与 TVBox / 猫源混合 */
  private async activateHikerLine(key: string): Promise<void> {
    if (!isHikerRuleKeySupported(key)) {
      promptAction.showToast({ message: '非视频类线路不支持' } as ToastOptions);
      return;
    }
    // 通知首页立即清掉旧源数据并进入 loading，避免等待海阔规则加载期间误读老数据
    AppStorage.setOrCreate<boolean>('hiker_line_switching', true);
    this.loading = true;
    this.showRuntimeDialog = true;
    this.waitingText = '正在切换海阔独立线路…';
    this.startLoadTicker();
    try {
      const ok: boolean = await getApiConfig().loadHikerLine(key);
      if (!ok) {
        promptAction.showToast({ message: '海阔规则不可用，请重新导入' } as ToastOptions);
        return;
      }
      this.configUrl = key;
      this.inputConfigUrl = key;
      this.activeLineKind = LINE_KIND_HIKER;
      this.activeHikerKey = key;
      const cfg = getApiConfig();
      this.sourceList = cfg.getSources();
      this.currentSourceKey = cfg.getHomeSourceKey();
      this.filterNonVideo = cfg.isFilterNonVideo();
      this.emptyKeysCount = cfg.getEmptySourceKeys().length;
      this.loadHint = '';
      this.showConfigUrlDialog = false;
      this.showHistoryDialog = false;
      AppStorage.setOrCreate<number>('runtime_version', Date.now());
      hilog.info(0x0001, 'YSC', 'activateHikerLine key=%{public}s sources=%{public}d',
        key, this.sourceList.length);
      promptAction.showToast({ message: '已切换至海阔独立线路：' + this.lineDisplayName(key) } as ToastOptions);
    } finally {
      AppStorage.setOrCreate<boolean>('hiker_line_switching', false);
      this.loading = false;
      this.stopLoadTicker();
      this.showRuntimeDialog = false;
    }
  }

  /** 配置地址弹窗：批量导入粘贴的全部海阔口令（云口令 / ￥xxx￥ 协议 / @import=js:），一次加入独立线路并自动去重，不切换当前播放线路 */
  private async batchImportHikerCodes(): Promise<void> {
    if (this.hikerBatchImporting) return;
    const raw: string = this.inputConfigUrl;
    const codes: number = extractHikerImportEntries(raw).length;
    if (codes === 0) {
      this.inputUrlHint = '未识别到海阔口令：支持 云5oooole/<id>、云6oooole/xxxxxx/<id>、￥home_rule_url￥URL 等 ￥xxx￥ 导入协议（支持多行）';
      promptAction.showToast({ message: this.inputUrlHint } as ToastOptions);
      return;
    }
    this.hikerBatchImporting = true;
    this.hikerBatchProgress = '正在导入 0/' + codes + ' 条…';
    try {
      const r: HikerBatchImportResult = await batchImportHikerCloudCodes(raw,
        (done: number, total: number): void => {
          this.hikerBatchProgress = '正在导入 ' + done + '/' + total + ' 条…';
        });
      this.hikerBatchProgress = '';
      if (r.imported.length > 0 || r.duplicates.length > 0) {
        this.setConfigLines(this.mergeHikerLines(this.configLines));
        await saveConfigLines(this.configLines);
        this.historyList = this.configLines.map((l: ConfigLine): string => l.url);
        this.historyEditList = this.historyList.slice();
        const parts: string[] = [];
        if (r.imported.length > 0) parts.push('新增 ' + r.imported.length + ' 条');
        if (r.duplicates.length > 0) parts.push('跳过重复 ' + r.duplicates.length + ' 条');
        if (r.unsupported.length > 0) parts.push('非视频类 ' + r.unsupported.length + ' 条不支持（未写入线路）');
        if (r.failed.length > 0) parts.push('失败 ' + r.failed.length + ' 条');
        const msg: string = '批量导入完成：' + parts.join('、');
        this.inputUrlHint = msg + (r.unsupported.length > 0
          ? '（' + this.unsupportedLineHint(r.unsupported) + '）' : '') + (r.failed.length > 0
          ? '（首条失败：' + r.failed[0].code + ' ' + r.failed[0].reason + '）' : '');
        promptAction.showToast({ message: msg } as ToastOptions);
        hilog.info(0x0001, 'YSC', 'batchImportHikerCodes total=%{public}d imported=%{public}d dup=%{public}d unsupported=%{public}d fail=%{public}d',
          r.total, r.imported.length, r.duplicates.length, r.unsupported.length, r.failed.length);
      } else {
        this.inputUrlHint = r.unsupported.length > 0
          ? this.unsupportedLineHint(r.unsupported) : ('批量导入失败：' + r.error);
        promptAction.showToast({ message: this.inputUrlHint, duration: 4000 } as ToastOptions);
      }
    } catch (e) {
      this.hikerBatchProgress = '';
      this.inputUrlHint = '批量导入失败：' + formatError(e);
      promptAction.showToast({ message: this.inputUrlHint } as ToastOptions);
    } finally {
      this.hikerBatchImporting = false;
    }
  }

  /** 自动测速内置 GitHub 加速节点，取延迟最低的 5 个写入镜像站点配置 */
  private async autoDetectBestProxies(): Promise<void> {
    if (this.ghProxyTesting) return;
    this.ghProxyTesting = true;
    this.ghProxyTestProgress = '正在测速内置加速节点…';
    try {
      const fastest: GhProxyResult[] = await findFastestGhProxies(5,
        (done: number, total: number, ok: number): void => {
          this.ghProxyTestProgress = '测速 ' + done + '/' + total + '，可用 ' + ok + ' 个';
        });
      if (fastest.length === 0) {
        this.ghProxyTestProgress = '';
        promptAction.showToast({ message: '未测到可用节点，已保留原配置' } as ToastOptions);
        return;
      }
      const sites: string[] = fastest.map((r: GhProxyResult): string => r.prefix);
      const value: string = sites.join('\n');
      this.mirrorSites = value;
      this.mirrorSitesInput = value;
      this.mirrorEnabled = true;
      await PreferencesUtil.put('mirror_sites', value);
      await PreferencesUtil.putBool('mirror_enabled', true);
      resetHostBreakers();
      getCatVodNodeRuntime().writeMirrorConfig();
      const first: string = fastest[0].prefix.replace('https://', '').replace(/\/$/, '');
      this.ghProxyTestProgress = '已写入 ' + fastest.length + ' 个最佳节点，最快 ' + first + ' ' + fastest[0].latencyMs + 'ms';
      promptAction.showToast({ message: '已写入 ' + fastest.length + ' 个最佳节点' } as ToastOptions);
    } catch (e) {
      this.ghProxyTestProgress = '';
      promptAction.showToast({ message: '测速失败：' + formatError(e) } as ToastOptions);
    } finally {
      this.ghProxyTesting = false;
    }
  }

  // ---------------------------------------------------------------- 备份还原
  private backupTip(message: string): void {
    try { promptAction.showToast({ message: message } as ToastOptions); } catch (_e) {}
  }

  private async doLocalBackup(): Promise<void> {
    try {
      const path: string = await BackupService.backupToLocal();
      this.backupTip('本地备份完成：' + path);
    } catch (e) {
      this.backupTip('本地备份失败：' + formatError(e));
    }
  }

  private async doLocalRestore(): Promise<void> {
    try {
      await BackupService.restoreFromLocal();
      this.backupTip('本地还原完成，请重启应用');
    } catch (e) {
      this.backupTip('本地还原失败：' + formatError(e));
    }
  }

  private async doWebDavBackup(): Promise<void> {
    try {
      await BackupService.backupToWebDav({});
      this.backupTip('WebDAV 备份完成');
    } catch (e) {
      this.backupTip('WebDAV 备份失败：' + formatError(e));
    }
  }

  private async doWebDavRestore(): Promise<void> {
    try {
      await BackupService.restoreFromWebDav({});
      this.backupTip('WebDAV 还原完成，请重启应用');
    } catch (e) {
      this.backupTip('WebDAV 还原失败：' + formatError(e));
    }
  }

  private setBackupIntervalByIndex(index: number): void {
    const hoursList: number[] = [6, 12, 24, 48, 72];
    this.backupIntervalHours = hoursList[index];
    BackupService.setSchedule(this.backupScheduleEnabled, this.backupIntervalHours).catch((): void => {});
  }

  private setBackupTargetByIndex(index: number): void {
    const targets: BackupTarget[] = ['local', 'webdav', 'both'];
    this.backupTarget = targets[index];
    BackupService.setBackupTarget(targets[index]).catch((): void => {});
  }

  // 分组卡片内的一行：主标题 + 副标题 + 右侧(胶囊下拉 / 箭头)
  @Builder
  SettingRow(p: NavRowParam) {
    Row() {
      Column({ space: 3 }) {
        Text(p.label)
          .fontSize(DS.bodyFont(this.bp))
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (p.subtitle.length > 0) {
          Text(p.subtitle)
            .fontSize(DS.smallFont(this.bp))
            .fontColor(Palette.textSecondary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (p.isPill) {
        Row() {
          Text(p.value)
            .fontSize(DS.smallFont(this.bp))
            .fontColor(Palette.textPrimary(this.isDark))
            .maxLines(1)
          SymbolGlyph($r('sys.symbol.chevron_down'))
            .fontSize(14)
            .fontColor([Palette.textSecondary(this.isDark)])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .margin({ left: 6 })
        }
        .padding({ left: 14, right: 14, top: 7, bottom: 7 })
        .backgroundColor($r('app.color.comp_background_chip'))
        .borderRadius(16)
      } else {
        Row({ space: 6 }) {
          Text(p.value)
            .fontSize(DS.smallFont(this.bp))
            .fontColor(Palette.textSecondary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.End)
            .layoutWeight(1)
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(16)
            .fontColor([Palette.textTertiary(this.isDark)])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(isWide(this.bp) ? 260 : 150)
        .justifyContent(FlexAlign.End)
      }
    }
    .width('100%')
    .height(DS.settingRowHeight(this.bp))
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
    .clickEffect({ level: ClickEffectLevel.LIGHT })
    .accessibilityDescription(p.label + (p.value.length > 0 ? '，当前：' + p.value : ''))
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .onClick(() => p.action())
  }

  @Builder
  AboutRow() {
    Row() {
      Text('版本')
        .fontSize(DS.bodyFont(this.bp))
        .fontColor(Palette.textPrimary(this.isDark))
        .maxLines(1)
        .layoutWeight(1)
      Text(this.appVersion)
        .fontSize(DS.bodyFont(this.bp))
        .fontColor(Palette.textSecondary(this.isDark))
        .maxLines(1)
    }
    .width('100%')
    .height(DS.settingRowHeight(this.bp))
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
  }

  // 带右侧 Toggle 开关的设置行
  @Builder
  SettingToggleRow(p: ToggleRowParam) {
    Row() {
      Column({ space: 3 }) {
        Text(p.label)
          .fontSize(DS.bodyFont(this.bp))
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (p.subtitle.length > 0) {
          Text(p.subtitle)
            .fontSize(DS.smallFont(this.bp))
            .fontColor(Palette.textSecondary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Toggle({ type: ToggleType.Switch, isOn: p.isOn })
        .systemMaterial(materialFor(GlassScene.FLOATING_PILL, this.materialRevision))
        .selectedColor(Palette.accentFill())
        .switchPointColor($r('app.color.font_on_brand'))
        .onChange((v: boolean): void => { p.onChange(v); })
    }
    .width('100%')
    .height(DS.settingRowHeight(this.bp))
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
    .clickEffect({ level: ClickEffectLevel.LIGHT })
    .accessibilityDescription(p.label + '，当前：' + (p.isOn ? '已开启' : '已关闭'))
    .accessibilityRole(AccessibilityRoleType.BUTTON)
  }

  // 带下拉菜单选择的设置行（点击弹出选项）
  @Builder
  SettingSelectRow(p: SelectRowParam) {
    Row() {
      Column({ space: 3 }) {
        Text(p.label)
          .fontSize(DS.bodyFont(this.bp))
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (p.subtitle.length > 0) {
          Text(p.subtitle)
            .fontSize(DS.smallFont(this.bp))
            .fontColor(Palette.textSecondary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Row() {
        Text(p.value)
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(14)
          .fontColor([Palette.textSecondary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .margin({ left: 6 })
      }
      .padding({ left: 14, right: 14, top: 7, bottom: 7 })
      .backgroundColor($r('app.color.comp_background_chip'))
      .borderRadius(16)
      .clickEffect({ level: ClickEffectLevel.LIGHT })
      .bindMenu(this.buildMenuElements(p.options, p.value, p.onSelect), { systemMaterial: materialFor(GlassScene.POPUP_MENU, this.materialRevision) })
    }
    .width('100%')
    .height(DS.settingRowHeight(this.bp))
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
    .clickEffect({ level: ClickEffectLevel.LIGHT })
    .accessibilityDescription(p.label + (p.value.length > 0 ? '，当前：' + p.value : ''))
    .accessibilityRole(AccessibilityRoleType.BUTTON)
  }

  /** 设置页左右滑动：跟手位移 + 松手动画切换 Tab */
  private onSettingsSwipeUpdate(offsetX: number): void {
    this.swipeDx = Math.max(-100, Math.min(100, offsetX * 0.35));
  }

  private onSwipeEnd(offsetX: number): void {
    const dx: number = offsetX;
    let next: number = this.settingsTab;
    if (dx <= -60) { next = this.settingsTab + 1; }
    else if (dx >= 60) { next = this.settingsTab - 1; }
    animateTo({ duration: 220, curve: Curve.EaseOut }, (): void => {
      this.swipeDx = 0;
      if (next >= 0 && next <= SETTINGS_TAB_MAX) {
        this.settingsTab = next;
        this.ensureSettingsTabVisible(next);
      }
    });
  }

  /** 顶部标签左对齐排列，仅当目标标签不在可视区时才最小幅度滚动，避免首标签居中留出大片空白 */
  private ensureSettingsTabVisible(index: number): void {
    try {
      this.settingsTabScroller.scrollToIndex(index, true, ScrollAlign.AUTO);
    } catch (_e) {}
  }

  /** 标签宽度按最长 4 字标签自适应，收紧标签之间的间隔 */
  private settingsTabWidth(): number {
    return DS.categoryFont(this.bp) * 4 + 12;
  }

  @Builder
  SettingsTabBar() {
    List({ space: 0, scroller: this.settingsTabScroller }) {
      ForEach(SETTINGS_TABS, (label: string, index: number) => {
        ListItem() {
          Column() {
            Text(label)
              .fontSize(DS.categoryFont(this.bp))
              .fontColor(index === this.settingsTab ? Palette.accent() : Palette.textSecondary(this.isDark))
              .fontWeight(index === this.settingsTab ? FontWeight.Medium : FontWeight.Normal)
              .maxLines(1)
            Row()
              .width(index === this.settingsTab ? DS.indicatorWidth : 0)
              .height(DS.indicatorHeight)
              .borderRadius(DS.indicatorHeight / 2)
              .backgroundColor(Palette.accentFill())
              .margin({ top: 6 })
          }
          .width(this.settingsTabWidth())
          .height(48)
          .justifyContent(FlexAlign.Center)
          .padding({ top: 6, bottom: 6 })
          .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
          .accessibilityDescription(label)
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
          .onClick(() => {
            this.settingsTab = index;
            this.ensureSettingsTabVisible(index);
          })
        }
      }, (label: string, index: number): string => 'settab_' + label)
    }
    .listDirection(Axis.Horizontal)
    .alignListItem(ListItemAlign.Center)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .width('100%')
    .height(48)
    .padding({ left: 20, right: 20 })
    .border({ width: { bottom: 0.5 }, color: Palette.glassBorder(this.isDark) })
    .margin({ bottom: 4 })
  }

  private copyText(text: string, tip: string): void {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        promptAction.showToast({ message: tip });
      }).catch(() => {
        promptAction.showToast({ message: '复制失败' });
      });
    } catch (e) {
      promptAction.showToast({ message: '复制失败' });
    }
  }

  private safeCspKey(key: string): string {
    let out: string = '';
    for (let i: number = 0; i < key.length; i++) {
      const c: string = key.charAt(i);
      if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
          (c >= '0' && c <= '9') || c === '_' || c === '-') { out += c; }
      else { out += '_'; }
    }
    return out;
  }

  private refreshDiag(): void {
    this.diagRecords = getSourceRecords(this.diagSourceKey, 30);
    this.diagSummary = summarize(this.diagSourceKey);
  }

  /** 精准清除引擎派生产物（保留配置/历史/收藏），清完提示重启 */
  private confirmClearEngineCaches(): void {
    promptAction.showDialog({
      title: '重置引擎缓存',
      message: '清除 JVM 日志、Guard 规则与中间产物（不删除配置、历史、收藏）。\n清完后请重启应用生效。',
      buttons: [{ text: '取消', color: $r('app.color.dialog_action_secondary') }, { text: '清除', color: $r('app.color.dialog_action_primary') }]
    }).then((r): void => {
      if (r.index !== 1) return;
      const res = clearEngineCaches();
      promptAction.showToast({ message: res.ok ? '已清除 ' + res.removed + ' 项，请重启应用' : '清除失败：未获取到应用目录' });
    }).catch((_e: Error): void => {});
  }

  /** 导出引擎诊断（文件大小 + JVM 日志尾部 + 内容缓存统计） */
  private showEngineDiagnostics(): void {
    let text: string = collectEngineDiagnostics();
    const cs: DataCacheStats = DataCache.stats();
    text += '\n--- 内容缓存 ---\n'
      + '档位: ' + cs.tier + ' 配置版本: ' + cs.configVersion + '\n'
      + '内存: ' + cs.memEntries + ' 项 / ' + cs.memBytes + ' 字节\n'
      + '磁盘: ' + cs.diskEntries + ' 项 / ' + cs.diskBytes + ' 字节\n'
      + '命中: ' + cs.hits + ' 未命中: ' + cs.misses + ' 淘汰: ' + cs.evictions
      + ' 落盘: ' + cs.diskWrites + ' 读盘: ' + cs.diskReads;
    if (text.length > 3000) text = text.slice(0, 3000) + '\n…（已截断）';
    promptAction.showDialog({
      title: '引擎诊断',
      message: text,
      buttons: [{ text: '关闭', color: $r('app.color.dialog_action_primary') }]
    }).catch((_e: Error): void => {});
  }

  private cacheTierLabel(): string {
    if (this.cacheTier === CACHE_TIER_OFF) return '关闭';
    if (this.cacheTier === CACHE_TIER_LIGHT) return '轻量 8MB';
    if (this.cacheTier === CACHE_TIER_WIDE) return '宽松 32MB';
    return '标准 16MB';
  }

  private refreshCacheUsage(): void {
    const cs: DataCacheStats = DataCache.stats();
    const kb: number = Math.round(cs.diskBytes / 1024);
    this.cacheUsageLabel = cs.diskEntries + ' 项 / ' + kb + ' KB';
  }

  private setCacheTierByIndex(index: number): void {
    const tiers: string[] = [CACHE_TIER_OFF, CACHE_TIER_LIGHT, CACHE_TIER_STANDARD, CACHE_TIER_WIDE];
    const next: string = tiers[index] ?? CACHE_TIER_STANDARD;
    this.cacheTier = next;
    DataCache.setTier(next).then((): void => {
      this.refreshCacheUsage();
    }).catch((): void => {});
  }

  private clearDataCache(): void {
    DataCache.clear().then((): void => {
      this.refreshCacheUsage();
      promptAction.showToast({ message: '已清除内容缓存' });
    }).catch((): void => {
      promptAction.showToast({ message: '清除内容缓存失败' });
    });
  }

  private openDiag(sourceKey?: string): void {
    const bean = (sourceKey !== undefined && sourceKey.length > 0)
      ? getApiConfig().getSource(sourceKey)
      : getApiConfig().getHomeSource();
    this.diagSourceKey = bean !== null ? bean.key : '';
    this.isCspSource = bean !== null && bean.api.startsWith('csp_');
    this.cspEntry = PreferencesUtil.getSync('csp_entry_' + this.safeCspKey(this.diagSourceKey), '');
    this.refreshDiag();
    this.showDiagDialog = true;
  }

  /** 汇总每个源最近一次解析结果（走全量 keys，不受源过滤/空源过滤影响） */
  private refreshSourceStatus(): void {
    const keys: string[] = getApiConfig().getSourceKeys();
    const items: SourceStatusItem[] = [];
    for (const key of keys) {
      const bean: SourceBean | null = getApiConfig().getSource(key);
      if (bean === null) continue;
      const recs: ParseRecord[] = getSourceRecords(key, 1);
      const last: ParseRecord | null = recs.length > 0 ? recs[0] : null;
      if (this.statusOnlyFail && last !== null && last.ok) continue;
      if (this.statusOnlySuccess && (last === null || !last.ok)) continue;
      let apiKind: string = 'http';
      if (bean.api.startsWith('csp_')) {
        apiKind = 'csp/java';
      } else if (bean.api.endsWith('.js') || bean.api.includes('.js?')) {
        apiKind = 'js';
      }
      items.push({
        key: key,
        name: bean.name.length > 0 ? bean.name : key,
        api: apiKind,
        status: last === null ? '未检测' : (last.ok ? '成功' : '失败'),
        kind: last === null ? '' : (last.ok ? '' : kindLabel(last.kind)),
        message: last === null ? '' : last.message,
        costMs: last === null ? 0 : last.costMs,
        stage: this.statusBusy ? SourceStage.get(key) : ''
      });
    }
    this.statusItems = items;
    this.statusDS.setData(items);
  }

  private openStatus(): void {
    this.refreshSourceStatus();
    this.showStatusDialog = true;
  }

  /** 阶段进度文案：检测源阶段带 X/N 计数，其余阶段只显示阶段名 */
  private stageText(): string {
    // 数量统一由下方汇总文字显示，这里只显示阶段名，避免同一数字出现两次
    return this.statusStage;
  }

  /** 共 X / 已检测 X / 成功 X / 失败 X，只显示一份 */
  private statusSummaryText(): string {
    const total: number = this.statusTotal > 0 ? this.statusTotal : getApiConfig().getSourceKeys().length;
    if (this.statusDone === 0) return '共 ' + total + ' 个源，尚未检测';
    return '共 ' + total + ' 个源，已检测 ' + this.statusDone +
      ' 个，成功 ' + this.statusOk + ' 个，失败 ' + this.statusFail + ' 个';
  }

  private refreshStatusListNow(): void {
    if (this.statusRefreshTimer >= 0) {
      clearTimeout(this.statusRefreshTimer);
      this.statusRefreshTimer = -1;
    }
    this.statusDS.setData(this.statusItems.slice());
  }

  private scheduleStatusListRefresh(): void {
    if (this.statusRefreshTimer >= 0) return;
    this.statusRefreshTimer = setTimeout((): void => {
      this.statusRefreshTimer = -1;
      this.statusDS.setData(this.statusItems.slice());
    }, 120);
  }

  /** 对所有源跑 homeContent，结果写入 ParseDiagnostic（失败原因也会记录） */
  /** 单个源完成后立即更新列表对应行，不重建整个 500+ 项数组 */
  private refreshOneStatus(key: string, forceOk: boolean | null = null): void {
    const bean: SourceBean | null = getApiConfig().getSource(key);
    if (bean === null) return;
    const recs: ParseRecord[] = getSourceRecords(key, 1);
    const last: ParseRecord | null = recs.length > 0 ? recs[0] : null;
    const isOk: boolean = forceOk !== null ? forceOk : (last !== null && last.ok);
    const filteredOut: boolean = (this.statusOnlyFail && isOk) || (this.statusOnlySuccess && !isOk);
    if (filteredOut) {
      const oldIdx: number = this.statusItems.findIndex((it: SourceStatusItem): boolean => it.key === key);
      if (oldIdx >= 0) {
        const trimmed: SourceStatusItem[] = this.statusItems.slice();
        trimmed.splice(oldIdx, 1);
        this.statusItems = trimmed;
        this.statusDS.setData(trimmed);
      }
      return;
    }
    let apiKind: string = 'http';
    if (bean.api.startsWith('csp_')) {
      apiKind = 'csp/java';
    } else if (bean.api.endsWith('.js') || bean.api.includes('.js?')) {
      apiKind = 'js';
    }
    const item: SourceStatusItem = {
      key: key,
      name: bean.name.length > 0 ? bean.name : key,
      api: apiKind,
      status: forceOk !== null ? (forceOk ? '成功' : '失败') : (last === null ? '未检测' : (last.ok ? '成功' : '失败')),
      // 失败原因要透出真实诊断（超时/403/DNS/格式），不能一律写「空源」
      kind: forceOk !== null
        ? (forceOk ? '' : (last !== null && !last.ok ? kindLabel(last.kind) : '空源'))
        : (last === null ? '' : (last.ok ? '' : kindLabel(last.kind))),
      message: forceOk !== null
        ? (forceOk ? '' : (last !== null && last.message.length > 0 ? last.message : '未解析出视频'))
        : (last === null ? '' : last.message),
      costMs: last === null ? 0 : last.costMs,
      stage: this.statusBusy ? SourceStage.get(key) : ''
    };
    const idx: number = this.statusItems.findIndex((it: SourceStatusItem): boolean => it.key === key);
    if (idx >= 0) {
      this.statusItems[idx] = item;
      this.scheduleStatusListRefresh();
    } else {
      // 过滤视图（仅看成功/仅看失败）下，新进入该集合的行也必须补进列表
      this.statusItems.push(item);
      this.scheduleStatusListRefresh();
    }
  }

  /** 检测中实时阶段回调：只改该行的 stage 字段，不重建整个列表 */
  private onSourceStageUpdate(key: string, stage: string): void {
    if (!this.statusBusy) { return; }
    const idx: number = this.statusItems.findIndex((it: SourceStatusItem): boolean => it.key === key);
    if (idx < 0) { return; }
    const old: SourceStatusItem = this.statusItems[idx];
    const item: SourceStatusItem = {
      key: old.key, name: old.name, api: old.api, status: old.status,
      kind: old.kind, message: old.message, costMs: old.costMs, stage: stage
    };
    this.statusItems[idx] = item;
    this.scheduleStatusListRefresh();
  }

  /** 并发扫描：8 个 worker 共享游标，每完成一个立即刷新该行 */
  /** 重新生成 csp_*Guard 规则并注册到运行时表 */
  onGuardPreparing(): void {
    this.guardPrepareMsg = this.guardRulePreparing
      ? (AppStorage.get<string>('guardRulePrepareMsg') ?? '正在解析 Guard 规则…')
      : '';
  }

  /**
   * 刷新「外部规则文件」状态摘要（设置页显示）。
   */
  /** 关于页显示的诊断数据，全部取运行时真实值（不是写死的占位数字） */
  private refreshAboutDiag(): void {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const config = getApiConfig();
      this.aboutDiag = '版本: ' + this.appVersion +
        '\n源: ' + config.getSourceKeys().length + ' 个（可用 ' + config.getSources().length + '）' +
        '\n解析: ' + config.getParseBeanList().length + ' 个' +
        '\n方向: ' + OrientationManager.modeLabel(this.orientMode) +
        '\nJVM 模式: ' + (AppStorage.get<string>('jvmRunMode') ?? '读取中…') +
        '\nJVM 状态: ' + (isJvmStarted() ? '已启动' : '未启动') +
        '\nJVM RWX 探测: ' + (AppStorage.get<string>('jvmProbe') ?? '未探测') +
        '\nNode.js 模式: ' + this.nodeModeLabel() +
        '\nNode.js 状态: ' + (getCatVodNodeRuntime().isStarted() ? '已启动' : '未启动（懒加载）') +
        '\nCPython 模式: ' + pythonModeLabel() +
        '\nCPython 状态: ' + (isPythonNativeStarted() ? '已启动' : '未启动（懒加载）') +
        '\njar 转换: Go 原生 (javajive)' +
        '\n数据目录: ' + ctx.filesDir;
    } catch (e) {
      this.aboutDiag = '读取诊断数据失败: ' + formatError(e);
    }
  }

  /** 导出诊断信息：版本/源/解析/方向/每源解析汇总/Guard 规则状态 */
  private async exportDiagnostics(): Promise<void> {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const config = getApiConfig();
      const keys: string[] = config.getSourceKeys();
      const lines: string[] = [];
      lines.push('鸿视 诊断信息');
      lines.push('导出时间: ' + new Date().toLocaleString());
      lines.push('版本: ' + this.appVersion);
      lines.push('源总数: ' + keys.length + '，可用: ' + config.getSources().length);
      lines.push('解析数量: ' + config.getParseBeanList().length);
      lines.push('方向设置: ' + OrientationManager.modeLabel(this.orientMode));
      lines.push('JVM 模式: ' + (AppStorage.get<string>('jvmRunMode') ?? '未知'));
      lines.push('JVM 状态: ' + (isJvmStarted() ? '已启动' : '未启动'));
      lines.push('JVM RWX 探测: ' + (AppStorage.get<string>('jvmProbe') ?? '未探测'));
      lines.push('Node.js 模式: ' + this.nodeModeLabel());
      lines.push('Node.js 状态: ' + (getCatVodNodeRuntime().isStarted() ? '已启动' : '未启动（懒加载）'));
      lines.push('CPython 模式: ' + pythonModeLabel());
      lines.push('CPython 状态: ' + (isPythonNativeStarted() ? '已启动' : '未启动（懒加载）'));
      lines.push('jar 转换: Go 原生 (javajive, MIT)');
      lines.push('数据目录: ' + ctx.filesDir);
      lines.push('配置地址: ' + this.configUrl);
      lines.push('当前源: ' + this.currentSourceKey);
      lines.push('Guard 规则: ' + this.guardRuleInfo);
      lines.push('');
      lines.push('各源解析诊断（最近 80 个）:');
      for (let i: number = 0; i < keys.length && i < 80; i++) {
        lines.push('  ' + keys[i] + ' — ' + summarize(keys[i]));
      }
      const dp = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSaveOptions();
      opt.newFileNames = ['hongshi_diag'];
      opt.fileSuffixChoices = ['文本文件|txt'];
      const uris: string[] = await dp.save(opt);
      const uri: string = this.pickRuleFileUri(uris);
      if (uri.length === 0) return;
      const ok: boolean = writeRuleTextToUri(uri, lines.join('\n'));
      promptAction.showToast({ message: ok ? '已导出诊断信息' : '导出写入失败' });
    } catch (e) {
      promptAction.showToast({ message: '导出异常: ' + formatError(e) });
    }
  }

  private refreshGuardRuleInfo(): void {
    try {
      const sum: GuardRuleSummary = getRuleSummary(getContext(this).filesDir);
      if (sum.userCount > 0) {
        this.guardRuleInfo = `外部规则 ${sum.userCount} 条（${sum.files.join('、')}）`;
      } else {
        this.guardRuleInfo = '当前没有外部规则文件，用的是内置 + 自动生成的规则';
      }
    } catch (e) {
      this.guardRuleInfo = '读取状态失败: ' + formatError(e);
    }
  }

  /** 摘取 picker 选择结果里的第一个 uri */
  private pickRuleFileUri(uris: string[]): string {
    if (!uris || uris.length === 0) return '';
    return uris[0];
  }

  /**
   * 导入规则文件：选一个 .json → 校验 → 落盘 filesDir/guard_rules.json → 立即注册生效。
   * 校验不过的条目会被跳过并列出原因，坏条目不影响其余规则。
   */
  private async importGuardRuleFile(): Promise<void> {
    if (this.guardRuleBusy) return;
    this.guardRuleBusy = true;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const dp = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.fileSuffixFilters = ['.json'];
      const uris: string[] = await dp.select(opt);
      const uri: string = this.pickRuleFileUri(uris);
      if (uri.length === 0) return;
      const text: string = readRuleTextFromUri(uri);
      if (text.length === 0) {
        promptAction.showToast({ message: '文件读取失败或内容为空' });
        return;
      }
      const r: GuardRuleStoreResult = saveUserRules(ctx.filesDir, text);
      this.refreshGuardRuleInfo();
      const lines: string[] = [];
      if (r.ok && r.count > 0) {
        lines.push(`已导入，当前生效 ${r.count} 条规则`);
        // 规则变更后清 spider 缓存，否则之前缓存的 CspSpider 不会升级为 GuardRuleSpider
        getApiConfig().clearAllSpiders();
        promptAction.showToast({ message: `导入成功：${r.count} 条规则已生效` });
      } else {
        lines.push('导入失败');
        promptAction.showToast({ message: '导入失败，详见规则说明' });
      }
      for (const e of r.errors.slice(0, 10)) lines.push('· ' + e);
      this.guardRegenMsg = lines.join('\n');
    } catch (e) {
      this.guardRegenMsg = '导入异常: ' + formatError(e);
      promptAction.showToast({ message: '导入异常' });
    } finally {
      this.guardRuleBusy = false;
    }
  }

  /** 导出当前外部规则到用户选的 .json 文件，便于备份/分享给别人 */
  private async exportGuardRules(): Promise<void> {
    if (this.guardRuleBusy) return;
    this.guardRuleBusy = true;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const sum: GuardRuleSummary = getRuleSummary(ctx.filesDir);
      if (sum.userCount === 0) {
        promptAction.showToast({ message: '当前没有外部规则可导出' });
        return;
      }
      const text: string = exportUserRules(ctx.filesDir);
      const dp = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSaveOptions();
      opt.newFileNames = ['guard_rules.json'];
      const uris: string[] = await dp.save(opt);
      const uri: string = this.pickRuleFileUri(uris);
      if (uri.length === 0) return;
      const ok: boolean = writeRuleTextToUri(uri, text);
      promptAction.showToast({ message: ok ? '已导出规则文件' : '导出写入失败' });
      if (ok) this.guardRegenMsg = `已导出 ${sum.userCount} 条规则到所选文件`;
    } catch (e) {
      promptAction.showToast({ message: '导出异常: ' + formatError(e) });
    } finally {
      this.guardRuleBusy = false;
    }
  }

  /** 清空外部规则，回到内置 + 运行时自动生成两层 */
  private clearGuardRules(): void {
    if (this.guardRuleBusy) return;
    const ctx = getContext(this);
    const ok: boolean = clearUserRules(ctx.filesDir);
    this.refreshGuardRuleInfo();
    this.guardRegenMsg = ok ? '已清空外部规则，改用内置规则' : '清空时有文件删除失败';
    promptAction.showToast({ message: ok ? '已清空外部规则' : '部分文件删除失败' });
  }

  private async regenGuardRules(): Promise<void> {
    if (this.guardRegenBusy) return;
    this.guardRegenBusy = true;
    this.guardRegenMsg = '正在下载 jar 并解析…';
    try {
      const ctx = getContext(this);
      const dir = ctx.filesDir + '/guard_auto';
      // 不能用 getSources()——它按"隐藏空源"过滤，Guard 源早被判成空源，
      // 传进去就是空列表，生成 0 条。必须遍历全部源（与 ensureGuardRules 一致）。
      const allSources: SourceBean[] = [];
      for (const k of getApiConfig().getSourceKeys()) {
        const sb: SourceBean | null = getApiConfig().getSource(k);
        if (sb !== null) allSources.push(sb);
      }
      const r = await regenerateAllGuardRules(allSources, dir, ctx.filesDir);
      const lines: string[] = [];
      lines.push(`生成 ${r.generated} 条规则`);
      if (r.failed.length > 0) {
        lines.push(`失败 ${r.failed.length} 项：`);
        for (const f of r.failed.slice(0, 5)) lines.push('· ' + f);
      }
      this.guardRegenMsg = lines.join('\n');
      promptAction.showToast({
        message: r.ok ? `已生成 ${r.generated} 条 Guard 规则` : '生成失败，详见下方说明'
      });
    } catch (e) {
      this.guardRegenMsg = '生成异常: ' + String(e);
      promptAction.showToast({ message: '生成异常' });
    } finally {
      this.guardRegenBusy = false;
    }
  }

  /**
   * 后台准备 Guard 规则：不阻塞当前检测，就绪后补测 Guard 源。
   *
   * 首次运行要下载 jar（约 1MB）+ 解密 + 抽 DEX + 探测站点，之后 jar 走缓存、
   * 规则走持久化，冷启动直接读回，几乎无耗时。
   */
  private startGuardPrepare(guardKeys: string[]): void {
    if (this.guardPreparing) { return; }
    this.guardPreparing = true;
    // 先把这些源标成「等待规则」，避免它们在状态列表里保持上一轮的失败
    for (const k of guardKeys) {
      this.refreshOneStatus(k, false);
    }
    this.guardPrepareText = `后台解析 ${guardKeys.length} 个 Guard 源规则…`;
    hilog.info(0x0001, 'YSC', 'Guard 源 %{public}d 个，后台准备规则', guardKeys.length);
    (async (): Promise<void> => {
      try {
        const ctx = getContext(this) as common.UIAbilityContext;
        if (ctx === undefined || ctx === null) { return; }
        const generated: boolean = await getApiConfig().ensureGuardRules(ctx.filesDir);
        this.guardPrepareText = '';
        hilog.info(0x0001, 'YSC', 'Guard 规则准备结束, 有新规则=%{public}s', generated ? 'true' : 'false');
        if (generated) {
          // 规则就绪，补测这些源
          await this.scanKeys(guardKeys, true);
        }
      } catch (e) {
        this.guardPrepareText = '';
        hilog.error(0x0001, 'YSC', 'Guard 规则准备失败: %{public}s', formatError(e));
      } finally {
        this.guardPreparing = false;
      }
    })();
  }

  /**
   * 全源检测 —— 单一有序流水线（导入源后的统一入口）：
   *   阶段 0：准备 Guard 规则（缺规则时下载 jar+解密+探测，进度可见）；
   *   阶段 1：规则就绪后一次性检测所有源（不再分普通/Guard 两批，无状态跳变）；
   *   阶段 2：统一写入空源集合 + 选首页 + 刷新列表；结果面板停留，不自动关闭。
   *
   * 旧实现先测普通源、后台补规则再补测 Guard 源，导致「满屏红→补测变绿」
   * 的状态跳变，且两批结果互相覆盖 emptySourceKeys，用户体感就是"没生效"。
   */
  private isSiteCooling(key: string): boolean {
    const st = this.siteBreakerState.get(key);
    return st !== undefined && st.openUntil > Date.now();
  }

  private recordSiteSuccess(key: string): void {
    this.siteBreakerState.delete(key);
  }

  private recordSiteTimeout(key: string): void {
    const prev = this.siteBreakerState.get(key);
    const count: number = (prev?.timeouts ?? 0) + 1;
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

  /** force=true 为用户主动点「检测全部源」：清空熔断强制重试 */
  private async scanAllSources(force: boolean = false): Promise<void> {
    if (force) {
      await saveSiteCooldowns(new Map<string, number>());
      resetHostBreakers();
    }
    // 整轮检测最外层兜底：任何未预期异常都只结束检测，绝不让 app 崩溃。
    try {
      return await this.scanAllSourcesInner();
    } catch (e) {
      this.statusBusy = false;
      this.statusStage = '检测异常，已跳过';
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
      this.refreshLineRecordMap();
    }
    this.scanGeneration++;
    const keys: string[] = getApiConfig().getSourceKeys();
    if (keys.length === 0) {
      this.statusBusy = false;
      this.statusTotal = 0;
      return;
    }

    // ── 直接检测所有源（参考 TVBox：不再生成规则）──────────────────
    // 旧版有"阶段0准备Guard规则"（下载jar+解密+探测，几十秒），那是鸿蒙端
    // 没有 DexClassLoader 时的降级方案。现在内嵌 JVM 优先跑真正的 Java spider，
    // 跑不了的加壳源 JVM 返回空→判空源隐藏，不再耗几十秒生成规则。
    this.statusStage = '正在检测源';
    this.refreshSourceStatus();
    // 同步 QuickJS 调用（drpy/JS 源的 eval/call + 桥内 HTTP）跑在 ArkTS 主线程，
    // 单次超过 3s 会触发系统 THREAD_BLOCK_3S 直接杀进程。检测期把上限收紧到 2.5s，
    // 结束后恢复播放/搜索用的长超时；宁可把慢源判失败，也不让整机检测闪退。
    try { qjs.setTimeouts(2500, 2500); } catch (_e) {}
    setDetectMode(true);
    try {
      await this.scanKeys(keys, false);
    } finally {
      setDetectMode(false);
      try { qjs.setTimeouts(15000, 12000); } catch (_e) {}
      hilog.info(0x0001, 'SettingsPage', 'source net policy: %{public}s', policySummary());
    }
  }

  /**
   * 检测一批源。
   * @param isSupplement true = Guard 规则就绪后的补测：只刷新状态，
   *        不改首页源、不重写空源集合（避免补测结果覆盖已有的正确判定）
   */
  private async scanKeys(keys: string[], isSupplement: boolean): Promise<void> {
    if (keys.length === 0) {
      // 全 Guard 配置时 normalKeys 为空：必须清掉 busy 并落一次空源结果，
      // 否则界面卡在"检测中"、空源集合不写入，首页看到全部失败源。
      if (!isSupplement) {
        this.statusBusy = false;
        promptAction.showToast({ message: '检测完成：本配置均为 Guard 源，正在后台准备规则' } as ToastOptions);
      }
      return;
    }
    this.statusTotal = keys.length;
    const scanStartTs: number = Date.now();
    // 按机型性能等级 + 设备类型自动定并发（低配机降并发减少卡顿，高配机最多 14），
    // 仍保留 WeightedSlotPool 加权槽与 ApiConfig.withSpider 同源锁，不放宽 native 安全边界。
    const capacity = deviceScanCapacity();
    const CONCURRENCY: number = capacity.concurrency;
    hilog.info(0x0001, 'SettingsPage', 'scanKeys capacity: %{public}s', capacity.reason);
    const generation: number = this.scanGeneration; // 本轮扫描代际，重载后旧 worker 退出
    // P1：按引擎权重 + 历史耗时/可用性排序，快源先出结果；重引擎源占 2 个槽位
    const cfgForWeight = getApiConfig();
    const weightOf = (key: string): number => {
      try {
        const sb = cfgForWeight.getSource(key);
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
    // P0-2：快慢两轮隔离——90s csp_ / 75s py 长尾源延后到第二轮，
    // 避免少数长尾源长期霸占加权槽；第一轮结束即把可用源与最快源落盘。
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
    // 记录正确的源：成功的 key 与失败的 key 分开统计
    const okKeys: string[] = [];
    // 源 -> 首页检测耗时(ms)，用于检测完成后挑最快的设为默认源。
    const sourceCostMs: Map<string, number> = new Map<string, number>();
    const badKeys: string[] = [];
    // 搜索型源（home/category 都不出列表，但支持搜索）不应当被当"空源"隐藏
    const unverifiableKeys: string[] = [];
    // 明确死站（HTTP 4xx / DNS 失败 / 连接拒绝）——与「超时」区分：
    // 网络整体故障时全部源都超时，不能因为一轮失败就把所有源隐藏。
    const definiteDeadKeys: string[] = [];
    const worker = async (): Promise<void> => {
      while (true) {
        if (this.scanGeneration !== generation) { break; } // 配置已重载，旧扫描退出
        const i: number = cursor++;
        if (i >= activeKeys.length) { break; }
        const key: string = activeKeys[i];
        let acquiredWeight: number = 0;
        if (this.isSiteCooling(key)) {
          // 熔断中的站点直接跳过，不再占 worker；白名单会保住它之前已验证的状态
          this.statusDone++;
          this.statusFail++;
          SourceStage.clear(key);
          this.refreshOneStatus(key, false);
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
        // py 源首次检测要下载脚本+初始化 CPython，超时多因脚本加载慢而非站点失效，
        // 提到 try 外供超时判定与失败判定共用。
        let isPySource: boolean = false;
        try {
          // 单源硬超时：底层 HttpUtil 单次 20s×2 重试 + homeVideoContent 串行，
          // 全部 worker 被卡死源占满时 Promise.all 永不返回、statusBusy 永真。
          // csp_ 源走内嵌 JVM，dex2jar 首选纯 Go 原生转换（毫秒级），
          // 90s 足够覆盖 Java 回退 + 下载；过长会导致切换配置时 drain 久等（P1-3）。
          // py 源首次要下载脚本 + 初始化 CPython + 走 GitHub 镜像回退（直连→镜像1→镜像2，
          // 串行最多 3×20s），15s 远不够镜像切换完成就被判失败，故单独放宽到 75s。
          let TIMEOUT_MS: number = 15000;
          try {
            const sb = getApiConfig().getSource(key);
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
          // 全源检测必须绕过业务缓存写入：否则一次检测 100+ 源会把磁盘缓存打满并挤掉用户常用源
          homeP = SourceViewModel.getHomeContent(key, 10000, 0, false, HomeRecommendMode.DETECT);
          // 超时后底层仍在跑：挂 catch 防止 unhandled rejection，等它 settle 后再释放上下文
          homeP.then((): void => {}, (): void => {});
          let home: HomeResult | null = null;
          try {
            home = await Promise.race<HomeResult>([homeP, timeoutP]);
            videoCount = home && home.list ? home.list.videoList.length : 0;
          } finally {
            if (timerId >= 0) { clearTimeout(timerId); }
          }
          // 首页只返回分类、没有推荐列表的源：最多试 2 个分类（很多源第一个分类为空，
          // 后续分类才有视频），并收紧每分类超时与总预算，避免慢源拖垮整轮检测。
          // 注：同源请求由 ApiConfig.withSpider 串行化，无法在同源代码层并发分类请求。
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
              } catch (_ce) {
                // 当前分类失败：继续下一个分类
              }
            }
          }
          // 没有首页列表、也没有任何分类，但配置标记为可搜索：属于搜索型源，
          // 不能用"空源"判死刑（典型：网盘/磁力/直播聚合源）。
          if (videoCount === 0 && unverifiable === false) {
            const hasCategory: boolean = home !== null && home.sort !== null && home.sort.sortList.length > 0;
            if (!hasCategory) {
              try {
                const sb = getApiConfig().getSource(key);
                if (sb !== null && sb.searchable === 1) unverifiable = true;
              } catch (_se) {}
            }
          }
        } catch (e) {
          // getSpider()/getSource() 在 try 外抛错时 SourceViewModel 不会记录，这里补上
          recordFail(key, 'home', formatError(e as Object), t0, 0);
          // py 源超时多是首次脚本下载/CPython 初始化慢，不是站点失效；
          // 计入熔断会让下次检测直接跳过，白名单里的可用源被误隐藏，故不计。
          if (timedOut && !isPySource) this.recordSiteTimeout(key);
          // py 源超时属于"待验证"：脚本本地缓存已逐步就绪，下轮通常能成功，
          // 本轮不判空源隐藏，避免把可用 py 源打入冷宫。
          if (timedOut && isPySource) unverifiable = true;
        }
        // 判定可用源：home 解析出实际视频（>0）才算成功；只有分类/空列表不算
        const hasOk: boolean = videoCount > 0;
        if (hasOk) {
          this.recordSiteSuccess(key);
          okKeys.push(key);
          // 检测成功 1 个就立刻入白名单并落盘：中途退出/后续失败不会让已验证源失效。
          try { await getApiConfig().addSourceWhitelist(key); } catch (_w) {}
          // 记录本源首页解析耗时，检测完成后据此选最快的源作默认。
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
          // 明确死站判定：取最近一条诊断记录，HTTP 4xx / DNS / 连接拒绝算确定失败；
          // timeout / 未知错误不算，避免网络抖动时误隐藏全部源。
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
        // 释放该源的 JS/QuickJS 上下文：151 个源各持有一个 VM 会导致内存暴涨、界面卡死。
        // 超时的源底层请求仍在跑，必须等它 settle 再释放，否则 native 上下文可能被提前销毁。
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
    // 每个 worker 包一层：任何未预期异常都记录为失败并吞掉，
    // 绝不让它把 Promise.all 打成 reject 中断整轮检测 / 触发 app 崩溃。
    const safeWorker = async (): Promise<void> => {
      try { await worker(); } catch (e) {
        try {
          this.statusDone++;
          this.statusFail++;
          SourceStage.clear(activeKeys[Math.max(0, cursor - 1)] ?? '');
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
    // 第一轮：常规源（15s 超时上限），不碰 75s/90s 长尾
    await runBatch(fastKeys);
    if (this.scanGeneration !== generation) { return; }
    // 第一轮已拿到可用源时先落白名单与最快源，用户不必等长尾第二轮结束即可使用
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
      this.sourceList = interimCfg.getSources();
      this.refreshStatusListNow();
      this.statusStage = '正在检测重引擎源';
      hilog.info(0x0001, 'YSC', 'scanKeys: fast batch done ok=%{public}d, pending long-tail=%{public}d',
        okKeys.length, longTailKeys.length);
    }
    // 第二轮：csp_ / py 长尾源，独占全部加权槽
    await runBatch(longTailKeys);
    if (this.scanGeneration !== generation) { return; } // 配置已重载，丢弃旧扫描结果
    if (!isSupplement) {
      this.statusBusy = false;
      this.statusTotal = keys.length;
      // 写入检测结果：失败的源标记为"空源"（开启空源过滤后自动隐藏），
      // 首个成功的源设为首页，保证加载配置后直接看到可用内容。
      const cfg = getApiConfig();
      // 白名单里的源是之前检测成功的，即使本轮未跑完/失败也保持可用。
      const whiteKeys: string[] = cfg.getSourceWhitelist();
      const validKeys: string[] = okKeys.slice();
      for (const wk of whiteKeys) { if (validKeys.indexOf(wk) < 0) validKeys.push(wk); }
      const hiddenKeys: string[] = decideHiddenKeys(okKeys, badKeys, definiteDeadKeys, unverifiableKeys)
        .filter((k: string): boolean => cfg.isSourceWhitelisted(k) === false);
      if (validKeys.length > 0) {
        // 白名单就是首页可选择的源；本轮成功的 + 之前成功的合并后一次性落盘
        await cfg.setSourceWhitelist(validKeys);
        // 选耗时最短的可用源设为默认（而不是遍历顺序第一个）。
        // 但用户手动选过源时以用户选择为准，检测不覆盖。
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
          // 用户已手选：只把源列表刷新，保留其选择
          this.currentSourceKey = cfg.getHomeSourceKey();
        }
      } else {
        // 一轮下来一个都没成功：只把明确死站排除出白名单，其余保留，避免网络抖动导致首页空白
        const kept: string[] = cfg.getSourceKeys().filter((k: string): boolean => definiteDeadKeys.indexOf(k) < 0);
        await cfg.setSourceWhitelist(kept);
      }
      // 立即刷新列表：首页/设置页用过滤后的源，不再等用户手动切换
      this.sourceList = cfg.getSources();
      this.refreshStatusListNow();
      this.statusStage = '检测完成';
      // 持久化本轮检测耗时：首页源选择列表据此显示耗时并按从快到慢排序
      await saveSourceScanCosts(sourceCostMs);
      // 持久化超时熔断，跨轮检测/重启生效
      await saveSiteCooldowns(this.cooldownMap());
      // 按线路持久化本次检测结果，供下次切换线路时提示上次检测时间与回放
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
          this.refreshLineRecordMap();
        }
      } catch (eRec) {
        hilog.warn(0x0001, 'YSC', 'putLineScanRecord failed: %{public}s', String(eRec));
      }
      const hiddenN: number = hiddenKeys.length;
      hilog.info(0x0001, 'YSC', 'scanKeys: done in %{public}dms total=%{public}d ok=%{public}d fail=%{public}d',
        Date.now() - scanStartTs, keys.length, okKeys.length, keys.length - okKeys.length);
      // 用模态对话框停留展示结果，避免 toast 一闪而过用户不知道什么情况
      try {
        this.getUIContext().getPromptAction().showDialog({
          title: '源检测完成',
          message: this.statusSummaryText() + '。已隐藏失败源' +
            (okKeys.length > 0 && !cfg.isHomeSourceUserPicked() ? '，并打开最快可用源' : '') + '。',
          buttons: [{ text: '知道了', color: $r('app.color.brand') }]
        }).catch((_e: Error): void => {});
      } catch (_e) {
        promptAction.showToast({ message: '检测完成：' + this.statusSummaryText() } as ToastOptions);
      }
    } else if (okKeys.length > 0) {
      // 补测：规则就绪后这些源能用了，直接并入白名单
      const cfg = getApiConfig();
      for (const k of okKeys) { await cfg.addSourceWhitelist(k); }
      promptAction.showToast({
        message: `Guard 规则就绪：${okKeys.length} 个源现已可用`
      } as ToastOptions);
    }
  }

  /** 对当前源跑一遍 home → category → detail → search，结果自动写入诊断记录 */
  private async runDiag(): Promise<void> {
    if (this.diagSourceKey.length === 0 || this.diagBusy) { return; }
    this.diagBusy = true;
    const key: string = this.diagSourceKey;
    try {
      const home = await SourceViewModel.getHomeContent(key, undefined, undefined, false);
      let tid: string = '';
      let vid: string = '';
      if (home !== null && home.sort !== null && home.sort.sortList.length > 0) {
        tid = home.sort.sortList[0].id;
      }
      if (home !== null && home.list !== null && home.list.videoList.length > 0) {
        vid = home.list.videoList[0].id;
      }
      if (tid.length > 0) {
        await SourceViewModel.getCategoryContent(key, tid, 1, new Map<string, string>(), undefined, undefined, false);
      }
      if (vid.length > 0) {
        await SourceViewModel.getDetailContent(key, [vid]);
      }
      await SourceViewModel.searchContent(key, '测试', true, 1);
    } catch (e) {
      // 异常已由 SourceViewModel 写入诊断记录，这里只结束 busy
    }
    this.diagBusy = false;
    this.refreshDiag();
    // 诊断用完释放该源的 JS 上下文，避免反复诊断累积 VM
    getApiConfig().clearSpider(key);
  }

  /** 线路列表中的检测结果摘要：显示上次检测时间与成功/失败数 */
  @Builder
  LineScanSummary(rec: LineScanRecord | undefined) {
    if (rec !== undefined && rec.scannedAt > 0) {
      Column() {
        Text('上次检测：' + formatScanTime(rec.scannedAt) + '（' + formatScanAge(rec.scannedAt) + '）')
          .fontSize(11)
          .fontColor(Palette.textSecondary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 4 })
        Text('共 ' + rec.total + ' 源 · 成功 ' + rec.ok + ' · 失败 ' + rec.fail)
          .fontSize(11)
          .fontColor(rec.ok > 0 ? $r('app.color.success') : Palette.textTertiary(this.isDark))
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
    } else {
      Text('未检测 · 切换后自动检测')
        .fontSize(11)
        .fontColor(Palette.textTertiary(this.isDark))
        .margin({ top: 4 })
    }
  }

  /** 线路切换弹窗：按线路类型的 TAB 选项卡 */
  @Builder
  LineSwitchTabBar() {
    Row() {
      ForEach(this.lineSwitchTabs, (tab: LineSwitchTabItem) => {
        Column() {
          Text(tab.label + ' (' + tab.count + ')')
            .fontSize(DS.smallFont(this.bp))
            .fontColor(tab.key === this.lineSwitchTab ? Palette.accent() : Palette.textSecondary(this.isDark))
            .fontWeight(tab.key === this.lineSwitchTab ? FontWeight.Medium : FontWeight.Normal)
            .maxLines(1)
          Row()
            .width(tab.key === this.lineSwitchTab ? DS.indicatorWidth : 0)
            .height(DS.indicatorHeight)
            .borderRadius(DS.indicatorHeight / 2)
            .backgroundColor(Palette.accentFill())
            .margin({ top: 4 })
        }
        .layoutWeight(1)
        .padding({ top: 4, bottom: 4 })
        .accessibilityDescription(tab.label)
        .stateStyles({ pressed: { opacity: 0.6 } })
        .onClick(() => {
          this.lineSwitchTab = tab.key;
          this.refreshLineSwitchList();
        })
      }, (tab: LineSwitchTabItem): string => 'lstab_' + tab.key + '_' + tab.count)
    }
    .width('100%')
    .border({ width: { bottom: 0.5 }, color: Palette.glassBorder(this.isDark) })
    .margin({ bottom: 8 })
  }

  /** 线路切换弹窗：搜索框 + 类型 TAB + 分组线路列表 */
  @Builder
  LineSwitchContent() {
    Column() {
      TextInput({ text: this.lineSwitchKeyword, placeholder: '搜索线路名称或地址（当前 TAB 内过滤）' })
        .type(InputType.Normal)
        .width('100%')
        .height(40)
        .fontSize(13)
        .fontColor(Palette.textPrimary(this.isDark))
        .backgroundColor($r('app.color.comp_background_chip'))
        .borderRadius(8)
        .padding({ left: 10, right: 10 })
        .onChange((val: string): void => {
          this.lineSwitchKeyword = val;
          this.refreshLineSwitchList();
        })

      this.LineSwitchTabBar()

      if (this.lineSwitchGroups.length > 0) {
        Scroll() {
          Column() {
            ForEach(this.lineSwitchGroups, (grp: LineSwitchGroup) => {
              Column({ space: 6 }) {
                Text(grp.title + ' · ' + grp.lines.length + ' 条')
                  .fontSize(12)
                  .fontColor(grp.key === LINE_KIND_HIKER ? Palette.accent() : Palette.textSecondary(this.isDark))
                  .width('100%')
                  .margin({ top: 4, bottom: 2 })
                ForEach(grp.lines, (item: ConfigLine) => {
                  this.LineSwitchRow(item)
                }, (item: ConfigLine): string => 'lsw_' + grp.sig + '_' + item.kind + '_' + item.url + '_' + item.name)
              }
              .width('100%')
            }, (grp: LineSwitchGroup): string => 'lswgrp_' + grp.key + '_' + grp.sig)
          }
          .width('100%')
        }
        .height(320)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)
        .margin({ bottom: 8 })
      } else {
        Column() {
          Text(this.lineSwitchKeyword.length > 0 ? '当前类型下没有匹配的线路' : '该类型暂无线路')
            .fontSize(13)
            .fontColor(Palette.textTertiary(this.isDark))
        }
        .width('100%')
        .height(220)
        .justifyContent(FlexAlign.Center)
      }
    }
    .width('100%')
  }

  /** 线路切换列表行：显示类型标签，海阔与配置线路分区展示 */
  @Builder
  LineSwitchRow(item: ConfigLine) {
    Row() {
      Column() {
        Row({ space: 6 }) {
          Text('[' + lineKindLabel(item.kind) + ']')
            .fontSize(11)
            .fontColor(Palette.textSecondary(this.isDark))
            .padding({ left: 5, right: 5, top: 2, bottom: 2 })
            .borderRadius(4)
            .backgroundColor($r('app.color.comp_background_chip'))
          Text((this.isLineActive(item) ? '● ' : '○ ') + item.name)
            .fontSize(14)
            .fontColor(this.isLineActive(item) ? Palette.accent() : Palette.textPrimary(this.isDark))
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        Text(item.url.length > 64 ? item.url.substring(0, 64) + '…' : item.url)
          .fontSize(12)
          .fontColor(Palette.textTertiary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 2 })
        if (item.kind === LINE_KIND_HIKER) {
          Text('独立规则线路 · 切换后仅显示该规则源')
            .fontSize(11)
            .fontColor(Palette.textSecondary(this.isDark))
            .margin({ top: 4 })
        } else {
          this.LineScanSummary(this.lineRecordMap[item.url])
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .padding({ left: 4, right: 8, top: 2, bottom: 2 })
      .onClick(() => {
        this.showHistoryDialog = false;
        this.selectHistoryUrl(item.url);
      })

      Column({ space: 8 }) {
        Text('编辑')
          .fontSize(12)
          .fontColor(Palette.accent())
          .padding({ left: 6, right: 6, top: 4, bottom: 4 })
          .onClick(() => {
            const idx: number = this.configLines.findIndex((l: ConfigLine): boolean => l.url === item.url);
            this.openEditLineDialog(idx);
          })
        Text('删除')
          .fontSize(12)
          .fontColor($r('app.color.warning'))
          .padding({ left: 6, right: 6, top: 4, bottom: 4 })
          .onClick(() => { this.removeHistoryLine(item.url); })
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ left: 8, right: 8, top: 8, bottom: 8 })
    .margin({ bottom: 6 })
    .borderRadius(8)
    .backgroundColor($r('app.color.comp_background_chip'))
  }

  @Builder
  SourceStatusDialog() {
    BottomSheet({
      show: true,
      title: '全源解析状态',
      sheetHeight: 560,
      // 检测中禁止关闭：拦截下拉/返回键/点遮罩，且隐藏关闭按钮
      cancelable: !this.statusBusy,
      onClose: () => { if (!this.statusBusy) { this.showStatusDialog = false; } }
    }) {
      Column({ space: 10 }) {
        // 阶段进度：准备规则 / 检测源 / 检测完成——用户随时知道进行到哪一步
        if (this.statusStage.length > 0) {
          Text(this.stageText())
            .fontSize(DS.smallFont(this.bp))
            .fontColor(this.statusStage === '检测完成' || this.statusStage === '历史检测结果'
              ? Palette.accent() : Palette.textSecondary(this.isDark))
            .fontWeight(FontWeight.Medium)
            .width('100%')
        }
        if (this.historyScanTimeText.length > 0) {
          Text(this.historyScanTimeText)
            .fontSize(12)
            .fontColor(Palette.textTertiary(this.isDark))
            .width('100%')
        }
        Text(this.statusSummaryText())
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textSecondary(this.isDark))

        Row({ space: 8 }) {
          Button(this.guardPrepareText.length > 0 ? '准备规则…' : (this.statusBusy ? '检测中…' : '检测全部源'))
            .btnSecondarySettings(this.bp, this.isDark)
            .layoutWeight(1)
            .enabled(!this.statusBusy)
            .onClick((): void => { this.scanAllSources(true); })
          Button(this.statusBusy ? '检测中…' : '关闭')
            .btnSecondarySettings(this.bp, this.isDark)
            .layoutWeight(1)
            .enabled(!this.statusBusy)
            .onClick((): void => {
              if (this.statusBusy) {
                promptAction.showToast({ message: '检测完成后才能关闭' } as ToastOptions);
                return;
              }
              this.showStatusDialog = false;
            })
        }
        .width('100%')
        Row({ space: 8 }) {
          Button(this.statusOnlyFail ? '显示全部' : '仅看失败')
            .btnSecondarySettings(this.bp, this.isDark)
            .layoutWeight(1)
            .fontColor(this.statusOnlyFail ? Palette.accent() : Palette.textPrimary(this.isDark))
            .onClick((): void => {
              this.statusOnlyFail = !this.statusOnlyFail;
              if (this.statusOnlyFail) this.statusOnlySuccess = false;
              this.refreshSourceStatus();
            })
          Button(this.statusOnlySuccess ? '显示全部' : '仅看成功')
            .btnSecondarySettings(this.bp, this.isDark)
            .layoutWeight(1)
            .fontColor(this.statusOnlySuccess ? Palette.accent() : Palette.textPrimary(this.isDark))
            .onClick((): void => {
              this.statusOnlySuccess = !this.statusOnlySuccess;
              if (this.statusOnlySuccess) this.statusOnlyFail = false;
              this.refreshSourceStatus();
            })
        }
        .width('100%')

        Scroll() {
          Column({ space: 5 }) {
            LazyForEach(this.statusDS, (obj: Object) => {
              Column({ space: 3 }) {
                Row({ space: 8 }) {
                  Text((obj as SourceStatusItem).name)
                    .fontSize(DS.smallFont(this.bp))
                    .fontColor(Palette.textPrimary(this.isDark))
                    .layoutWeight(1)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text('[' + (obj as SourceStatusItem).api + ']')
                    .fontSize(12)
                    .fontColor(Palette.textTertiary(this.isDark))
                  Text((obj as SourceStatusItem).stage.length > 0 ? (obj as SourceStatusItem).stage : (obj as SourceStatusItem).status)
                    .fontSize(DS.smallFont(this.bp))
                    .fontColor((obj as SourceStatusItem).stage.length > 0 ? Palette.accent()
                      : (obj as SourceStatusItem).status === '成功' ? $r('app.color.success')
                      : (obj as SourceStatusItem).status === '失败' ? $r('app.color.warning') : Palette.textTertiary(this.isDark))
                  Text((obj as SourceStatusItem).costMs > 0 ? (obj as SourceStatusItem).costMs + 'ms' : '')
                    .fontSize(12)
                    .fontColor(Palette.textTertiary(this.isDark))
                }
                .width('100%')
                if ((obj as SourceStatusItem).message.length > 0) {
                  Text((obj as SourceStatusItem).kind + ': ' + (obj as SourceStatusItem).message)
                    .fontSize(12)
                    .fontColor(Palette.textSecondary(this.isDark))
                    .width('100%')
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
              }
              .width('100%')
              .padding(8)
              .borderRadius(8)
              .backgroundColor(Palette.surface(this.isDark))
              .onClick((): void => {
                if (this.statusBusy) {
                  promptAction.showToast({ message: '检测完成后才能查看诊断' } as ToastOptions);
                  return;
                }
                this.showStatusDialog = false;
                this.openDiag((obj as SourceStatusItem).key);
              })
            }, (obj: Object): string => {
              const item: SourceStatusItem = obj as SourceStatusItem;
              // LazyForEach 对 key 不变的数据项会复用原组件（不重跑 itemGenerator）；
              // 把会变化的展示字段并入 key，状态/阶段变化时只重建该行。
              return item.key + '|' + item.status + '|' + item.stage + '|' +
                item.kind + '|' + item.costMs + '|' + item.message;
            })
          }
          .width('100%')
        }
        .width('100%')
        .height(420)
      }
      .width('100%')
    }
  }

  @Builder
  DiagDialog() {
    BottomSheet({
      show: true,
      title: '源状态 / 检测',
      sheetHeight: 560,
      onClose: () => { this.showDiagDialog = false; }
    }) {
      Column({ space: 12 }) {
        Text(this.diagSummary)
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textSecondary(this.isDark))
          .width('100%')

        Row({ space: 8 }) {
          Button(this.guardRulePreparing ? '准备规则…' : (this.diagBusy ? '检测中…' : '检测当前源'))
            .btnSecondarySettings(this.bp, this.isDark)
            .layoutWeight(1)
            .onClick((): void => { this.runDiag(); })
          Button('清空记录')
            .btnSecondarySettings(this.bp, this.isDark)
            .layoutWeight(1)
            .onClick((): void => { clearRecords(this.diagSourceKey); this.refreshDiag(); })
        }
        .width('100%')

        if (this.isCspSource) {
          TextInput({ placeholder: 'csp_ 入口 JS 文件名（留空自动匹配）', text: this.cspEntry })
            .fontSize(DS.smallFont(this.bp))
            .width('100%')
            .onChange((v: string): void => { this.cspEntry = v; })
          Button('保存入口 JS')
            .btnSecondarySettings(this.bp, this.isDark)
            .width('100%')
            .onClick((): void => {
              PreferencesUtil.put('csp_entry_' + this.safeCspKey(this.diagSourceKey), this.cspEntry);
              promptAction.showToast({ message: '入口设置已保存，下次加载生效' });
            })
        }

        // Guard 规则：内置规则 + 运行时自动生成 + 外部规则文件三层。
        // 外部规则文件优先级最高，改文件即生效，不用重新打包。
        Column({ space: 6 }) {
          Text('Guard 规则')
            .fontSize(DS.smallFont(this.bp))
            .fontColor(Palette.textPrimary(this.isDark))
            .fontWeight(FontWeight.Medium)
            .width('100%')
          Text(this.guardRegenMsg.length > 0 ? this.guardRegenMsg : '规则由配置加载时自动生成；这里只管理外部规则文件（导入/导出/清空）')
            .fontSize(DS.smallFont(this.bp) - 1)
            .fontColor(Palette.textSecondary(this.isDark))
            .width('100%')
          Text(this.guardRuleInfo.length > 0 ? this.guardRuleInfo : '正在读取规则状态…')
            .fontSize(DS.smallFont(this.bp) - 2)
            .fontColor(Palette.textTertiary(this.isDark))
            .width('100%')
          Row({ space: 6 }) {
            Button(this.guardRuleBusy ? '处理中…' : '导入规则文件')
              .btnSecondarySettings(this.bp, this.isDark)
              .layoutWeight(1)
              .enabled(!this.guardRuleBusy)
              .onClick((): void => { this.importGuardRuleFile(); })
            Button('导出')
              .btnSecondarySettings(this.bp, this.isDark)
              .layoutWeight(1)
              .enabled(!this.guardRuleBusy)
              .onClick((): void => { this.exportGuardRules(); })
            Button('清空')
              .btnSecondarySettings(this.bp, this.isDark)
              .layoutWeight(1)
              .enabled(!this.guardRuleBusy)
              .onClick((): void => { this.clearGuardRules(); })
          }
          .width('100%')
        }
        .width('100%')

        Scroll() {
          Column({ space: 6 }) {
            ForEach(this.diagRecords, (r: ParseRecord) => {
              Row({ space: 8 }) {
                Text(r.method)
                  .fontSize(DS.smallFont(this.bp))
                  .fontColor(Palette.textSecondary(this.isDark))
                  .width(64)
                Text(r.ok ? '成功' : kindLabel(r.kind))
                  .fontSize(DS.smallFont(this.bp))
                  .fontColor(r.ok ? $r('app.color.success') : $r('app.color.warning'))
                  .width(64)
                Text(r.costMs + 'ms')
                  .fontSize(DS.smallFont(this.bp))
                  .fontColor(Palette.textTertiary(this.isDark))
                  .width(56)
                Text(r.message)
                  .fontSize(DS.smallFont(this.bp))
                  .fontColor(Palette.textTertiary(this.isDark))
                  .layoutWeight(1)
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')
            }, (r: ParseRecord): string => String(r.at) + '_' + r.method)
          }
          .width('100%')
        }
        .width('100%')
        .height(260)

        Button('关闭')
          .btnSecondarySettings(this.bp, this.isDark)
          .width('100%')
          .onClick((): void => { this.showDiagDialog = false; })
      }
      .width('100%')
    }
  }

  @Builder
  SponsorPanel() {
    Column({ space: 12 }) {
      this.GroupTitle('支持项目')
      Column({ space: 10 }) {
        Text('鸿视是开源项目，代码全部公开。如果你觉得有用，除了下面的方式，也欢迎在 QQ 群里提建议和反馈问题。')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textSecondary(this.isDark))
          .width('100%')
        Row() {
          SymbolGlyph($r('sys.symbol.star'))
            .fontSize(20)
            .fontColor([Palette.accent()])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          Text('复制项目地址去 Star')
            .fontSize(DS.bodyFont(this.bp))
            .fontColor(Palette.textPrimary(this.isDark))
            .layoutWeight(1)
            .margin({ left: 10 })
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(14)
            .fontColor([Palette.textTertiary(this.isDark)])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width('100%')
        .height(DS.settingRowHeight(this.bp))
        .padding({ left: 16, right: 16 })
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .onClick(() => this.copyText(PROJECT_URL, '项目地址已复制'))

        Row() {
          SymbolGlyph($r('sys.symbol.square_and_pencil'))
            .fontSize(20)
            .fontColor([Palette.accent()])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          Text('复制反馈地址')
            .fontSize(DS.bodyFont(this.bp))
            .fontColor(Palette.textPrimary(this.isDark))
            .layoutWeight(1)
            .margin({ left: 10 })
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(14)
            .fontColor([Palette.textTertiary(this.isDark)])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width('100%')
        .height(DS.settingRowHeight(this.bp))
        .padding({ left: 16, right: 16 })
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .onClick(() => this.copyText(ISSUES_URL, '反馈地址已复制'))
      }
      .width('100%')
      .backgroundColor(Palette.surface(this.isDark))
      .borderRadius(16)
      .padding({ top: 16, bottom: 16 })

      /* ───── 赞助方式：支付宝 / 微信 双 Tab 收款码 ───── */
      this.GroupTitle('赞助作者')
      Column({ space: 12 }) {
        Row({ space: 8 }) {
          this.sponsorTabBtn('支付宝', 0)
          this.sponsorTabBtn('微信', 1)
        }
        .width('100%')

        /* 二维码底必须恒为白：扫码器依赖白底黑码，深色模式下也不能改成深底 */
        Column() {
          Image(this.sponsorTab === 0
            ? $r('app.media.sponsor_alipay')
            : $r('app.media.sponsor_wechat'))
            .width(220)
            .height(220)
            .objectFit(ImageFit.Contain)
            .alt('赞助二维码')
            .clickEffect({ level: ClickEffectLevel.LIGHT })
            .onClick((): void => { this.sponsorPreview = true; })
        }
        .width('100%')
        .padding(12)
        .backgroundColor($r('app.color.font_on_brand'))
        .borderRadius(16)
        .onClick((): void => { this.sponsorPreview = true; })

        Text(this.sponsorTab === 0
          ? '支付宝扫一扫 · 点击放大 / 长按图片可保存'
          : '微信扫一扫 · 点击放大 / 长按图片可保存')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textSecondary(this.isDark))
      }
      .width('100%')
      .padding({ top: 16, bottom: 16, left: 16, right: 16 })
      .backgroundColor(Palette.surface(this.isDark))
      .borderRadius(16)

    }
    .width('100%')
  }

  @Builder
  sponsorTabBtn(label: string, idx: number) {
    Text(label)
      .fontSize(DS.bodyFont(this.bp))
      .fontWeight(FontWeight.Medium)
      .fontColor(this.sponsorTab === idx
        ? $r('app.color.font_on_brand')
        : Palette.textSecondary(this.isDark))
      .layoutWeight(1)
      .height(38)
      .textAlign(TextAlign.Center)
      .backgroundColor(this.sponsorTab === idx
        ? Palette.accent()
        : Palette.surface(this.isDark))
      .borderRadius(20)
      .clickEffect({ level: ClickEffectLevel.LIGHT })
      .onClick(() => { this.sponsorTab = idx; })
  }

  /** 赞助二维码全屏预览：点击任意处收回，白底保证扫码器可识别 */
  @Builder
  SponsorPreviewOverlay() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.media_overlay'))
      Column() {
        Image(this.sponsorTab === 0
          ? $r('app.media.sponsor_alipay')
          : $r('app.media.sponsor_wechat'))
          .width('88%')
          .height('88%')
          .objectFit(ImageFit.Contain)
          .alt('赞助二维码')
          .padding(16)
          .backgroundColor($r('app.color.font_on_brand'))
          .borderRadius(16)
          .onClick((): void => { this.sponsorPreview = false; })
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .onClick((): void => { this.sponsorPreview = false; })
    }
    .width('100%')
    .height('100%')
    .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
  }

  @Builder
  feedbackRow(label: string, value: string, icon: Resource) {
    Row({ space: 12 }) {
      SymbolGlyph(icon)
        .fontSize(18)
        .fontColor([Palette.accent()])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      Column({ space: 2 }) {
        Text(label)
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textTertiary(this.isDark))
        Text(value)
          .fontSize(DS.bodyFont(this.bp))
          .fontColor(Palette.textPrimary(this.isDark))
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Text('复制')
        .fontSize(DS.smallFont(this.bp))
        .fontColor(Palette.accent())
    }
    .width('100%')
    .padding(12)
    .backgroundColor(this.isDark ? $r('app.color.comp_background_card') : $r('app.color.comp_background_chip'))
    .borderRadius(16)
    .clickEffect({ level: ClickEffectLevel.LIGHT })
    .onClick(() => this.copyText(value, '已复制' + label))
  }

  @Builder
  DebugPanel() {
    Column({ space: 12 }) {
      this.GroupTitle('诊断信息')
      Column({ space: 8 }) {
        Text('查看运行环境状态、导出诊断报告，或进入 JVM Spider 诊断页。')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textTertiary(this.isDark))
          .width('100%')
          .lineHeight(20)
        Text(this.aboutDiag.length > 0 ? this.aboutDiag : '正在读取…')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textSecondary(this.isDark))
          .width('100%')
          .lineHeight(20)
      }
      .width('100%')
      .padding(16)
      .backgroundColor(Palette.surface(this.isDark))
      .borderRadius(16)
      .margin({ left: 20, right: 20 })

      Column() {
        this.SettingRow({
          label: '导出诊断信息',
          subtitle: '导出版本、源与解析状态（不含 Cookie 与密码）',
          value: '导出', isPill: false,
          action: (): void => { this.exportDiagnostics().catch((): void => {}); }
        })
        this.RowDivider()
        this.SettingRow({
          label: 'JVM Spider 诊断',
          subtitle: '侧载验证用，查看 JVM 运行环境与规则测试',
          value: '进入', isPill: false,
          action: (): void => { router.pushUrl({ url: 'pages/JvmTestPage' }); }
        })
      }
      .width('100%')
      .backgroundColor(Palette.surface(this.isDark))
      .borderRadius(16)
      .margin({ left: 20, right: 20, bottom: 10 })
    }
    .width('100%')
  }

  @Builder
  AboutPanel() {
    Column({ space: 12 }) {
      // 应用品牌头图卡片
      Row({ space: 14 }) {
        Stack() {
          Text('鸿')
            .fontSize(28)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.font_on_brand'))
        }
        .width(56)
        .height(56)
        .borderRadius(16)
        .alignContent(Alignment.Center)
        .backgroundColor(Palette.accentFill())

        Column({ space: 4 }) {
          Text('鸿视')
            .fontSize(22)
            .fontWeight(FontWeight.Bold)
            .fontColor(Palette.textPrimary(this.isDark))
          Text('TvBoxHarmony · HarmonyOS NEXT')
            .fontSize(DS.smallFont(this.bp))
            .fontColor(Palette.textSecondary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Text('v' + this.appVersion)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.accent())
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .backgroundColor(this.isDark ? $r('app.color.comp_background_chip') : $r('app.color.comp_background_card'))
          .borderRadius(12)
      }
      .width('100%')
      .padding(16)
      .backgroundColor(Palette.surface(this.isDark))
      .borderRadius(20)
      .margin({ left: 20, right: 20 })

      Text(this.releaseNote)
        .fontSize(DS.smallFont(this.bp))
        .fontColor(Palette.textSecondary(this.isDark))
        .width('100%')
        .lineHeight(20)
        .padding(16)
        .backgroundColor(Palette.surface(this.isDark))
        .borderRadius(16)
        .margin({ left: 20, right: 20 })

      Row({ space: 8 }) {
        Column() {
          Text('版权声明')
            .fontSize(DS.smallFont(this.bp))
            .fontWeight(FontWeight.Medium)
            .fontColor(Palette.accent())
        }
        .layoutWeight(1)
        .height(48)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(Palette.surface(this.isDark))
        .borderRadius(12)
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .accessibilityDescription('查看版权声明')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { showTextDialog(this.getUIContext(), '版权声明', FIRST_LICENSE_NOTICE); })

        Column() {
          Text('更新说明')
            .fontSize(DS.smallFont(this.bp))
            .fontWeight(FontWeight.Medium)
            .fontColor(Palette.accent())
        }
        .layoutWeight(1)
        .height(48)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(Palette.surface(this.isDark))
        .borderRadius(12)
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .accessibilityDescription('查看更新说明')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { showTextDialog(this.getUIContext(), '更新说明（全部版本）', allReleaseNotes(), true); })

        Column() {
          Text('检查更新')
            .fontSize(DS.smallFont(this.bp))
            .fontWeight(FontWeight.Medium)
            .fontColor(Palette.accent())
        }
        .layoutWeight(1)
        .height(48)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(Palette.surface(this.isDark))
        .borderRadius(12)
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .accessibilityDescription('检查更新')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { this.updates.check(this.getUIContext(), true); })
      }
      .width('100%')
      .margin({ left: 20, right: 20 })

      Row() {
        Text('轻启应用 ID')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textSecondary(this.isDark))
          .width(96)
        TextInput({ text: this.quietStartAppId, placeholder: '上架后填写' })
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textPrimary(this.isDark))
          .layoutWeight(1)
          .onChange((value: string): void => {
            this.quietStartAppId = value.trim();
            PreferencesUtil.put('quietstart_app_id', this.quietStartAppId);
          })
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 8, bottom: 8 })
      .backgroundColor(Palette.surface(this.isDark))
      .borderRadius(16)
      .margin({ left: 20, right: 20 })

        this.GroupTitle('反馈与交流')
      Column({ space: 8 }) {
        Text('遇到问题或者有想法，用下面任一种方式都行。点一下即可复制。')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textTertiary(this.isDark))
          .width('100%')
          .margin({ bottom: 4 })

        this.feedbackRow('QQ 群', QQ_GROUP, $r('sys.symbol.square_and_pencil'))
        this.feedbackRow('邮箱', MAIL, $r('sys.symbol.star'))
      }
      .width('100%')
      .padding({ top: 16, bottom: 16, left: 16, right: 16 })
      .backgroundColor(Palette.surface(this.isDark))
      .borderRadius(16)
      .margin({ left: 20, right: 20 })

      this.GroupTitle('版权与许可')
      Column({ space: 10 }) {
        Text('鸿视（TvBoxHarmony）基于 yuppiesnotzhuhao/TvBoxHarmony（提交 3914aae）移植适配 HarmonyOS NEXT。' +
          '上游与本项目均采用 Apache License 2.0，版权归各自作者及贡献者所有。')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textSecondary(this.isDark))
          .width('100%')

        Text('使用的第三方组件（组件 — 许可证 — 版权方）：')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textSecondary(this.isDark))
          .width('100%')

        Text('· dexvm 0.2.1 — Apache-2.0 — © tachibana-shin\n' +
          '· QuickJS（quickjs-ng）— MIT — © Fabrice Bellard 等\n' +
          '· mbedTLS 3.6.4 — Apache-2.0 — © Arm Limited\n' +
          '· OpenJDK JRE（17.0.19，含 Zero VM / HotSpot）— GPL-2.0 + Classpath Exception — © Oracle / OpenJDK 贡献者\n' +
          '· ohos-zero 补丁（OpenJDK Zero 解释器适配）— Apache-2.0 — © ohos_netbeans 贡献者\n' +
          '· libffi 3.4.8 — MIT — © 1996-2024 Anthony Green, Red Hat, Inc. and others\n' +
          '· javajive（纯 Go dex2jar）— MIT — © 2026 VillanCh\n' +
          '· Go runtime（ohos_golang_go，GOOS=openharmony）— BSD-3-Clause — © 2009 The Go Authors\n' +
          '· mpv-arkts（@mpv-ohos/mpv-arkts）— MIT — © 2026 ErBW_s\n' +
          '· libmpv / FFmpeg（mpv 播放内核，可选依赖）— LGPL-3.0-or-later — © mpv / FFmpeg 贡献者\n' +
          '· dexlib2（dex-translator / dex-reader / dex-ir）— Apache-2.0 — © Google / smali\n' +
          '· ASM 9.5 — BSD-3-Clause — © OW2\n' +
          '· OkHttp / Okio / Gson / Picasso — Apache-2.0 — © Square, Inc. / Google\n' +
          '· Kotlin stdlib — Apache-2.0 — © JetBrains\n' +
          '· JSON-java — JSON License — © JSON.org\n' +
          '· Protobuf — BSD-3-Clause — © Google；Brotli — MIT — © Google；SLF4J — MIT — © QOS.ch\n' +
          '· PersistentCookieJar — Apache-2.0 — © Francisco Montiel\n' +
          '· drpy / drpy2 规则引擎及随附 JS 库（cheerio、dayjs、jsencrypt、json5、node-rsa、pako、underscore、URI.js 等）— LGPL-3.0 / MIT — © hjdhnx 等各库作者\n' +
          '· crypto-js.js — MIT — © Jeff Mott；crypto-hiker.js（CryptoJS core）— BSD-3-Clause — © Cédric Mesnil\n' +
          '· jinja.js（jinja-js 0.1.8）— MIT — © sstur；cat.js（打包的 cheerio / nunjucks 依赖）— MIT — 各库贡献者\n' +
          '· Rhino 1.7.13（海阔规则 JS 引擎，JVM 宿主 jar）— MPL-2.0 — © Mozilla Foundation / Rhino contributors\n' +
          '· jsoup 1.9.2（JVM 宿主 jar，海阔规则 HTML 解析）— MIT — © Jonathan Hedley\n' +
          '· jsoup 接口 — MIT — © Jonathan Hedley（dexvm 侧用 Rust 重写实现）\n' +
          '· catvod spider 接口（com.github.catvod）及随附库源自公开 TVBox 生态，用于兼容 jar / csp 源\n' +
          '· libc++_shared.so — Apache-2.0 with LLVM Exception — © LLVM Project\n' +
          '· libaki_jsbind.so / libmpv_wrapper.so — MIT — © 2026 ErBW_s（随 mpv-arkts 分发）\n' +
          '· 光鸭 / 115 / UC TV 接口实现 — 依据公开接口协议自研\n' +
          '· 联通云盘接口协议 — 参考 Lumjiel/wocloud（MIT，© 2026 Lumjiel），未复制源码\n' +
          '· Node.js 运行时（@fellow99/node-runtime，libnode.so）— MIT — © Node.js contributors\n' +
          '· @fellow99/node-bridge（NAPI 引导 / 宿主桥）— MIT — © 2026 fellow99\n' +
          '· CPython 3.12.15（libpython3.12.so / 标准库 / C 扩展）— PSF-2.0 — © Python Software Foundation\n' +
          '· OpenSSL 3.0.15 / zlib（libssl.so.3 / libcrypto.so.3 / libz.so）— OpenSSL License / zlib License — © OpenSSL Project / Jean-loup Gailly & Mark Adler\n' +
          '· requests 2.34.2 — Apache-2.0 — © Kenneth Reitz & contributors；urllib3 / charset_normalizer — MIT；certifi — MPL-2.0；idna — BSD-3-Clause')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textTertiary(this.isDark))
          .width('100%')
          .lineHeight(20)

        Text('Apache-2.0 全文见仓库 LICENSE；MIT / BSD-3-Clause / JSON License / MPL-2.0 / libffi / Node.js / CPython(PSF-2.0) / OpenSSL / zlib 许可见 licenses/；OpenJDK 各模块许可见 jre/legal；dexlib2 许可见对应 jar 的 META-INF。完整清单见仓库 THIRD-PARTY-NOTICES.md。')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textTertiary(this.isDark))
          .width('100%')

        Row() {
          Text('复制本项目地址')
            .fontSize(DS.bodyFont(this.bp))
            .fontColor(Palette.accent())
            .layoutWeight(1)
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(14)
            .fontColor([Palette.textTertiary(this.isDark)])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width('100%')
        .height(DS.settingRowHeight(this.bp))
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .onClick(() => this.copyText(PROJECT_URL, '项目地址已复制'))

        Row() {
          Text('复制原项目地址')
            .fontSize(DS.bodyFont(this.bp))
            .fontColor(Palette.accent())
            .layoutWeight(1)
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(14)
            .fontColor([Palette.textTertiary(this.isDark)])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width('100%')
        .height(DS.settingRowHeight(this.bp))
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .onClick(() => this.copyText(UPSTREAM_URL, '原项目地址已复制'))
      }
      .width('100%')
      .backgroundColor(Palette.surface(this.isDark))
      .borderRadius(16)
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .margin({ left: 20, right: 20, bottom: 10 })

    }
    .width('100%')
  }

  @Builder
  SelectMenu(options: string[], current: string, onSelect: (index: number) => void) {
    // 自定义弹出菜单，跟随应用深色/浅色模式
    Column() {
      ForEach(options, (opt: string, index: number) => {
        Row() {
          Text(opt)
            .fontSize(14)
            .fontColor(opt === current ? Palette.accent() : Palette.textPrimary(this.isDark))
            .fontWeight(opt === current ? FontWeight.Bold : FontWeight.Normal)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (opt === current) {
            SymbolGlyph($r('sys.symbol.checkmark'))
              .fontSize(16)
              .fontColor([Palette.accent()])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .margin({ left: 8 })
          }
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 10, bottom: 10 })
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .onClick((): void => { onSelect(index); })
      }, (opt: string, index: number): string => opt + index)
    }
    .constraintSize({ minWidth: 160 })
    .backgroundColor(tintFor(GlassScene.PANEL, this.materialRevision))
    .backgroundBlurStyle(blurStyleFor(GlassScene.PANEL, this.materialRevision), blurOptions(this.isDark))
    .border({ width: 1, color: Palette.glassBorder(this.isDark) })
    .borderRadius(16)
    .padding({ top: 4, bottom: 4 })
    .shadow({ radius: 16, color: $r('app.color.shadow_medium'), offsetX: 0, offsetY: 4 })
  }

  private buildMenuElements(options: string[], current: string, onSelect: (index: number) => void): MenuElement[] {
    const list: MenuElement[] = [];
    for (let i = 0; i < options.length; i++) {
      const idx: number = i;
      list.push({
        value: options[i],
        action: (): void => { onSelect(idx); }
      } as MenuElement);
    }
    return list;
  }

  @Builder
  DragPreviewBox(label: string) {
    Row() {
      Text(label)
        .fontSize(14)
        .fontColor(Palette.textPrimary(this.isDark))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width(260)
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .borderRadius(8)
    .backgroundColor($r('app.color.comp_background_elevated'))
    .shadow({ radius: 12, color: $r('app.color.shadow_small'), offsetX: 0, offsetY: 4 })
  }

  @Builder
  HistoryDragPreview(index: number) {
    this.DragPreviewBox(this.historyEditList[index] || '')
  }

  @Builder
  SortDragPreview(index: number) {
    this.DragPreviewBox(this.sortCategories[index] ? this.sortCategories[index].name : '')
  }

  @Builder
  RowDivider() {
    Divider()
      .strokeWidth(0.5)
      .color(Palette.border(this.isDark))
      .margin({ left: 16, right: 16 })
  }

  @Builder
  GroupTitle(t: string) {
    Text(t)
      .fontSize(13)
      .fontColor(Palette.textSecondary(this.isDark))
      .fontWeight(FontWeight.Medium)
      .width('100%')
      .textAlign(TextAlign.Start)
      .padding({ left: 36, right: 36 })
      .margin({ top: 8, bottom: 4 })
  }

  /** 清除全部应用数据并重启到初始状态 */
  async confirmClearData(): Promise<void> {
    if (this.clearingData) return;
    if (!this.clearSubscription && !this.clearJvmMode && !this.clearPrefs &&
      !this.clearHistory && !this.clearCollect && !this.clearFiles && !this.clearCache && !this.clearMagnet) {
      promptAction.showToast({ message: '请至少选择一项要清除的数据' } as ToastOptions);
      return;
    }
    this.clearingData = true;
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const err: string = await resetAppDataSelective(ctx, {
        subscription: this.clearSubscription,
        jvmMode: this.clearJvmMode,
        preferences: this.clearPrefs,
        history: this.clearHistory,
        collect: this.clearCollect,
        files: this.clearFiles,
        cache: this.clearCache,
        magnet: this.clearMagnet
      });
      if (err.length > 0) {
        this.clearingData = false;
        promptAction.showToast({ message: '部分数据清除失败：' + err } as ToastOptions);
        return;
      }
      this.showClearDataDialog = false;
      // 清除任一偏好类（订阅配置/运行模式/其他偏好）涉及内存态，需重启；仅清历史/收藏/文件/缓存无需重启
      if (!this.clearSubscription && !this.clearJvmMode && !this.clearPrefs) {
        this.clearingData = false;
        promptAction.showToast({ message: '已清除所选数据' } as ToastOptions);
        return;
      }
      promptAction.showToast({ message: '已清除，应用将重启' } as ToastOptions);
      const want: Want = {
        bundleName: ctx.abilityInfo.bundleName,
        abilityName: ctx.abilityInfo.name
      };
      setTimeout((): void => {
        try {
          const appCtx = ctx.getApplicationContext();
          appCtx.restartApp(want);
        } catch (e) {
          this.clearingData = false;
          hilog.error(DOMAIN, TAG, 'restartApp failed: %{public}s', formatError(e));
          try { ctx.terminateSelf(); } catch (_eTerm) {}
        }
      }, 350);
    } catch (e) {
      this.clearingData = false;
      promptAction.showToast({ message: '清除失败：' + formatError(e) } as ToastOptions);
    }
  }

  /** 清除数据对话框中的单个可勾选项 */
  @Builder
  ClearDataItem(title: string, desc: string, checked: boolean, onChange: (v: boolean) => void) {
    Row({ space: 12 }) {
      Checkbox({ name: title, group: 'clear_data_group' })
        .select(checked)
        .selectedColor(Palette.accentFill())
        .width(22)
        .height(22)
        .onChange((value: boolean): void => { onChange(value); })
      Column({ space: 2 }) {
        Text(title)
          .fontSize(14)
          .fontColor(Palette.textPrimary(this.isDark))
        Text(desc)
          .fontSize(11)
          .fontColor(Palette.textSecondary(this.isDark))
          .lineHeight(16)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .onClick((): void => { onChange(!checked); })
    }
    .width('100%')
    .padding({ top: 8, bottom: 8 })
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
      PageNav({ title: '设置', topInset: this.topSafe, isDark: this.isDark, onBack: () => { this.goHome(); }, autoHideTopBar: true, scrollY: this.scrollY }) {
        Stack() {
          Column() {
            // 可滚动设置列表（分组卡片）
            Scroll() {
              Column() {
                if (this.emptyProbing || this.emptyProbeShowResult) {
                  Row() {
                    Text(this.emptyProbing
                      ? ('正在检测空源…' + this.emptyProbeDone + '/' + this.emptyProbeTotal + '，已发现 ' + this.emptyProbeFound + ' 个，请勿退出应用')
                      : ('检测完成，共发现 ' + this.emptyProbeFound + ' 个空源'))
                      .fontSize(12)
                      .fontColor(Palette.textPrimary(this.isDark))
                      .layoutWeight(1)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  .width('100%')
                  .padding({ left: 20, right: 20, top: 8, bottom: 8 })
                  .backgroundColor(tintFor(GlassScene.APP_TOP_BAR, this.materialRevision))
                  .backgroundBlurStyle(blurStyleFor(GlassScene.APP_TOP_BAR, this.materialRevision), blurOptions(this.isDark))
                  .border({ width: { bottom: 0.5 }, color: Palette.glassBorder(this.isDark) })
                  .margin({ bottom: 12 })
                  .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -8 })).animation({ duration: 220, curve: Curve.EaseOut }))
                }
                this.SettingsTabBar()
                Column() {
                if (this.settingsTab === 0) {
                  this.GroupTitle('通用')
                Column() {
                  this.SettingSelectRow({ label: '显示设置', subtitle: '深色 / 浅色 / 跟随系统', value: ThemeManager.modeLabel(this.themeMode), options: ['跟随系统', '浅色', '深色'], onSelect: (index: number): void => { this.setThemeByIndex(index); } })
                  this.RowDivider()
                  this.SettingSelectRow({ label: '横竖屏设置', subtitle: '控制应用默认显示方向', value: OrientationManager.modeLabel(this.orientMode), options: ['跟随系统', '横屏', '竖屏'], onSelect: (index: number): void => { this.setOrientByIndex(index); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: '显示实时网速', subtitle: '直播与两个播放器顶部显示当前下载速度', isOn: this.showNetSpeed,
                    onChange: (v: boolean): void => { this.showNetSpeed = v; PreferencesUtil.putBool('show_net_speed', v).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingSelectRow({ label: 'JVM 模式', subtitle: 'JIT 更快；解释模式更稳定，切换后自动重启生效', value: this.jvmModeLabel(), options: ['JIT 模式', '解释模式'], onSelect: (index: number): void => { this.onSelectJvmMode(index); } })
                  this.RowDivider()
                  this.SettingSelectRow({ label: 'Node.js 模式', subtitle: '猫源运行环境：JIT 更快；无 JIT 兼容性更好，下次启动猫源生效', value: this.nodeModeLabel(), options: ['JIT 模式', '无 JIT 模式'], onSelect: (index: number): void => { this.onSelectNodeMode(index); } })
                  this.RowDivider()
                  this.SettingRow({ label: '应用图标', subtitle: isAlternateIconSupported() ? '选择桌面与应用内显示图标' : '当前系统版本仅支持应用内图标切换', value: getIconById(this.appIconId).label, isPill: false, action: (): void => { this.showIconPicker = true; } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                  this.GroupTitle('界面材质')
                Column() {
                  this.SettingToggleRow({ label: '液态玻璃', subtitle: '启用 HarmonyOS 7 沉浸光感（设备支持时生效）', isOn: this.materialEnabled, onChange: (v: boolean): void => { this.materialEnabled = v; this.saveMaterialConfig().catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingSelectRow({ label: '材质强度', subtitle: '整体加厚或减薄一档', value: this.materialShiftLabel(), options: ['更薄', '标准', '更厚'], onSelect: (index: number): void => { this.setMaterialShiftByIndex(index).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: '深色烟熏玻璃', subtitle: '深色主题叠加烟熏底色，文字更清晰', isOn: this.materialDarkGlass, onChange: (v: boolean): void => { this.materialDarkGlass = v; this.saveMaterialConfig().catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: '低算力设备启用', subtitle: '关闭后低算力设备走纯色/模糊兜底', isOn: this.materialLowPower, onChange: (v: boolean): void => { this.materialLowPower = v; this.saveMaterialConfig().catch((): void => {}); } })
                  this.RowDivider()
                  Text(this.materialDiag)
                    .fontSize(DS.smallFont(this.bp))
                    .fontColor(Palette.textSecondary(this.isDark))
                    .width('100%')
                    .padding({ left: 16, right: 16, top: 10, bottom: 12 })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                  this.GroupTitle('数据缓存')
                Column() {
                  this.SettingSelectRow({ label: '内容缓存容量', subtitle: '缓存首页与分类原始内容，换配置自动失效；不影响详情与播放地址', value: this.cacheTierLabel(), options: ['关闭', '轻量 8MB', '标准 16MB', '宽松 32MB'], onSelect: (index: number): void => { this.setCacheTierByIndex(index); } })
                  this.RowDivider()
                  this.SettingRow({ label: '清除内容缓存', subtitle: '仅清除源内容缓存，不删除配置、历史与收藏', value: this.cacheUsageLabel, isPill: false, action: (): void => { this.clearDataCache(); } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                  this.GroupTitle('存储')
                Column() {
                  this.SettingRow({ label: '清除缓存', subtitle: '选择要清除的数据类别，按需勾选', value: this.clearingData ? '清理中…' : '清除', isPill: false, action: (): void => { if (!this.clearingData) this.showClearDataDialog = true; } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                } else if (this.settingsTab === 1) {
                  this.GroupTitle('播放器')
                Column() {
                  this.SettingSelectRow({ label: '默认播放器', subtitle: '默认 mpv 内核，格式与轨道能力更强；系统内核兼容性更好，可随时切换', value: this.playerEngine, options: ['系统内核', 'mpv 内核'], onSelect: (index: number): void => { const v: string = index === 0 ? '系统内核' : 'mpv 内核'; this.playerEngine = v; PreferencesUtil.put('player_engine', v).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingSelectRow({ label: '默认播放速度', subtitle: '两个播放器打开视频时自动应用', value: 'x' + this.defaultSpeed.toFixed(1), options: ['x0.5', 'x0.75', 'x1.0', 'x1.25', 'x1.5', 'x2.0', 'x3.0'], onSelect: (index: number): void => { const speeds: number[] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]; this.defaultSpeed = speeds[index]; PreferencesUtil.put('default_play_speed', this.defaultSpeed.toString()).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: '音效', subtitle: this.playerEngine === 'mpv 内核' ? '开启系统音效；mpv 内核的独立音效（均衡器 / 夜听 / 重低音）请在播放页「音效」菜单设置' : '开启系统音效；HiFi / 影院 / 重低音等具体效果由系统音效设置决定', isOn: this.audioEffectEnabled, onChange: (v: boolean): void => { this.audioEffectEnabled = v; PreferencesUtil.putBool('audio_effect_enabled', v).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: 'mpv 兜底播放', subtitle: '系统内核播放失败时自动用 mpv 重试', isOn: this.mpvFallback, onChange: (v: boolean): void => { this.mpvFallback = v; PreferencesUtil.putBool('player_mpv_fallback', v).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: 'mpv 硬件解码', subtitle: '开启鸿蒙原生硬解（ohcodec），个别编码异常可关闭改用软解', isOn: this.mpvHwdec, onChange: (v: boolean): void => { this.mpvHwdec = v; PreferencesUtil.putBool('mpv_hwdec', v).catch((): void => {}); PreferencesUtil.putBool('mpv_hwdec_manual', true).catch((): void => {}); MpvPlayerHolder.setHwdec(v); } })
                  this.RowDivider()
                  this.SettingRow({ label: 'mpv 播放器', subtitle: '手动输入地址或使用 mpv 内核播放', value: '打开', isPill: false, action: (): void => { const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext; launchMpvPlayer(ctx, { bundleName: 'com.wyf.tvbox', abilityName: 'MpvPlayerAbility', parameters: { url: '', title: 'mpv 播放器', returnToApp: true, speed: Number(PreferencesUtil.getSync('default_play_speed', '1')) || 1 } }); } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                  this.GroupTitle('画中画')
                Column() {
                  this.SettingToggleRow({ label: '画中画播放', subtitle: '系统播放器退出播放页或回桌面时自动转为 PiP 继续播放', isOn: this.floatPlayEnabled, onChange: (v: boolean): void => { this.floatPlayEnabled = v; PreferencesUtil.putBool('float_play_enabled', v).catch((): void => {}); } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                } else if (this.settingsTab === 2) {
                  this.GroupTitle('播放源')
                Column() {
                  this.SettingRow({ label: '配置地址', subtitle: '订阅配置的URL', value: this.getConfigUrlDisplay(), isPill: false, action: (): void => { this.openConfigUrlDialog(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '直播地址', subtitle: '直播源URL', value: this.getLiveUrlDisplay(), isPill: false, action: (): void => { this.openLiveDialog(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '线路切换', subtitle: '线路名称与检测结果，切换时确认是否重检', value: this.configLines.length > 0 ? this.configLines.length + '条' : '', isPill: false, action: (): void => { this.openHistoryDialog(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '源过滤', subtitle: this.getSourceFilterSubtitle(), value: this.filterNonVideo ? '已开启' : '未开启', isPill: false, action: (): void => { this.openSourceFilterDialog(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '空源过滤', subtitle: this.getEmptySourceSubtitle(), value: this.hideEmptySources ? '已开启' : '未开启', isPill: false, action: (): void => { this.openEmptySourceDialog(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '首页排序', subtitle: '自定义首页分类顺序', value: '点击配置', isPill: false, action: (): void => { this.openSortDialog(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '解析接口', subtitle: '播放解析线路', value: this.getCurrentParseName(), isPill: false, action: (): void => { this.openParseDialog(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '源状态', subtitle: '查看各源解析成功/失败记录', value: '', isPill: false, action: (): void => { this.openDiag(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '全源状态', subtitle: '列出每个源的解析结果与错误', value: '进入', isPill: false, action: (): void => { this.openStatus(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '源检测', subtitle: '跑一遍 home/category/detail/search', value: '开始', isPill: false, action: (): void => { this.openDiag(); this.runDiag(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '重置引擎缓存', subtitle: '解析全失败时清除 JVM 日志/规则缓存，需重启应用', value: '清除', isPill: false, action: (): void => { this.confirmClearEngineCaches(); } })
                  this.RowDivider()
                  this.SettingRow({ label: '引擎诊断', subtitle: '查看缓存文件大小与 JVM 日志尾部', value: '查看', isPill: false, action: (): void => { this.showEngineDiagnostics(); } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                } else if (this.settingsTab === 3) {
                  this.GroupTitle('首页推荐')
                Column() {
                  this.SettingToggleRow({ label: '首页豆瓣推荐', subtitle: '关闭后推荐页显示当前源自身的推荐内容', isOn: this.homeDoubanRecommend,
                    onChange: (v: boolean): void => { this.homeDoubanRecommend = v; PreferencesUtil.putBool(PREF_HOME_DOUBAN, v).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: 'TMDB 热门推荐', subtitle: DoubanRecommend.isTmdbConfigured()
                    ? '与豆瓣共同丰富首页推荐，复用已配置的 TMDB API Key'
                    : '需先在下方「影片信息」中配置 TMDB API Key', isOn: this.homeTmdbRecommend,
                    onChange: (v: boolean): void => { this.homeTmdbRecommend = v; PreferencesUtil.putBool(PREF_HOME_TMDB, v).catch((): void => {}); } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                  this.GroupTitle('影片信息')
                Column() {
                  this.SettingToggleRow({ label: '联网获取扩展信息', subtitle: '关闭后只显示解析到的内容', isOn: this.metaFetchEnabled,
                    onChange: (v: boolean): void => { this.metaFetchEnabled = v; this.saveMetaToggle(KEY_META_FETCH, v); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: '豆瓣信息', subtitle: 'doubaninfo.com 中文主源', isOn: this.srcDoubaninfoEnabled,
                    onChange: (v: boolean): void => { this.srcDoubaninfoEnabled = v; this.saveMetaToggle(KEY_SRC_DOUBANINFO, v); } })
                  this.RowDivider()
                  this.SettingRow({ label: '豆瓣信息 API Key', subtitle: 'doubaninfo.com 中文主源', value: this.metaKeyDisplay(this.doubaninfoKey), isPill: false, action: (): void => { this.openMetaKeyDialog('douban'); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: 'Bangumi', subtitle: '动画/剧集/三次元资料（免 Key）', isOn: this.srcBangumiEnabled,
                    onChange: (v: boolean): void => { this.srcBangumiEnabled = v; this.saveMetaToggle(KEY_SRC_BANGUMI, v); } })
                  this.RowDivider()
                  this.SettingRow({ label: 'Bangumi Access Token', subtitle: '可选，提高匿名调用限额', value: this.metaKeyDisplay(this.bangumiToken), isPill: false, action: (): void => { this.openMetaKeyDialog('bangumi'); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: 'TMDB', subtitle: '图片/演员/预告/相似作品', isOn: this.srcTmdbEnabled,
                    onChange: (v: boolean): void => { this.srcTmdbEnabled = v; this.saveMetaToggle(KEY_SRC_TMDB, v); } })
                  this.RowDivider()
                  this.SettingRow({ label: 'TMDB API Key', subtitle: '图片/演员/预告/相似作品', value: this.metaKeyDisplay(this.tmdbKey), isPill: false, action: (): void => { this.openMetaKeyDialog('tmdb'); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: 'OMDb', subtitle: 'IMDb/烂番茄/Metacritic 评分', isOn: this.srcOmdbEnabled,
                    onChange: (v: boolean): void => { this.srcOmdbEnabled = v; this.saveMetaToggle(KEY_SRC_OMDB, v); } })
                  this.RowDivider()
                  this.SettingRow({ label: 'OMDb API Key', subtitle: 'IMDb/烂番茄/Metacritic 评分兜底', value: this.metaKeyDisplay(this.omdbKey), isPill: false, action: (): void => { this.openMetaKeyDialog('omdb'); } })
                  this.RowDivider()
                  this.SettingRow({ label: '网络可用性检测', subtitle: 'DoH 解析 + 延迟排序，记录最优域名', value: this.metaProbeRunning ? '检测中…' : '开始', isPill: false, action: (): void => { this.runMetaProbe().catch((): void => {}); } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                  this.GroupTitle('弹幕')
                Column() {
                  this.SettingToggleRow({ label: '弹幕', subtitle: '在播放器上层显示弹幕，默认关闭', isOn: this.danmakuEnabled, onChange: (v: boolean): void => { this.danmakuEnabled = v; PreferencesUtil.putBool('danmaku_enabled', v).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: '弹幕自动匹配', subtitle: '按剧名和集数向自填弹幕接口查询；不内置公共弹幕源', isOn: this.danmakuAuto, onChange: (v: boolean): void => { this.danmakuAuto = v; PreferencesUtil.putBool('danmaku_auto', v).catch((): void => {}); } })
                  this.RowDivider()
                  Column() {
                    Text('弹幕接口地址')
                      .fontSize(12)
                      .fontColor(Palette.textSecondary(this.isDark))
                    TextInput({ placeholder: 'https://dm.aobreeze.com/<TOKEN> 或自建 danmu_api 根地址，留空不联网', text: this.danmakuApiUrl })
                      .fontSize(12)
                      .width('100%')
                      .onChange((v: string): void => {
                        this.danmakuApiUrl = v;
                        PreferencesUtil.put('danmaku_api_url', v).catch((): void => {});
                      })
                    Text('本地弹幕文件')
                      .fontSize(12)
                      .fontColor(Palette.textSecondary(this.isDark))
                    Row({ space: 10 }) {
                      Text(this.danmakuLocalPath.length > 0
                        ? this.danmakuLocalPath.substring(this.danmakuLocalPath.lastIndexOf('/') + 1)
                        : '未选择')
                        .fontSize(DS.smallFont(this.bp))
                        .fontColor(this.danmakuLocalPath.length > 0 ? Palette.textPrimary(this.isDark) : Palette.textTertiary(this.isDark))
                        .layoutWeight(1)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Button('选择文件')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .padding({ left: 16, right: 16 })
                        .onClick((): void => {
                          const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
                          DanmakuService.pickLocal(ctx, ctx.filesDir).then((p: string): void => {
                            if (p.length === 0) return;
                            this.danmakuLocalPath = p;
                            PreferencesUtil.put('danmaku_local_path', p).catch((): void => {});
                            promptAction.showToast({ message: '本地弹幕已导入' });
                          }).catch((e: Error): void => {
                            promptAction.showToast({ message: '导入失败: ' + formatError(e) });
                          });
                        })
                    }
                    .width('100%')
                    .margin({ top: 6 })
                  }
                  .width('100%')
                  .padding({ left: 16, right: 16 })
                  .alignItems(HorizontalAlign.Start)
                  .margin({ top: 8, bottom: 8 })
                  this.RowDivider()
                  Column() {
                    Text('弹幕字号')
                      .fontSize(DS.bodyFont(this.bp))
                      .fontColor(Palette.textPrimary(this.isDark))
                    Text('输入数字字号，默认 25，范围 12-72')
                      .fontSize(DS.smallFont(this.bp))
                      .fontColor(Palette.textSecondary(this.isDark))
                      .margin({ top: 3 })
                    Row({ space: 8 }) {
                      TextInput({ placeholder: '25', text: this.danmakuFontSizeInput })
                        .fontSize(14)
                        .layoutWeight(1)
                        .height(36)
                        .maxLength(3)
                        .onChange((v: string): void => { this.danmakuFontSizeInput = v; })
                      Text('应用')
                        .fontSize(14)
                        .fontColor(Palette.accent())
                        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                        .borderRadius(16)
                        .backgroundColor($r('app.color.comp_background_chip'))
                        .onClick(() => this.applyDanmakuFontSize())
                    }
                    .width('100%')
                    .margin({ top: 8 })
                  }
                  .width('100%')
                  .padding({ left: 16, right: 16, top: 10, bottom: 10 })
                  this.RowDivider()
                  this.SettingToggleRow({ label: '随机弹幕颜色', subtitle: '每条弹幕使用不同的随机颜色', isOn: this.danmakuRandomColor, onChange: (v: boolean): void => { this.danmakuRandomColor = v; PreferencesUtil.putBool('danmaku_random_color', v).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingSelectRow({ label: '弹幕透明度', subtitle: '弹幕整体透明度', value: this.danmakuOpacityLabel(), options: ['100%', '80%', '60%', '40%'], onSelect: (index: number): void => { const vals: number[] = [1, 0.8, 0.6, 0.4]; this.danmakuOpacity = vals[index]; PreferencesUtil.put('danmaku_opacity', vals[index].toString()).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingSelectRow({ label: '弹幕速度', subtitle: '滚动弹幕移动速度', value: this.danmakuSpeedLabel(), options: ['慢', '标准', '快'], onSelect: (index: number): void => { const vals: number[] = [0.7, 1, 1.4]; this.danmakuSpeed = vals[index]; PreferencesUtil.put('danmaku_speed', vals[index].toString()).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingSelectRow({ label: '弹幕显示区域', subtitle: '控制弹幕占用画面高度', value: this.danmakuAreaLabel(), options: ['1/4', '1/3', '1/2', '3/4', '全部'], onSelect: (index: number): void => { const vals: number[] = [0.25, 0.33, 0.5, 0.75, 1]; this.danmakuArea = vals[index]; PreferencesUtil.put('danmaku_area', vals[index].toString()).catch((): void => {}); } })
                  this.RowDivider()
                  Text('支持弹幕类型：B站 XML、通用 JSON（含弹弹play comments/p 格式）、本地 .xml / .json / .txt；接口支持 danmu_api 的 /danmaku 或 dandanplay 兼容 API。')
                    .fontSize(12)
                    .fontColor(Palette.textSecondary(this.isDark))
                    .width('100%')
                    .padding({ left: 16, right: 16, top: 10, bottom: 12 })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                } else if (this.settingsTab === 4) {
                  this.GroupTitle('任务概览')
                MagnetEntryCard({ isDark: this.isDark })
                .margin({ left: 20, right: 20, bottom: 10 })

                  this.GroupTitle('下载管理')
                Column() {
                  this.SettingRow({ label: '磁力任务管理', subtitle: '查看下载进度、暂停 / 继续、删除任务、选择文件与边下边播', value: '进入', isPill: false,
                    action: (): void => { router.pushUrl({ url: 'pages/MagnetTasksPage' }).catch((): void => {}); } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                  this.GroupTitle('说明')
                Column() {
                  Text('• 支持磁力链接与 .torrent 种子，下载文件保存在应用私有目录。\n• Tracker 每天自动从订阅源获取活跃节点，可在上方卡片手动更新或修改订阅源。\n• 仅提供本地 BT 下载能力，不内置索引或搜索站点，请用于合法授权内容。')
                    .fontSize(12)
                    .fontColor(Palette.textSecondary(this.isDark))
                    .lineHeight(19)
                    .width('100%')
                    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                } else if (this.settingsTab === 5) {
                  this.GroupTitle('网络代理')
                Column() {
                  this.SettingToggleRow({ label: 'GitHub 镜像加速', subtitle: '开启后 GitHub 请求优先走代理，失败自动回落直连（下载与猫源内部请求）', isOn: this.mirrorEnabled,
                    onChange: (v: boolean): void => { this.mirrorEnabled = v; PreferencesUtil.putBool('mirror_enabled', v).then((): void => { resetHostBreakers(); getCatVodNodeRuntime().writeMirrorConfig(); }).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingRow({ label: '镜像站点', subtitle: '一行一个代理/镜像地址，下载时依次优先尝试', value: this.mirrorSites.split('\n').filter((s: string): boolean => s.trim().length > 0).length + ' 个', isPill: false,
                    action: (): void => { this.mirrorSitesInput = this.mirrorSites; this.showMirrorDialog = true; } })
                  this.RowDivider()
                  this.SettingRow({ label: '自动获取最佳节点', subtitle: this.ghProxyTestProgress.length > 0 ? this.ghProxyTestProgress : '测速内置加速节点，取延迟最短的 5 个写入镜像站点', value: this.ghProxyTesting ? '测速中…' : '开始', isPill: false,
                    action: (): void => { if (!this.ghProxyTesting) this.autoDetectBestProxies().catch((): void => {}); } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                  this.GroupTitle('网盘')
                Column() {
                  this.SettingRow({ label: 'Cookie 配置', subtitle: '阿里 / 夸克 / UC / 115 / 百度 / 光鸭 / 联通 / AList / WebDAV / 哔哩', value: '进入配置', isPill: false, action: (): void => { router.pushUrl({ url: 'pages/PanConfigPage' }); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: '网盘本地代理', subtitle: '本机 127.0.0.1 注入 Cookie/Referer/UA 并透传 Range，兼容不支持 header 的播放器', isOn: this.panLocalProxy, onChange: (v: boolean): void => { this.panLocalProxy = v; PreferencesUtil.putBool('pan_local_proxy', v).catch((): void => {}); } })
                  this.RowDivider()
                  this.SettingToggleRow({ label: '网盘并发加速', subtitle: '4 路 Range 并发预取，缓解网盘 CDN 单连接限速导致的卡顿；关闭后回退单连接', isOn: this.panBoostEnabled, onChange: (v: boolean): void => { this.panBoostEnabled = v; PreferencesUtil.putBool('pan_boost_enabled', v).catch((): void => {}); } })
                }
                .backgroundColor(Palette.surface(this.isDark))
                .borderRadius(16)
                .margin({ left: 20, right: 20, bottom: 10 })

                } else if (this.settingsTab === 6) {
                  BackupRestorePanel({ onRestored: () => { this.afterBackupRestore().catch((): void => {}); } })
                } else if (this.settingsTab === 7) {
                  this.SponsorPanel()
                } else if (this.settingsTab === 8) {
                  this.DebugPanel()
                } else {
                  this.AboutPanel()
                }
                }
                .width('100%')
                .translate({ x: this.swipeDx })
                // 底部留白
                Column()
                  .width('100%')
                  .height(40)
              }
              .width('100%')
              .padding({ top: 4, bottom: 20 + this.bottomSafe })
              .constraintSize({ maxWidth: isWide(this.bp) ? 680 : 10000 })
            }
            .padding({ top: this.topSafe + 56 })
            .width('100%')
            .layoutWeight(1)
            .align(Alignment.Top)
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.Spring)
            .gesture(
              PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 10 })
                .onActionUpdate((ev: GestureEvent): void => { this.onSettingsSwipeUpdate(ev.offsetX); })
                .onActionEnd((ev: GestureEvent): void => { this.onSwipeEnd(ev.offsetX); })
            )
            .onDidScroll((_x: number, y: number): void => { if (this.navTouching) { this.scrollY = y; } })
            .onTouch((event: TouchEvent): void => { this.navTouching = event.type === TouchType.Down || event.type === TouchType.Move; })
          }
          .width('100%')
          .height('100%')
          .padding({ left: Math.max(this.leftSafe, this.rightSafe), right: Math.max(this.leftSafe, this.rightSafe) })
          .backgroundColor(Palette.bg(this.isDark))

          // ========== 源状态/检测对话框 ==========
          if (this.showDiagDialog) {
            this.DiagDialog()
          }
          if (this.showStatusDialog) {
            this.SourceStatusDialog()
          }

          // ========== 清除缓存与数据选择对话框 ==========
          if (this.showClearDataDialog) {
            BottomSheet({
              show: true,
              title: '清除缓存与数据',
              sheetHeight: 600,
              onClose: () => { if (!this.clearingData) { this.showClearDataDialog = false; } }
            }) {
              Column() {
                Text('请选择要清除的数据类别，未勾选的类别将保留。')
                  .fontSize(13)
                  .fontColor(Palette.textSecondary(this.isDark))
                  .width('100%')
                  .lineHeight(20)

                Column({ space: 2 }) {
                  this.ClearDataItem('订阅配置', '订阅地址、订阅内容、订阅历史与失败地址记录',
                    this.clearSubscription, (v: boolean): void => { this.clearSubscription = v; })
                  this.ClearDataItem('运行模式', 'JIT/解释模式选择及各运行时标记',
                    this.clearJvmMode, (v: boolean): void => { this.clearJvmMode = v; })
                  this.ClearDataItem('其他偏好设置', '弹幕/播放设置、主题、图标、首页排序等',
                    this.clearPrefs, (v: boolean): void => { this.clearPrefs = v; })
                  this.ClearDataItem('观看历史', '全部观看记录与搜索历史',
                    this.clearHistory, (v: boolean): void => { this.clearHistory = v; })
                  this.ClearDataItem('收藏', '已收藏的影片与剧集',
                    this.clearCollect, (v: boolean): void => { this.clearCollect = v; })
                  this.ClearDataItem('应用文件', '本地媒体包、弹幕、字幕及应用内下载文件',
                    this.clearFiles, (v: boolean): void => { this.clearFiles = v; })
                  this.ClearDataItem('磁力下载', '磁力任务、元数据、下载进度及已下载的种子文件',
                    this.clearMagnet, (v: boolean): void => { this.clearMagnet = v; })
                  this.ClearDataItem('应用缓存', '临时缓存文件',
                    this.clearCache, (v: boolean): void => { this.clearCache = v; })
                }
                .width('100%')
                .margin({ top: 6 })

                Text('此操作不可撤销；已下载到公共目录的文件不受影响。勾选任一偏好类后应用将重启。')
                  .fontSize(11)
                  .fontColor($r('app.color.warning'))
                  .width('100%')
                  .lineHeight(16)
                  .margin({ top: 8 })

                Row({ space: 12 }) {
                  Button('取消')
                    .btnSecondarySettings(this.bp, this.isDark)
                    .layoutWeight(1)
                    .enabled(!this.clearingData)
                    .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                    .onClick(() => { if (!this.clearingData) this.showClearDataDialog = false; })
                  Button(this.clearingData ? '清除中…' : '确认清除')
                    .btnDangerSettings(this.bp)
                    .layoutWeight(1)
                    .enabled(!this.clearingData)
                    .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                    .onClick(() => { this.confirmClearData().catch((): void => {}); })
                }
                .width('100%')
                .margin({ top: 14 })
              }
              .width('100%')
            }
          }

          if (this.showMetaKeyDialog) {
            BottomSheet({
              show: true,
              title: this.metaKeyTitle(this.metaKeyTarget),
              sheetHeight: 300,
              onClose: () => { this.showMetaKeyDialog = false; }
            }) {
              Column({ space: 12 }) {
                Text(this.metaKeyHint(this.metaKeyTarget))
                  .fontSize(12)
                  .fontColor(Palette.textSecondary(this.isDark))
                  .width('100%')
                TextInput({ text: this.inputMetaKey, placeholder: '粘贴 API Key' })
                  .type(InputType.Password)
                  .width('100%')
                  .height(44)
                  .fontSize(14)
                  .fontColor(Palette.textPrimary(this.isDark))
                  .backgroundColor($r('app.color.comp_background_chip'))
                  .borderRadius(8)
                  .onChange((v: string): void => {
                    this.inputMetaKey = v;
                    this.metaKeyCheckMsg = '';
                  })
                if (this.metaKeyCheckMsg.length > 0) {
                  Text(this.metaKeyCheckMsg)
                    .fontSize(12)
                    .fontColor(this.metaKeyCheckMsg.startsWith('不可用') ? $r('app.color.danger') : Palette.textSecondary(this.isDark))
                    .width('100%')
                }
                Row({ space: 10 }) {
                  Button('取消')
                    .btnSecondarySettings(this.bp, this.isDark)
                    .layoutWeight(1)
                    .onClick(() => { this.showMetaKeyDialog = false; })
                  Button(this.metaKeyChecking ? '验证中…' : '保存')
                    .btnPrimarySettings(this.bp)
                    .enabled(!this.metaKeyChecking)
                    .layoutWeight(1)
                    .onClick(() => { this.saveMetaKeyDialog().catch((): void => {}); })
                }
                .width('100%')
                .margin({ top: 6 })
              }
              .width('100%')
            }
          }

          // ========== 配置地址对话框 ==========
          if (this.showConfigUrlDialog) {
            BottomSheet({
              show: true,
              title: '配置地址',
              // 自适应内容高度：原先固定 580 会在弹窗上方/下方留下大片空白
              sheetHeight: 0,
              onClose: () => { this.showConfigUrlDialog = false; }
            }) {
              Column() {
                    this.SettingSelectRow({
                      label: '源类型',
                      subtitle: '自动识别或手动指定本次输入的加载方式；海阔规则作为独立线路，不与其它线路混合',
                      value: this.configKindLabel(),
                      options: ['自动识别', 'TVBox', '猫源', '海阔'],
                      onSelect: (index: number): void => {
                        const kinds: string[] = [LINE_KIND_AUTO, LINE_KIND_TVBOX, LINE_KIND_CATVOD, LINE_KIND_HIKER];
                        this.inputConfigKind = kinds[index];
                        this.inputUrlHint = this.validateConfigInput(this.inputConfigUrl);
                      }
                    })

                    TextArea({ text: this.inputConfigUrl, placeholder: this.configInputPlaceholder() })
                      .width('100%')
                      .height(110)
                      .fontSize(14)
                      .fontColor(Palette.textPrimary(this.isDark))
                      .backgroundColor(($r('app.color.comp_background_chip')))
                      .borderRadius(8)
                      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                      .copyOption(CopyOptions.LocalDevice)
                      .enabled(!this.loading)
                      .onChange((val: string): void => {
                        this.inputConfigUrl = val;
                        this.inputUrlHint = this.validateConfigInput(val);
                      })

                    Text(this.inputUrlHint.length > 0 ? this.inputUrlHint :
                      (this.inputConfigKind === LINE_KIND_HIKER
                        ? '多条云口令请点「批量导入海阔口令」一次全部加入线路；单条可直接点「加载」激活'
                        : '当前类型：' + this.configKindLabel() + '；每行一个地址（最多 10 条），加载后合并所有源'))
                      .fontSize(DS.smallFont(this.bp) - 1)
                      .fontColor(this.inputUrlHint.length > 0 ? $r('app.color.warning') : Palette.textTertiary(this.isDark))
                      .width('100%')
                      .margin({ top: 8 })

                    if (this.inputConfigKind === LINE_KIND_HIKER || extractHikerImportEntries(this.inputConfigUrl).length > 0) {
                      Column() {
                        Button(this.hikerBatchImporting ? this.hikerBatchProgress
                          : '批量导入海阔口令（一次全部加入线路，自动去重）')
                          .btnSecondarySettings(this.bp, this.isDark)
                          .width('100%')
                          .enabled(!this.loading && !this.hikerBatchImporting)
                          .onClick(() => { this.batchImportHikerCodes().catch((): void => {}); })
                        Text('支持多行混贴：云5oooole / 云6oooole 口令、￥home_rule_url￥合集、￥home_sub￥订阅、￥home_rule￥规则 JSON 等 ￥xxx￥ 协议；重复口令与相同规则自动跳过，不切换当前播放线路')
                          .fontSize(DS.smallFont(this.bp) - 2)
                          .fontColor(Palette.textTertiary(this.isDark))
                          .width('100%')
                          .margin({ top: 4 })
                      }
                      .width('100%')
                      .margin({ top: 10 })
                    }

                    if (this.failedConfigUrls.length > 0 && this.getConfigUrlLines().length > 0) {
                      Scroll() {
                        Column() {
                          ForEach(this.getConfigUrlLines(), (url: string, index: number) => {
                            Row() {
                              Text(this.isFailedUrl(url) ? '✕ 失效' : '✓ 正常')
                                .fontSize(12)
                                .fontColor(this.isFailedUrl(url) ? $r('app.color.warning') : $r('app.color.success'))
                                .width(52)
                              Text(url.length > 42 ? url.substring(0, 42) + '...' : url)
                                .fontSize(12)
                                .fontColor(this.isFailedUrl(url) ? $r('app.color.warning') : Palette.textSecondary(this.isDark))
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .layoutWeight(1)
                            }
                            .width('100%')
                            .margin({ top: 4 })
                          }, (url: string, index: number): string => 'cfg_status_' + index + '_' + url)
                        }
                        .width('100%')
                      }
                      .width('100%')
                      .height(80)
                      .margin({ top: 8 })
                      .scrollBar(BarState.Off)
                      .edgeEffect(EdgeEffect.Spring)

                      Row() {
                        Blank()
                        Button('删除失效地址')
                          .btnDangerSettings(this.bp)
                          .onClick(() => { this.removeFailedUrls(); })
                      }
                      .width('100%')
                      .margin({ top: 4 })
                    }

                    if (this.loading) {
                      Row() {
                        LoadingProgress()
                          .width(24)
                          .height(24)
                          .color(Palette.accent())
                        Column({ space: 3 }) {
                          Text(this.loadHint.length > 0 ? this.loadHint : '正在加载…')
                            .fontSize(DS.smallFont(this.bp))
                            .fontColor(Palette.textPrimary(this.isDark))
                            .width('100%')
                          Text('已等待 ' + String(this.loadElapsedSec) + ' 秒，请勿退出')
                            .fontSize(DS.smallFont(this.bp) - 2)
                            .fontColor(Palette.textTertiary(this.isDark))
                            .width('100%')
                        }
                        .layoutWeight(1)
                        .alignItems(HorizontalAlign.Start)
                        .margin({ left: 10 })
                      }
                      .width('100%')
                      .alignItems(VerticalAlign.Center)
                      .padding({ left: 12, right: 12, top: 10, bottom: 10 })
                      .backgroundColor($r('app.color.comp_background_chip'))
                      .borderRadius(8)
                      .margin({ top: 12 })
                    }

                    Row({ space: 8 }) {
                      Button('选择本地配置')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1)
                        .enabled(!this.loading)
                        .onClick(() => { this.importLocalConfigFromPicker(false); })
                      Button('导入本地包 ZIP')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1)
                        .enabled(!this.loading)
                        .onClick(() => { this.importLocalConfigFromPicker(true); })
                    }
                    .width('100%')
                    .margin({ top: 10 })

                    if (this.localImportHint.length > 0) {
                      Text(this.localImportHint)
                        .fontSize(DS.smallFont(this.bp) - 1)
                        .fontColor(Palette.textSecondary(this.isDark))
                        .width('100%')
                        .margin({ top: 6 })
                    }

                    // 局域网扫码配置：手机同网段扫码打开网页，填接口地址推送到电视输入框
                    if (!this.showLanQr) {
                      Button('📱 扫码配置（手机推送地址）')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .width('100%')
                        .margin({ top: 10 })
                        .enabled(!this.loading)
                        .onClick(() => { this.startLanConfig(); })
                    } else {
                      Column() {
                        QRCode(this.lanIp.length > 0 ? ('http://' + this.lanIp + ':9978/') : '')
                          .width(140).height(140).color($r('app.color.diagnostic_panel'))
                          .backgroundColor($r('app.color.font_on_brand')).padding(8).borderRadius(8)
                        Text(this.lanIp.length > 0 ? ('手机扫码或访问 http://' + this.lanIp + ':9978/') : '未获取到局域网 IP，请确认已连 Wi-Fi')
                          .fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 8 })
                        Button('关闭扫码')
                          .btnSecondarySettings(this.bp, this.isDark)
                          .margin({ top: 8 })
                          .onClick(() => { this.stopLanConfig(); })
                      }
                      .width('100%').margin({ top: 12 })
                    }

                    Row() {
                      Button(this.loading ? '隐藏' : '取消')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1)
                        .onClick(() => { this.showConfigUrlDialog = false; })

                      Button(this.loading ? '加载中…' : '加载')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1)
                        .margin({ left: 12 })
                        .enabled(!this.loading)
                        .onClick(() => {
                          this.pendingNaming = true;
                          this.namingDone = false;
                          this.loadConfig();
                        })
                    }
                    .width('100%')
                    .margin({ top: 20 })
              }
              .width('100%')
            }
          }

          // ========== GitHub 镜像站点对话框 ==========
          if (this.showMirrorDialog) {
            BottomSheet({
              show: true,
              title: 'GitHub 镜像站点',
              sheetHeight: 0,
              onClose: () => { this.showMirrorDialog = false; }
            }) {
              Column() {
                Text('开启镜像加速后，GitHub 下载优先按下列顺序尝试代理，全部失败再回落直连。仅对 GitHub 域名生效，一行一个地址。')
                  .fontSize(DS.smallFont(this.bp))
                  .fontColor(Palette.textSecondary(this.isDark))
                  .width('100%')
                  .margin({ bottom: 10 })

                TextArea({ text: this.mirrorSitesInput, placeholder: 'https://gh-proxy.com/\nhttps://gitproxy.click/' })
                  .width('100%')
                  .height(150)
                  .fontSize(14)
                  .fontColor(Palette.textPrimary(this.isDark))
                  .backgroundColor($r('app.color.comp_background_chip'))
                  .borderRadius(8)
                  .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                  .copyOption(CopyOptions.LocalDevice)
                  .onChange((val: string): void => { this.mirrorSitesInput = val; })

                Row() {
                  Button('取消')
                    .btnSecondarySettings(this.bp, this.isDark)
                    .layoutWeight(1)
                    .onClick(() => { this.showMirrorDialog = false; })
                  Button('保存')
                    .btnSecondarySettings(this.bp, this.isDark)
                    .layoutWeight(1)
                    .margin({ left: 12 })
                    .onClick(() => { this.saveMirrorSites(); })
                }
                .width('100%')
                .margin({ top: 16 })
              }
              .width('100%')
            }
          }

          // ========== 配置历史对话框（可编辑 + 拖动排序 + 失效自动切换） ==========
          if (this.showWarehouseDialog) {
            BottomSheet({
              show: true,
              title: '选择线路',
              sheetHeight: 480,
              onClose: () => { this.showWarehouseDialog = false; }
            }) {
              Column() {
                    Text('检测到多仓配置，请选择一条线路加载并检测')
                      .fontSize(12)
                      .fontColor(Palette.textSecondary(this.isDark))
                      .margin({ bottom: 12 })
                    Scroll() {
                      Column() {
                        ForEach(this.warehouseLines, (item: Object, index: number) => {
                          Row() {
                            Column() {
                              Text(String((item as Record<string, Object>)['name'] || ('线路 ' + (index + 1))))
                                .fontSize(14)
                                .fontColor(Palette.textPrimary(this.isDark))
                              Text(String((item as Record<string, Object>)['url'] || ''))
                                .fontSize(12)
                                .fontColor(Palette.textTertiary(this.isDark))
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                                .margin({ top: 2 })
                            }
                            .alignItems(HorizontalAlign.Start)
                            .layoutWeight(1)
                          }
                          .width('100%')
                          .padding({ left: 12, right: 12, top: 10, bottom: 10 })
                          .margin({ bottom: 6 })
                          .borderRadius(8)
                          .backgroundColor($r('app.color.comp_background_chip'))
                          .onClick(() => {
                            this.selectWarehouseLine(String((item as Record<string, Object>)['url'] || ''));
                          })
                        }, (item: Object, index: number): string => 'warehouse_' + index + '_' + String((item as Record<string, Object>)['url'] || ''))
                      }
                    }
                    .height(300)
                    Button('取消')
                      .btnSecondarySettings(this.bp, this.isDark)
                      .width('100%')
                      .margin({ top: 12 })
                      .onClick(() => { this.showWarehouseDialog = false; })
              }
              .width('100%')
            }
          }

          if (this.showHistoryDialog) {
            BottomSheet({
              show: true,
              title: '线路切换',
              sheetHeight: 560,
              onClose: () => { this.showHistoryDialog = false; }
            }) {
              Column() {
                this.LineSwitchContent()
                Text('共 ' + this.configLines.length + ' 条线路（海阔独立线路 ' + this.hikerLines.length + ' 条），点击线路直接切换；可编辑或删除')
                  .fontSize(11)
                  .fontColor(Palette.textTertiary(this.isDark))
                  .width('100%')
                  .margin({ bottom: 6 })

                Button('关闭')
                  .btnSecondarySettings(this.bp, this.isDark)
                  .width('100%')
                  .onClick(() => { this.showHistoryDialog = false; })
              }
              .width('100%')
            }
          }

          if (this.showEditLineDialog) {
            BottomSheet({
              show: true,
              title: '编辑线路名称',
              sheetHeight: 220,
              onClose: () => {
                this.showEditLineDialog = false;
                this.openHistoryDialog();
              }
            }) {
              Column({ space: 10 }) {
                Text('名称（默认取地址最后的文件名，不含后缀）')
                  .fontSize(12)
                  .fontColor(Palette.textSecondary(this.isDark))
                  .width('100%')
                TextInput({ text: this.editLineName, placeholder: '请输入线路名称' })
                  .type(InputType.Normal)
                  .width('100%')
                  .height(44)
                  .fontSize(14)
                  .fontColor(Palette.textPrimary(this.isDark))
                  .backgroundColor($r('app.color.comp_background_chip'))
                  .borderRadius(8)
                  .padding({ left: 12, right: 12 })
                  .onChange((val: string): void => { this.editLineName = val; })

                Row({ space: 8 }) {
                  Button('取消')
                    .btnSecondarySettings(this.bp, this.isDark)
                    .layoutWeight(1)
                    .onClick(() => {
                      this.showEditLineDialog = false;
                      this.openHistoryDialog();
                    })
                  Button('保存')
                    .btnSecondarySettings(this.bp, this.isDark)
                    .layoutWeight(1)
                    .onClick(() => { this.commitEditLine(); })
                }
                .width('100%')
                .margin({ top: 8 })
              }
              .width('100%')
            }
          }

          // ========== 配置线路命名对话框（单仓/多仓统一，自动核对已存线路） ==========
          if (this.showNameLinesDialog) {
            BottomSheet({
              show: true,
              title: this.namingTitle,
              sheetHeight: 0,
              onClose: () => { this.cancelNamingLines(); }
            }) {
              Column() {
                Text('已与已存线路核对，重复地址不会重复添加；可修改名称，默认取地址最后的文件名（不含后缀）')
                  .fontSize(12)
                  .fontColor(Palette.textSecondary(this.isDark))
                  .width('100%')
                  .margin({ bottom: 10 })

                Scroll() {
                  Column({ space: 10 }) {
                    ForEach(this.namingLines, (item: ConfigLine, index: number) => {
                      Column({ space: 4 }) {
                        Row({ space: 6 }) {
                          Text('线路 ' + (index + 1) + ' [' + lineKindLabel(item.kind) + ']')
                            .fontSize(12)
                            .fontColor(Palette.textSecondary(this.isDark))
                          if (this.namingExisting[item.url]) {
                            Text('已存在 · 沿用原名称')
                              .fontSize(11)
                              .fontColor(Palette.accent())
                              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                              .borderRadius(4)
                              .backgroundColor($r('app.color.comp_background_chip'))
                          }
                        }
                        .width('100%')
                        TextInput({ text: item.name, placeholder: '请输入线路名称' })
                          .type(InputType.Normal)
                          .width('100%')
                          .height(40)
                          .fontSize(14)
                          .fontColor(Palette.textPrimary(this.isDark))
                          .backgroundColor($r('app.color.comp_background_chip'))
                          .borderRadius(8)
                          .padding({ left: 12, right: 12 })
                          .onChange((val: string): void => {
                            const arr: ConfigLine[] = this.namingLines.slice();
                            arr[index] = createConfigLine(item.url, val, item.kind);
                            this.namingLines = arr;
                          })
                        Text(item.url.length > 80 ? item.url.substring(0, 80) + '…' : item.url)
                          .fontSize(11)
                          .fontColor(Palette.textTertiary(this.isDark))
                          .maxLines(2)
                          .textOverflow({ overflow: TextOverflow.Ellipsis })
                          .width('100%')
                      }
                      .width('100%')
                      .padding({ left: 8, right: 8, top: 8, bottom: 8 })
                      .borderRadius(8)
                      .backgroundColor($r('app.color.diagnostic_panel'))
                    }, (item: ConfigLine, index: number): string => 'naming_' + index + '_' + item.url)
                  }
                  .width('100%')
                }
                .width('100%')
                .height(this.namingLines.length > 3 ? 320 : 110 * this.namingLines.length)
                .scrollBar(BarState.Auto)

                Row({ space: 8 }) {
                  Button('取消')
                    .btnSecondarySettings(this.bp, this.isDark)
                    .layoutWeight(1)
                    .onClick(() => { this.cancelNamingLines(); })
                  Button('确认并继续')
                    .btnSecondarySettings(this.bp, this.isDark)
                    .layoutWeight(1)
                    .onClick(() => { this.commitNamingLines(); })
                }
                .width('100%')
                .margin({ top: 12 })
              }
              .width('100%')
            }
          }

          // ========== 源选择对话框 ==========
          if (this.showSourceDialog) {
            BottomSheet({
              show: true,
              title: '选择源',
              sheetHeight: 480,
              onClose: () => { this.showSourceDialog = false; }
            }) {
              Column() {
                    if (this.sourceList.length === 0) {
                      Text('暂无可用源，请先加载配置')
                        .fontSize(14)
                        .fontColor(Palette.textSecondary(this.isDark))
                        .margin({ top: 20, bottom: 20 })
                    } else {
                      Scroll() {
                        Column() {
                          ForEach(this.sourceList, (item: SourceBean, index: number) => {
                            Row() {
                              Text(item.name)
                                .fontSize(14)
                                .fontColor(Palette.textPrimary(this.isDark))
                                .layoutWeight(1)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })

                              if (item.key === this.currentSourceKey) {
                                SymbolGlyph($r('sys.symbol.checkmark'))
                                  .fontSize(18)
                                  .fontColor([Palette.accent()])
                                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                                  .margin({ left: 8 })
                              }
                            }
                            .width('100%')
                            .padding({ top: 12, bottom: 12, left: 12, right: 12 })
                            .borderRadius(8)
                            .backgroundColor(item.key === this.currentSourceKey ? Palette.border(this.isDark) : ($r('app.color.comp_background_chip')))
                            .margin({ bottom: 6 })
                            .onClick(() => { this.selectSource(item.key); })
                          }, (item: SourceBean, index: number): string => item.key + '_' + index)
                        }
                        .width('100%')
                      }
                      .layoutWeight(1)
                      .constraintSize({ maxHeight: 350 })
                    }

                    Button('关闭')
                      .btnSecondarySettings(this.bp, this.isDark)
                      .width('100%')
                      .margin({ top: 16 })
                      .onClick(() => { this.showSourceDialog = false; })
              }
              .width('100%')
            }
          }

          // ========== 源过滤对话框 ==========
          if (this.showSourceFilterDialog) {
            BottomSheet({
              show: true,
              title: '源过滤',
              sheetHeight: 580,
              onClose: () => { this.showSourceFilterDialog = false; }
            }) {
              Column() {
                    Row() {
                      Column({ space: 3 }) {
                        Text('启用源过滤')
                          .fontSize(DS.bodyFont(this.bp))
                          .fontColor(Palette.textPrimary(this.isDark))
                        Text('按关键字过滤源，搜索/切换源均生效')
                          .fontSize(DS.smallFont(this.bp))
                          .fontColor(Palette.textSecondary(this.isDark))
                          .maxLines(2)
                      }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)
                      Toggle({ type: ToggleType.Switch, isOn: this.inputFilterNonVideo })
                        .systemMaterial(materialFor(GlassScene.FLOATING_PILL, this.materialRevision))
                        .selectedColor(Palette.accentFill())
                        .onChange((v: boolean): void => { this.inputFilterNonVideo = v; })
                    }
                    .width('100%')
                    .padding({ top: 6, bottom: 6 })
                    .alignItems(VerticalAlign.Center)

                    Row() {
                      Column({ space: 3 }) {
                        Text('隐藏非视频分类')
                          .fontSize(DS.bodyFont(this.bp))
                          .fontColor(Palette.textPrimary(this.isDark))
                        Text('分类解析时隐藏小说/漫画/图片/文章等，保留视频、直播与听书/音频')
                          .fontSize(DS.smallFont(this.bp))
                          .fontColor(Palette.textSecondary(this.isDark))
                          .maxLines(2)
                      }
                      .alignItems(HorizontalAlign.Start)
                      .layoutWeight(1)
                      Toggle({ type: ToggleType.Switch, isOn: this.inputFilterNonVideoCategories })
                        .systemMaterial(materialFor(GlassScene.FLOATING_PILL, this.materialRevision))
                        .selectedColor(Palette.accentFill())
                        .onChange((v: boolean): void => { this.inputFilterNonVideoCategories = v; })
                    }
                    .width('100%')
                    .padding({ top: 6, bottom: 6 })
                    .alignItems(VerticalAlign.Center)

                    Text('过滤关键字')
                      .fontSize(DS.smallFont(this.bp))
                      .fontColor(Palette.textSecondary(this.isDark))
                      .width('100%')
                      .margin({ top: 8, bottom: 6 })

                    TextArea({ text: this.inputSourceFilterKeywords, placeholder: '多个关键字用空格分隔，例如：小说 听书 音乐' })
                      .width('100%')
                      .height(96)
                      .fontSize(14)
                      .fontColor(Palette.textPrimary(this.isDark))
                      .backgroundColor(($r('app.color.comp_background_chip')))
                      .borderRadius(8)
                      .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                      .copyOption(CopyOptions.LocalDevice)
                      .onChange((val: string): void => { this.inputSourceFilterKeywords = val; })

                    Text('命中任一关键字的源，将不会出现在搜索、切换源、选择源等位置')
                      .fontSize(DS.smallFont(this.bp) - 1)
                      .fontColor(Palette.textTertiary(this.isDark))
                      .width('100%')
                      .margin({ top: 8 })

                    Row() {
                      Button('取消')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1)
                        .margin({ right: 8 })
                        .onClick(() => { this.showSourceFilterDialog = false; })
                      Button('保存')
                        .btnPrimarySettings(this.bp)
                        .layoutWeight(1)
                        .onClick(() => { this.saveSourceFilterDialog(); })
                    }
                    .width('100%')
                    .margin({ top: 16 })
              }
              .width('100%')
            }
          }

          // ========== 空源过滤对话框 ==========
          if (this.showEmptySourceDialog) {
            BottomSheet({
              show: true,
              title: '空源过滤',
              sheetHeight: 480,
              onClose: () => { this.showEmptySourceDialog = false; }
            }) {
              Column() {
                    Text('检测每个源是否能获取到资源，无返回的源会被隐藏，搜索时也不参与')
                      .fontSize(12)
                      .fontColor(Palette.textSecondary(this.isDark))
                      .margin({ bottom: 16 })

                    Row() {
                      Text('隐藏无资源的源')
                        .fontSize(14)
                        .fontColor(Palette.textPrimary(this.isDark))
                        .layoutWeight(1)
                      Toggle({ type: ToggleType.Switch, isOn: this.hideEmptySources })
                        .systemMaterial(materialFor(GlassScene.FLOATING_PILL, this.materialRevision))
                        .onChange((on: boolean): void => {
                          this.toggleHideEmptySources(on).then((): void => {}).catch((): void => {});
                        })
                    }
                    .width('100%')
                    .padding({ top: 10, bottom: 10 })

                    Text(this.emptyKeysCount > 0 ? ('已标记空源：' + this.emptyKeysCount + ' 个') : '尚未检测')
                      .fontSize(14)
                      .fontColor(Palette.textSecondary(this.isDark))
                      .width('100%')
                      .margin({ top: 6, bottom: 6 })

                    if (this.statusBusy) {
                      Text('检测中…' + this.statusDone + '/' + this.statusTotal + '，请勿退出应用')
                        .fontSize(12)
                        .fontColor(Palette.textSecondary(this.isDark))
                        .width('100%')
                        .margin({ top: 4, bottom: 4 })
                    }

                    Row() {
                      Button(this.guardPrepareText.length > 0 ? '准备规则…' : (this.statusBusy ? '检测中…' : '立即检测'))
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1)
                        .enabled(!this.statusBusy)
                        .onClick(() => { this.runProbeEmptySources().then((): void => {}).catch((): void => {}); })

                      Button('清除标记')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1)
                        .margin({ left: 8 })
                        .enabled(!this.statusBusy && this.emptyKeysCount > 0)
                        .onClick(() => { this.clearEmptySourceCache().then((): void => {}).catch((): void => {}); })
                    }
                    .width('100%')
                    .margin({ top: 10 })

                    Button('关闭')
                      .btnSecondarySettings(this.bp, this.isDark)
                      .width('100%')
                      .margin({ top: 10 })
                      .onClick(() => { this.showEmptySourceDialog = false; })
              }
              .width('100%')
            }
          }

          // ========== 直播地址对话框 ==========
          if (this.showLiveDialog) {
            BottomSheet({
              show: true,
              title: '直播地址',
              sheetHeight: 560,
              onClose: () => { this.showLiveDialog = false; }
            }) {
              Column() {
                    TextInput({ text: this.inputLiveUrl, placeholder: '请输入直播地址' })
                      .type(InputType.Normal)
                      .enterKeyType(EnterKeyType.Done)
                      .width('100%')
                      .height(48)
                      .fontSize(14)
                      .fontColor(Palette.textPrimary(this.isDark))
                      .backgroundColor(($r('app.color.comp_background_chip')))
                      .borderRadius(8)
                      .padding({ left: 12, right: 12 })
                      .copyOption(CopyOptions.LocalDevice)
                      .onChange((val: string): void => {
                        this.inputLiveUrl = val;
                      })

                    if (this.liveHistoryList.length > 0) {
                      Text('历史地址 (最多 5 条)')
                        .fontSize(12)
                        .fontColor(Palette.textSecondary(this.isDark))
                        .width('100%')
                        .margin({ top: 14, bottom: 8 })
                      List({ space: 6 }) {
                        ForEach(this.liveHistoryList.slice(0, 5), (item: string, index: number) => {
                          ListItem() {
                            Row() {
                              if (this.editingLiveIndex === index) {
                                TextInput({ text: item, placeholder: '直播地址' })
                                  .type(InputType.Normal)
                                  .fontSize(14)
                                  .fontColor(Palette.textPrimary(this.isDark))
                                  .placeholderColor(Palette.textSecondary(this.isDark))
                                  .layoutWeight(1)
                                  .height(38)
                                  .backgroundColor(Color.Transparent)
                                  .style(TextInputStyle.Inline)
                                  .textAlign(TextAlign.Start)
                                  .padding({ left: 4, right: 4, top: 8, bottom: 8 })
                                  .caretColor(Palette.accent())
                                  .copyOption(CopyOptions.LocalDevice)
                                  .onChange((v: string): void => { this.updateLiveHistoryItem(index, v); })
                                  .onSubmit((): void => {
                                    this.getUIContext()?.animateTo({ duration: 180, curve: Curve.EaseOut }, () => { this.commitLiveHistoryEdit(); });
                                  })
                              } else {
                                Text(item)
                                  .fontSize(14)
                                  .fontColor(Palette.textPrimary(this.isDark))
                                  .layoutWeight(1)
                                  .maxLines(1)
                                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                                  .padding({ left: 4, top: 8, bottom: 8 })
                              }

                              Text('使用')
                                .fontSize(12)
                                .fontColor(Palette.textPrimary(this.isDark))
                                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                                .borderRadius(8)
                                .backgroundColor(($r('app.color.comp_background_elevated')))
                                .margin({ left: 6 })
                                .clickEffect({ level: ClickEffectLevel.LIGHT })
                                .onClick(() => {
                                  this.getUIContext()?.animateTo({ duration: 180, curve: Curve.EaseOut }, () => { this.selectLiveHistoryUrl(this.liveHistoryList[index]); });
                                })

                              SymbolGlyph(this.editingLiveIndex === index ? $r('sys.symbol.checkmark') : $r('sys.symbol.square_and_pencil'))
                                .fontSize(18)
                                .fontColor([this.editingLiveIndex === index ? Palette.accent() : Palette.textSecondary(this.isDark)])
                                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                                .padding(6)
                                .margin({ left: 4 })
                                .animation({ duration: 180, curve: Curve.EaseOut })
                                .clickEffect({ level: ClickEffectLevel.LIGHT })
                                .onClick(() => {
                                  this.getUIContext()?.animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
                                    if (this.editingLiveIndex === index) { this.commitLiveHistoryEdit(); }
                                    else { this.editingLiveIndex = index; }
                                  });
                                })

                              SymbolGlyph($r('sys.symbol.trash'))
                                .fontSize(18)
                                .fontColor([Palette.textSecondary(this.isDark)])
                                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                                .padding(6)
                                .margin({ left: 4 })
                                .clickEffect({ level: ClickEffectLevel.LIGHT })
                                .accessibilityDescription('删除该记录')
                                .onClick(() => {
                                  this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.removeLiveHistoryItem(index); });
                                })
                            }
                            .width('100%')
                            .padding({ top: 4, bottom: 4, left: 10, right: 6 })
                            .borderRadius(8)
                            .backgroundColor(($r('app.color.comp_background_chip')))
                          }
                        }, (item: string, index: number): string => 'lh' + index + '_' + item)
                      }
                      .listDirection(Axis.Vertical)
                      .scrollBar(BarState.Off)
                      .width('100%')
                      .clip(false)
                      .constraintSize({ maxHeight: 5 * 54 + 4 })
                    }

                    Row() {
                      Button('取消')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1)
                        .onClick(() => { this.showLiveDialog = false; })

                      Button('保存')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1)
                        .margin({ left: 12 })
                        .onClick(() => { this.saveLiveUrl(); })
                    }
                    .width('100%')
                    .margin({ top: 20 })
              }
              .width('100%')
            }
          }

          // ========== 解析接口对话框 ==========
          if (this.showParseDialog) {
            BottomSheet({
              show: true,
              title: '选择解析接口',
              sheetHeight: 480,
              onClose: () => { this.showParseDialog = false; }
            }) {
              Column() {
                    if (this.parseList.length === 0) {
                      Text('暂无解析接口')
                        .fontSize(14)
                        .fontColor(Palette.textSecondary(this.isDark))
                        .margin({ top: 20, bottom: 20 })
                    } else {
                      Scroll() {
                        Column() {
                          ForEach(this.parseList, (item: ParseBean, index: number) => {
                            Row() {
                              Column() {
                                Text(item.name)
                                  .fontSize(14)
                                  .fontColor(item.isDefault ? Palette.accent() : Palette.textPrimary(this.isDark))
                                  .fontWeight(item.isDefault ? FontWeight.Bold : FontWeight.Normal)
                                  .maxLines(1)
                                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                                if (item.type === -1) {
                                  Text('自动尝试所有解析器直到成功')
                                    .fontSize(12)
                                    .fontColor(Palette.textSecondary(this.isDark))
                                    .margin({ top: 2 })
                                    .maxLines(1)
                                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                                }
                              }
                              .alignItems(HorizontalAlign.Start)
                              .layoutWeight(1)

                              if (item.isDefault) {
                                SymbolGlyph($r('sys.symbol.checkmark'))
                                  .fontSize(18)
                                  .fontColor([Palette.accent()])
                                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                                  .margin({ left: 8 })
                              }
                            }
                            .width('100%')
                            .padding({ top: 12, bottom: 12, left: 12, right: 12 })
                            .borderRadius(8)
                            .backgroundColor(item.isDefault ? Palette.border(this.isDark) : ($r('app.color.comp_background_chip')))
                            .margin({ bottom: 6 })
                            .animation({ duration: 180, curve: Curve.EaseOut })
                            .clickEffect({ level: ClickEffectLevel.LIGHT })
                            .onClick(() => {
                              this.getUIContext()?.animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
                                this.selectParse(item.name);
                              });
                            })
                          }, (item: ParseBean, index: number): string => item.name + '_' + index)
                        }
                        .width('100%')
                      }
                      .layoutWeight(1)
                      .constraintSize({ maxHeight: 350 })
                      .scrollBar(BarState.Off)
                    }

                    Button('关闭')
                      .btnSecondarySettings(this.bp, this.isDark)
                      .width('100%')
                      .margin({ top: 16 })
                      .onClick(() => { this.showParseDialog = false; })
              }
              .width('100%')
            }
          }

          // ========== 首页排序对话框 ==========
          if (this.showSortDialog) {
            BottomSheet({
              show: true,
              title: '首页排序',
              sheetHeight: 500,
              onClose: () => { this.showSortDialog = false; }
            }) {
              Column() {
                    Text('长按拖动排序（首页推荐分类固定）')
                      .fontSize(DS.smallFont(this.bp))
                      .fontColor(Palette.textSecondary(this.isDark))
                      .margin({ bottom: 16 })

                    if (this.sortLoading) {
                      Text('加载中…')
                        .fontSize(DS.smallFont(this.bp))
                        .fontColor(Palette.textSecondary(this.isDark))
                        .margin({ top: 20, bottom: 20 })
                    } else if (this.sortCategories.length === 0) {
                      Text('暂无可排序的分类')
                        .fontSize(DS.smallFont(this.bp))
                        .fontColor(Palette.textSecondary(this.isDark))
                        .margin({ top: 20, bottom: 20 })
                    } else {
                      List({ space: 6 }) {
                        ForEach(this.sortCategories, (item: SortData, index: number) => {
                          ListItem() {
                            Row() {
                              Text((index + 1) + '. ' + item.name)
                                .fontSize(DS.smallFont(this.bp))
                                .fontColor(Palette.textPrimary(this.isDark))
                                .layoutWeight(1)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })

                            }
                            .width('100%')
                            .padding({ top: 8, bottom: 8, left: 12, right: 6 })
                            .borderRadius(8)
                            .backgroundColor(this.dragSortIndex === index ? ($r('app.color.comp_background_elevated')) : ($r('app.color.comp_background_chip')))
                            .shadow(this.dragSortIndex === index ? { radius: 18, color: 'rgba(0,0,0,0.28)', offsetX: 0, offsetY: 6 } : { radius: 0, color: 'rgba(0,0,0,0)', offsetX: 0, offsetY: 0 })
                            .translate(this.dragSortIndex === index ? { x: 0, y: this.dragSortOffset } : { x: 0, y: this.sortRowShift(index) })
                            .zIndex(this.dragSortIndex === index ? 10 : 0)
                            .animation(this.dragSortIndex === index ? { duration: 0 } : { duration: 260, curve: Curve.FastOutSlowIn })
                            .gesture(
                              GestureGroup(GestureMode.Sequence,
                                LongPressGesture({ repeat: false, duration: 300 })
                                  .onAction((): void => { this.startSortDrag(index); }),
                                PanGesture({ direction: PanDirection.Vertical, distance: 0 })
                                  .onActionUpdate((ev: GestureEvent): void => { this.commitSortPan(ev.offsetY); })
                                  .onActionEnd((): void => { this.endSortDrag(); })
                                  .onActionCancel((): void => { this.endSortDrag(); })
                              )
                            )
                          }
                        }, (item: SortData, index: number): string => item.id + '_' + index)
                      }
                      .listDirection(Axis.Vertical)
                      .scrollBar(BarState.Off)
                      .width('100%')
                      .clip(false)
                      .constraintSize({ maxHeight: 350 })
                    }

                    Row() {
                      Button('取消')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1)
                        .onClick(() => { this.showSortDialog = false; })
                      Button('保存')
                        .btnSecondarySettings(this.bp, this.isDark)
                        .layoutWeight(1) .margin({ left: 12 })
                        .enabled(!this.sortLoading && this.sortCategories.length > 0)
                        .onClick(() => { this.saveSortOrder(); })
                    }
                    .width('100%').margin({ top: 16 })
              }
              .width('100%')
            }
          }

        }
        .width('100%')
        .height('100%')
      }
      FloatingTabBar({
        active: 'settings',
        isLand: this.isLand,
        isDark: this.isDark,
        rightInset: this.rightSafe,
        bottomInset: this.bottomSafe,
        show: true
      })
      if (this.metaProbeRunning) {
        this.MetaProbeDialog()
      }
      if (this.showRuntimeDialog) {
        this.RuntimeSwitchDialog()
      }
      if (this.showIconPicker) {
        this.IconPickerDialog()
      }
      if (this.sponsorPreview) {
        this.SponsorPreviewOverlay()
      }
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  IconPickerDialog() {
    BottomSheet({
      show: true,
      title: '选择应用图标',
      sheetHeight: 420,
      onClose: (): void => { this.showIconPicker = false; }
    }) {
      Column({ space: 6 }) {
        Text(isAlternateIconSupported()
          ? '选择后立即切换桌面图标与应用内图标'
          : '当前系统版本仅支持应用内图标切换，桌面图标保持默认')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textSecondary(this.isDark))
          .width('100%')
          .margin({ top: -8 })

        Grid() {
          ForEach(APP_ICONS, (item: IconItem): void => {
            GridItem() {
              Column({ space: 4 }) {
                Image(item.res)
                  .width(56)
                  .height(56)
                  .borderRadius(12)
                  .objectFit(ImageFit.Cover)
                Text(item.label)
                  .fontSize(11)
                  .fontColor(item.id === this.appIconId ? Palette.accent() : Palette.textSecondary(this.isDark))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')
              .onClick((): void => { this.onSelectAppIcon(item.id); })
            }
          }, (item: IconItem): string => item.id)
        }
        .columnsTemplate('1fr 1fr 1fr 1fr 1fr')
        .rowsTemplate('1fr 1fr 1fr')
        .columnsGap(6)
        .rowsGap(10)
        .width('100%')
        .height(258)
        .margin({ top: 2 })
      }
      .width('100%')
      .padding({ top: 4 })
    }
  }

  private async onSelectAppIcon(id: string): Promise<void> {
    const ok: boolean = await applyAppIcon(id);
    this.showIconPicker = false;
    if (!isAlternateIconSupported()) {
      promptAction.showToast({ message: '已切换应用内图标（当前系统不支持动态桌面图标）' } as ToastOptions);
    } else if (!ok) {
      promptAction.showToast({ message: '应用内图标已切换，桌面图标切换失败（可能被主题图标占用）' } as ToastOptions);
    } else {
      promptAction.showToast({ message: '已切换图标' } as ToastOptions);
    }
  }
}
