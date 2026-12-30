/**
 * 首页
 * 顶部栏(应用名+时钟) + 横向分类滚动条 + 用户面板/视频网格
 */
import { NetworkImage } from '../components/NetworkImage';
import { router, promptAction } from '@kit.ArkUI';
import { curves } from '@kit.ArkUI';
import { getApiConfig, isPyApi } from '../api/ApiConfig';
import { getPythonRuntime, isPythonNativeStarted } from '../api/PythonRuntime';
import { waitJvmBoot, waitJvmBootWithTimeout, bootJvmAsync, isJvmBootDone, isJvmStarted, getRecordedJvmMode, startJvmWithChoice, getLastJvmError, isLastJitPending } from '../api/JvmBoot';
import { isCatVodMd5Url, getCatVodNodeRuntime, saveNodeRunMode } from '../api/CatVodNodeRuntime';
import { DoubanRecommend, DoubanCategory, DOUBAN_SOURCE_KEY, PREF_HOME_DOUBAN, PREF_HOME_TMDB, PREF_HOME_BAIDU, PREF_HOME_MAOYAN, PREF_HOME_RECO_DIRTY } from '../utils/DoubanRecommend';
import { SourceViewModel, HomeRecommendMode } from '../viewmodel/SourceViewModel';
import { AbsXml, VodItem, emptyAbsXml, HomeResult } from '../model/Movie';
import { MovieSort, SortData, SortFilter, applyCustomOrder, createSortData } from '../model/MovieSort';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { BackupService } from '../utils/BackupService';
import { showLaunchNotices } from '../utils/LaunchNotice';
import { checkOnlineSourceUpdate } from '../utils/OnlineSourceUpdate';
import { MemoryPressureInfo, runMemoryGuardCheck, shouldWarnMemory, claimMemoryWarn, showMemoryPressureDialog, openMemoryGate } from '../utils/MemoryGuard';
import { SourceBean } from '../model/SourceBean';
import { VodCard } from '../components/VodCard';
import { preloadImages } from '../components/NetworkImage';
import { LoadingIndicator } from '../components/LoadingIndicator';
import { EmptyState } from '../components/EmptyState';
import { formatError } from '../utils/HttpUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { getVerticalBreakpointByVp, VerticalBreakpoint, VB_LG, VB_MD, VB_SM, getBottomSafeAreaVp, getTopSafeAreaVp, getTopSafeAreaSync, getLeftSafeAreaVp, getRightSafeAreaVp, getBreakpoint, getBreakpointByWidth, Breakpoint, BP_SM, BP_XS, BP_MD, BP_LG, BP_XL, isWide } from '../utils/ScreenAdapter';
import { DS, Motion } from '../utils/DesignSystem';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor, glowOpacityFor } from '../utils/MaterialSpec';
import { FloatingTabBar } from '../components/FloatingTabBar';
import { display } from '@kit.ArkUI';
import { PageNav } from '../components/PageNav';
import { ArrayDataSource } from '../components/ListDataSource';
import { getIconById, initAppIcon, DEFAULT_ICON_ID } from '../utils/AppIconManager';
import { SplashOverlay } from '../components/SplashOverlay';
import { getSourceScanCosts, formatScanCost, sortSourcesByScanCost } from '../utils/SourceScanCost';
import { DataCache } from '../utils/DataCache';
import { BottomSheet } from '../components/BottomSheet';
import { LineSwitchSheet } from '../components/LineSwitchSheet';
import { getActiveLineKind, getActiveHikerKey, LINE_KIND_HIKER } from '../utils/ConfigLineStore';
import { isHikerApi, isHikerRulesEnabledSync, loadHikerSourceBeans } from '../utils/HikerRuleStore';
const WEEK_DAYS: string[] = ['周日', '周一', '周二', '周三', '周四', '周五', '周六'];

interface RowData {
  rowIndex: number;
  items: VodItem[];
}

@Entry
@Component
struct HomePage {
  @State @Watch('onSortListChange') sortList: SortData[] = [];
  @State currentTid: string = '';
  @State currentTidIndex: number = 0;
  /** 独立「推荐」页：不占用 sortList 的任何原分类 */
  @State isRecommendTab: boolean = true;
  @State doubanCategories: DoubanCategory[] = [];
  private swiperController: SwiperController = new SwiperController();
  /** 切源序号：快速连续切源时只接受最后一次 */
  private switchSourceSeq: number = 0;
  /** 切源期间屏蔽 Swiper.onChange：sortList 从 N→0→M 收缩会触发旧索引回弹回调 */
  private switchingSource: boolean = false;
  /** 程序化 changeIndex 期间的守卫，避免回退动画的中间页码触发 onCategoryClick */
  private swiperSyncing: boolean = false;
  private swiperSyncSeq: number = 0;
  /** 当前 sortList 归属的源，用于识别源切换后强制回到推荐/首个分类 */
  private loadedSortSourceKey: string = '';
  private bannerController: SwiperController = new SwiperController();
  @State bannerIndex: number = 0;
  @State videoList: VodItem[] = [];
  @State currentPage: number = 1;
  @State pagecount: number = 0;
  @State loading: boolean = false;
  @State loadingMore: boolean = false;
  @State hasError: boolean = false;
  @State errorMsg: string = '';
  @State loadingCategoryName: string = '';
  /** 运行环境（JVM / Node）正在启动：显示明确的友好提示，避免用户以为源数据加载失败 */
  @State runtimeStarting: boolean = false;
  /** 当前加载提示文案（运行环境启动 / 切换源 / 分类加载） */
  @State loadingHint: string = '';
  @State sourceName: string = '';
  /** 订阅源菜单缓存：避免每次 build 都重新过滤 getSources() */
  @State private sourceMenuList: SourceBean[] = [];
  /** 切源面板：源数量多时改用可滚动半模态 + 搜索，Menu 对长列表会截断 */
  @State private showSourceSheet: boolean = false;
  /** 左上角 APP 图标：原地弹出的「线路切换」面板（不跳转设置页） */
  @State private showLineSwitchSheet: boolean = false;
  @State private sourceSearchText: string = '';
  /** 切源面板是否处于海阔线路模式（填充全部海阔线路，点击切换海阔规则） */
  @State private hikerMenuActive: boolean = false;
  /** 全源检测耗时（源 key -> ms），用于菜单显示与按快到慢排序 */
  private sourceCostMap: Map<string, number> = new Map<string, number>();
  @State bootGateVisible: boolean = false;
  @State bootGateDone: boolean = false;
  @State bootGateResult: string = '';
  @State bootGatePassed: boolean = false;
  @State bootChoiceError: string = '';
  @State bootStarting: boolean = false;
  @State bootLastJitCrashed: boolean = false;
  @State bootJvmChosen: boolean = false;
  @State bootNodeChosen: boolean = false;
  @State bootNodeMode: string = 'jit';
  @State configLoaded: boolean = false;
  @State hasHomeSource: boolean = false;
  @State currentDate: string = '';
  private sourceKey: string = '';
  private homeTid: string = '';
  private homeVideoList: VodItem[] = [];
  // 分类请求序号：快速连点多个分类时，只接受最后一次点击的结果，避免乱序覆盖
  private categoryReqSeq: number = 0;
  private homeLoadSeq: number = 0;
  /** 上一次加载首页推荐时的来源开关快照，用于返回首页时检测开关变化并自动刷新 */
  private lastRecoSignature: string = '';
  /** 在线源更新应用序号：设置页手动更新后返回首页强制刷新 */
  private lastOnlineConfigSeq: number = AppStorage.get<number>('onlineConfigUpdatedSeq') ?? 0;
  /** 运行环境门闩：避免 initApp / onPageShow 并发重复等待 */
  private runtimeGateRunning: boolean = false;
  private scroller: Scroller = new Scroller();
  @State bottomInset: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State topInset: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @StorageLink('appIconId') appIconId: string = DEFAULT_ICON_ID;
  @State showSplash: boolean = true;
  @State leftInset: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightInset: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  @State showTabBar: boolean = true;
  @State headerHidden: boolean = false;
  @State runtimeLabel: string = '';
  /** 运行环境标签刷新序号：丢弃异步读取 JVM 模式时的过期结果，避免覆盖 py/Node 标签 */
  private runtimeLabelSeq: number = 0;
  @StorageLink('runtime_version') @Watch('onRuntimeVersion') runtimeVersion: number = 0;
  /** 设置页激活海阔独立线路期间：首页立即清旧数据并显示 loading，避免误读老数据 */
  @StorageLink('hiker_line_switching') @Watch('onHikerLineSwitching') hikerLineSwitching: boolean = false;
  @State lineSwitchPending: boolean = false;
  @State showFilter: boolean = false;
  @State filterVersion: number = 0;
  // 面板内暂存的筛选选择，点击 完成 后才会提交到 sd.filterSelect 并触发拉取
  @State pendingFilterSelect: Map<string, string> = new Map();
  private headerAccum: number = 0;
  private categoryScroller: Scroller = new Scroller();
  private clockTimer: number = -1;
  private lastBackTime: number = 0;
  @State exitBackingUp: boolean = false;
  @State bp: Breakpoint = BP_SM;
  @State vbp: VerticalBreakpoint = VB_LG;
  @State isLand: boolean = false;
  @State scrollContentHeight: number = 0;
  @State scrollViewportHeight: number = 0;
  /** 累计滚动位置（onDidScroll 的 yOffset 是每帧增量，这里本地累加成绝对位置，避免每帧同步查 scroller） */
  private scrollPos: number = 0;
  /** 顶部长下滑强制刷新：仅当 scrollPos<=0 时按手指位移累积，松手达阈值触发 */
  private static readonly PULL_REFRESH_THRESHOLD: number = 90;
  @State pullDistance: number = 0;
  private pullTouchStartY: number = -1;
  private pullRefreshing: boolean = false;
  @StorageProp('isDarkMode') isDark: boolean = true;
  @StorageProp('materialRevision') materialRevision: number = 0;
  @StorageProp('emptyProbing') emptyProbing: boolean = false;
  @StorageProp('emptyProbeDone') emptyProbeDone: number = 0;
  @StorageProp('emptyProbeTotal') emptyProbeTotal: number = 0;
  @StorageProp('emptyProbeFound') emptyProbeFound: number = 0;
  @StorageProp('emptyProbeOk') emptyProbeOk: number = 0;
  @StorageProp('emptyProbePending') emptyProbePending: number = 0;
  @StorageProp('emptyProbeShowResult') emptyProbeShowResult: boolean = false;
  @StorageProp('emptyProbeDialogText') @Watch('onProbeDialogText') emptyProbeDialogText: string = '';

    private foldListener: (s: display.FoldStatus) => void = (_s: display.FoldStatus): void => { this.recomputeLayout(); };
  private displayListener: (id: number) => void = (_id: number): void => { this.recomputeLayout(); };
  private winListener: (size: window.Size) => void = (size: window.Size): void => { this.applyWindowSize(size.width, size.height); };
  private winInstance: window.Window | null = null;
  @State winW: number = 0;
  @State winH: number = 0;

  private densityVp(): number {
    try {
      const d = display.getDefaultDisplaySync();
      return d.densityPixels > 0 ? d.densityPixels : 1;
    } catch (e) {
      return 1;
    }
  }

  private applyWindowSize(widthPx: number, heightPx: number): void {
    const den: number = this.densityVp();
    this.winW = widthPx / den;
    this.winH = heightPx / den;
    const curBp: Breakpoint = getBreakpointByWidth(widthPx);
    this.vbp = getVerticalBreakpointByVp(this.winW, this.winH);
    const newIsLand: boolean = isWide(curBp);
    const orientationChanged: boolean = newIsLand !== this.isLand;
    this.isLand = newIsLand;
    if (orientationChanged) {
      setTimeout((): void => {
        try { this.scroller.scrollTo({ xOffset: 0, yOffset: 1 }); } catch (e) {}
        setTimeout((): void => {
          try { this.scroller.scrollTo({ xOffset: 0, yOffset: 0 }); } catch (e) {}
        }, 50);
      }, 120);
    }
  }

  /** 全源检测完成后弹窗汇报（成功/失败数来自 ApiConfig.probeEmptySources） */
  onProbeDialogText(): void {
    const txt: string = this.emptyProbeDialogText;
    if (!txt || txt.length === 0) return;
    try {
      this.getUIContext().getPromptAction().showDialog({
        title: '源检测结果',
        message: txt,
        buttons: [{ text: '知道了', color: $r('app.color.brand') }]
      }).catch((_e: Error): void => {});
    } catch (_e) {
      // 弹窗失败不影响主流程
    }
  }

  private recomputeLayout(): void {
    try {
      if (this.winInstance) {
        const rect = this.winInstance.getWindowProperties().windowRect;
        this.applyWindowSize(rect.width, rect.height);
        return;
      }
    } catch (e) {}
    try {
      const d = display.getDefaultDisplaySync();
      this.applyWindowSize(d.width, d.height);
    } catch (e) {
      this.isLand = isWide(getBreakpoint());
    }
  }

  private initBreakpoint(): void {
    this.recomputeLayout();
  }
  /** avoidAreaChange 回调引用：匿名回调无法 off，会导致监听随进出页面累积并钉住整个页面实例 */
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;
  /** 注册监听时用的窗口实例，供 aboutToDisappear 里 off 用 */
  private avoidWin: window.Window | null = null;


  onRuntimeVersion(): void {
    this.refreshRuntimeLabel();
  }

  /** 线路切换信号：进入时立即清掉旧源列表并强制 loading；结束时交给 onPageShow 拉新源数据 */
  onHikerLineSwitching(): void {
    if (this.hikerLineSwitching) {
      this.lineSwitchPending = true;
      this.clearStaleHomeData('正在切换海阔线路，请稍候…');
    } else {
      this.lineSwitchPending = false;
      if (this.loading) {
        this.loadingHint = '正在加载海阔线路，请稍候…';
      }
    }
  }

  /** 切换线路/源时立即清空旧数据、作废在途请求并进入加载态 */
  private clearStaleHomeData(hint: string): void {
    this.homeLoadSeq++;
    this.categoryReqSeq++;
    this.loading = true;
    this.hasError = false;
    this.errorMsg = '';
    this.loadingHint = hint;
    this.isRecommendTab = true;
    this.showFilter = false;
    this.sortList = [];
    this.onSortListChange();
    this.doubanCategories = [];
    this.videoList = [];
    this.refreshRows();
    this.homeVideoList = [];
    this.currentPage = 1;
    this.pagecount = 0;
    this.currentTid = '';
    this.currentTidIndex = 0;
    this.homeTid = '';
    this.loadedSortSourceKey = '';
    this.scrollPos = 0;
    try { this.scroller.scrollTo({ xOffset: 0, yOffset: 0 }); } catch (_e) {}
  }

  /** 当前主页源是否为 py 脚本源 */
  private isCurrentSourcePy(): boolean {
    try {
      const bean = getApiConfig().getHomeSource();
      return bean !== null && isPyApi(bean.api);
    } catch (_e) {
      return false;
    }
  }

  /** 当前主页源是否为海阔源（csp_HikerRule，内嵌 JVM + Rhino 规则引擎） */
  private isCurrentSourceHiker(): boolean {
    if (getActiveLineKind() === LINE_KIND_HIKER && isHikerRulesEnabledSync()) return true;
    try {
      const bean = getApiConfig().getHomeSource();
      return bean !== null && isHikerApi(bean.api);
    } catch (_e) {
      return false;
    }
  }

  /** 品牌名后小字：按当前源的实际运行方式判断（py 源 / 猫源 / 海阔 / JVM 模式） */
  private async refreshRuntimeLabel(): Promise<void> {
    const seq: number = ++this.runtimeLabelSeq;
    // 1) 当前源为 py 脚本源 → Python
    if (this.isCurrentSourcePy()) {
      this.runtimeLabel = 'Python';
      return;
    }
    // 2) 海阔源 → 内嵌 JVM 中的 HikerRule(Rhino)，与 TVBox Java spider 区分
    if (this.isCurrentSourceHiker()) {
      let mode: string = '';
      try { mode = await getRecordedJvmMode(); } catch (_e) { mode = ''; }
      if (seq !== this.runtimeLabelSeq) return;
      this.runtimeLabel = mode === 'interp' ? 'JVM · 海阔(解释)' : 'JVM · 海阔';
      return;
    }
    // 3) 配置地址为猫源（.js.md5）→ Node.js
    let cfgUrl: string = '';
    try { cfgUrl = PreferencesUtil.getSync('config_url', ''); } catch (_eCfg) { cfgUrl = ''; }
    if (/\.js\.md5(\?.*)?$/i.test(cfgUrl.trim())) {
      this.runtimeLabel = 'Node.js';
      return;
    }
    // 4) 其余 TVBox 源 → JVM 运行模式（异步读取，期间配置可能加载完成，需丢弃过期结果）
    let mode: string = '';
    try { mode = await getRecordedJvmMode(); } catch (_e) { mode = ''; }
    if (seq !== this.runtimeLabelSeq) return;
    this.runtimeLabel = mode === 'jit' ? 'JVM · JIT' : (mode === 'interp' ? 'JVM · 解释' : 'JVM');
  }

  async aboutToAppear() {
    this.initBreakpoint();
    initAppIcon().catch((_e: Error): void => {});
    this.refreshRuntimeLabel();
    this.refreshSourceMenuList();
    try { display.on('change', this.displayListener); display.on('foldStatusChange', this.foldListener); } catch (e) {}
    // 安全区初始化不能拦住首页数据加载（冷启动偶发 window API 未就绪会抛错）
    try { await this.initInset(); } catch (e) { hilog.warn(0x0001, 'YSC', 'initInset skipped: %{public}s', String(e)); }
    // 内存压力提示必须早于任何 JVM 启动 / 启动门 / 启动提示，且与它们串行（R1/R4/R5）
    await this.awaitMemoryWarnGate();
    if (isJvmBootDone()) {
      this.afterBootGate();
      return;
    }
    // 安装后首次运行才检测并记录；之后按已记录模式直接启动，不再每次检测/弹窗
    getRecordedJvmMode().then((mode: string): void => {
      if (mode.length > 0) {
        try {
          bootJvmAsync(this.getUIContext().getHostContext() as common.UIAbilityContext, 0);
        } catch (e) {}
        waitJvmBoot().then((_ok: boolean): void => {
          this.afterBootGate();
        }).catch((_e: Object): void => {
          this.afterBootGate();
        });
        setTimeout((): void => {
          if (!this.bootGatePassed) { this.afterBootGate(); }
        }, 15000);
      } else {
        // 首次运行（运行模式未落盘）：弹用户选择对话框
        this.showBootGateChoice();
      }
    }).catch((_e: Object): void => {
      this.showBootGateChoice();
    });
  }

  /**
   * 启动早期内存压力门：等待 EntryAbility 同一次检查结果（single-flight）；
   * 压力高时先弹一次「内存不足提醒」，用户点「知道了」后才返回，后续 JVM 启动、
   * 首次运行启动门、版权/版本弹窗依次进行，保证同一时刻只有一个弹窗。
   * fail-open：检查或弹窗失败都不阻断启动。
   */
  private async awaitMemoryWarnGate(): Promise<void> {
    let info: MemoryPressureInfo;
    try {
      info = await runMemoryGuardCheck();
    } catch (_e) {
      openMemoryGate();
      return;
    }
    if (!shouldWarnMemory(info)) {
      // 无需告警：检查已完成，放行 JVM/mpv 加载
      openMemoryGate();
      return;
    }
    if (!claimMemoryWarn(info)) {
      // 已被领取过：弹窗进行中时保持内存门关闭（门在弹窗 finish 时打开），已结束则门已打开
      return;
    }
    try { AppStorage.setOrCreate<boolean>('memPressureWarnPending', false); } catch (_eFlag) {}
    try { AppStorage.setOrCreate<MemoryPressureInfo>('memPressureInfo', info); } catch (_eInfo) {}
    await new Promise<void>((resolve: () => void): void => {
      let settled: boolean = false;
      let fallbackTimer: number = -1;
      const finish = (): void => {
        if (settled) return;
        settled = true;
        if (fallbackTimer !== -1) {
          clearTimeout(fallbackTimer);
          fallbackTimer = -1;
        }
        // 用户确认（或兜底结束）后才打开内存门，放行 JVM/mpv 加载
        openMemoryGate();
        resolve();
      };
      try {
        showMemoryPressureDialog(this.getUIContext(), info, finish);
      } catch (_e) {
        finish();
        return;
      }
      // 兜底：弹窗异常消失且未回调时也不永久卡住启动（正常点「知道了」会先走 finish）
      fallbackTimer = setTimeout((): void => { finish(); }, 60000);
    });
  }

  /** 首次运行：弹出运行模式选择对话框（JVM 与 Node.js 两组） */
  private showBootGateChoice(): void {
    this.bootGateVisible = true;
    this.bootGateDone = false;
    this.bootGateResult = '';
    this.bootChoiceError = '';
    this.bootStarting = false;
    this.bootJvmChosen = false;
    this.bootNodeChosen = false;
    this.bootNodeMode = 'jit';
    // 上次 JIT 启动是否闪退（pending 标记残留）→ 提示用户选解释模式
    isLastJitPending().then((crashed: boolean): void => {
      this.bootLastJitCrashed = crashed;
    }).catch((_e: Object): void => {
      this.bootLastJitCrashed = false;
    });
  }

  /** 用户选择运行模式：启动成功才落盘；失败留在弹窗并提示重选 */
  private onChooseBootMode(choice: string): void {
    if (this.bootStarting || this.bootGateDone) return;
    this.bootStarting = true;
    this.bootChoiceError = '';
    let ctx: common.UIAbilityContext;
    try {
      ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    } catch (e) {
      this.bootStarting = false;
      this.bootChoiceError = '启动异常: ' + String(e);
      return;
    }
    startJvmWithChoice(ctx, choice).then((ok: boolean): void => {
      this.bootStarting = false;
      if (ok) {
        this.bootJvmChosen = true;
        this.bootChoiceError = '';
        this.maybeFinishBootGate();
      } else {
        const errTxt: string = getLastJvmError();
        this.bootChoiceError = (choice === 'jit' ? 'JIT 启动失败' : '解释模式启动失败') +
          (errTxt.length > 0 ? '：' + errTxt : '') +
          (choice === 'jit' ? '\n请选择「解释模式」重试' : '');
      }
    }).catch((e: Object): void => {
      this.bootStarting = false;
      this.bootChoiceError = '启动异常: ' + String(e);
    });
  }

  /** 首次弹窗：选 Node.js 运行模式（懒加载，无需启动验证，直接落盘） */
  private onChooseNodeMode(choice: string): void {
    const m: string = choice === 'nojit' ? 'nojit' : 'jit';
    saveNodeRunMode(m).then((ok: boolean): void => {
      if (!ok) {
        this.bootChoiceError = 'Node.js 运行模式保存失败，请重试';
        return;
      }
      this.bootNodeMode = m;
      this.bootNodeChosen = true;
      this.bootChoiceError = '';
      this.maybeFinishBootGate();
    }).catch((e: Object): void => {
      this.bootChoiceError = 'Node.js 运行模式保存异常: ' + String(e);
    });
  }

  /** 两组运行模式都选定后，汇总结果并进入首页 */
  private maybeFinishBootGate(): void {
    if (!this.bootJvmChosen || !this.bootNodeChosen) { return; }
    const jvmTxt: string = AppStorage.get<string>('jvmRunMode') ?? '';
    const nodeTxt: string = this.bootNodeMode === 'jit' ? 'Node.js · JIT' : 'Node.js · 无 JIT';
    this.bootGateResult = 'JVM: ' + jvmTxt + '\n' + nodeTxt + '\n（已保存，后续启动自动使用）';
    this.bootGateDone = true;
    setTimeout((): void => { this.afterBootGate(); }, 800);
  }

  /** 首次运行：弹出运行模式检测门，显示检测结果后再进首页 */
  private showBootGateDetection(): void {
    // 冷启动：先弹运行模式检测门，等 JVM 检测出结果再进首页，
    // 避免后台探测期间用户操作源检测全部失败。
    this.bootGateVisible = true;
    try {
      bootJvmAsync(this.getUIContext().getHostContext() as common.UIAbilityContext, 0);
    } catch (e) {}
    waitJvmBoot().then((ok: boolean): void => {
      const mode: string = AppStorage.get<string>('jvmRunMode') ?? (ok ? '已启动' : '未启动');
      const probe: string = AppStorage.get<string>('jvmProbe') ?? '未探测';
      this.bootGateResult = '运行模式: ' + mode + '\nRWX 探测: ' + probe + '\n（结果已记录，后续启动按此模式运行）';
      this.bootGateDone = true;
      setTimeout((): void => { this.afterBootGate(); }, 1800);
    }).catch((_e: Object): void => {
      this.bootGateResult = '运行模式检测异常';
      this.bootGateDone = true;
      setTimeout((): void => { this.afterBootGate(); }, 1500);
    });
    // 兜底：检测长时间无结果也要能进首页
    setTimeout((): void => {
      if (!this.bootGateDone) {
        this.bootGateResult = '检测超时，按解释模式进入';
        this.bootGateDone = true;
        setTimeout((): void => { this.afterBootGate(); }, 1200);
      }
    }, 30000);
  }

  /** 启动门结束：关闭弹窗，开始首页加载与启动提示 */
  private afterBootGate(): void {
    if (this.bootGatePassed) return;
    this.bootGatePassed = true;
    this.bootGateVisible = false;
    // JVM 自动回落/落盘失败等场景下把原因显示出来，不静默卡在首页
    const bootErr: string = AppStorage.get<string>('jvmStartError') ?? '';
    if (bootErr.length > 0) {
      AppStorage.setOrCreate<string>('jvmStartError', '');
      promptAction.showToast({ message: bootErr, duration: 5000 });
    }
    this.initApp();
    try {
      showLaunchNotices(this.getUIContext()).catch((e: Object): void => {
        hilog.warn(0x0001, 'HomePage', 'showLaunchNotices failed: %{public}s', String(e));
      });
    } catch (e) {
      hilog.warn(0x0001, 'HomePage', 'showLaunchNotices sync failed: %{public}s', String(e));
    }
  }

  // 从设置页返回时，如果订阅源发生变化（或此前未配置），重新加载首页数据
  onPageShow(): void {
    this.refreshRuntimeLabel();
    if (this.bootGateVisible || !this.bootGatePassed) return;
    this.refreshSourceMenuList();
    const config = getApiConfig();
    const currentKey: string = config.getHomeSourceKey();
    const bean = config.getHomeSource();
    const hasSource: boolean = bean !== null || currentKey.length > 0;
    if (!hasSource) return;
    // 订阅源变化，或此前未成功加载过首页数据时，重新加载
    const keyChanged: boolean = currentKey !== this.sourceKey;
    const notLoaded: boolean = this.sortList.length === 0;
    // 设置页保存了首页分类排序：页面实例还在，onPageShow 原本不会重加载，导致排序不生效
    const sortDirty: boolean = PreferencesUtil.getSync('home_sort_dirty_' + currentKey, '') === '1';
    if (sortDirty) { PreferencesUtil.put('home_sort_dirty_' + currentKey, ''); }
    // 设置页切换了首页推荐来源开关：返回首页时自动刷新推荐显示内容，无需手动下拉或重启
    const recoDirty: boolean = PreferencesUtil.getSync(PREF_HOME_RECO_DIRTY, '') === '1';
    if (recoDirty) { PreferencesUtil.put(PREF_HOME_RECO_DIRTY, ''); }
    const recoChanged: boolean = this.lastRecoSignature.length > 0
      && this.recoSignature() !== this.lastRecoSignature;
    const recoRefresh: boolean = recoDirty || recoChanged;
    const onlineCfgSeq: number = AppStorage.get<number>('onlineConfigUpdatedSeq') ?? 0;
    const onlineCfgUpdated: boolean = onlineCfgSeq !== this.lastOnlineConfigSeq;
    if (onlineCfgUpdated) this.lastOnlineConfigSeq = onlineCfgSeq;
    if (this.hikerLineSwitching && !this.lineSwitchPending) {
      this.onHikerLineSwitching();
    }
    if (keyChanged || notLoaded || sortDirty || recoRefresh || onlineCfgUpdated) {
      try {
        bootJvmAsync(this.getUIContext().getHostContext() as common.UIAbilityContext, 0);
      } catch (e) {}
      if (!this.lineSwitchPending) {
        if (keyChanged) {
          this.clearStaleHomeData('正在切换线路，请稍候…');
        } else if (notLoaded || sortDirty || onlineCfgUpdated) {
          this.clearStaleHomeData('正在加载数据，请稍候…');
        }
        // 仅推荐开关变化时不清空列表，由 loadHomeContent 在后台刷新，避免返回首页时白屏闪烁
      }
      this.configLoaded = true;
      this.hasHomeSource = true;
      this.sourceKey = currentKey;
      this.sourceName = bean ? bean.name : '';
      this.loadHomeWithRuntimeGate();
    }
  }

  /** 首页推荐来源开关快照（百度热搜 / 猫眼榜单 / 豆瓣 / TMDB），顺序固定 */
  private recoSignature(): string {
    const doubanOn: boolean = PreferencesUtil.getBoolSync(PREF_HOME_DOUBAN, false);
    const tmdbOn: boolean = PreferencesUtil.getBoolSync(PREF_HOME_TMDB, false) && DoubanRecommend.isTmdbConfigured();
    const baiduOn: boolean = PreferencesUtil.getBoolSync(PREF_HOME_BAIDU, false);
    const maoyanOn: boolean = PreferencesUtil.getBoolSync(PREF_HOME_MAOYAN, true);
    return (doubanOn ? '1' : '0') + (tmdbOn ? '1' : '0') + (baiduOn ? '1' : '0') + (maoyanOn ? '1' : '0');
  }

  onPageHide(): void {
    // 离开首页时自动收起筛选面板，回来时不残留
    this.showFilter = false;
  }

  // 返回键：先收起频道/面板类状态，否则双击退出
  onBackPress(): boolean {
    const now: number = Date.now();
    if (now - this.lastBackTime < 2000) {
      // 2 秒内再次按下：退出应用。开启退出备份时先等待备份完成
      if (this.exitBackingUp) { return true; }
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.exitBackingUp = true;
      BackupService.isExitBackupEnabled().then((enabled: boolean): Promise<void> => {
        if (!enabled) { return Promise.resolve(); }
        promptAction.showToast({ message: '正在备份，完成后自动退出…', duration: 5000 });
        return BackupService.backupBeforeExit().catch((): boolean => false).then((): void => {});
      }).then((): void => {
        this.exitBackingUp = false;
        ctx.terminateSelf();
      }).catch((): void => {
        this.exitBackingUp = false;
        ctx.terminateSelf();
      });
      return true;
    }
    this.lastBackTime = now;
    try {
      promptAction.showToast({ message: '再按一次返回键退出', duration: 2000 });
    } catch (e) {
    }
    return true;
  }

  /** 回到列表顶部时强制恢复顶部栏（含回弹后真实偏移为 0 的情况） */
  private revealHeaderAtTop(): void {
    this.scrollPos = 0;
    this.headerAccum = 0;
    if (this.headerHidden) { this.headerHidden = false; }
  }

  private onHeaderScroll(dy: number, curY: number): void {
    if (curY <= 20) {
      this.revealHeaderAtTop();
      return;
    }
    if (Math.abs(dy) < 1) { return; }
    if ((dy > 0 && this.headerAccum < 0) || (dy < 0 && this.headerAccum > 0)) {
      this.headerAccum = 0;
    }
    this.headerAccum += dy;
    const threshold: number = 24;
    if (this.headerAccum > threshold && !this.headerHidden) {
      this.headerHidden = true;
      this.headerAccum = 0;
    } else if (this.headerAccum < -threshold && this.headerHidden) {
      this.headerHidden = false;
      this.headerAccum = 0;
    }
  }

  private async initInset() {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.bottomInset = await getBottomSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    this.topInset = await getTopSafeAreaVp(ctx);
    this.leftInset = await getLeftSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    this.rightInset = await getRightSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    this.isLand = isWide(getBreakpoint());
    // 监听安全区变化：横竖屏/导航条模式切换时动态更新，避免 Tab 栏压住小白条
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      this.winInstance = win;
      const rect = win.getWindowProperties().windowRect;
      this.applyWindowSize(rect.width, rect.height);
      win.on('windowSizeChange', this.winListener);
      this.avoidWin = win;
      this.avoidCb = (data: window.AvoidAreaOptions): void => {
        this.onAvoidAreaChange(data);
      };
      win.on('avoidAreaChange', this.avoidCb);
    } catch (e) {
    }
  }

  /** 安全区变化回调：抽成独立方法再 bind —— ArkTS 不允许把 async 箭头函数赋给类字段
   *  （arkts-no-standalone-this），直接写 this.xxx = async (d) => {...} 编译不过。 */
  private onAvoidAreaChange(data: window.AvoidAreaOptions): void {
    const win: window.Window | null = this.avoidWin;
    if (win === null) return;
    {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
        this.recomputeLayout();
        if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          const h: number = data.area.bottomRect.height;
          if (h > 0) {
            this.bottomInset = px2vp(h) + DS.cornerInset(this.bp);
          }
        } else if (data.type === window.AvoidAreaType.TYPE_SYSTEM || data.type === window.AvoidAreaType.TYPE_CUTOUT) {
          const th: number = getTopSafeAreaSync(win);
          if (th > 0) {
            this.topInset = th;
          }
          // 回调必须是同步的（on() 要 Callback<T> 即返回 void），
          // 原 await 改成 then 回填，语义等价且不阻塞回调
          getLeftSafeAreaVp(ctx).then((v: number): void => {
            this.leftInset = v + DS.cornerInset(this.bp);
          }).catch((e: Object): void => {});
          getRightSafeAreaVp(ctx).then((v: number): void => {
            this.rightInset = v + DS.cornerInset(this.bp);
          }).catch((e: Object): void => {});
        }
    }
  }

  aboutToDisappear() {
    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_eOff) {}
      this.avoidCb = null;
      this.avoidWin = null;
    }

    try { display.off('change', this.displayListener); display.off('foldStatusChange', this.foldListener); } catch (e) {}
    if (this.winInstance) { try { this.winInstance.off('windowSizeChange', this.winListener); } catch (e) {} this.winInstance = null; }
    if (this.clockTimer !== -1) {
      clearInterval(this.clockTimer);
      this.clockTimer = -1;
    }
  }

  updateClock(): void {
    const now: Date = new Date();
    const y: number = now.getFullYear();
    const m: number = now.getMonth() + 1;
    const d: number = now.getDate();
    const w: string = WEEK_DAYS[now.getDay()];
    const hh: number = now.getHours();
    const mm: number = now.getMinutes();
    const hhStr: string = hh < 10 ? '0' + hh : '' + hh;
    const mmStr: string = mm < 10 ? '0' + mm : '' + mm;
    this.currentDate = y + '/' + (m < 10 ? '0' + m : '' + m) + '/' + (d < 10 ? '0' + d : '' + d) + '  ' + w + '  ' + hhStr + ':' + mmStr;
  }

  /** 当前已保存的配置是否为猫源（.js.md5，依赖内嵌 Node 运行时） */
  private async isCurrentConfigCatVod(): Promise<boolean> {
    try {
      const saved: string = await getApiConfig().getSavedConfigUrl();
      const parts: string[] = saved.split('\n');
      for (const p of parts) {
        const t: string = p.trim();
        if (t.length > 0) { return isCatVodMd5Url(t); }
      }
    } catch (_e) {}
    return false;
  }

  /** Promise<boolean> 超时兜底：超时按 false 处理，避免页面永久停在加载态 */
  private raceBool(p: Promise<boolean>, ms: number): Promise<boolean> {
    return new Promise<boolean>((resolve: (v: boolean) => void): void => {
      let done: boolean = false;
      const timer: number = setTimeout((): void => {
        if (!done) { done = true; resolve(false); }
      }, ms);
      p.then((v: boolean): void => {
        if (!done) { done = true; clearTimeout(timer); resolve(v); }
      }, (_e: Object): void => {
        if (!done) { done = true; clearTimeout(timer); resolve(false); }
      });
    });
  }

  /**
   * 等待当前配置所需的运行环境就绪：
   * - 猫源：拉起 Node 并等 /health；
   * - py 源：预热内嵌 CPython（懒加载，首次需释放 10MB 标准库并初始化解释器）；
   * - TVBox 源：触发/等待 JVM 启动（single-flight，不会重复创建 JVM）。
   */
  private async waitRuntimeReady(isNodeCfg: boolean, isPyCfg: boolean = false): Promise<boolean> {
    const config = getApiConfig();
    let ctx: common.UIAbilityContext | undefined = undefined;
    try { ctx = this.getUIContext().getHostContext() as common.UIAbilityContext; } catch (_e) { ctx = undefined; }
    if (isNodeCfg) {
      return await this.raceBool(config.ensureRuntimeForCurrentConfig(ctx), 30000);
    }
    if (isPyCfg) {
      // py 源懒加载 CPython：预热解释器，首次会释放标准库 zip 并初始化，后续为 0ms
      try {
        const err: string = await getPythonRuntime().ensureStarted();
        return err.length === 0;
      } catch (_e) {
        return false;
      }
    }
    try {
      bootJvmAsync(this.getUIContext().getHostContext() as common.UIAbilityContext, 0);
    } catch (_e) {}
    const ok: boolean = await waitJvmBootWithTimeout(15000);
    if (ok) { return true; }
    // 启动可能刚失败或仍在途：交给统一入口按需再拉起（single-flight 共享同一启动任务）
    return await this.raceBool(config.ensureRuntimeForCurrentConfig(ctx), 15000);
  }

  /**
   * 冷启动/重进应用/切换源统一入口：先等运行环境就绪并展示明确提示，再取首页数据；
   * 首轮仍失败时自动再等一次并重试，避免用户把“环境还在启动”误认为“源数据加载不了”。
   */
  private async loadHomeWithRuntimeGate(nodeCfgHint?: boolean): Promise<void> {
    // 每次加载前按“当前源”重算运行环境标签。
    // aboutToAppear 里的刷新早于 initApp→restoreConfig，彼时 getHomeSource() 还是 null，
    // 会把 py 源误判成 JVM；而 runtime_version 从未递增，@Watch 也不会补刷。
    // 此方法是冷启动/切源/重试的统一入口，在这里重算可覆盖所有路径。
    this.refreshRuntimeLabel();
    if (this.runtimeGateRunning) { return; }
    this.runtimeGateRunning = true;
    try {
      let isNodeCfg: boolean = false;
      if (nodeCfgHint !== undefined) {
        isNodeCfg = nodeCfgHint;
      } else {
        isNodeCfg = await this.isCurrentConfigCatVod();
      }
      const isPyCfg: boolean = !isNodeCfg && this.isCurrentSourcePy();
      const already: boolean = isNodeCfg
        ? getCatVodNodeRuntime().isStarted()
        : (isPyCfg ? isPythonNativeStarted() : isJvmStarted());
      this.loading = true;
      this.hasError = false;
      this.errorMsg = '';
      const envName: string = isNodeCfg ? 'Node.js' : (isPyCfg ? 'Python（CPython）' : '');
      this.loadingHint = already
        ? '正在加载数据，请稍候…'
        : (envName.length > 0 ? '正在启动 ' + envName + ' 运行环境，请稍候…' : '正在启动运行环境，请稍候…');
      this.runtimeStarting = !already;
      let ready: boolean = already;
      if (!ready) {
        try { ready = await this.waitRuntimeReady(isNodeCfg, isPyCfg); } catch (_e) { ready = false; }
        this.runtimeStarting = false;
      }
      if (!ready) {
        hilog.warn(0x0001, 'YSC', 'runtime not ready before home load (node=%{public}s py=%{public}s)',
          String(isNodeCfg), String(isPyCfg));
      }
      this.loadingHint = '';
      await this.loadHomeContent();
      if (this.hasError && !ready) {
        // 运行环境启动较慢导致首轮失败：自动再等一次并重试，期间保持加载态不先露出错误
        const seqAfterFirst: number = this.homeLoadSeq;
        const savedHasError: boolean = this.hasError;
        const savedErr: string = this.errorMsg;
        this.runtimeStarting = true;
        this.loading = true;
        const envName2: string = isNodeCfg ? 'Node.js' : (isPyCfg ? 'Python（CPython）' : '运行环境');
        this.loadingHint = envName2 + ' 启动较慢，正在重试…';
        let ready2: boolean = false;
        try { ready2 = await this.waitRuntimeReady(isNodeCfg, isPyCfg); } catch (_e) { ready2 = false; }
        this.runtimeStarting = false;
        this.loadingHint = '';
        if (seqAfterFirst !== this.homeLoadSeq) { return; }
        if (ready2) {
          await this.loadHomeContent();
        } else {
          this.hasError = savedHasError;
          this.errorMsg = savedErr;
          this.loading = false;
        }
      }
    } finally {
      this.runtimeGateRunning = false;
    }
  }

  private loadingText(): string {
    if (this.loadingHint.length > 0) { return this.loadingHint; }
    if (this.loadingCategoryName.length > 0) { return '正在加载「' + this.loadingCategoryName + '」…'; }
    return '加载中…';
  }

  private retryCurrentLoad(): void {
    if (!this.isRecommendTab && this.sortList.length > this.currentTidIndex && this.currentTid.length > 0) {
      this.loadCategoryContent(this.currentTid, 1, true);
    } else {
      this.loadHomeWithRuntimeGate();
    }
  }

  async initApp() {
    hilog.info(0x0001, 'YSC', 'initApp started');
    const config = getApiConfig();
    const restored = await config.restoreConfig();
    hilog.info(0x0001, 'YSC', 'restoreConfig result: %{public}s', String(restored));
    this.configLoaded = true;
    if (!restored) {
      // 配置缓存读取失败或损坏：不静默当成功。提示用户去设置页重新导入。
      promptAction.showToast({ message: '本地配置读取失败，请到设置页重新导入配置' });
    }
    if (restored) {
      // 首次安装无配置时 EntryAbility 跳过了原生启动；配置恢复后补启 mpv/JVM
      try {
        bootJvmAsync(this.getUIContext().getHostContext() as common.UIAbilityContext, 0);
      } catch (e) {}
      this.sourceKey = config.getHomeSourceKey();
      const bean = config.getHomeSource();
      this.sourceName = bean ? bean.name : '';
      this.hasHomeSource = bean !== null || this.sourceKey.length > 0;
      hilog.info(0x0001, 'YSC', 'sourceKey=%{public}s sourceName=%{public}s api=%{public}s type=%{public}d',
        this.sourceKey, this.sourceName, bean ? bean.api : 'null', bean ? bean.type : -1);
      this.refreshSourceMenuList();
      await this.loadHomeWithRuntimeGate();
      // 冷启动时 JVM 是首帧后异步启动的：若首页仍报错/为空，JVM 就绪后再自动重载一次，
      // 避免用户必须切走再切回来才看到内容。
      waitJvmBoot().then((ok: boolean): void => {
        if (!ok) return;
        if (this.hasError || this.sortList.length === 0) {
          hilog.info(0x0001, 'YSC', 'JVM ready, retry home load (cold-start first attempt failed)');
          this.loadHomeWithRuntimeGate();
        }
      }).catch((_e: Object): void => {});
      // 在线源加载前联网检测更新：由用户选择「直接加载」或「更新后加载」
      checkOnlineSourceUpdate(this.getUIContext(), false).catch((e: Object): void => {
        hilog.warn(0x0001, 'YSC', 'checkOnlineSourceUpdate error: %{public}s', String(e));
      });
    }
  }

  private isPhoneClass(): boolean {
    if (this.winW > 0 && this.winH > 0) {
      return Math.min(this.winW, this.winH) < 600;
    }
    try {
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      const shortEdge: number = Math.min(d.width, d.height) / density;
      return shortEdge < 600;
    } catch (e) {
      return true;
    }
  }

  private gridCols(): number {
    if (this.isPhoneClass()) {
      if (!this.isLand) {
        return 3;
      }
      const wVp: number = this.winW > 0 ? this.winW : 800;
      const hVp: number = this.winH > 0 ? this.winH : 400;
      const availW: number = wVp - 124;
      const availH: number = hVp - 130;
      const gap: number = DS.gridGap(this.bp);
      const targetPosterH: number = availH / 2 - 46;
      if (targetPosterH > 0) {
        const targetCardW: number = targetPosterH * 0.72;
        let cols: number = Math.ceil(availW / (targetCardW + gap));
        if (cols < 4) { cols = 4; }
        if (cols > 12) { cols = 12; }
        return cols;
      }
      return 6;
    }
    const wVp: number = this.winW > 0 ? this.winW : 800;
    const availW: number = wVp - DS.hPadding(this.bp) * 2 - (this.isLand ? 88 : 0);
    // 主流影视 App 手机竖屏 3 列大图（2:3 海报），不再挤成 4 列小图
    let cols: number = Math.round(availW / 180);
    if (cols < 3) { cols = 3; }
    if (cols > 8) { cols = 8; }
    return cols;
  }

  private currentTidName(): string {
    if (this.currentTidIndex >= 0 && this.currentTidIndex < this.sortList.length) {
      return this.sortList[this.currentTidIndex].name;
    }
    return '全部';
  }

  /** 首页虚拟化前的全量行缓存 */
  private cachedRows: RowData[] = [];
  private rowDS: ArrayDataSource<RowData> =
    new ArrayDataSource<RowData>((): RowData => ({ rowIndex: 0, items: [] }));
  private sortDS: ArrayDataSource<SortData> =
    new ArrayDataSource<SortData>((): SortData => createSortData('', ''));

  onSortListChange(): void {
    this.sortDS.setData(this.sortList);
  }

  /** videoList 变化后必须调这个刷新行缓存 */
  private refreshRows(): void {
    this.cachedRows = this.getRows();
    this.rowDS.setData(this.cachedRows);
  }

  private getRows(): RowData[] {
    const cols: number = this.gridCols();
    const rows: RowData[] = [];
    const list: VodItem[] = this.videoList;
    for (let i: number = 0; i < list.length; i += cols) {
      rows.push({ rowIndex: i / cols, items: list.slice(i, i + cols) });
    }
    return rows;
  }

  /** 显示列数：与恢复前的 GridRow 断点列数完全一致，保证样式不变 */
  private gridDisplayCols(): number {
    if (this.bp === BP_XS) { return 2; }
    if (this.bp === BP_SM) { return 3; }
    if (this.bp === BP_MD) { return this.vbp === VB_MD ? 3 : 4; }
    if (this.bp === BP_LG) { return this.vbp === VB_SM ? 6 : 5; }
    return 6;
  }

  private gridColumnsTemplate(): string {
    const cols: number = this.gridDisplayCols();
    let tpl: string = '';
    for (let i: number = 0; i < cols; i++) {
      if (i > 0) { tpl += ' '; }
      tpl += '1fr';
    }
    return tpl;
  }

  private checkReachEnd(yOffset?: number): void {
    if (this.loadingMore || this.loading) return;
    if (this.scrollContentHeight <= 0 || this.scrollViewportHeight <= 0) return;
    try {
      // 调用方已经把 yOffset 拿在手上时直接传进来，避免同一帧第二次同步查询 scroller
      const y: number = yOffset !== undefined ? yOffset : this.scroller.currentOffset().yOffset;
      if (y + this.scrollViewportHeight >= this.scrollContentHeight - 300) {
        this.loadMore();
      }
    } catch (e) {}
  }

  async loadHomeContent() {
    // 绑定请求发起时的源与代际：缓存命中会把加载压到几毫秒，
    // 必须作废上一个源在途的分类请求，并防止旧源结果回写覆盖新源。
    const sourceKey: string = this.sourceKey;
    const seq: number = ++this.homeLoadSeq;
    this.categoryReqSeq++;
    hilog.info(0x0001, 'YSC', 'loadHomeContent started, sourceKey=%{public}s seq=%{public}d', sourceKey, seq);
    this.loading = true;
    this.hasError = false;
    try {
      // 海阔独立线路展示规则自身首页（小程序式规则通常无 TVBox class 分类），
      // 不套用全局豆瓣热门覆盖，避免首页被豆瓣数据取代或被误判无数据。
      const hikerOnly: boolean = getActiveLineKind() === LINE_KIND_HIKER && isHikerRulesEnabledSync();
      const doubanOn: boolean = PreferencesUtil.getBoolSync(PREF_HOME_DOUBAN, false);
      const tmdbOn: boolean = PreferencesUtil.getBoolSync(PREF_HOME_TMDB, false) && DoubanRecommend.isTmdbConfigured();
      const baiduOn: boolean = PreferencesUtil.getBoolSync(PREF_HOME_BAIDU, false);
      const maoyanOn: boolean = PreferencesUtil.getBoolSync(PREF_HOME_MAOYAN, true);
      this.lastRecoSignature = this.recoSignature();
      const useRecommend: boolean = !hikerOnly && (doubanOn || tmdbOn || baiduOn || maoyanOn);
      const recommendMode: HomeRecommendMode = !hikerOnly &&
        ((doubanOn && DoubanRecommend.hasFreshCache()) || (tmdbOn && DoubanRecommend.hasFreshTmdbCache())
          || (baiduOn && DoubanRecommend.hasFreshBaiduCache())
          || (maoyanOn && DoubanRecommend.hasFreshMaoyanCache()))
        ? HomeRecommendMode.SKIP : HomeRecommendMode.DEFAULT;
      const result = await SourceViewModel.getHomeContent(sourceKey, undefined, undefined, true, recommendMode);
      if (sourceKey !== this.sourceKey || seq !== this.homeLoadSeq) return; // 旧请求已被新请求取代，丢弃结果
      hilog.info(0x0001, 'YSC', 'loadHomeContent result: sortList=%{public}d videoList=%{public}d',
        result.sort.sortList.length, result.list.videoList.length);
      let loadedSort: SortData[] = result.sort.sortList;
      const orderStr: string = PreferencesUtil.getSync('home_sort_' + sourceKey, '');
      if (orderStr.length > 0 && loadedSort.length > 1) {
        const orderIds: string[] = orderStr.split(',');
        // 保持首个分类(推荐/豆瓣)不参与排序，其余按保存顺序
        const head: SortData[] = loadedSort.slice(0, 1);
        const rest: SortData[] = applyCustomOrder(loadedSort.slice(1), orderIds);
        loadedSort = head.concat(rest);
      }
      const sourceChanged: boolean = this.loadedSortSourceKey !== sourceKey;
      this.loadedSortSourceKey = sourceKey;
      this.sortList = loadedSort;
      if (sourceChanged) {
        this.isRecommendTab = true;
        this.showFilter = false;
        this.syncSwiperTo(0, false);
      }
      if (this.sortList.length > 0 || (hikerOnly && result.list.videoList.length > 0)) {
        this.hasHomeSource = true;
        this.currentTid = this.sortList.length > 0 ? this.sortList[0].id : '';
        this.currentTidIndex = 0;
        this.homeTid = this.currentTid;
        this.homeVideoList = result.list.videoList.length > 0 ? result.list.videoList : [];
        this.videoList = result.list.videoList.length > 0 ? result.list.videoList : [];
        this.refreshRows();
        this.currentPage = 1;
        this.pagecount = result.list.pagecount;
        if (this.videoList.length === 0 && this.currentTid.length > 0) {
          await this.loadCategoryContent(this.currentTid, 1, true);
        }
      } else {
        const bean = getApiConfig().getSource(sourceKey);
        if (bean && bean.type === 3) {
          const isJar: boolean = !bean.api.startsWith('http://') && !bean.api.startsWith('https://') && !bean.api.endsWith('.js') && !bean.api.includes('.js?');
          if (isJar) {
            this.hasError = true;
            this.errorMsg = '当前源为JAR源(' + bean.api + ')，鸿蒙暂不支持\n请在设置中切换HTTP或JS类型的源';
          } else {
            this.hasError = true;
            this.errorMsg = '首页无数据，请检查源配置';
          }
        } else {
          this.hasError = true;
          this.errorMsg = '首页无数据，请检查源配置';
        }
      }
      if (!useRecommend) {
        // 关闭首页推荐来源开关后，推荐页直接显示当前源自身的推荐内容
        this.doubanCategories = [];
      } else {
        // 推荐页按开关聚合百度热搜/猫眼榜单/豆瓣/TMDB 热门数据（与当前源无关），关闭全部开关则回退源推荐。
        // 分类页仍走当前源的 categoryContent，不受影响。
        try {
          const cats: DoubanCategory[] = await DoubanRecommend.getHomeCategories(doubanOn, tmdbOn, baiduOn, maoyanOn);
          if (sourceKey !== this.sourceKey || seq !== this.homeLoadSeq) return;
          const flat: VodItem[] = [];
          for (const cat of cats) { for (const v of cat.items) flat.push(v); }
          if (flat.length > 0) {
            this.doubanCategories = cats;
            this.homeVideoList = flat;
            if (this.isRecommendTab) {
              this.videoList = flat;
              this.refreshRows();
              this.hasError = false;
              this.currentPage = 1;
              this.pagecount = 1;
              // 预加载最终展示的推荐封面（首屏 20 张），不再预加载会被覆盖的源列表
              preloadImages(flat.map((v: VodItem): string => v.pic));
            }
          } else {
            // 启用中的推荐源全部拉取失败：清掉旧推荐分组，回退当前源列表，避免残留已关闭来源的内容
            this.doubanCategories = [];
            this.homeVideoList = result.list.videoList.length > 0 ? result.list.videoList : [];
            if (this.isRecommendTab) {
              this.videoList = this.homeVideoList;
              this.refreshRows();
            }
          }
        } catch (_e) {}
      }
    } catch (e) {
      if (sourceKey !== this.sourceKey || seq !== this.homeLoadSeq) return;
      this.hasError = true;
      this.errorMsg = formatError(e);
      hilog.error(0x0001, 'YSC', 'loadHomeContent error: %{public}s', formatError(e));
    } finally {
      if (sourceKey === this.sourceKey && seq === this.homeLoadSeq) {
        this.loading = false;
        hilog.info(0x0001, 'YSC', 'loadHomeContent finished, loading=false seq=%{public}d', seq);
      }
    }
  }

  async loadCategoryContent(tid: string, page: number, isRefresh: boolean) {
    const sourceKey: string = this.sourceKey;
    const seq: number = ++this.categoryReqSeq;
    if (isRefresh) {
      this.loading = true;
      // 立即清掉上一分类的内容，避免"新标签+旧列表"让用户以为取错数据
      this.videoList = [];
      const loadingSort: SortData | undefined = this.sortList[this.currentTidIndex];
      this.loadingCategoryName = loadingSort ? loadingSort.name : '';
    } else {
      this.loadingMore = true;
    }
    this.hasError = false;
    try {
      const extend = new Map<string, string>();
      const curSort: SortData | undefined = this.sortList[this.currentTidIndex];
      if (curSort && curSort.filterSelect) {
        curSort.filterSelect.forEach((v: string, k: string): void => {
          if (v && v.length > 0) extend.set(k, v);
        });
      }
      const result = await SourceViewModel.getCategoryContent(sourceKey, tid, page, extend);
      if (sourceKey !== this.sourceKey || seq !== this.categoryReqSeq) {
        return;
      }
      if (isRefresh) {
        this.videoList = result.videoList;
        this.refreshRows();
        this.currentPage = 1;
      } else {
        this.videoList = this.videoList.concat(result.videoList);
        this.refreshRows();
        this.currentPage = page;
      }
      this.pagecount = result.pagecount;
      this.loadingCategoryName = '';
      preloadImages(result.videoList.map((v: VodItem): string => v.pic));
    } catch (e) {
      if (sourceKey !== this.sourceKey || seq !== this.categoryReqSeq) return;
      this.hasError = true;
      this.errorMsg = formatError(e);
    } finally {
      // 过期请求不能清掉最新请求的 loading 状态
      if (sourceKey === this.sourceKey && seq === this.categoryReqSeq) {
        this.loading = false;
        this.loadingMore = false;
      }
    }
  }

  toggleFilter(): void {
    if (!this.showFilter) { this.seedPendingFilter(); }
    this.animateFilter(!this.showFilter);
  }

  closeFilter(): void {
    this.animateFilter(false);
  }

  /** 打开面板前，把当前生效的筛选拷贝一份作为待编辑草稿 */
  private seedPendingFilter(): void {
    const sd: SortData | undefined = this.sortList[this.currentTidIndex];
    const map: Map<string, string> = new Map();
    if (sd && sd.filterSelect) {
      sd.filterSelect.forEach((v: string, k: string): void => { map.set(k, v); });
    }
    this.pendingFilterSelect = map;
    this.filterVersion++;
  }

  /** 点击"完成"：把草稿提交，重新拉取该分类 */
  applyFilter(): void {
    const sd: SortData | undefined = this.sortList[this.currentTidIndex];
    if (sd) {
      const map: Map<string, string> = new Map();
      this.pendingFilterSelect.forEach((v: string, k: string): void => { map.set(k, v); });
      sd.filterSelect = map;
      this.loadCategoryContent(this.currentTid, 1, true);
    }
    this.closeFilter();
  }

  private animateFilter(next: boolean): void {
    this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
      this.showFilter = next;
    });
  }

  /** 切到独立推荐页：原分类一个都不占用 */
  /** 让选中分类始终滚动到可见区域（居中） */
  private scrollCategoryTo(index: number): void {
    const target: number = Math.max(0, index);
    setTimeout((): void => {
      try { this.categoryScroller.scrollToIndex(target, true, ScrollAlign.CENTER); } catch (_e) {}
    }, 50);
  }

  /** 程序化切换 Swiper 页码，期间屏蔽 onChange 回弹（动画中间页码会触发 onCategoryClick） */
  private syncSwiperTo(index: number, animated: boolean): void {
    const seq: number = ++this.swiperSyncSeq;
    this.swiperSyncing = true;
    try { this.swiperController.changeIndex(index, animated); } catch (_e) {}
    setTimeout((): void => {
      if (seq === this.swiperSyncSeq) { this.swiperSyncing = false; }
    }, animated ? 420 : 150);
  }

  onRecommendTab(): void {
    if (this.isRecommendTab) return;
    this.categoryReqSeq++; // 丢弃在途分类结果，别覆盖推荐页
    this.isRecommendTab = true;
    this.animateFilter(false);
    this.syncSwiperTo(0, false);
    if (this.homeVideoList.length > 0) { this.videoList = this.homeVideoList; }
    try { this.scroller.scrollTo({ xOffset: 0, yOffset: 0 }); } catch (e) {}
    this.scrollCategoryTo(0);
  }

  onCategoryClick(index: number, fromSwiper: boolean = false) {
    if (index < 0 || index >= this.sortList.length) return;
    const wasRecommend: boolean = this.isRecommendTab;
    this.isRecommendTab = false;
    // 已经在当前分类页时（不是从推荐页进来），点击当前分类且带筛选项时切换筛选面板
    if (!wasRecommend && index === this.currentTidIndex) {
      const cur = this.sortList[index];
      if (cur && cur.filters && cur.filters.length > 0) {
        this.animateFilter(!this.showFilter);
      }
      return;
    }
    this.animateFilter(false);
    this.currentTidIndex = index;
    this.currentTid = this.sortList[index].id;
    if (!fromSwiper) { this.syncSwiperTo(index + 1, false); }
    this.scrollCategoryTo(index + 1);
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 });
    this.loadCategoryContent(this.currentTid, 1, true);
  }

  /** 左右滑动切换标签页（跳过筛选面板/未加载完成的情况）*/
  switchTabRelative(delta: number): void {
    if (!this.configLoaded || !this.hasHomeSource) return;
    // 推荐页是第 0 页：向右进第一个原分类，向左已到头
    if (this.isRecommendTab) {
      if (delta > 0) { this.swiperController.showNext(); }
      return;
    }
    // 第一个原分类向左回推荐页
    if (delta < 0 && this.currentTidIndex === 0) {
      this.swiperController.showPrevious();
      return;
    }
    if (this.sortList.length <= 1) return;
    const next: number = this.currentTidIndex + delta;
    if (next < 0 || next >= this.sortList.length) return;
    if (delta > 0) { this.swiperController.showNext(); }
    else { this.swiperController.showPrevious(); }
  }

  loadMore() {
    if (this.loadingMore || this.loading || this.hasError) return;
    // pagecount 大于 0 时按 pagecount 判断；
    // pagecount 为 0/1 但当前已加载的数量是 20 的倍数（drpy 常见页大小），继续尝试加载下一页
    // 直到某一页返回空为止（result.videoList.length === 0 表示到底）
    if (this.pagecount > 1 && this.currentPage >= this.pagecount) return;
    if (this.pagecount <= 1 && this.videoList.length > 0 && this.videoList.length % 20 !== 0) return;
    this.loadCategoryContent(this.currentTid, this.currentPage + 1, false);
  }

  /** 底部「主页」：回到默认推荐页并滚到顶部 */
  goHomeTab(): void {
    if (!this.isRecommendTab) { this.onRecommendTab(); }
    try {
      this.scroller.scrollTo({ xOffset: 0, yOffset: 0, animation: { duration: 200, curve: Curve.FastOutSlowIn } });
    } catch (e) {}
  }

  goSearch() {
    this.animateFilter(false);
    router.pushUrl({ url: 'pages/SearchPage' });
  }

  /** 强制刷新当前页：清掉当前源当前页的缓存，再重新拉取数据 */
  async forceRefreshCurrentPage(): Promise<void> {
    this.animateFilter(false);
    this.pullDistance = 0;
    this.pullTouchStartY = -1;
    const prefix: string = this.isRecommendTab
      ? DataCache.keyPrefix(this.sourceKey, 'home')
      : DataCache.buildKey(this.sourceKey, 'category', this.currentTid + '|');
    const removed: number = await DataCache.clearPrefix(prefix);
    hilog.info(0x0001, 'YSC', 'forceRefresh: cleared %{public}d cache entries source=%{public}s page=%{public}s',
      removed, this.sourceKey, this.isRecommendTab ? 'recommend' : this.currentTid);
    if (this.isRecommendTab) {
      await this.loadHomeContent();
    } else {
      await this.loadCategoryContent(this.currentTid, 1, true);
    }
    promptAction.showToast({ message: removed > 0 ? '已清除本页缓存并重新加载' : '已重新加载' });
  }

  goSettings(tab: number = 0) {
    this.animateFilter(false);
    router.pushUrl({ url: 'pages/SettingsPage', params: { tab: tab } });
  }

  

  

  goLive() {
    this.animateFilter(false);
    router.pushUrl({ url: 'pages/LivePlayPage' });
  }

  goHistory() {
    this.animateFilter(false);
    router.pushUrl({ url: 'pages/HistoryPage' });
  }

  goCollect() {
    this.animateFilter(false);
    router.pushUrl({ url: 'pages/FavoritePage' });
  }

  /** 推荐页的豆瓣条目走搜索页按片名跨源搜索；其它源条目走详情播放 */
  openItem(item: VodItem): void {
    if (item.sourceKey === DOUBAN_SOURCE_KEY) {
      this.goSearchByName(item.name);
      return;
    }
    this.goDetail(item);
  }

  goSearchByName(name: string): void {
    this.animateFilter(false);
    router.pushUrl({
      url: 'pages/SearchPage',
      params: { keyword: name, autoSearch: true }
    }).catch((): void => {});
  }

  goDetail(item: VodItem) {
    this.animateFilter(false);
    // 把当前选中分类名带给详情页：红果短剧/275听书等规则本身声明 type=video 或 other，
    // 详情页需要靠「听书」分类上下文识别并分流到独立听书播放器（普通短剧分类名不会命中）。
    let categoryName: string = '';
    if (!this.isRecommendTab && this.currentTidIndex >= 0 && this.currentTidIndex < this.sortList.length) {
      categoryName = this.sortList[this.currentTidIndex].name;
    }
    if (categoryName.length === 0) categoryName = item.type;
    router.pushUrl({
      url: 'pages/DetailPage',
      params: {
        vodId: item.id,
        sourceKey: item.sourceKey,
        name: item.name,
        pic: item.pic,
        categoryName: categoryName
      }
    });
  }

  /** 顶栏实际可用宽度(vp)：扣除左右边距、圆角/安全区与横屏右侧悬浮按钮预留 */
  private topBarAvailWidth(): number {
    const w: number = this.winW > 0 ? this.winW : 360;
    const hPad: number = DS.hPadding(this.bp);
    return Math.max(0, w - hPad * 2 - this.leftInset - this.rightInset - (this.isLand ? 88 : 0));
  }

  /** 顶栏紧凑模式：窄屏/安全区较大时隐藏运行环境标签、收窄品牌与源名，优先保住右侧两个按钮 */
  private topBarCompact(): boolean {
    return this.topBarAvailWidth() < 520;
  }

  /** 当前源名最大宽度：为品牌区与搜索/强制刷新两个 36vp 按钮留足空间 */
  private topBarChipMaxWidth(): number {
    const avail: number = this.topBarAvailWidth();
    const brand: number = this.topBarCompact() ? 92 : 136;
    const buttons: number = DS.iconButtonSize * 2 + 16;
    const chipChrome: number = 36;
    return Math.max(48, Math.min(160, Math.floor(avail - brand - buttons - chipChrome)));
  }

  @Builder
  TopBar() {
    Row() {
      // 品牌标识：色块 + 应用名（影视类 App 的视觉锤）
      // 左上角 APP 图标：点击进入设置页并直接弹出「线路切换」菜单（与设置页同一套切换/检测/编辑逻辑）
      Row({ space: 8 }) {
        Image(getIconById(this.appIconId).res)
          .width(28)
          .height(28)
          .borderRadius(8)
          .objectFit(ImageFit.Cover)
          .responseRegion({ x: -8, y: -8, width: 44, height: 44 })
          .stateStyles({ pressed: { opacity: 0.65 }, disabled: { opacity: 0.4 } })
          .accessibilityDescription('切换线路')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .flexShrink(0)
          .onClick(() => this.openLineSwitchMenu())
        Text('鸿视')
          .fontSize(DS.titleFont(this.bp) - 4)
          .fontColor(Palette.textPrimary(this.isDark))
          .fontWeight(FontWeight.Bold)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: this.topBarCompact() ? 52 : 100 })
        if (this.runtimeLabel.length > 0 && !this.topBarCompact()) {
          Text(this.runtimeLabel)
            .fontSize(10)
            .fontColor(Palette.textTertiary(this.isDark))
            .maxLines(1)
            .padding({ left: 4, right: 5, top: 2, bottom: 2 })
            .borderRadius(4)
            .backgroundColor(Palette.glassBorder(this.isDark))
        }
      }
      .padding({ right: 8, top: 6, bottom: 6 })
      .flexShrink(1)

      Blank()

      // 当前源 chip：品牌色淡底 + 下拉箭头；宽度跟随实际可用空间收缩，避免挤掉右侧按钮
      if (this.sourceName.length > 0) {
        Row({ space: 4 }) {
          Text(this.sourceName)
            .fontSize(DS.smallFont(this.bp))
            .fontColor(Palette.accent())
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: this.topBarChipMaxWidth() })
          SymbolGlyph($r('sys.symbol.chevron_down'))
            .fontSize(12)
            .fontColor([Palette.accent()])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            .flexShrink(0)
        }
        .padding({ left: this.topBarCompact() ? 10 : 12, right: this.topBarCompact() ? 8 : 10, top: 6, bottom: 6 })
        .borderRadius(999)
        .backgroundColor($r('app.color.brand_container'))
        .responseRegion({ x: 0, y: -6, width: '100%', height: 48 })
        .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
        .accessibilityDescription('切换数据源')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .flexShrink(1)
        .onClick(() => this.openSourceSheet())
      }

      // 搜索入口：视觉 36vp / 热区 44vp；固定不收缩，保证任何机型都在屏内
      Stack() {
        SymbolGlyph($r('sys.symbol.magnifyingglass'))
          .fontSize(20)
          .fontColor([Palette.textPrimary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(DS.iconButtonSize)
      .height(DS.iconButtonSize)
      .borderRadius(DS.iconButtonSize / 2)
      .alignContent(Alignment.Center)
      .backgroundColor($r('app.color.comp_background_chip'))
      .responseRegion({ x: 0, y: -8, width: '100%', height: 48 })
      .accessibilityDescription('搜索')
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
      .flexShrink(0)
      .margin({ left: this.topBarCompact() ? 8 : 12 })
      .onClick(() => this.goSearch())

      // 强制刷新：清除当前页缓存并重取数据；固定不收缩
      Stack() {
        SymbolGlyph($r('sys.symbol.arrow_clockwise'))
          .fontSize(19)
          .fontColor([Palette.textPrimary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(DS.iconButtonSize)
      .height(DS.iconButtonSize)
      .borderRadius(DS.iconButtonSize / 2)
      .alignContent(Alignment.Center)
      .backgroundColor($r('app.color.comp_background_chip'))
      .responseRegion({ x: 0, y: -8, width: '100%', height: 48 })
      .accessibilityDescription('强制刷新当前页')
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
      .enabled(!this.loading)
      .flexShrink(0)
      .margin({ left: this.topBarCompact() ? 6 : 8 })
      .onClick(() => this.forceRefreshCurrentPage().catch((_e: Error): void => {}))
    }
    .width('100%')
    .height((isWide(this.bp) ? 44 : DS.topBarHeight(this.bp)) + this.topInset)
    .padding({ left: DS.hPadding(this.bp) + this.leftInset,
               right: (this.isLand ? 88 : DS.hPadding(this.bp)) + this.rightInset,
               top: this.topInset })
    .alignItems(VerticalAlign.Center)
  }
  /** 当前是否处于海阔独立线路模式 */
  private isHikerLineMode(): boolean {
    return getActiveLineKind() === LINE_KIND_HIKER && isHikerRulesEnabledSync();
  }

  /** 海阔线路显示名：按规则 key 查当前可用线路名称，找不到退回 key */
  private hikerLineName(key: string): string {
    const hit: SourceBean | undefined = loadHikerSourceBeans().find(
      (b: SourceBean): boolean => b.key === key);
    return hit !== undefined && hit.name.length > 0 ? hit.name : key;
  }

  /** 打开线路/源切换面板（右上角当前源 chip 使用，首页已有的数据源下拉） */
  private openSourceSheet(): void {
    this.refreshSourceMenuList();
    this.showSourceSheet = true;
  }

  /** 左上角 APP 图标：直接弹出线路切换面板（与设置页同一套线路列表/切换/编辑/删除） */
  private openLineSwitchMenu(): void {
    this.openLineSwitchSheet();
  }

  /** 左上角 APP 图标：直接弹出线路切换面板 */
  private openLineSwitchSheet(): void {
    this.animateFilter(false);
    this.showLineSwitchSheet = true;
  }

  /** 线路切换开始：立即清空旧首页数据并进入加载态 */
  private onLineSwitchStart(): void {
    this.clearStaleHomeData('正在切换线路，请稍候…');
  }

  /** 线路切换完成/失败回退：关闭面板并按当前生效线路重新加载首页 */
  private async reloadHomeAfterLineSwitch(): Promise<void> {
    this.showLineSwitchSheet = false;
    const seq: number = ++this.switchSourceSeq;
    const config = getApiConfig();
    this.configLoaded = true;
    const bean = config.getHomeSource();
    this.hasHomeSource = bean !== null || config.getHomeSourceKey().length > 0;
    this.refreshSourceMenuList();
    // 等待可能仍在途的上一轮加载门闩释放，避免新线路结果因门闩直接返回
    let waited: number = 0;
    while (this.runtimeGateRunning && waited < 10000) {
      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 100); });
      waited += 100;
    }
    if (seq !== this.switchSourceSeq) return;
    const curKey: string = config.getHomeSourceKey();
    const curBean = config.getHomeSource();
    this.beginSourceSwitchUi(curKey, curBean ? curBean.name : '', '正在加载数据，请稍候…');
    try {
      await this.loadHomeWithRuntimeGate();
    } finally {
      if (seq === this.switchSourceSeq) {
        this.switchingSource = false;
        const syncSeq: number = ++this.swiperSyncSeq;
        this.swiperSyncing = true;
        setTimeout((): void => {
          if (syncSeq === this.swiperSyncSeq) { this.swiperSyncing = false; }
        }, 220);
      }
    }
  }

  private refreshSourceMenuList(): void {
    try {
      if (this.isHikerLineMode()) {
        // 海阔线路模式：首页源切换列表填充全部海阔线路（仅视频/音频类），点击直接切换海阔规则
        this.hikerMenuActive = true;
        const list: SourceBean[] = loadHikerSourceBeans();
        const activeKey: string = getActiveHikerKey();
        if (activeKey.length > 0 && !list.some((b: SourceBean): boolean => b.key === activeKey)) {
          const cur: SourceBean | null = getApiConfig().getHomeSource();
          if (cur !== null) list.unshift(cur);
        }
        this.sourceMenuList = list;
        return;
      }
      this.hikerMenuActive = false;
      this.sourceCostMap = getSourceScanCosts();
      this.sourceMenuList = sortSourcesByScanCost(getApiConfig().getSources(), this.sourceCostMap);
      hilog.info(0x0001, 'HomePage', 'source menu sorted: entries=%{public}d top=%{public}s',
        this.sourceCostMap.size,
        this.sourceMenuList.slice(0, 5).map((b: SourceBean): string =>
          b.key + '=' + (this.sourceCostMap.get(b.key) ?? 0) + 'ms').join(','));
    } catch (_e) {}
  }

  /** 菜单里的源名称（保持原有主文字颜色） */
  private sourceMenuItemName(bean: SourceBean): string {
    return bean.name.length > 0 ? bean.name : bean.key;
  }

  /** 菜单里的耗时文本：无记录时不显示 */
  private sourceMenuItemCost(bean: SourceBean): string {
    const cost: number = this.sourceCostMap.get(bean.key) ?? 0;
    return cost > 0 ? formatScanCost(cost) : '';
  }

  /** 耗时颜色：1 秒内绿（success），超过 1 秒红（danger），均随明暗主题自动切换 */
  private sourceCostColor(bean: SourceBean): Resource {
    const cost: number = this.sourceCostMap.get(bean.key) ?? 0;
    return cost > 0 && cost < 1000 ? $r('app.color.success') : $r('app.color.danger');
  }

  /** 按搜索词过滤源列表：名称或 key 命中即可 */
  private sourceMenuItems(): SourceBean[] {
    const kw: string = this.sourceSearchText.trim().toLowerCase();
    if (kw.length === 0) return this.sourceMenuList;
    return this.sourceMenuList.filter((bean: SourceBean): boolean => {
      return bean.name.toLowerCase().includes(kw) || bean.key.toLowerCase().includes(kw);
    });
  }

  /** 切源 UI 重置：清掉旧源内容、作废在途请求并进入 loading */
  private beginSourceSwitchUi(key: string, name: string, hint: string): void {
    this.switchingSource = true;
    this.loadedSortSourceKey = '';
    this.sourceKey = key;
    this.sourceName = name;
    // 切换源后立即刷新标题后的运行环境标签（py / 猫源 / JVM）
    this.refreshRuntimeLabel();
    // 作废切源前所有在途首页/分类请求，避免旧源分类内容晚于新源首页返回并覆盖列表
    this.homeLoadSeq++;
    this.categoryReqSeq++;
    this.loading = true;
    this.hasError = false;
    this.errorMsg = '';
    this.loadingHint = hint;
    this.isRecommendTab = true;
    this.showFilter = false;
    this.pullDistance = 0;
    this.pullTouchStartY = -1;
    this.sortList = [];
    this.onSortListChange();
    this.videoList = [];
    this.refreshRows();
    this.homeVideoList = [];
    this.currentPage = 1;
    this.pagecount = 0;
    this.currentTid = '';
    this.currentTidIndex = 0;
    this.homeTid = '';
    this.scrollPos = 0;
    this.syncSwiperTo(0, false);
    try { this.scroller.scrollTo({ xOffset: 0, yOffset: 0 }); } catch (_e) {}
    try { this.categoryScroller.scrollToIndex(0, false, ScrollAlign.START); } catch (_e) {}
  }

  async switchHomeSource(key: string): Promise<void> {
    if (key === this.sourceKey) return;
    const seq: number = ++this.switchSourceSeq;
    const config = getApiConfig();
    if (this.isHikerLineMode()) {
      // 海阔线路：切规则 key 重建源视图，先进入加载态再等待配置重建完成
      this.beginSourceSwitchUi(key, this.hikerLineName(key), '正在切换海阔线路，请稍候…');
      let ok: boolean = false;
      try {
        ok = await config.loadHikerLine(key);
      } catch (_e) {
        ok = false;
      }
      if (seq !== this.switchSourceSeq) return;
      if (!ok) {
        this.switchingSource = false;
        this.loading = false;
        this.hasError = true;
        this.errorMsg = '海阔规则不可用，请重新导入';
        promptAction.showToast({ message: '海阔规则不可用，请重新导入' });
        return;
      }
      this.refreshSourceMenuList();
      this.refreshRuntimeLabel();
      try {
        await this.loadHomeWithRuntimeGate();
      } finally {
        if (seq === this.switchSourceSeq) {
          this.switchingSource = false;
          hilog.info(0x0001, 'YSC', 'switchHomeSource hiker done key=%{public}s sortList=%{public}d',
            this.sourceKey, this.sortList.length);
          const syncSeq: number = ++this.swiperSyncSeq;
          this.swiperSyncing = true;
          setTimeout((): void => {
            if (syncSeq === this.swiperSyncSeq) { this.swiperSyncing = false; }
          }, 220);
        }
      }
      return;
    }
    await config.setHomeSource(key);
    if (seq !== this.switchSourceSeq) return;
    config.clearSpider(key);
    const bean = config.getHomeSource();
    this.beginSourceSwitchUi(key, bean ? bean.name : '', '正在切换源，请稍候…');
    this.refreshSourceMenuList();
    try {
      await this.loadHomeWithRuntimeGate();
    } finally {
      if (seq === this.switchSourceSeq) {
        this.switchingSource = false;
        hilog.info(0x0001, 'YSC', 'switchHomeSource done key=%{public}s isRecommendTab=%{public}d currentTidIndex=%{public}d sortList=%{public}d',
          this.sourceKey, this.isRecommendTab ? 1 : 0, this.currentTidIndex, this.sortList.length);
        // 数据回填后 Swiper 页数变化仍可能延迟触发一次 clamp 回调，延后一帧再解除守卫
        const syncSeq: number = ++this.swiperSyncSeq;
        this.swiperSyncing = true;
        setTimeout((): void => {
          if (syncSeq === this.swiperSyncSeq) { this.swiperSyncing = false; }
        }, 220);
      }
    }
  }

  @Builder
  CategoryBar() {
    Row() {
      List({ space: 0, scroller: this.categoryScroller }) {
        // 独立「推荐」入口：排在分类栏最前，不占用 sortList 中的任何分类
        ListItem() {
          Column() {
            Row() {
              Text('推荐')
                .fontSize(DS.categoryFont(this.bp))
                .fontColor(this.isRecommendTab ? Palette.accent() : Palette.textSecondary(this.isDark))
                .fontWeight(this.isRecommendTab ? FontWeight.Medium : FontWeight.Normal)
                .maxLines(1)
            }
            if (this.isRecommendTab) {
              Row()
                .width(DS.indicatorWidth)
                .height(DS.indicatorHeight)
                .borderRadius(DS.indicatorHeight / 2)
                .backgroundColor(Palette.accentFill())
                .margin({ top: 6 })
            } else {
              Row().width(DS.indicatorWidth).height(DS.indicatorHeight).margin({ top: 6 })
            }
          }
          .padding({ left: 14, right: 14, top: 4, bottom: 4 })
          .responseRegion({ x: 0, y: -5, width: '100%', height: 48 })
          .accessibilityDescription('推荐')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
          .onClick(() => this.onRecommendTab())
        }

        LazyForEach(this.sortDS, (item: SortData, index: number) => {
          ListItem() {
            Column() {
              Row() {
                Text(item.name)
                  .fontSize(DS.categoryFont(this.bp))
                  .fontColor(!this.isRecommendTab && index === this.currentTidIndex ? Palette.accent() : Palette.textSecondary(this.isDark))
                  .fontWeight(!this.isRecommendTab && index === this.currentTidIndex ? FontWeight.Medium : FontWeight.Normal)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                if (item.filters.length > 0) {
                  SymbolGlyph((!this.isRecommendTab && index === this.currentTidIndex && this.showFilter) ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
                    .fontSize(12)
                    .fontColor([!this.isRecommendTab && index === this.currentTidIndex ? Palette.accent() : Palette.textSecondary(this.isDark)])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .margin({ left: 4 })
                }
              }
              // 选中下划线：20×2vp 品牌色（低对比主题下也能看清）
              if (!this.isRecommendTab && index === this.currentTidIndex) {
                Row()
                  .width(DS.indicatorWidth)
                  .height(DS.indicatorHeight)
                  .borderRadius(DS.indicatorHeight / 2)
                  .backgroundColor(Palette.accentFill())
                  .margin({ top: 6 })
              } else {
                Row().width(DS.indicatorWidth).height(DS.indicatorHeight).margin({ top: 6 })
              }
            }
            .padding({ left: 14, right: 14, top: 4, bottom: 4 })
            .responseRegion({ x: 0, y: -5, width: '100%', height: 48 })
            .accessibilityDescription(item.name)
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
            .onClick(() => this.onCategoryClick(index))
          }
        }, (item: SortData, index: number): string => item.id + index)
      }
      .listDirection(Axis.Horizontal)
      .alignListItem(ListItemAlign.Center)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .width('100%')
      .height(DS.categoryBarHeight(this.bp))
      .key('homeCategoryList_' + this.sourceKey)
      .padding({ left: DS.hPadding(this.bp) + this.leftInset, right: DS.hPadding(this.bp) })
    }
    .width('100%')
    .border({ width: { bottom: 0.5 }, color: Palette.glassBorder(this.isDark) })
    .padding({ right: (this.isLand ? 88 : 0) + this.rightInset })
    .height(isWide(this.bp) ? 44 : DS.categoryBarHeight(this.bp))
  }
  /** 悬浮胶囊页签项（照 legado-harmony MainTabsPage.tabItem）：24vp 图标 + 12vp 文字 */
  /**
   * 悬浮胶囊底部导航（照 legado-harmony HdsTabs 悬浮胶囊规格）：
   * 56vp 高、单项 64vp、THIN 沉浸光感、半透明底 + 1vp 细描边 + 柔和阴影。
   * 内容铺满到屏幕底，胶囊浮在内容之上；显隐用 opacity + translate。
   */
  @Builder
  BottomTabBar() {
    FloatingTabBar({
      active: 'home',
      isDark: this.isDark,
      isLand: this.isLand,
      rightInset: this.rightInset,
      bottomInset: this.bottomInset,
      show: this.showTabBar,
      interceptTabTap: true,
      onTabTap: (tab: string): void => {
        this.animateFilter(false);
        if (tab === 'home') { this.goHomeTab(); }
        else if (tab === 'live') { this.goLive(); }
        else if (tab === 'history') { this.goHistory(); }
        else if (tab === 'favorite') { this.goCollect(); }
        else if (tab === 'settings') { this.goSettings(); }
      }
    })
  }

  @Builder
  UserDashboard() {
    this.GridContent()
  }

  private bannerScale(index: number): number {
    return index === this.bannerIndex ? 1 : 0.86;
  }

  private bannerOpacity(index: number): number {
    return index === this.bannerIndex ? 1 : 0.68;
  }

  private bannerHeightVp(): number {
    const base: number = DS.bannerHeight(this.bp);
    if (!this.isLand || this.winH <= 0) return base;
    // 横屏可视高度有限：轮播过高会挤占首屏海报网格，按窗口高度限幅（竖屏保持原尺寸）
    const cap: number = Math.round(this.winH * 0.40);
    return Math.max(136, Math.min(base, cap));
  }

  /** 横屏轮播总宽：中间主卡约 1.55 倍高度，两侧各完整露出 0.86 倍缩放的预览卡 */
  private bannerLandWidth(): number {
    const h: number = this.bannerHeightVp();
    return Math.round(Math.min(this.winW - 120, h * 4.35));
  }

  private bannerEdgeMargin(): number {
    if (!this.isLand) return isWide(this.bp) ? 30 : 72;
    return Math.round((this.bannerLandWidth() - this.bannerHeightVp() * 1.55) / 2);
  }

  @Builder
  HomeBanner() {
    if (this.videoList.length >= 3) {
      Row() {
        Swiper(this.bannerController) {
        ForEach(this.videoList.slice(0, 5), (item: VodItem, index: number) => {
          Stack({ alignContent: Alignment.BottomStart }) {
            NetworkImage({ imageUrl: item.pic, imageFit: ImageFit.Cover })
            // 底部渐变遮罩：透明 → 黑，保证标题可读
            Column()
              .width('100%')
              .height('55%')
              .alignItems(HorizontalAlign.Start)
              .linearGradient({
                angle: 180,
                colors: [[$r('app.color.transparent'), 0.0], [$r('app.color.scrim'), 1.0]]
              })
              .hitTestBehavior(HitTestMode.Transparent)
            Column({ space: 6 }) {
              Text(item.name)
                .fontSize(DS.titleFont(this.bp) - 4)
                .fontColor($r('app.color.media_text'))
                .fontWeight(FontWeight.Bold)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.MARQUEE })
                .textAlign(TextAlign.Center)
                .width('100%')
              if (item.note.length > 0) {
                Text(item.note)
                  .fontSize(DS.smallFont(this.bp))
                  .fontColor($r('app.color.media_text_secondary'))
                  .maxLines(1)
              }
            }
            .width('100%')
            .padding({ left: 16, right: 16, bottom: 20 })
            .hitTestBehavior(HitTestMode.Transparent)
          }
          .width('100%')
          .height(this.bannerHeightVp())
          .borderRadius(16)
          .clip(true)
          .scale({ x: this.bannerScale(index), y: this.bannerScale(index) })
          .opacity(this.bannerOpacity(index))
          .animation({ duration: 320, curve: Curve.EaseOut })
          .accessibilityDescription('轮播推荐：' + item.name)
          .onClick(() => {
            if (index === this.bannerIndex) {
              this.openItem(item);
            } else if (index < this.bannerIndex) {
              this.bannerController.showPrevious();
            } else {
              this.bannerController.showNext();
            }
          })
        }, (item: VodItem): string => 'banner_' + item.id + '_' + item.sourceKey)
      }
      .autoPlay(true)
      .interval(4500)
      .loop(true)
      .duration(320)
      .curve(Curve.EaseOut)
      .indicator(true)
      .itemSpace(10)
      // 竖屏露出两侧相邻海报；横屏居中主卡、左右两侧各露出缩小预览（三卡并排、中间大）
      .prevMargin(this.bannerEdgeMargin())
      .nextMargin(this.bannerEdgeMargin())
      .onChange((index: number): void => { this.bannerIndex = index; })
      .width(this.isLand ? this.bannerLandWidth() : '100%')
      .margin({ bottom: DS.sectionGap })
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
    }
  }

  @Builder
  SectionTitle(title: string, subtitle: string) {
    Row() {
      Text(title)
        .fontSize(DS.sectionTitleFont(this.bp))
        .fontColor(Palette.textPrimary(this.isDark))
        .fontWeight(FontWeight.Bold)
        .maxLines(1)
      Blank()
      if (subtitle.length > 0) {
        Text(subtitle)
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textTertiary(this.isDark))
          .maxLines(1)
      }
    }
    .width('100%')
    .margin({ bottom: 12 })
  }

  private headerHeight(): number {
    return (isWide(this.bp) ? 44 : DS.topBarHeight(this.bp)) + this.topInset
      + (isWide(this.bp) ? 44 : DS.categoryBarHeight(this.bp));
  }

  private getRowsFor(items: VodItem[]): RowData[] {
    const cols: number = this.gridCols();
    const rows: RowData[] = [];
    for (let i: number = 0; i < items.length; i += cols) {
      rows.push({ rowIndex: i / cols, items: items.slice(i, i + cols) });
    }
    return rows;
  }

  @Builder
  ItemRows(items: VodItem[]) {
    ForEach(this.getRowsFor(items), (rowData: RowData) => {
      Row() {
        ForEach(rowData.items, (item: VodItem) => {
          Column() {
            VodCard({
              item: item,
              pic: item.pic, note: item.note, title: item.name,
              bp: this.bp,
              onItemClick: (vod: VodItem): void => { this.openItem(vod) }
            })
          }
          .layoutWeight(1)
          .padding({ left: DS.gridGap(this.bp) / 2, right: DS.gridGap(this.bp) / 2 })
        }, (item: VodItem): string => item.id + '_' + item.sourceKey)
      }
      .width('100%')
      .margin({ left: -(DS.gridGap(this.bp) / 2), right: -(DS.gridGap(this.bp) / 2) })
    }, (rowData: RowData): string => 'crow_' + rowData.rowIndex + '_c' + rowData.items.length)
  }

  /** 顶部长下滑手势：只在列表已回到顶部且非加载态时武装 */
  private onPullTouch(event: TouchEvent): void {
    if (event.type === TouchType.Down) {
      if (this.scrollPos <= 0 && !this.loading && !this.pullRefreshing) {
        this.pullTouchStartY = event.touches[0].screenY;
      } else {
        this.pullTouchStartY = -1;
      }
      return;
    }
    if (this.pullTouchStartY < 0 || this.pullRefreshing) return;
    if (event.type === TouchType.Move) {
      if (this.scrollPos > 0) {
        this.pullTouchStartY = -1;
        this.pullDistance = 0;
        return;
      }
      // TouchObject.screenY 单位已是 vp，无需 px2vp 再转换
      const dyVp: number = event.touches[0].screenY - this.pullTouchStartY;
      if (dyVp <= 0) {
        this.pullTouchStartY = -1;
        this.pullDistance = 0;
        return;
      }
      // 0.65 阻尼，最长拉出 130vp，约 140vp 手指位移触发 90vp 阈值
      this.pullDistance = Math.min(130, dyVp * 0.65);
      return;
    }
    if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      const shouldRefresh: boolean = this.pullDistance >= HomePage.PULL_REFRESH_THRESHOLD;
      this.pullTouchStartY = -1;
      this.pullDistance = 0;
      if (shouldRefresh) {
        this.pullRefreshing = true;
        this.forceRefreshCurrentPage().catch((_e: Error): void => {}).finally((): void => {
          this.pullRefreshing = false;
        });
      }
    }
  }

  @Builder
  GridContent() {
    Column() {
      if (this.pullDistance > 0) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(16)
            .fontColor([Palette.accent()])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          Text(this.pullDistance >= HomePage.PULL_REFRESH_THRESHOLD ? '松开立即刷新' : '下拉刷新数据')
            .fontSize(12)
            .fontColor(Palette.textSecondary(this.isDark))
        }
        .width('100%')
        .height(this.pullDistance)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
      }
    List({ space: DS.gridGap(this.bp), scroller: this.scroller }) {
      ListItem() {
        Row().width('100%').height(12 + this.headerHeight()).accessibilityLevel('no')
      }
      if (this.isRecommendTab) {
        ListItem() {
          this.HomeBanner()
        }
      }
      if (this.isRecommendTab && this.doubanCategories.length > 0) {
        // 推荐页按豆瓣类别分组展示，每类 10 条；与用户选择的源无关
        ForEach(this.doubanCategories, (cat: DoubanCategory) => {
          ListItem() {
            Column({ space: DS.gridGap(this.bp) }) {
              this.SectionTitle(cat.name, cat.items.length + ' 部')
              this.ItemRows(cat.items)
            }
            .width('100%')
          }
        }, (cat: DoubanCategory): string => cat.name)
      } else {
        ListItem() {
          if (this.isRecommendTab) {
            this.SectionTitle('为你推荐', this.videoList.length + ' 部')
          } else {
            this.SectionTitle(this.currentTidName(), this.videoList.length + ' 部')
          }
        }
        LazyForEach(this.rowDS, (rowData: RowData) => {
          ListItem() {
            Row() {
              ForEach(rowData.items, (item: VodItem) => {
                Column() {
                  VodCard({
                    item: item,
                    pic: item.pic, note: item.note, title: item.name,
                    bp: this.bp,
                    onItemClick: (vod: VodItem): void => { this.openItem(vod) }
                  })
                }
                .layoutWeight(1)
                .padding({ left: DS.gridGap(this.bp) / 2, right: DS.gridGap(this.bp) / 2 })
              }, (item: VodItem): string => item.id + '_' + item.sourceKey)
            }
            .width('100%')
            .margin({ left: -(DS.gridGap(this.bp) / 2), right: -(DS.gridGap(this.bp) / 2) })
          }
        }, (rowData: RowData): string => 'row_' + rowData.rowIndex + '_c' + rowData.items.length)
      }
      ListItem() {
        Row().width('100%').height(80 + this.bottomInset).accessibilityLevel('no')
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 1280 })
    .alignSelf(ItemAlign.Center)
    .layoutWeight(1)
    .padding({ left: DS.hPadding(this.bp) + this.leftInset, right: (this.isLand ? 88 : DS.hPadding(this.bp)) + this.rightInset })
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .key('homeScroll_' + this.isLand + '_' + this.bp)
    .onReachStart(() => {
      this.revealHeaderAtTop();
    })
    .onReachEnd(() => {
      this.loadMore();
    })
    .onAreaChange((_: Area, newArea: Area): void => {
      this.scrollViewportHeight = newArea.height as number;
    })
    // List 的 onDidScroll 回调签名是 (scrollOffset, scrollState) 两参，
    // 第一参才是每帧滚动增量，第二参是 ScrollState（0/1/2）不能当增量用
    .onDidScroll((scrollOffset: number, scrollState: ScrollState): void => {
      // scrollOffset 是相对上一帧的增量（正=内容上滑、向下滚），累计成本地滚动位置
      this.scrollPos = Math.max(0, this.scrollPos + scrollOffset);
      this.onHeaderScroll(scrollOffset, this.scrollPos);
    })
    .onScrollStop((): void => {
      // 停止后用真实总偏移校准一次（每手势一次查询，非每帧）
      try {
        this.scrollPos = Math.max(0, this.scroller.currentOffset().yOffset);
      } catch (e) {
      }
      if (this.scrollPos <= 20) {
        this.revealHeaderAtTop();
      }
    })
    .onTouch((event: TouchEvent): void => { this.onPullTouch(event); })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  VideoGrid() {
    if (this.lineSwitchPending || this.hikerLineSwitching || this.runtimeStarting
        || (this.loading && this.videoList.length === 0)) {
      LoadingIndicator({ text: this.loadingText() })
        .layoutWeight(1)
    } else if (this.hasError && this.videoList.length === 0) {
      EmptyState({ text: this.errorMsg, onRetry: (): void => { this.retryCurrentLoad() } })
        .layoutWeight(1)
    } else if (this.videoList.length === 0 && !this.loading) {
      Column() {
        Text('暂无数据')
          .fontSize(16)
          .fontColor(Palette.textSecondary(this.isDark))
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .layoutWeight(1)
    } else {
      this.GridContent()
    }
  }

  // 分类筛选面板（年份/地区/类型/排序等）
  @Builder
  FilterPanel() {
    Column() {
      Scroll() {
        Column() {
          ForEach(this.sortList[this.currentTidIndex].filters, (filter: SortFilter, fIndex: number) => {
            Column() {
              Text(filter.name)
                .fontSize(DS.smallFont(this.bp))
                .fontWeight(FontWeight.Bold)
                .fontColor(Palette.textPrimary(this.isDark))
                .margin({ bottom: 8 })
              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach(this.filterKeys(filter), (key: string, kIndex: number) => {
                  Text(this.filterLabel(filter, key))
                    .fontSize(this.isFilterSelected(filter.key, key) ? DS.smallFont(this.bp) + 1 : DS.smallFont(this.bp))
                    .fontWeight(this.isFilterSelected(filter.key, key) ? FontWeight.Bold : FontWeight.Normal)
                    .fontColor(this.isFilterSelected(filter.key, key) ? Palette.textPrimary(this.isDark) : Palette.textSecondary(this.isDark))
                    .backgroundColor(this.isFilterSelected(filter.key, key) ? ($r('app.color.glass_border')) : ($r('app.color.comp_background_chip')))
                    .borderRadius(16)
                    .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                    .margin({ right: 8, bottom: 8 })
                    .onClick(() => { this.onFilterSelect(filter.key, key); })
                }, (key: string, kIndex: number): string => filter.key + key + kIndex)
              }
              .width('100%')
            }
            .alignItems(HorizontalAlign.Start)
            .width('100%')
            .margin({ bottom: 12 })
          }, (filter: SortFilter, fIndex: number): string => filter.key + fIndex)
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 16, bottom: 8 })
      }
      .scrollBar(BarState.Off)
      .constraintSize({ maxHeight: '55%' })

      // 完成 / 收起 操作条
      Row() {
        Blank()
        Text('重置')
          .fontSize(DS.smallFont(this.bp))
          .fontColor(Palette.textSecondary(this.isDark))
          .backgroundColor($r('app.color.overlay_subtle'))
          .borderRadius(16)
          .padding({ left: 18, right: 18, top: 8, bottom: 8 })
          .margin({ right: 10 })
          .onClick(() => {
            this.pendingFilterSelect = new Map();
            this.filterVersion++;
            this.applyFilter();
          })
        Text('筛选')
          .fontSize(DS.smallFont(this.bp))
          .fontWeight(FontWeight.Bold)
          .fontColor(Palette.textPrimary(this.isDark))
          .backgroundColor(Palette.accentFill())
          .borderRadius(16)
          .padding({ left: 22, right: 22, top: 8, bottom: 8 })
          .onClick(() => { this.applyFilter(); })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 4, bottom: 14 })
    }
    .margin({
      left: DS.hPadding(this.bp) + this.leftInset,
      right: (this.isLand ? 88 : DS.hPadding(this.bp)) + this.rightInset
    })
    .backgroundColor(tintFor(GlassScene.PANEL, this.materialRevision))
    .backgroundBlurStyle(blurStyleFor(GlassScene.PANEL, this.materialRevision), blurOptions(this.isDark))
    .border({ width: 1, color: Palette.glassBorder(this.isDark) })
    .borderRadius(20)
    .shadow({ radius: 24, color: $r('app.color.overlay_subtle'), offsetY: 6 })
  }

  private filterKeys(filter: SortFilter): string[] {
    const keys: string[] = [];
    if (filter.values) {
      const entries: Array<[string, string]> = Array.from(filter.values.entries());
      for (const entry of entries) { keys.push(entry[0]); }
    }
    return keys;
  }

  private filterLabel(filter: SortFilter, key: string): string {
    if (filter.values) {
      const val: string | undefined = filter.values.get(key);
      return val !== undefined ? val : key;
    }
    return key;
  }

  private isFilterSelected(filterKey: string, value: string): boolean {
    const sd: SortData | undefined = this.sortList[this.currentTidIndex];
    if (!sd) return false;
    // 面板打开时以草稿为准，关闭时以已提交的选择为准
    const src: Map<string, string> = this.showFilter ? this.pendingFilterSelect : sd.filterSelect;
    const sel: string | undefined = src.get(filterKey);
    if (sel === undefined || sel === '') {
      // 未选择时，默认高亮"全部"(空值)对应项
      const f: SortFilter | undefined = sd.filters.find((x: SortFilter): boolean => x.key === filterKey);
      return f !== undefined && (value === f.init || value === '');
    }
    return sel === value;
  }

  private onFilterSelect(filterKey: string, value: string): void {
    // 仅更新草稿，不立即刷新；点击"完成"后再统一提交
    this.pendingFilterSelect.set(filterKey, value);
    this.filterVersion++;
  }

  

  /** 中央加载浮层：高对比品牌色转圈 + 明确文案 + 卡片底，保证在浅/深主题与玻璃背景上都清晰可见 */
  @Builder
  CenterLoadingOverlay() {
    Column() {
      Column({ space: 12 }) {
        LoadingProgress()
          .width(56)
          .height(56)
          .color(Palette.accent())
        Text(this.loadingText())
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.textPrimary(this.isDark))
          .textAlign(TextAlign.Center)
          .maxLines(2)
      }
      .padding({ left: 28, right: 28, top: 22, bottom: 22 })
      .borderRadius(20)
      .backgroundColor($r('app.color.comp_background_card'))
      .border({ width: 1, color: Palette.glassBorder(this.isDark) })
      .shadow({ radius: 24, color: $r('app.color.glass_shadow'), offsetY: 6 })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .hitTestBehavior(HitTestMode.Transparent)
    .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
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
      PageNav({ hideTitleBar: true, showBack: false, isDark: this.isDark }) {
        Stack() {
          Column() {
            // 内容区域
            if (!this.configLoaded) {
              LoadingIndicator({ text: this.bootGatePassed ? '正在初始化…' : '正在启动运行环境，请稍候…' })
                .layoutWeight(1)
            } else if (!this.hasHomeSource) {
              // 未配置订阅
              Column() {
                Text('请先在设置中配置订阅地址')
                  .fontSize(18)
                  .fontColor(Palette.textPrimary(this.isDark))
                  .margin({ bottom: 20 })
                Button('去设置')
                  .fontSize(16)
                  .fontColor(Palette.textPrimary(this.isDark))
                  .backgroundColor(tintFor(GlassScene.FLOATING_PILL, this.materialRevision))
                  .backgroundBlurStyle(blurStyleFor(GlassScene.FLOATING_PILL, this.materialRevision), blurOptions(this.isDark))
                  .borderRadius(20)
                  .border({ width: 1, color: $r('app.color.glass_border_bright') })
                  .padding({ left: 32, right: 32, top: 12, bottom: 12 })
                  .animation({ duration: 180, curve: Curve.EaseOut })
                  .clickEffect({ level: ClickEffectLevel.MIDDLE, scale: 0.96 })
                  .onClick(() => {
                    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.goSettings(2); });
                  })
              }
              .width('100%')
              .layoutWeight(1)
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)
            } else {
              // Swiper：原生 GPU 合成的水平滑动，代替手动 translate 动画
              Swiper(this.swiperController) {
                // 第 0 页：独立「推荐」，sortList 的所有原分类完整保留在第 1..N 页
                Column() {
                  if (this.isRecommendTab) {
                    this.UserDashboard()
                  }
                }
                .width('100%')
                .height('100%')
                .key('recommend_page')

                ForEach(this.sortList, (sd: SortData, idx: number) => {
                  Column() {
                    if (!this.isRecommendTab && idx === this.currentTidIndex) {
                      this.VideoGrid()
                    } else {
                      LoadingProgress()
                        .width(48)
                        .height(48)
                        .color(Palette.accent())
                    }
                  }
                  .width('100%')
                  .height('100%')
                  .justifyContent(FlexAlign.Center)
                  .alignItems(HorizontalAlign.Center)
                }, (sd: SortData, idx: number): string => 'tab_' + idx + '_' + sd.id + '_' + this.isLand)
              }
              .index(this.isRecommendTab ? 0 : this.currentTidIndex + 1)
              .key('homeSwiper_' + this.sourceKey)
              .loop(false)
              .indicator(false)
              .autoPlay(false)
              .duration(300)
              .curve(Curve.FastOutSlowIn)
              .layoutWeight(1)
              .width('100%')
              .onChange((index: number): void => {
                // 切源 / 程序化归零期间 Swiper 收缩页数会回调旧索引，
                // 若不屏蔽会把刚切好的推荐页重新拉回某个分类。
                if (this.switchingSource || this.swiperSyncing) return;
                if (index === 0) { this.onRecommendTab(); return; }
                const ci: number = index - 1;
                if (ci < 0 || ci >= this.sortList.length) return;
                // 手势从推荐页滑到第一个分类时，currentTidIndex 仍是 0，不能因 ci===currentTidIndex 就跳过加载；
                // 仍在推荐页时必须走 onCategoryClick（它内部才把 wasRecommend 判对并加载分类）。
                if (this.isRecommendTab || ci !== this.currentTidIndex) {
                  this.onCategoryClick(ci, true);
                } else {
                  this.isRecommendTab = false;
                  this.scrollCategoryTo(ci + 1);
                }
              })
            }

            // 底部加载更多 / 已到底提示
            if (this.loadingMore) {
              Row() {
                LoadingProgress()
                  .width(20)
                  .height(20)
                  .color(Palette.accent())
                Text('加载更多...')
                  .fontSize(12)
                  .fontColor($r('app.color.font_secondary'))
                  .margin({ left: 8 })
              }
              .width('100%')
              .height(36)
              .justifyContent(FlexAlign.Center)
            }
          }
          .width('100%')
          .height('100%')
          .backgroundColor(Palette.bg(this.isDark))

          // 顶部玻璃栏：叠在内容之上，让滚动内容从下方穿过
          Column() {
            // 顶部栏：应用名 + 时钟
            this.TopBar()

            // 空源检测提示条
            if (this.emptyProbing || this.emptyProbeShowResult) {
              Row() {
                Text(this.emptyProbing
                  ? ('正在检测 ' + this.emptyProbeDone + '/' + this.emptyProbeTotal +
                     '  ·  成功 ' + this.emptyProbeOk + '  ·  失败 ' + this.emptyProbeFound)
                  : ('检测完成，成功 ' + this.emptyProbeOk + ' 个，失败 ' + this.emptyProbeFound + ' 个'))
                  .fontSize(12)
                  .fontColor(Palette.textPrimary(this.isDark))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 6, bottom: 6 })
              .border({ width: { bottom: 0.5 }, color: Palette.glassBorder(this.isDark) })
              .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -8 })).animation({ duration: 220, curve: Curve.EaseOut }))
            }

            // 分类横向滚动条
            this.CategoryBar()


          }
          .width('100%')
          .align(Alignment.Top)
          .position({ x: 0, y: 0 })
          .opacity(this.headerHidden ? 0 : 1)
          .translate({ y: this.headerHidden ? -this.headerHeight() : 0 })
          .animation({ duration: Motion.DUR_BASE, curve: Motion.spring() })
          .hitTestBehavior(this.headerHidden ? HitTestMode.None : HitTestMode.Default)
          .backgroundColor(tintFor(GlassScene.APP_TOP_BAR, this.materialRevision))
          // 沉浸光感（指南）：顶栏 ULTRA_THIN 渐变模糊——渐变直接作用于顶栏自身背景，无独立矩形条
          .linearGradient({ angle: 180, colors: [[Color.Transparent, 0.5], [$r('app.color.glass_top_fade'), 1]] })
          .backgroundBlurStyle(blurStyleFor(GlassScene.APP_TOP_BAR, this.materialRevision), blurOptions(this.isDark))
          .systemMaterial(materialFor(GlassScene.APP_TOP_BAR, this.materialRevision))

          // 首页内容加载指示（切换线路中 / 无内容 / 运行环境启动中：中央显示高对比浮层，带明确文案）
          if (this.lineSwitchPending || this.hikerLineSwitching
              || (this.configLoaded && this.hasHomeSource && (this.runtimeStarting || (this.loading
                  && this.videoList.length === 0 && this.homeVideoList.length === 0)))) {
            this.CenterLoadingOverlay()
          }

          // 分类筛选面板（全屏遮罩 + 顶部下拉卡片 + 动画）
          if (!this.isRecommendTab && this.showFilter && this.sortList.length > this.currentTidIndex
              && this.sortList[this.currentTidIndex].filters.length > 0) {
            Column()
              .width('100%')
              .height('100%')
              .backgroundColor($r('app.color.media_overlay'))
              .onClick(() => { this.closeFilter(); })
              .transition(TransitionEffect.opacity(0).animation({ duration: 200, curve: Curve.EaseOut }))

            Column() {
              Column()
                .width('100%')
                .height((isWide(this.bp) ? 30 : DS.topBarHeight(this.bp)) + this.topInset + (isWide(this.bp) ? 38 : DS.categoryBarHeight(this.bp)))
                .hitTestBehavior(HitTestMode.Transparent)
              this.FilterPanel()
            }
            .width('100%')
            .height('100%')
            .alignItems(HorizontalAlign.Start)
            .hitTestBehavior(HitTestMode.Transparent)
            .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -20 })).animation({ duration: 220, curve: Curve.EaseOut }))
          }

          // 底部悬浮玻璃 Tab 栏
          if (this.configLoaded) {
            this.BottomTabBar()
          }

          if (this.exitBackingUp) {
            Column() {
              LoadingProgress().width(48).height(48).color(Palette.accent())
              Text('正在备份，完成后自动退出…')
                .fontSize(16)
                .fontColor(Palette.textPrimary(this.isDark))
                .margin({ top: 12 })
            }
            .width('100%')
            .height('100%')
            .backgroundColor($r('app.color.media_gradient_start'))
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .zIndex(1000)
          }
        }
        .alignContent(Alignment.BottomStart)
        .width('100%')
        .height('100%')

  
      }

      // 左上角 APP 图标线路切换面板：原地弹出，选中线路直接切换并刷新首页
      if (this.showLineSwitchSheet) {
        LineSwitchSheet({
          onClose: (): void => {
            this.showLineSwitchSheet = false;
          },
          onSwitchStart: (): void => {
            this.onLineSwitchStart();
          },
          onSwitched: (): void => {
            this.reloadHomeAfterLineSwitch().catch((): void => {});
          }
        })
      }

      // 切源面板：遵循 HarmonyOS 7 响应式弹窗规范，窄屏底部弹出、宽屏居中；
      // 用可滚动列表 + 搜索替代 Menu，避免源数量多（如 122 个）时菜单显示不全。
      if (this.showSourceSheet) {
        BottomSheet({
          show: true,
          title: this.hikerMenuActive ? '切换海阔线路' : '切换数据源',
          subtitle: this.hikerMenuActive
            ? ('共 ' + this.sourceMenuList.length + ' 条海阔线路 · 点击切换')
            : ('共 ' + this.sourceMenuList.length + ' 个源 · 按解析耗时从快到慢'),
          sheetHeight: 520,
          preferType: isWide(this.bp) ? SheetType.CENTER : SheetType.BOTTOM,
          onClose: (): void => {
            this.showSourceSheet = false;
            this.sourceSearchText = '';
          }
        }) {
          Column() {
            TextInput({ text: this.sourceSearchText, placeholder: this.hikerMenuActive ? '搜索海阔线路名称' : '搜索源名称或标识' })
              .fontSize(DS.bodyFont(this.bp))
              .fontColor(Palette.textPrimary(this.isDark))
              .placeholderColor(Palette.textSecondary(this.isDark))
              .backgroundColor($r('app.color.comp_background_chip'))
              .borderRadius(12)
              .height(40)
              .width('100%')
              .padding({ left: 12, right: 12 })
              .onChange((value: string): void => { this.sourceSearchText = value; })

            Column({ space: 6 }) {
              ForEach(this.sourceMenuItems(), (bean: SourceBean): void => {
                Row() {
                  Column() {
                    Text(this.sourceMenuItemName(bean))
                      .fontSize(DS.bodyFont(this.bp))
                      .fontColor(Palette.textPrimary(this.isDark))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    if (this.sourceMenuItemCost(bean).length > 0) {
                      Text(this.sourceMenuItemCost(bean))
                        .fontSize(DS.smallFont(this.bp))
                        .fontColor(this.sourceCostColor(bean))
                        .margin({ top: 2 })
                    }
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)

                  if (bean.key === this.sourceKey) {
                    SymbolGlyph($r('sys.symbol.checkmark'))
                      .fontSize(16)
                      .fontColor([Palette.accent()])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                      .margin({ left: 8 })
                  }
                }
                .width('100%')
                .padding({ left: 14, right: 14, top: 10, bottom: 10 })
                .borderRadius(12)
                .backgroundColor(bean.key === this.sourceKey
                  ? tintFor(GlassScene.FLOATING_PILL, this.materialRevision)
                  : $r('app.color.comp_background_chip'))
                .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                .onClick((): void => {
                  this.showSourceSheet = false;
                  this.switchHomeSource(bean.key);
                })
              }, (bean: SourceBean): string => bean.key)
            }
            .width('100%')
            .margin({ top: 12 })
          }
          .width('100%')
        }
      }

      // 启动门：冷启动先显示运行模式检测结果，再进入首页
      if (this.bootGateVisible) {
        Column() {
          Column() {
            Text(this.bootGateDone ? '运行模式' : '选择运行模式')
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor(Palette.textPrimary(this.isDark))
            if (!this.bootGateDone) {
              Text('选择两个运行环境的模式，选完自动进入首页。\nJVM 用于 TVBox 源，Node.js 用于猫源。')
                .fontSize(13)
                .lineHeight(20)
                .fontColor(Palette.textSecondary(this.isDark))
                .margin({ top: 12 })
                .textAlign(TextAlign.Center)

              // 第一组：JVM 运行模式（选择后立即启动验证）
              Text('Java 虚拟机（TVBox 源）')
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor(Palette.textPrimary(this.isDark))
                .margin({ top: 14, bottom: 4 })
              if (this.bootJvmChosen) {
                Text('✓ ' + (AppStorage.get<string>('jvmRunMode') ?? '已选择'))
                  .fontSize(13)
                  .fontColor('#30D158')
                  .margin({ top: 6 })
              } else if (this.bootStarting) {
                LoadingProgress()
                  .width(26)
                  .height(26)
                  .color(Palette.accent())
                  .margin({ top: 8 })
                Text('正在启动 JVM…')
                  .fontSize(12)
                  .fontColor(Palette.textSecondary(this.isDark))
                  .margin({ top: 4 })
              } else {
                if (this.bootLastJitCrashed) {
                  Text('上次 JIT 启动闪退，建议选「解释模式」')
                    .fontSize(12)
                    .fontColor('#FF9F0A')
                    .margin({ top: 4 })
                }
                Row() {
                  Button('JIT 模式（推荐）')
                    .fontSize(14)
                    .fontColor(Palette.textPrimary(this.isDark))
                    .backgroundColor(tintFor(GlassScene.FLOATING_PILL, this.materialRevision))
                    .borderRadius(16)
                    .border({ width: 1, color: $r('app.color.glass_border_bright') })
                    .padding({ left: 18, right: 18, top: 8, bottom: 8 })
                    .onClick(() => { this.onChooseBootMode('jit'); })
                  Button('解释模式')
                    .fontSize(14)
                    .fontColor(Palette.textPrimary(this.isDark))
                    .backgroundColor(tintFor(GlassScene.FLOATING_PILL, this.materialRevision))
                    .borderRadius(16)
                    .border({ width: 1, color: Palette.glassBorder(this.isDark) })
                    .padding({ left: 18, right: 18, top: 8, bottom: 8 })
                    .margin({ left: 10 })
                    .onClick(() => { this.onChooseBootMode('interp'); })
                }
                .margin({ top: 8 })
              }

              // 第二组：Node.js 运行模式（懒加载，选择即记录，无需启动）
              Text('Node.js（猫源）')
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor(Palette.textPrimary(this.isDark))
                .margin({ top: 16, bottom: 4 })
              if (this.bootNodeChosen) {
                Text('✓ ' + (this.bootNodeMode === 'jit' ? 'JIT 模式' : '无 JIT 模式'))
                  .fontSize(13)
                  .fontColor('#30D158')
                  .margin({ top: 6 })
              } else {
                Row() {
                  Button('JIT 模式（推荐）')
                    .fontSize(14)
                    .fontColor(Palette.textPrimary(this.isDark))
                    .backgroundColor(tintFor(GlassScene.FLOATING_PILL, this.materialRevision))
                    .borderRadius(16)
                    .border({ width: 1, color: $r('app.color.glass_border_bright') })
                    .padding({ left: 18, right: 18, top: 8, bottom: 8 })
                    .onClick(() => { this.onChooseNodeMode('jit'); })
                  Button('无 JIT 模式')
                    .fontSize(14)
                    .fontColor(Palette.textPrimary(this.isDark))
                    .backgroundColor(tintFor(GlassScene.FLOATING_PILL, this.materialRevision))
                    .borderRadius(16)
                    .border({ width: 1, color: Palette.glassBorder(this.isDark) })
                    .padding({ left: 18, right: 18, top: 8, bottom: 8 })
                    .margin({ left: 10 })
                    .onClick(() => { this.onChooseNodeMode('nojit'); })
                }
                .margin({ top: 8 })
              }

              if (this.bootChoiceError.length > 0) {
                Text(this.bootChoiceError)
                  .fontSize(12)
                  .lineHeight(18)
                  .fontColor('#FF9F0A')
                  .margin({ top: 12 })
                  .textAlign(TextAlign.Center)
              }
            } else {
              Text(this.bootGateResult)
                .fontSize(14)
                .lineHeight(22)
                .fontColor(Palette.textSecondary(this.isDark))
                .margin({ top: 14 })
                .textAlign(TextAlign.Center)
              Button('进入首页')
                .fontSize(15)
                .fontColor(Palette.textPrimary(this.isDark))
                .backgroundColor(tintFor(GlassScene.FLOATING_PILL, this.materialRevision))
                .borderRadius(18)
                .border({ width: 1, color: $r('app.color.glass_border_bright') })
                .padding({ left: 28, right: 28, top: 10, bottom: 10 })
                .margin({ top: 18 })
                .onClick(() => { this.afterBootGate(); })
            }
          }
          .width('82%')
          .constraintSize({ maxWidth: 420 })
          .padding(24)
          .borderRadius(20)
          // 弹窗卡片必须不透明：背景页的加载转圈会从半透明卡片透出来压在按钮上
          .backgroundColor(Palette.pick(this.isDark, '#1C1C1E', '#FFFFFF'))
          .border({ width: 1, color: Palette.glassBorder(this.isDark) })
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#99000000')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .zIndex(2000)
        .onClick(() => {})
      }
      if (this.showSplash) {
        SplashOverlay({
          iconId: this.appIconId,
          onDone: (): void => { this.showSplash = false; }
        })
          .zIndex(3000)
      }
    }
    .width('100%')
    .height('100%')
  }
}
