/**
 * 直播播放页
 * 全屏播放器 + 左侧频道列表 + 右上角频道号 + 底部控制栏
 * 修复: 播放器切换频道重新加载 / 按键事件 / onError / loading状态 / 生命周期清理
 */
import { ColorHex } from '../utils/ColorHex';
import { router, promptAction } from '@kit.ArkUI';
import { LiveChannelItem, LiveChannelGroup, EpgInfo } from '../model/LiveChannel';
import { EpgUtil } from '../util/EpgUtil';
import { parseLiveContentAsync } from '../api/LiveParser';
import { isHikerLiveUrl, loadHikerLiveGroups, resolveHikerLiveUrl } from '../api/HikerLiveProvider';
import { getApiConfig } from '../api/ApiConfig';
import { httpGet, formatError } from '../utils/HttpUtil';
import { getLocalPackageManager } from '../utils/LocalPackageManager';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { OrientationManager } from '../utils/OrientationManager';
import { getTopSafeAreaVp, getTopSafeAreaSync, getBottomSafeAreaVp, getLeftSafeAreaVp, getRightSafeAreaVp } from '../utils/ScreenAdapter';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor } from '../utils/MaterialSpec';
import { statistics } from '@kit.NetworkKit';
import { bundleManager } from '@kit.AbilityKit';
import { window, PiPWindow } from '@kit.ArkUI';
import { audio } from '@kit.AudioKit';
import { media } from '@kit.MediaKit';
import { image } from '@kit.ImageKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import fs from '@ohos.file.fs';
import { AVCastPicker } from '@kit.AVSessionKit';
import { AVCastPickerState } from '@ohos.multimedia.avCastPickerParam';
import { CastSessionHelper } from '../utils/CastSessionHelper';
import { PageNav } from '../components/PageNav';
import { BottomSheet } from '../components/BottomSheet';
import { ArrayDataSource } from '../components/ListDataSource';
import { MpvPlayerHolder } from '../utils/MpvPlayerHolder';
import { MpvPlayerEventHub, MpvEventSink, MpvVideoParams } from '../utils/MpvEventHub';
import { Media, Player } from '@mpv-ohos/mpv-arkts';
import { PiPStopWatcher } from '../utils/PiPStopWatcher';

const PREF_KEY_LIVE_URL: string = 'live_url';
const PREF_KEY_LIVE_GROUP_INDEX: string = 'live_group_index';
const PREF_KEY_LIVE_CHANNEL_INDEX: string = 'live_channel_index';
// 记录上次保存频道位置对应的直播源；若换源则频道位置作废
const PREF_KEY_LIVE_LAST_URL_FOR_INDEX: string = 'live_last_url_for_index';
const AUTO_HIDE_MS: number = 5000;
const CHANNEL_NUM_INDICATOR_MS: number = 3000;
const CHANNEL_NUM_INPUT_TIMEOUT_MS: number = 1500;
const RELOAD_DELAY_MS: number = 200;
const LIVE_SCALE_MODES: string[] = ['默认', '拉伸', '平铺'];
const LIVE_TIMEOUT_OPTIONS: number[] = [5, 10, 20, 30, 60];
const PREF_KEY_LIVE_TIMEOUT_ENABLED: string = 'live_timeout_enabled';
const PREF_KEY_LIVE_TIMEOUT_SEC: string = 'live_timeout_sec';
const TAG: string = 'YSC';
const DOMAIN: number = 0x0001;

interface SettingItemInfo {
  name: string;
  action: () => void;
}

interface LiveSizeResult {
  w: number | string;
  h: number | string;
}

/**
 * 直播页 XComponent Surface 生命周期控制器。
 * 横竖屏切换、窗口尺寸变化时底层 Surface 可能重建或改变尺寸，
 * 仅靠 XComponent.onLoad() 拿一次 surfaceId 会显示到已失效的旧 Surface（有声无画）。
 */
class LiveSurfaceController extends XComponentController {
  private createdCb: ((surfaceId: string) => void) | null = null;
  private changedCb: ((surfaceId: string, w: number, h: number) => void) | null = null;
  private destroyedCb: ((surfaceId: string) => void) | null = null;

  setCallbacks(
    created: (surfaceId: string) => void,
    changed: (surfaceId: string, w: number, h: number) => void,
    destroyed: (surfaceId: string) => void
  ): void {
    this.createdCb = created;
    this.changedCb = changed;
    this.destroyedCb = destroyed;
  }

  onSurfaceCreated(surfaceId: string): void {
    if (this.createdCb) { this.createdCb(surfaceId); }
  }

  onSurfaceChanged(surfaceId: string, rect: SurfaceRect): void {
    if (this.changedCb) { this.changedCb(surfaceId, rect.surfaceWidth, rect.surfaceHeight); }
  }

  onSurfaceDestroyed(surfaceId: string): void {
    if (this.destroyedCb) { this.destroyedCb(surfaceId); }
  }
}

@Entry
@Component
struct LivePlayPage {
  @State @Watch('onGroupListChange') groupList: LiveChannelGroup[] = [];
  @State currentGroupIndex: number = 0;
  @State @Watch('onBrowsingGroupChange') browsingGroupIndex: number = 0;
  @State currentChannelIndex: number = 0;
  @State loading: boolean = false;
  @State hasError: boolean = false;
  @State errorMsg: string = '';
  @State playUrl: string = '';
  @State sourceIndex: number = 0;
  @State sourceNum: number = 0;
  @StorageProp('isDarkMode') isDark: boolean = true;
  @State showChannelList: boolean = false;
  /** 横屏频道面板三栏独立收缩（分组 / 频道 / 节目） */
  @State groupPanelCollapsed: boolean = false;
  @State channelPanelCollapsed: boolean = false;
  @State programPanelCollapsed: boolean = false;
  @State @Watch('onLinePickerChange') showLinePicker: boolean = false;
  @State showTimeoutPicker: boolean = false;
  @State liveUrl: string = '';
  @State channelNum: number = 0;
  @State channelName: string = '';
  @State showChannelNum: boolean = false;
  @State showControls: boolean = false;
  @State manualLandscape: boolean = false;
  @State isPlaying: boolean = true;
  @State channelNumInput: string = '';
  @State showChannelNumInput: boolean = false;
  @State showLiveSourceDialog: boolean = false;
  @State castPickerOpen: boolean = false;
  @State @Watch('onHistoryChange') liveHistoryList: string[] = [];
  @State errorSourceCount: number = 0;
  @State topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @State bottomSafe: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State leftSafe: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightSafe: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  @State scaleModeIndex: number = 0;
  @State netSpeed: string = '0KB/s';
  @State showNetSpeed: boolean = true;
  @State videoWidth: number = 0;
  @State videoHeight: number = 0;
  /** 视频显示宽高比（含 SAR/DAR），mpv 内核下用于替代编码宽高比计算画面层尺寸 */
  @State videoDisplayAspect: number = 0;
  @State timeoutEnabled: boolean = false;
  @State timeoutSec: number = 30;
  /** 竖屏底部面板当前页签：0 分组 / 1 频道 / 2 节目 / 3 线路 */
  @State portraitTab: number = 1;
  /** 竖屏播放区悬浮控件是否显示（无操作自动隐藏，单击画面切换） */
  @State portraitControlsVisible: boolean = true;
  @State showInfoSheet: boolean = false;
  @State showLiveSettings: boolean = false;
  /** 横屏方向锁定状态（false=开放旋转，true=锁定当前横屏） */
  @State orientationLocked: boolean = false;
  /** 实际窗口是否横屏（width > height）；布局分支以实际窗口方向为准，系统自动旋转也能正确切换 */
  @State @Watch('onWindowLandscapeChange') windowLandscape: boolean = false;
  /** 频道 EPG 缓存：key=频道名，value=当日节目表 */
  @State epgLists: Map<string, EpgInfo[]> = new Map<string, EpgInfo[]>();
  private epgToken: number = 0;
  private epgLoading: Set<string> = new Set<string>();
  private pipController: PiPWindow.PiPController | null = null;
  private pipInited: boolean = false;
  private pipActive: boolean = false;
  private pipStopWatcher: PiPStopWatcher = new PiPStopWatcher();
  private pipStopRequestedByApp: boolean = false;
  private disposed: boolean = false;
  private winSizeCb: ((size: window.Size) => void) | null = null;
  /** 是否由竖屏「全屏」按钮进入横屏，用于横屏返回时先退回竖屏 */
  private fullscreenFromPortrait: boolean = false;
  private hasStartedPlaying: boolean = false;
  // 超时中断标记：为 true 时忽略后续 prepared/playing 回调，避免旧流延迟起播覆盖超时提示
  private aborting: boolean = false;
  private appUid: number = -1;
  private lastRxBytes: number = -1;
  private netTimerId: number = -1;
  private loadTimeoutId: number = -1;
  @State screenBrightness: number = 0.5;
  @State sysVolume: number = 0;
  @State sysMaxVolume: number = 15;
  @State playerVolume: number = 1.0;
  private gestureStartPlayerVolume: number = 1.0;
  private pendingVolume: number = -1;
  private volumeSetInFlight: boolean = false;
  private volumeQueued: number = -1;
  @State showGestureHud: boolean = false;
  @State gestureHudIcon: string = '';
  @State gestureHudText: string = '';
  private gestureIsLeft: boolean = false;
  private gestureStartBrightness: number = 0.5;
  private gestureStartVolume: number = 0;
  private gestureHudTimer: number = -1;
  private surfaceTimerId: number = -1;
  /** 是否使用 mpv 内核（跟随系统默认播放器设置） */
  private useMpv: boolean = false;
  private mpvPlayer: Player = MpvPlayerHolder.ensure();
  private mpvSink: MpvEventSink | null = null;
  private mpvSurfaceAttached: boolean = false;
  @State private channelWindowStart: number = 0;
  @State private channelWindowEnd: number = 40;
  private groupDS: ArrayDataSource<LiveChannelGroup> =
    new ArrayDataSource<LiveChannelGroup>((): LiveChannelGroup => new LiveChannelGroup());
  private channelDS: ArrayDataSource<LiveChannelItem> =
    new ArrayDataSource<LiveChannelItem>((): LiveChannelItem => new LiveChannelItem());
  private lineDS: ArrayDataSource<string> = new ArrayDataSource<string>((): string => '');
  private historyDS: ArrayDataSource<string> = new ArrayDataSource<string>((): string => '');
  /** 节目单列表滚动器：切到节目单 / 换台 / 打开横屏菜单时自动定位到当前时间节目 */
  private portraitProgramScroller: Scroller = new Scroller();
  private landscapeProgramScroller: Scroller = new Scroller();
  private programScrollTimerId: number = -1;
  /** 聚合直播异步取链的换台序号，避免快速切台时旧请求覆盖新频道 */
  private hikerLiveSeq: number = 0;

  onGroupListChange(): void {
    this.groupDS.setData(this.groupList);
    this.channelDS.setData(this.getBrowsingGroup()?.liveChannelItems ?? []);
  }

  onBrowsingGroupChange(): void {
    this.channelDS.setData(this.getBrowsingGroup()?.liveChannelItems ?? []);
  }

  onWindowLandscapeChange(): void {
    this.containerW = 0;
    this.containerH = 0;
    this.syncSystemBarsWithOrientation();
    if (!this.windowLandscape) {
      // 回到竖屏：清理横屏悬浮控制层的自动隐藏定时器，补加载当前分组 EPG
      if (this.hideTimerId !== -1) { clearTimeout(this.hideTimerId); this.hideTimerId = -1; }
      this.showControls = false;
      this.showPortraitControls();
      this.loadGroupEpg(this.browsingGroupIndex);
      this.loadCurrentChannelEpg();
    } else {
      // 进入横屏：收起竖屏专属弹框，控制层先显示 5s 再自动隐藏，并预热频道/节目 EPG
      this.showInfoSheet = false;
      this.showLiveSettings = false;
      this.showChannelList = false;
      this.showControlsAutoHide();
      this.loadGroupEpg(this.browsingGroupIndex);
      this.loadCurrentChannelEpg();
    }
  }

  onHistoryChange(): void {
    this.historyDS.setData(this.liveHistoryList);
  }

  onLinePickerChange(): void {
    if (this.showLinePicker) { this.lineDS.setData(this.getLineUrls()); }
  }
  @State containerW: number = 0;
  @State containerH: number = 0;
  private avPlayer: media.AVPlayer | null = null;
  private castHelper: CastSessionHelper = new CastSessionHelper();
  private xComponentController: LiveSurfaceController = new LiveSurfaceController();
  private surfaceId: string = '';
  /** 已绑定到播放器的 surfaceId；用于避免旋转期间重复 reset/attach */
  private boundSurfaceId: string = '';
  /** 实际 XComponent Surface 尺寸（px），供 mpv ohos-surface-size 使用 */
  private liveSurfaceW: number = 0;
  private liveSurfaceH: number = 0;
  private surfaceResizeTimerId: number = -1;
  private rebindingSurface: boolean = false;
  private preparing: boolean = false;
  private hideTimerId: number = -1;
  private portraitHideTimerId: number = -1;
  private channelNumTimerId: number = -1;
  private channelNumInputTimer: number = -1;
  private reloadTimerId: number = -1;
  private pausedForBackground: boolean = false;
  private panAxis: string = '';
  private lastPanEndTime: number = 0;
  private pendingClickTimerId: number = -1;
  private lastDoubleTapTime: number = 0;
  private volumeCb: ((e: audio.VolumeEvent) => void) | null = null;
  /** avoidAreaChange 回调引用：匿名回调无法 off，会导致监听随进出页面累积并钉住整个页面实例 */
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;
  /** 注册监听时用的窗口实例，供 aboutToDisappear 里 off 用 */
  private avoidWin: window.Window | null = null;
  /** 亮度手势用的窗口缓存：每帧 getLastWindow + IPC 太贵，且退出时必须复位亮度 */
  private brightWin: window.Window | null = null;
  /** 是否动过亮度（动过才需要在退出时复位，否则会把用户原设置改成 -1 语义） */
  private brightTouched: boolean = false;



  aboutToAppear() {
    this.xComponentController.setCallbacks(
      (id: string): void => this.onLiveSurfaceCreated(id),
      (id: string, w: number, h: number): void => this.onLiveSurfaceChanged(id, w, h),
      (id: string): void => this.onLiveSurfaceDestroyed(id)
    );
    this.applyPlayOrientation();
    this.loadTimeoutPref();
    this.showNetSpeed = PreferencesUtil.getBoolSync('show_net_speed', true);
    this.loadLiveHistory();
    this.useMpv = PreferencesUtil.getSync('player_engine', 'mpv 内核') === 'mpv 内核';
    if (this.useMpv) {
      // mpv 内核：绑定事件 hub，不创建 AVPlayer
      this.initMpvEvents();
    } else {
      this.initAVPlayer();
    }
    this.castHelper.ensure(this.getUIContext().getHostContext() as common.UIAbilityContext).then((): void => { this.updateCastMetadata(); });
    this.initLive();
    this.prepareOrientationAndBars();
    this.keepScreenOn(true);
    this.initSystemVolume();
    this.startNetSpeedTimer();
    this.startLivePipStopWatcher();
    this.showPortraitControls();
  }

  async loadLiveHistory(): Promise<void> {
    const raw: string = await PreferencesUtil.get('live_history', '');
    if (!raw || raw.length === 0) { this.liveHistoryList = []; return; }
    try {
      const arr: string[] = JSON.parse(raw) as string[];
      this.liveHistoryList = Array.isArray(arr) ? arr.slice(0, 5) : [];
    } catch (e) {
      this.liveHistoryList = [];
    }
  }

  async switchLiveSource(url: string): Promise<void> {
    if (!url || url.length === 0) { return; }
    if (url === this.liveUrl) { this.showLiveSourceDialog = false; return; }
    this.showLiveSourceDialog = false;
    this.liveUrl = url;
    try {
      await PreferencesUtil.put(PREF_KEY_LIVE_URL, url);
      await PreferencesUtil.putInt(PREF_KEY_LIVE_GROUP_INDEX, 0);
      await PreferencesUtil.putInt(PREF_KEY_LIVE_CHANNEL_INDEX, 0);
      await PreferencesUtil.put(PREF_KEY_LIVE_LAST_URL_FOR_INDEX, url);
    } catch (e) {}
    getApiConfig().setLiveUrl(url);
    this.currentGroupIndex = 0;
    this.browsingGroupIndex = 0;
    this.currentChannelIndex = 0;
    this.sourceIndex = 0;
    this.sourceNum = 0;
    this.groupList = [];
    this.hikerLiveSeq++;
    this.hasError = false;
    this.errorMsg = '';
    this.loading = true;
    this.initLive();
    promptAction.showToast({ message: '正在加载新直播源...', duration: 1500 });
  }

  private async applyPlayOrientation(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const mode = OrientationManager.getSavedMode();
      await OrientationManager.applyWindowMode(ctx, mode);
      this.manualLandscape = (mode === 'landscape');
    } catch (e) {
      hilog.error(0x0001, 'YSC', 'applyPlayOrientation failed: %{public}s', JSON.stringify(e));
    }
  }

  /** 按横/竖屏切换系统栏与状态栏图标颜色：竖屏顶栏为浅/深色面板，横屏叠在视频上统一用白色图标 */
  private async syncSystemBarsWithOrientation(): Promise<void> {
    await this.restoreSystemBars();
    await this.applyLiveSystemBarStyle();
    await this.refreshSafeAreas();
  }

  private async applyLiveSystemBarStyle(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const win = await window.getLastWindow(ctx);
      const whiteStatus: boolean = this.windowLandscape || this.isDark;
      const props: window.SystemBarProperties = {
        statusBarColor: ColorHex.transparent,
        navigationBarColor: ColorHex.transparent,
        statusBarContentColor: whiteStatus ? ColorHex.white : ColorHex.black,
        navigationBarContentColor: this.isDark ? ColorHex.white : ColorHex.black
      };
      await win.setWindowSystemBarProperties(props);
    } catch (_e) {}
  }

  private async restoreThemeSystemBars(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const win = await window.getLastWindow(ctx);
      const props: window.SystemBarProperties = {
        statusBarColor: ColorHex.transparent,
        navigationBarColor: ColorHex.transparent,
        statusBarContentColor: this.isDark ? ColorHex.white : ColorHex.black,
        navigationBarContentColor: this.isDark ? ColorHex.white : ColorHex.black
      };
      await win.setWindowSystemBarProperties(props);
    } catch (_e) {}
  }

  private async refreshSafeAreas(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.topSafe = await getTopSafeAreaVp(ctx);
      this.bottomSafe = await getBottomSafeAreaVp(ctx);
      this.leftSafe = await getLeftSafeAreaVp(ctx);
      this.rightSafe = await getRightSafeAreaVp(ctx);
      const win = await window.getLastWindow(ctx);
      const rect: window.Rect = win.getWindowProperties().windowRect;
      if (rect.width > 0 && rect.height > 0) {
        this.windowLandscape = rect.width > rect.height;
      }
    } catch (_e) {}
  }

  private async prepareOrientationAndBars(): Promise<void> {
    await this.applyPlayOrientation();
    await this.syncSystemBarsWithOrientation();
    await this.initSafeArea();
    if (!this.windowLandscape) {
      this.loadGroupEpg(this.browsingGroupIndex);
      this.loadCurrentChannelEpg();
    }
  }

  private async restoreSystemBars(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const win = await window.getLastWindow(ctx);
      await win.setWindowSystemBarEnable(['status', 'navigation']);
    } catch (_e) {}
  }

  private async keepScreenOn(enable: boolean): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const win = await window.getLastWindow(ctx);
      await win.setWindowKeepScreenOn(enable);
    } catch (e) {
      hilog.warn(0x0001, 'YSC', 'setWindowKeepScreenOn(%{public}b) failed: %{public}s', enable, JSON.stringify(e) ?? '');
    }
  }

  private async initSafeArea() {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.topSafe = await getTopSafeAreaVp(ctx);
    this.bottomSafe = await getBottomSafeAreaVp(ctx);
    this.leftSafe = await getLeftSafeAreaVp(ctx);
    this.rightSafe = await getRightSafeAreaVp(ctx);
    // 动态监听状态栏安全区：就绪/横竖屏切换时更新，避免控制栏顶栏压住状态栏
    try {
      const win = await window.getLastWindow(ctx);
      this.avoidWin = win;
      this.avoidCb = (data): void => {
        if (data.type === window.AvoidAreaType.TYPE_SYSTEM || data.type === window.AvoidAreaType.TYPE_CUTOUT) {
          const th: number = getTopSafeAreaSync(win);
          if (th > 0) { this.topSafe = th; }
          this.leftSafe = px2vp(data.area.leftRect.width);
          this.rightSafe = px2vp(data.area.rightRect.width);
        } else if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          const bh: number = data.area.bottomRect.height;
          if (bh > 0) { this.bottomSafe = px2vp(bh); }
        }
      };
      win.on('avoidAreaChange', this.avoidCb);
      this.winSizeCb = (size: window.Size): void => {
        if (size.width > 0 && size.height > 0) {
          this.windowLandscape = size.width > size.height;
        }
      };
      win.on('windowSizeChange', this.winSizeCb);
      const rect: window.Rect = win.getWindowProperties().windowRect;
      if (rect.width > 0 && rect.height > 0) {
        this.windowLandscape = rect.width > rect.height;
      }
    } catch (_e) {}
  }

  aboutToDisappear() {
    this.disposed = true;
    this.epgToken++;
    this.stopLivePiP();
    this.pipStopWatcher.stop();
    const oldPip: PiPWindow.PiPController | null = this.pipController;
    this.pipController = null;
    this.pipInited = false;
    if (oldPip !== null) {
      try { oldPip.setAutoStartEnabled(false); } catch (_e) {}
      try { oldPip.off('stateChange'); oldPip.off('controlEvent'); } catch (_e) {}
    }
    // 亮度必须复位：手势把窗口亮度改成了具体值，不还原的话
    // 返回首页/设置页仍是那个暗度，用户观感就是"应用永久变暗"。
    if (this.brightTouched && this.brightWin) {
      try { this.brightWin.setWindowBrightness(-1).catch((e: Object): void => {}); } catch (_eBr) {}
      this.brightTouched = false;
    }

    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_eOff) {}
      this.avoidCb = null;
      if (this.winSizeCb) {
        try { this.avoidWin.off('windowSizeChange', this.winSizeCb); } catch (_eOff2) {}
        this.winSizeCb = null;
      }
      this.avoidWin = null;
    }

    this.pausedForBackground = false;
    try {
      if (this.volumeCb) {
        // 必须带上自己的回调：不带参数会把整个应用的 volumeChange 监听一起清掉，
        // 带错了则删不掉自己那个，回调继续对已销毁页面写 sysVolume。
        audio.getAudioManager().getVolumeManager().off('volumeChange', this.volumeCb);
        this.volumeCb = null;
      }
    } catch (_eVol) {}
    this.restoreAutoRotation();
    this.keepScreenOn(false);
    this.restoreSystemBars();
    this.restoreThemeSystemBars();
    this.clearAllTimers();
    if (this.pendingClickTimerId !== -1) { clearTimeout(this.pendingClickTimerId); this.pendingClickTimerId = -1; }
    if (this.useMpv && this.mpvSink) { MpvPlayerEventHub.clearSink(this.mpvSink); this.mpvSink = null; }
    this.releaseAVPlayer();
    if (!this.castHelper.isCasting) {
      this.castHelper.release();
    }
  }

  onPageHide() {
    // 返回桌面自动 PiP：onPageHide 可能早于 PiP STARTED 回调，此时不能释放播放器，
    // 否则小窗拉起后 mpv/AVPlayer 已停止，表现为"进入 PiP 不播放"。
    const pipAutoEnabled: boolean = PiPWindow.isPiPEnabled()
      && PreferencesUtil.getBoolSync('float_play_enabled', true)
      && this.playUrl.length > 0
      && (this.isPlaying || this.hasStartedPlaying);
    if (this.pipActive || pipAutoEnabled) {
      hilog.info(DOMAIN, TAG, 'onPageHide: keep player alive for PiP');
      return;
    }
    if (this.avPlayer || this.useMpv) {
      if (this.reloadTimerId !== -1) { clearTimeout(this.reloadTimerId); this.reloadTimerId = -1; }
      if (this.netTimerId !== -1) { clearInterval(this.netTimerId); this.netTimerId = -1; }
      this.hasStartedPlaying = false;
      this.loading = false;
      this.releaseAVPlayer();
      if (!this.castHelper.isCasting) {
        this.castHelper.release();
      }
      this.pausedForBackground = true;
      hilog.info(DOMAIN, TAG, 'onPageHide: player released for background');
    }
  }

  onPageShow() {
    // 画中画返回全屏 / 回前台时复刷系统栏样式与安全区，避免系统还原成默认白底
    this.syncSystemBarsWithOrientation().catch((): void => {});
    if (this.pausedForBackground && this.playUrl.length > 0) {
      this.pausedForBackground = false;
      this.loading = true;
      this.hasStartedPlaying = false;
      this.startNetSpeedTimer();
      if (this.useMpv) {
        this.initMpvEvents();
        this.startMpvPlayback();
      } else {
        this.initAVPlayer().then((): void => {
          this.startPlayback();
        });
      }
      hilog.info(DOMAIN, TAG, 'onPageShow: resuming after background');
      this.castHelper.ensure(this.getUIContext().getHostContext() as common.UIAbilityContext).then((): void => { this.updateCastMetadata(); });
    }
  }

  /** 注册 mpv 事件槽（ Playing / Buffering / Error / VideoParams 驱动直播页状态与菜单） */
  private initMpvEvents(): void {
    const sink: MpvEventSink = new MpvEventSink();
    sink.onPlaying = (value: boolean): void => {
      if (this.aborting) { return; }
      if (value) {
        this.isPlaying = true;
        this.hasStartedPlaying = true;
        this.loading = false;
        this.clearLoadTimeout();
        hilog.info(DOMAIN, TAG, 'mpv playing');
      } else {
        this.isPlaying = false;
      }
    };
    sink.onBuffering = (value: boolean): void => {
      if (this.aborting) { return; }
      if (this.hasStartedPlaying) { this.loading = value; }
    };
    sink.onError = (value: string): void => {
      hilog.error(DOMAIN, TAG, 'mpv error: %{public}s', value);
      this.loading = false;
      this.onPlayError();
    };
    sink.onVideoParams = (vp: MpvVideoParams): void => {
      if (vp.w > 0 && vp.h > 0) {
        this.videoWidth = vp.w;
        this.videoHeight = vp.h;
        let asp: number = vp.aspect !== undefined ? vp.aspect : 0;
        if (asp <= 0) {
          try {
            const pa: number = this.mpvPlayer.native.getProperty('video-params/aspect');
            if (pa > 0) { asp = pa; }
          } catch (_e) {}
        }
        if (asp <= 0 && vp.dw > 0 && vp.dh > 0) { asp = vp.dw / vp.dh; }
        this.videoDisplayAspect = asp > 0 ? asp : vp.w / vp.h;
        hilog.info(DOMAIN, TAG, 'live videoParams w=%{public}d h=%{public}d dw=%{public}d dh=%{public}d aspect=%{public}s display=%{public}s',
          vp.w, vp.h, vp.dw, vp.dh, `${asp}`, `${this.videoDisplayAspect}`);
      }
    };
    this.mpvSink = sink;
    MpvPlayerEventHub.bind(this.mpvPlayer);
    MpvPlayerEventHub.setSink(sink);
  }

  /** mpv 内核起播：直链播放当前频道（禁用 ytdl，无需 .m3u8 后缀） */
  private startMpvPlayback(): void {
    if (this.playUrl.length === 0) { return; }
    this.preparing = false;
    this.hasStartedPlaying = false;
    this.loading = true;
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    const headers: Map<string, string> = ch ? ch.channelHeader : new Map<string, string>();
    try {
      try { this.mpvPlayer.stop(); } catch (_e) {}
      MpvPlayerHolder.setHttpHeaders(headers);
      this.mpvPlayer.open(new Media(this.playUrl));
      this.startLoadTimeout();
      hilog.info(DOMAIN, TAG, 'mpv open: %{public}s', this.playUrl);
      // 与点播一致：播放开始即注册退桌面自动 PiP 控制器（仅 setAutoStartEnabled，不手动拉起）
      this.ensureLivePiP();
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'mpv open failed: %{public}s', JSON.stringify(e));
      this.loading = false;
      this.onPlayError();
    }
  }

  async initAVPlayer(): Promise<void> {
    try {
      this.avPlayer = await media.createAVPlayer();
      this.setupAVPlayerEvents();
      hilog.info(DOMAIN, TAG, 'AVPlayer created');
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'createAVPlayer failed: %{public}s', JSON.stringify(e));
    }
  }

  private async updateCastMetadata(): Promise<void> {
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    const title: string = ch ? ch.channelName : this.channelName;
    const logo: string = ch ? ch.channelLogo : '';
    await this.castHelper.updateMetadata(title, logo, '', this.playUrl);
  }

  releaseAVPlayer(): void {
    if (this.useMpv) {
      this.mpvSurfaceAttached = false;
      try { this.mpvPlayer.stop(); } catch (_e) {}
      if (this.mpvSink) { MpvPlayerEventHub.clearSink(this.mpvSink); }
      return;
    }
    if (this.avPlayer) {
      try { this.avPlayer.release(); } catch (_e) {}
      this.avPlayer = null;
    }
  }

  setupAVPlayerEvents(): void {
    if (!this.avPlayer) return;
    const player = this.avPlayer;
    player.on('stateChange', (state: string, reason: media.StateChangeReason) => {
      hilog.info(DOMAIN, TAG, 'AVPlayer state: %{public}s', state);
      switch (state) {
        case 'initialized':
          // 设置音频渲染信息，确保 AVPlayer.setVolume 的软件增益在平板/HarmonyOS 6 上能够作用到 AudioRenderer 输出
          try {
            player.audioRendererInfo = { usage: audio.StreamUsage.STREAM_USAGE_MOVIE, rendererFlags: 0 };
          } catch (_eAri) {}
          if (this.surfaceId.length === 0) {
            let waited: number = 0;
            if (this.surfaceTimerId !== -1) clearInterval(this.surfaceTimerId);
            this.surfaceTimerId = setInterval(() => {
              waited += 100;
              if (this.surfaceId.length > 0) { clearInterval(this.surfaceTimerId); this.surfaceTimerId = -1; this.tryPrepare(); }
              else if (waited >= 3000) { clearInterval(this.surfaceTimerId); this.surfaceTimerId = -1; this.tryPrepare(); }
            }, 100);
          } else {
            player.surfaceId = this.surfaceId;
            this.tryPrepare();
          }
          break;
        case 'prepared':
          if (this.aborting) { break; }
          // 按画面比例模式设置系统缩放（默认等比居中 / 拉伸铺满 / 平铺裁剪），必须在 prepared 及之后设置
          this.applyAvScaleType();
          // AVPlayer 始终满增益，实际音量由系统媒体音量控制
          try { player.setVolume(1.0); this.playerVolume = 1.0; } catch (_e) {}
          player.play().catch((err: Error) => { hilog.error(DOMAIN, TAG, 'play failed: %{public}s', err.message); });
          break;
        case 'playing':
          if (this.aborting) {
            try { player.pause(); } catch (_e) {}
            break;
          }
          this.isPlaying = true;
          this.loading = false;
          this.hasError = false;
          this.hasStartedPlaying = true;
          this.errorSourceCount = 0;
          this.clearLoadTimeout();
          break;
        case 'paused':
          this.isPlaying = false;
          break;
        case 'completed':
          // 直播流一般不会 completed，出现则尝试重载
          this.playCurrentChannel();
          break;
        case 'error':
          this.onPlayError();
          break;
        default:
          break;
      }
    });
    player.on('error', (err: Error) => {
      const msg: string = err.message || '';
      hilog.error(DOMAIN, TAG, 'AVPlayer error: %{public}s', msg);
      // 忽略 setVideoScale/getCurrentTime 等 API 时序性抛出的非致命错误，防止误触发换线路循环
      const nonFatal: boolean = msg.indexOf('Operate Not Permit') >= 0
        || msg.indexOf('unsupport video scale operation') >= 0
        || msg.indexOf('current state is not') >= 0;
      if (nonFatal) { return; }
      this.onPlayError();
    });
    player.on('videoSizeChange', (width: number, height: number) => {
      this.videoWidth = width;
      this.videoHeight = height;
    });
    player.on('bufferingUpdate', (infoType: media.BufferingInfoType, value: number) => {
      if (infoType === media.BufferingInfoType.BUFFERING_START) {
        if (!this.hasStartedPlaying) { this.loading = true; }
      } else if (infoType === media.BufferingInfoType.BUFFERING_END) {
        this.loading = false;
      }
    });
    // 音量设置回调：AVPlayer.setVolume 是异步的，需等本次完成后再发下一次，否则中间会被丢弃
    try {
      player.on('volumeChange', (_vol: number) => {
        this.volumeSetInFlight = false;
        if (this.volumeQueued >= 0) {
          const nv: number = this.volumeQueued;
          this.volumeQueued = -1;
          try { this.volumeSetInFlight = true; player.setVolume(nv); } catch (_ev) { this.volumeSetInFlight = false; }
        }
      });
    } catch (_eOn) {}
  }

  /** XComponent Surface 创建/重建（含横竖屏旋转后重建）：重新绑定播放器，否则画面丢失 */
  private onLiveSurfaceCreated(id: string): void {
    hilog.info(DOMAIN, TAG, 'live surface created: %{public}s useMpv=%{public}s', id, `${this.useMpv}`);
    this.surfaceId = id;
    this.bindSurfaceToPlayer(id);
  }

  /** XComponent Surface 尺寸变化：同步 mpv 实际 surface 尺寸，保证横屏居中不偏移 */
  private onLiveSurfaceChanged(id: string, w: number, h: number): void {
    hilog.info(DOMAIN, TAG, 'live surface changed: %{public}s %{public}dx%{public}d mode=%{public}s cw=%{public}d ch=%{public}d dispAsp=%{public}s',
      id, w, h, LIVE_SCALE_MODES[this.scaleModeIndex], this.containerW, this.containerH, `${this.displayAspect()}`);
    if (id.length > 0 && id !== this.surfaceId) {
      this.surfaceId = id;
      this.bindSurfaceToPlayer(id);
    }
    if (w <= 0 || h <= 0) { return; }
    this.liveSurfaceW = w;
    this.liveSurfaceH = h;
    this.pushMpvSurfaceSize(w, h);
    this.applyAvScaleType();
  }

  private onLiveSurfaceDestroyed(id: string): void {
    hilog.info(DOMAIN, TAG, 'live surface destroyed: %{public}s', id);
    if (this.surfaceId === id) { this.surfaceId = ''; }
    // 仅当销毁的是当前已绑定的 surface 时才清除 attached；
    // 横竖屏/布局重建时旧 surface 的销毁回调晚于新 surface 创建，不能误清新绑定状态，
    // 否则 mpv ohos-surface-size 之后永不再同步，画面按旧视口渲染导致偏心/比例错误。
    if (this.boundSurfaceId === id) {
      this.boundSurfaceId = '';
      if (this.useMpv) { this.mpvSurfaceAttached = false; }
    }
  }

  /** 把当前 surfaceId（重新）交给播放器；AVPlayer 已播放时必须先回 initialized 再设置，否则新 surface 不生效 */
  private bindSurfaceToPlayer(id: string): void {
    if (id.length === 0 || id === this.boundSurfaceId) { return; }
    this.boundSurfaceId = id;
    if (this.useMpv) {
      try {
        this.mpvPlayer.native.attachSurface(id);
        this.mpvSurfaceAttached = true;
        this.applyMpvScaleProps();
        if (this.liveSurfaceW > 0 && this.liveSurfaceH > 0) {
          this.mpvPlayer.native.setProperty('ohos-surface-size', `${this.liveSurfaceW}x${this.liveSurfaceH}`);
        }
        hilog.info(DOMAIN, TAG, 'mpv attached live surface: %{public}s', id);
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'mpv attachSurface failed: %{public}s', JSON.stringify(e));
      }
      return;
    }
    const player = this.avPlayer;
    if (!player) { return; }
    const state: string = player.state;
    hilog.info(DOMAIN, TAG, 'AVPlayer bind surface %{public}s state=%{public}s', id, state);
    if (state === 'initialized') {
      player.surfaceId = id;
      this.tryPrepare();
      return;
    }
    if (state === 'prepared' || state === 'playing' || state === 'paused' ||
        state === 'completed' || state === 'stopped') {
      // 官方 AVPlayer API：surfaceId 初始化后可在 prepared/playing/paused/completed/stopped
      // 状态直接重设，视频会在新窗口继续渲染。直播流绝不因横竖屏切换而 stop/reset/重设 url，
      // 否则等于掐断重连，表现为旋转后黑屏、缓冲甚至播放失败。
      try {
        player.surfaceId = id;
        this.applyAvScaleType();
        hilog.info(DOMAIN, TAG, 'AVPlayer surface switched in-place state=%{public}s id=%{public}s', state, id);
        return;
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'AVPlayer in-place surface switch failed: %{public}s', JSON.stringify(e));
      }
      // 仅当直接切换被系统拒绝时才退回 stop/reset/url 重连兜底
      if (this.rebindingSurface || this.playUrl.length === 0) {
        this.rebindingSurface = false;
        return;
      }
      this.rebindingSurface = true;
      const url: string = this.playUrlWithHlsHint(this.playUrl);
      try { player.stop(); } catch (_eStop) {}
      try { player.reset(); } catch (_eReset) {}
      try {
        player.url = url;
        this.rebindingSurface = false;
      } catch (e) {
        this.rebindingSurface = false;
        hilog.error(DOMAIN, TAG, 'AVPlayer rebind url failed: %{public}s', JSON.stringify(e));
      }
    }
  }

  /** 防抖下发 mpv 实际 surface 尺寸；旋转期间会连续触发多次尺寸回调 */
  private pushMpvSurfaceSize(w: number, h: number): void {
    if (!this.useMpv || !this.mpvSurfaceAttached || w <= 0 || h <= 0) { return; }
    if (this.surfaceResizeTimerId !== -1) { clearTimeout(this.surfaceResizeTimerId); }
    this.surfaceResizeTimerId = setTimeout((): void => {
      this.surfaceResizeTimerId = -1;
      try {
        this.mpvPlayer.native.setProperty('ohos-surface-size', `${w}x${h}`);
        hilog.info(DOMAIN, TAG, 'mpv ohos-surface-size %{public}dx%{public}d', w, h);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'mpv ohos-surface-size failed: %{public}s', JSON.stringify(e));
      }
    }, 100);
  }

  tryPrepare(): void {
    const player = this.avPlayer;
    if (!player) return;
    if (this.preparing) return;
    if (player.state !== 'initialized') return;
    this.preparing = true;
    player.prepare().then(() => {
      this.preparing = false;
      hilog.info(DOMAIN, TAG, 'AVPlayer prepared');
    }).catch((err: Error) => {
      this.preparing = false;
      hilog.error(DOMAIN, TAG, 'prepare failed: %{public}s', err.message);
      this.onPlayError();
    });
  }

  /** 无扩展名的直播地址补 ?m3u8 提示，让 AVPlayer 识别为 HLS；已有明确后缀的原样返回 */
  private playUrlWithHlsHint(url: string): string {
    if (url.length === 0) return url;
    // 去掉查询/片段后看路径末尾是否有已知流扩展名
    const clean: string = url.split('?')[0].split('#')[0];
    const lower: string = clean.toLowerCase();
    if (lower.endsWith('.m3u8') || lower.endsWith('.mpd') || lower.endsWith('.ism')
        || lower.endsWith('.ts') || lower.endsWith('.mp4') || lower.endsWith('.flv')) {
      return url;
    }
    const sep: string = url.includes('?') ? '&' : '?';
    return url + sep + '.m3u8';
  }

  async startPlayback(): Promise<void> {
    this.resetVideoMetrics();
    if (this.useMpv) {
      this.startMpvPlayback();
      return;
    }
    const player = this.avPlayer;
    if (!player || this.playUrl.length === 0) return;
    this.preparing = false;
    try {
      if (player.state !== 'idle') {
        await player.reset();
      }
      // 直播频道可能带鉴权 header；HLS 直连以规避 HiStreamer 分片下载 bug
      const ch: LiveChannelItem | null = this.getCurrentChannel();
      const headers: Map<string, string> = ch ? ch.channelHeader : new Map<string, string>();
      // 部分直播源用无扩展名地址（如 /c/g-0f4e5e/c-229a9f）返回 m3u8，
      // AVPlayer 靠 URL 后缀识别流格式，不带 .m3u8 会被当成普通文件而播不了。
      // 这类地址补 ?m3u8 查询参数（不改路径，服务端实测同样返回 m3u8），让 AVPlayer 正确识别为 HLS。
      const playUrl: string = this.playUrlWithHlsHint(this.playUrl);
      const lowerUrl: string = playUrl.toLowerCase();
      const isHls: boolean = lowerUrl.includes('m3u8');
      if (headers.size > 0 && !isHls) {
        const headerRecord: Record<string, string> = {};
        headers.forEach((v: string, k: string) => { headerRecord[k] = v; });
        const mediaSource: media.MediaSource = media.createMediaSourceWithUrl(playUrl, headerRecord);
        await player.setMediaSource(mediaSource);
      } else {
        player.url = playUrl;
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'startPlayback failed: %{public}s', JSON.stringify(e));
      try {
        if (this.avPlayer && this.avPlayer.state !== 'idle') { await this.avPlayer.reset(); }
        if (this.avPlayer) { this.avPlayer.url = this.playUrlWithHlsHint(this.playUrl); }
      } catch (_e2) {
        this.onPlayError();
      }
    }
    this.ensureLivePiP();
  }

  clearAllTimers() {
    if (this.hideTimerId !== -1) {
      clearTimeout(this.hideTimerId);
      this.hideTimerId = -1;
    }
    if (this.portraitHideTimerId !== -1) {
      clearTimeout(this.portraitHideTimerId);
      this.portraitHideTimerId = -1;
    }
    if (this.channelNumTimerId !== -1) {
      clearTimeout(this.channelNumTimerId);
      this.channelNumTimerId = -1;
    }
    if (this.channelNumInputTimer !== -1) {
      clearTimeout(this.channelNumInputTimer);
      this.channelNumInputTimer = -1;
    }
    if (this.reloadTimerId !== -1) {
      clearTimeout(this.reloadTimerId);
      this.reloadTimerId = -1;
    }
    if (this.netTimerId !== -1) {
      clearInterval(this.netTimerId);
      this.netTimerId = -1;
    }
    if (this.pendingClickTimerId !== -1) {
      clearTimeout(this.pendingClickTimerId);
      this.pendingClickTimerId = -1;
    }
    if (this.surfaceTimerId !== -1) { clearInterval(this.surfaceTimerId); this.surfaceTimerId = -1; }
    if (this.surfaceResizeTimerId !== -1) { clearTimeout(this.surfaceResizeTimerId); this.surfaceResizeTimerId = -1; }
    if (this.gestureHudTimer !== -1) { clearTimeout(this.gestureHudTimer); this.gestureHudTimer = -1; }
    if (this.programScrollTimerId !== -1) { clearTimeout(this.programScrollTimerId); this.programScrollTimerId = -1; }
    this.clearLoadTimeout();
  }

  // ==================== 网速统计 ====================
  private resolveAppUid(): void {
    if (this.appUid >= 0) return;
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      this.appUid = info.appInfo.uid;
    } catch (e) {
    }
  }

  private async readRxBytes(): Promise<number> {
    if (this.appUid >= 0) {
      try {
        return await statistics.getUidRxBytes(this.appUid);
      } catch (e) {
      }
    }
    return await statistics.getAllRxBytes();
  }

  startNetSpeedTimer(): void {
    if (this.netTimerId !== -1) {
      clearInterval(this.netTimerId);
    }
    this.lastRxBytes = -1;
    this.resolveAppUid();
    this.netTimerId = setInterval((): void => {
      this.readRxBytes().then((total: number): void => {
        if (this.lastRxBytes >= 0 && total >= this.lastRxBytes) {
          this.netSpeed = this.formatSpeed(total - this.lastRxBytes);
        }
        this.lastRxBytes = total;
      }).catch((): void => {});
    }, 1000);
  }

  formatSpeed(bytesPerSec: number): string {
    if (bytesPerSec >= 1024 * 1024) {
      return (bytesPerSec / (1024 * 1024)).toFixed(1) + 'MB/s';
    } else if (bytesPerSec >= 1024) {
      return (bytesPerSec / 1024).toFixed(0) + 'KB/s';
    }
    return Math.round(bytesPerSec) + 'B/s';
  }

  // ==================== 画面比例 ====================
  /** 当前视频的显示宽高比（优先 DAR / SAR 修正后的 aspect，回退编码宽高比） */
  private displayAspect(): number {
    if (this.videoDisplayAspect > 0) { return this.videoDisplayAspect; }
    if (this.videoWidth > 0 && this.videoHeight > 0) { return this.videoWidth / this.videoHeight; }
    return 0;
  }

  /** 换台/换线路时重置上一路流的尺寸，避免沿用旧比例造成画面错位 */
  private resetVideoMetrics(): void {
    this.videoWidth = 0;
    this.videoHeight = 0;
    this.videoDisplayAspect = 0;
  }

  /**
   * 系统内核画面缩放：XComponent 固定铺满容器，由 AVPlayer 按真实显示宽高比居中缩放，
   * 不依赖 videoSizeChange 的编码宽高，避免 SAR/旋转/换台残留导致的比例错误与偏心。
   */
  private applyAvScaleType(): void {
    if (this.useMpv || !this.avPlayer) { return; }
    const state: string = this.avPlayer.state;
    if (state !== 'prepared' && state !== 'playing' && state !== 'paused' && state !== 'completed') { return; }
    const mode: string = LIVE_SCALE_MODES[this.scaleModeIndex];
    let type: media.VideoScaleType = media.VideoScaleType.VIDEO_SCALE_TYPE_SCALED_ASPECT;
    if (mode === '拉伸') {
      type = media.VideoScaleType.VIDEO_SCALE_TYPE_FIT;
    } else if (mode === '平铺') {
      type = media.VideoScaleType.VIDEO_SCALE_TYPE_FIT_CROP;
    }
    try { this.avPlayer.videoScaleType = type; } catch (_e) {}
  }

  /** mpv 内核缩放属性：与 XComponent 宽高配合，拉伸态需关闭 keepaspect-window 才会真正铺满 */
  private applyMpvScaleProps(): void {
    if (!this.useMpv) { return; }
    try {
      this.mpvPlayer.native.setProperty('keepaspect-window', this.scaleModeIndex !== 1);
      this.mpvPlayer.native.setProperty('video-zoom', 0);
    } catch (_e) {}
  }

  private getVideoLayerSize(): LiveSizeResult {
    const cw: number = this.containerW;
    const ch: number = this.containerH;
    if (cw <= 0 || ch <= 0) {
      return { w: '100%', h: '100%' };
    }
    const mode: string = LIVE_SCALE_MODES[this.scaleModeIndex];
    // 系统内核：画面层始终铺满容器，居中与比例由 applyAvScaleType() 交给系统处理
    if (!this.useMpv) {
      return { w: cw, h: ch };
    }
    if (mode === '拉伸') {
      return { w: cw, h: ch };
    }
    const ratio: number = this.displayAspect();
    if (ratio <= 0) {
      return { w: cw, h: ch };
    }
    const containerRatio: number = cw / ch;
    let w: number;
    let h: number;
    if (mode === '平铺') {
      if (ratio > containerRatio) { h = ch; w = ch * ratio; }
      else { w = cw; h = cw / ratio; }
    } else {
      if (ratio > containerRatio) { w = cw; h = cw / ratio; }
      else { h = ch; w = ch * ratio; }
    }
    return { w: w, h: h };
  }

  getScaleModeText(): string {
    return LIVE_SCALE_MODES[this.scaleModeIndex];
  }

  onScaleModeClick(): void {
    this.cycleScaleMode();
  }

  // ==================== 超时换线路 ====================
  private loadTimeoutPref(): void {
    this.timeoutEnabled = PreferencesUtil.getBoolSync(PREF_KEY_LIVE_TIMEOUT_ENABLED, false);
    this.timeoutSec = PreferencesUtil.getIntSync(PREF_KEY_LIVE_TIMEOUT_SEC, 30);
  }

  private clearLoadTimeout(): void {
    if (this.loadTimeoutId !== -1) {
      clearTimeout(this.loadTimeoutId);
      this.loadTimeoutId = -1;
    }
  }

  private startLoadTimeout(): void {
    this.clearLoadTimeout();
    // 未启用"超时切换线路"时，不设置任何超时保护——用户明确关闭。
    if (!this.timeoutEnabled) return;
    // 仅当前频道存在多条线路时才开启超时切线路；仅一条线路时也不做超时。
    const ch0: LiveChannelItem | null = this.getCurrentChannel();
    const hasMultiSource: boolean = ch0 !== null && ch0.sourceNum > 1;
    if (!hasMultiSource) return;
    const secAtStart: number = this.timeoutSec;
    this.loadTimeoutId = setTimeout((): void => {
      this.loadTimeoutId = -1;
      if (this.hasStartedPlaying) { return; }
      hilog.warn(DOMAIN, TAG, 'load timeout %{public}ds, aborting current stream: %{public}s', secAtStart, this.channelName);
      // 同步中止旧流，避免延迟到达的 prepared/playing 回调把画面又拉起来
      this.aborting = true;
      this.loading = false;
      try { if (this.avPlayer) { this.avPlayer.stop(); } } catch (_e) {}
      try { if (this.avPlayer && this.avPlayer.state !== 'idle') { this.avPlayer.reset(); } } catch (_e) {}
      const ch: LiveChannelItem | null = this.getCurrentChannel();
      if (ch !== null && ch.sourceNum > 1) {
        promptAction.showToast({ message: '超时' + secAtStart + 's，自动切换线路', duration: 1500 });
        this.switchSource();
      } else {
        promptAction.showToast({ message: '超时' + secAtStart + 's，重新加载', duration: 1500 });
        this.playCurrentChannel();
      }
    }, secAtStart * 1000);
  }

  setTimeoutEnabled(enabled: boolean): void {
    this.timeoutEnabled = enabled;
    PreferencesUtil.putBool(PREF_KEY_LIVE_TIMEOUT_ENABLED, enabled);
    // 关闭后立即清掉现有 watchdog；开启后按最新设定重启（仅在多线路频道会真正生效）。
    this.clearLoadTimeout();
    if (enabled && !this.hasStartedPlaying && this.playUrl.length > 0) {
      this.startLoadTimeout();
    }
  }

  setTimeoutSec(sec: number): void {
    this.timeoutSec = sec;
    PreferencesUtil.putInt(PREF_KEY_LIVE_TIMEOUT_SEC, sec);
    if (!this.hasStartedPlaying && this.playUrl.length > 0) {
      this.startLoadTimeout();
    }
  }

  async initLive() {
    const config = getApiConfig();
    this.liveUrl = await PreferencesUtil.get(PREF_KEY_LIVE_URL, '');
    if (this.liveUrl.length === 0) {
      this.liveUrl = config.getLiveUrl();
    }
    if (this.liveUrl.length === 0) {
      // 未配置普通直播源时仍展示聚合直播，避免直播页完全空白
      this.loading = true;
      this.hasError = false;
      this.errorMsg = '';
      this.appendHikerLiveGroups().then((): void => {
        this.loading = false;
        if (this.groupList.length > 0) {
          this.currentGroupIndex = 0;
          this.browsingGroupIndex = 0;
          this.currentChannelIndex = 0;
          this.playCurrentChannel();
          this.loadGroupEpg(this.browsingGroupIndex);
        } else {
          this.hasError = true;
          this.errorMsg = '请先在设置中配置直播地址';
        }
      });
      return;
    }
    await this.loadLiveContent();
  }

  async loadLiveContent() {
    this.loading = true;
    this.hasError = false;
    try {
      let raw: string = '';
      if (this.liveUrl.startsWith('localpkg://')) {
        raw = getLocalPackageManager().readConfigText(this.liveUrl);
      } else if (this.liveUrl.startsWith('/')) {
        raw = getLocalPackageManager().readConfigTextByPath(this.liveUrl);
      } else {
        raw = await httpGet(this.liveUrl);
      }
      const groups: LiveChannelGroup[] = await parseLiveContentAsync(raw);
      if (groups.length === 0) {
        this.hasError = true;
        this.errorMsg = '解析直播源失败，未找到频道';
      } else {
        this.groupList = groups;
        const lastUrl: string = PreferencesUtil.getSync(PREF_KEY_LIVE_LAST_URL_FOR_INDEX, '');
        const sameUrl: boolean = lastUrl === this.liveUrl;
        const savedGroup: number = sameUrl ? PreferencesUtil.getIntSync(PREF_KEY_LIVE_GROUP_INDEX, 0) : 0;
        const savedChannel: number = sameUrl ? PreferencesUtil.getIntSync(PREF_KEY_LIVE_CHANNEL_INDEX, 0) : 0;
        if (!sameUrl) {
          await PreferencesUtil.put(PREF_KEY_LIVE_LAST_URL_FOR_INDEX, this.liveUrl);
          await PreferencesUtil.putInt(PREF_KEY_LIVE_GROUP_INDEX, 0);
          await PreferencesUtil.putInt(PREF_KEY_LIVE_CHANNEL_INDEX, 0);
        }
        if (savedGroup >= 0 && savedGroup < groups.length) {
          this.currentGroupIndex = savedGroup;
        } else {
          this.currentGroupIndex = 0;
        }
        const g: LiveChannelGroup = groups[this.currentGroupIndex];
        if (g && savedChannel >= 0 && savedChannel < g.liveChannelItems.length) {
          this.currentChannelIndex = savedChannel;
        } else {
          this.currentChannelIndex = 0;
        }
        this.browsingGroupIndex = this.currentGroupIndex;
        this.playCurrentChannel();
        this.loadGroupEpg(this.browsingGroupIndex);
        // 异步追加聚合直播分组，不阻塞普通直播源首播
        this.appendHikerLiveGroups();
      }
    } catch (e) {
      this.hasError = true;
      this.errorMsg = formatError(e);
    } finally {
      this.loading = false;
    }
  }

  /** 把海阔 live 规则解析出的频道追加到直播列表末尾（不改动已有索引） */
  async appendHikerLiveGroups(): Promise<void> {
    try {
      const baseGroup: number = this.groupList.length;
      let baseChannel: number = 0;
      for (const g of this.groupList) baseChannel += g.liveChannelItems.length;
      const extra: LiveChannelGroup[] = await loadHikerLiveGroups(baseGroup, baseChannel, baseChannel);
      if (extra.length === 0) return;
      this.groupList = this.groupList.concat(extra);
      hilog.info(DOMAIN, TAG, 'hiker live groups appended: %{public}d', extra.length);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'appendHikerLiveGroups failed: %{public}s', JSON.stringify(e));
    }
  }

  getCurrentGroup(): LiveChannelGroup | null {
    if (this.currentGroupIndex >= 0 && this.currentGroupIndex < this.groupList.length) {
      return this.groupList[this.currentGroupIndex];
    }
    return null;
  }

  private isNarrowScreen(): boolean {
    return this.containerW > 0 && this.containerW < 600;
  }

  // 右侧列表显示的是"正在浏览"的分类，可能不同于正在播放的分类
  private resetChannelWindow(): void {
    const g: LiveChannelGroup | null = this.getBrowsingGroup();
    const total: number = g === null ? 0 : g.liveChannelItems.length;
    this.channelWindowStart = 0;
    this.channelWindowEnd = Math.min(40, total);
  }

  getBrowsingGroup(): LiveChannelGroup | null {
    if (this.browsingGroupIndex >= 0 && this.browsingGroupIndex < this.groupList.length) {
      return this.groupList[this.browsingGroupIndex];
    }
    return null;
  }

  getCurrentChannel(): LiveChannelItem | null {
    const g: LiveChannelGroup | null = this.getCurrentGroup();
    if (g && this.currentChannelIndex >= 0 && this.currentChannelIndex < g.liveChannelItems.length) {
      return g.liveChannelItems[this.currentChannelIndex];
    }
    return null;
  }

  playCurrentChannel() {
    // 关闭其它悬浮弹框（保留频道列表以便继续换台）
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups('channel'); });
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    if (!ch) return;
    this.channelNum = ch.channelNum;
    this.channelName = ch.channelName;
    if (!this.windowLandscape) { this.browsingGroupIndex = this.currentGroupIndex; }
    this.updateCastMetadata();
    this.sourceIndex = ch.sourceIndex;
    this.sourceNum = ch.sourceNum;
    this.errorSourceCount = 0;
    this.hasError = false;
    this.hasStartedPlaying = false;
    this.aborting = false;

    // 切台：聚合直播伪地址需先换取真实直链，普通直播源维持原有同步起播
    const rawUrl: string = ch.getUrl();
    if (isHikerLiveUrl(rawUrl)) {
      const seq: number = ++this.hikerLiveSeq;
      this.loading = true;
      resolveHikerLiveUrl(rawUrl).then((res): void => {
        if (seq !== this.hikerLiveSeq) return;
        ch.channelHeader = res.header;
        this.applyResolvedPlayUrl(res.url);
      }).catch((e: Object): void => {
        if (seq !== this.hikerLiveSeq) return;
        this.loading = false;
        this.hasError = true;
        this.errorMsg = '聚合直播解析失败：' + formatError(e);
      });
      return;
    }
    this.hikerLiveSeq++;
    this.applyResolvedPlayUrl(rawUrl);
  }

  private applyResolvedPlayUrl(newUrl: string): void {
    this.playUrl = newUrl;
    this.loading = true;
    this.loadCurrentChannelEpg();
    this.scheduleProgramScrollToNow();

    if (this.reloadTimerId !== -1) {
      clearTimeout(this.reloadTimerId);
    }
    this.reloadTimerId = setTimeout((): void => {
      this.startPlayback();
      this.reloadTimerId = -1;
      this.startLoadTimeout();
    }, RELOAD_DELAY_MS);

    PreferencesUtil.putInt(PREF_KEY_LIVE_GROUP_INDEX, this.currentGroupIndex);
    PreferencesUtil.putInt(PREF_KEY_LIVE_CHANNEL_INDEX, this.currentChannelIndex);
    this.showChannelNumIndicator();
    this.showControlsAutoHide();
    hilog.info(DOMAIN, TAG, 'playChannel: %{public}s url=%{public}s', this.channelName, this.playUrl);
  }

  switchSource() {
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    if (!ch) return;
    if (ch.sourceNum <= 1) {
      promptAction.showToast({ message: '该频道仅一条线路', duration: 1500 });
      return;
    }
    ch.nextSource();
    this.sourceIndex = ch.sourceIndex;
    this.errorSourceCount = 0;
    this.hasError = false;
    this.hasStartedPlaying = false;
    this.aborting = false;

    this.playUrl = ch.getUrl();
    this.loading = true;

    if (this.reloadTimerId !== -1) {
      clearTimeout(this.reloadTimerId);
    }
    this.reloadTimerId = setTimeout((): void => {
      this.startPlayback();
      this.reloadTimerId = -1;
      this.startLoadTimeout();
    }, RELOAD_DELAY_MS);

    hilog.info(DOMAIN, TAG, 'switchSource: %{public}s source=%{public}d/%{public}d', ch.channelName, this.sourceIndex + 1, this.sourceNum);
    this.showControlsAutoHide();
  }

  selectSource(idx: number) {
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    if (!ch) return;
    if (idx < 0 || idx >= ch.sourceNum) return;
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.showLinePicker = false; });
    if (idx === ch.sourceIndex) { this.showControlsAutoHide(); return; }
    ch.sourceIndex = idx;
    this.sourceIndex = idx;
    this.errorSourceCount = 0;
    this.hasError = false;
    this.hasStartedPlaying = false;
    this.aborting = false;
    this.playUrl = ch.getUrl();
    this.loading = true;
    if (this.reloadTimerId !== -1) { clearTimeout(this.reloadTimerId); }
    this.reloadTimerId = setTimeout((): void => {
      this.startPlayback();
      this.reloadTimerId = -1;
      this.startLoadTimeout();
    }, RELOAD_DELAY_MS);
    hilog.info(DOMAIN, TAG, 'selectSource: %{public}s source=%{public}d/%{public}d', ch.channelName, this.sourceIndex + 1, this.sourceNum);
    this.showControlsAutoHide();
  }

  getLineUrls(): string[] {
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    return ch ? ch.channelUrls : [];
  }

  getLineName(idx: number): string {
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    if (!ch) return '线路' + String(idx + 1);
    const name: string = ch.channelSourceNames[idx] ?? '';
    return name.length > 0 ? name : ('线路' + String(idx + 1));
  }

  showChannelNumIndicator() {
    this.showChannelNum = true;
    if (this.channelNumTimerId !== -1) {
      clearTimeout(this.channelNumTimerId);
    }
    this.channelNumTimerId = setTimeout((): void => {
      this.showChannelNum = false;
      this.channelNumTimerId = -1;
    }, CHANNEL_NUM_INDICATOR_MS);
  }

  // 点击左侧分类：仅切换右侧浏览的频道列表，不换台（保持当前播放）
  onGroupClick(index: number) {
    if (index === this.browsingGroupIndex) return;
    this.getUIContext()?.animateTo({ duration: 180, curve: Curve.EaseOut }, () => { this.browsingGroupIndex = index; });
    this.resetChannelWindow();
    this.loadGroupEpg(index);
  }

  // 点击右侧具体频道：切换到该分类的该频道并换台；保留频道列表方便继续换台
  onChannelClick(index: number) {
    if (this.browsingGroupIndex === this.currentGroupIndex && index === this.currentChannelIndex) {
      return;
    }
    this.currentGroupIndex = this.browsingGroupIndex;
    this.currentChannelIndex = index;
    this.playCurrentChannel();
  }

  // 跨分类循环切台：按当前分组顺序遍历，末尾自动跳到下一分组，全部结束回到第一个
  prevChannel() {
    const groups: LiveChannelGroup[] = this.groupList;
    if (!groups || groups.length === 0) return;
    let gi: number = this.currentGroupIndex;
    let ci: number = this.currentChannelIndex;
    for (let step: number = 0; step < 1024; step++) {
      if (ci > 0) {
        ci--;
      } else {
        gi = (gi - 1 + groups.length) % groups.length;
        const items: LiveChannelItem[] = groups[gi].liveChannelItems;
        if (!items || items.length === 0) continue;
        ci = items.length - 1;
      }
      const items2: LiveChannelItem[] = groups[gi].liveChannelItems;
      if (items2 && items2.length > 0) {
        this.currentGroupIndex = gi;
        this.currentChannelIndex = ci;
        this.playCurrentChannel();
        return;
      }
    }
  }

  nextChannel() {
    const groups: LiveChannelGroup[] = this.groupList;
    if (!groups || groups.length === 0) return;
    let gi: number = this.currentGroupIndex;
    let ci: number = this.currentChannelIndex;
    for (let step: number = 0; step < 1024; step++) {
      const items: LiveChannelItem[] = groups[gi].liveChannelItems;
      if (items && ci < items.length - 1) {
        ci++;
      } else {
        gi = (gi + 1) % groups.length;
        ci = 0;
      }
      const items2: LiveChannelItem[] = groups[gi].liveChannelItems;
      if (items2 && items2.length > 0) {
        this.currentGroupIndex = gi;
        this.currentChannelIndex = ci;
        this.playCurrentChannel();
        return;
      }
    }
  }

  // 按频道名称跨分类排序的全局切换：返回 [groupIndex, channelIndex, item] 数组
  private sortedCacheKey: string = '';
  private sortedCache: Array<[number, number, LiveChannelItem]> = [];

  private buildSortedChannels(): Array<[number, number, LiveChannelItem]> {
    let total: number = 0;
    for (const g of this.groupList) total += g.liveChannelItems.length;
    const key: string = String(this.groupList.length) + '|' + String(total) + '|' + String(this.groupList.length > 0 ? this.groupList[0].groupName : '');
    if (key === this.sortedCacheKey) return this.sortedCache;
    const list: Array<[number, number, LiveChannelItem]> = [];
    for (let gi: number = 0; gi < this.groupList.length; gi++) {
      const items: LiveChannelItem[] = this.groupList[gi].liveChannelItems;
      for (let ci: number = 0; ci < items.length; ci++) {
        list.push([gi, ci, items[ci]]);
      }
    }
    list.sort((a: [number, number, LiveChannelItem], b: [number, number, LiveChannelItem]): number => {
      const na: string = a[2].channelName || '';
      const nb: string = b[2].channelName || '';
      return na.localeCompare(nb, 'zh-Hans-CN');
    });
    this.sortedCacheKey = key;
    this.sortedCache = list;
    return list;
  }

  // 按频道名排序后，跨分类切换到 上一个/下一个 频道；首尾循环
  private jumpChannelSorted(delta: number): void {
    const sorted = this.buildSortedChannels();
    if (sorted.length === 0) return;
    let curIdx: number = -1;
    for (let i: number = 0; i < sorted.length; i++) {
      if (sorted[i][0] === this.currentGroupIndex && sorted[i][1] === this.currentChannelIndex) {
        curIdx = i;
        break;
      }
    }
    let nextIdx: number = curIdx < 0 ? 0 : (curIdx + delta);
    if (nextIdx < 0) nextIdx = sorted.length - 1;
    if (nextIdx >= sorted.length) nextIdx = 0;
    const target = sorted[nextIdx];
    this.currentGroupIndex = target[0];
    this.currentChannelIndex = target[1];
    this.playCurrentChannel();
  }

  prevChannelSorted(): void { this.jumpChannelSorted(-1); }
  nextChannelSorted(): void { this.jumpChannelSorted(1); }

  prevSource() {
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    if (!ch || ch.sourceNum <= 1) return;
    ch.prevSource();
    this.sourceIndex = ch.sourceIndex;
    this.errorSourceCount = 0;
    this.hasError = false;
    this.hasStartedPlaying = false;

    this.playUrl = ch.getUrl();
    this.loading = true;

    if (this.reloadTimerId !== -1) {
      clearTimeout(this.reloadTimerId);
    }
    this.reloadTimerId = setTimeout((): void => {
      this.startPlayback();
      this.reloadTimerId = -1;
      this.startLoadTimeout();
    }, RELOAD_DELAY_MS);

    hilog.info(DOMAIN, TAG, 'prevSource: %{public}s source=%{public}d/%{public}d', ch.channelName, this.sourceIndex + 1, this.sourceNum);
    this.showControlsAutoHide();
  }

    // 一次只能打开一个弹框：关闭除 keep 之外的所有悬浮弹框
  closeOtherPopups(keep: string = ''): boolean {
    let closedAny = false;
    if (keep !== 'channel' && this.showChannelList) { this.showChannelList = false; closedAny = true; }
    if (keep !== 'line' && this.showLinePicker) { this.showLinePicker = false; closedAny = true; }
    if (keep !== 'timeout' && this.showTimeoutPicker) { this.showTimeoutPicker = false; closedAny = true; }
    if (keep !== 'source' && this.showLiveSourceDialog) { this.showLiveSourceDialog = false; closedAny = true; }
    if (keep !== 'info' && this.showInfoSheet) { this.showInfoSheet = false; closedAny = true; }
    if (keep !== 'settings' && this.showLiveSettings) { this.showLiveSettings = false; closedAny = true; }
    return closedAny;
  }

  toggleChannelList() {
    const willOpen: boolean = !this.showChannelList;
    // 一次只能打开一个弹框：先关闭其他弹框，然后带动画切换频道列表
    this.getUIContext()?.animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
      this.closeOtherPopups('channel');
      this.showChannelList = willOpen;
      if (willOpen) {
        // 打开列表时，浏览分类默认定位到当前正在播放的分类
        this.browsingGroupIndex = this.currentGroupIndex;
        this.showControls = false;
      }
    });
    if (!willOpen) {
      this.showControlsAutoHide();
    } else {
      this.scheduleProgramScrollToNow();
    }
  }

  /** 统一暂停/恢复：同时兼容 AVPlayer 与 mpv 内核 */
  private applyPlayToggle(): void {
    if (this.useMpv) {
      try {
        if (this.isPlaying) {
          this.mpvPlayer.pause();
          this.isPlaying = false;
        } else {
          this.mpvPlayer.play();
          this.isPlaying = true;
        }
      } catch (_e) {}
      return;
    }
    const player = this.avPlayer;
    if (!player) return;
    if (this.isPlaying) {
      try { player.pause(); } catch (_e) {}
      this.isPlaying = false;
    } else {
      try { player.play(); } catch (_e) {}
      this.isPlaying = true;
    }
  }

  onLiveDoubleClick(): void {
    if (this.pendingClickTimerId !== -1) {
      clearTimeout(this.pendingClickTimerId);
      this.pendingClickTimerId = -1;
    }
    this.lastDoubleTapTime = Date.now();
    if (!this.useMpv && !this.avPlayer) return;
    this.applyPlayToggle();
    this.showGestureFeedback('', this.isPlaying ? '播放' : '暂停');
  }

  togglePlay() {
    // 一次只能打开一个弹框：点击其他按钮时先关闭已开弹框
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups(''); });
    if (!this.useMpv && !this.avPlayer) return;
    this.applyPlayToggle();
    this.showControlsAutoHide();
    if (!this.windowLandscape) { this.showPortraitControls(); }
  }

  onLiveClick() {
    // 双击后 300ms 内忽略单击（双击第二下也会触发 TapGesture count=1）
    if (Date.now() - this.lastDoubleTapTime < 300) {
      return;
    }
    // 滑动手势进行中或刚结束 300ms 内忽略单击（Parallel 模式下 TapGesture 在手指抬起时仍会触发）
    if (this.panAxis !== '' || Date.now() - this.lastPanEndTime < 300) {
      return;
    }
    if (!this.windowLandscape) {
      // 竖屏：单击画面切换悬浮控件显隐，显示后 5s 无操作自动隐藏
      if (this.portraitControlsVisible) {
        this.portraitControlsVisible = false;
        if (this.portraitHideTimerId !== -1) {
          clearTimeout(this.portraitHideTimerId);
          this.portraitHideTimerId = -1;
        }
      } else {
        this.showPortraitControls();
      }
      return;
    }
    if (this.pendingClickTimerId !== -1) {
      clearTimeout(this.pendingClickTimerId);
    }
    this.pendingClickTimerId = setTimeout((): void => {
      this.pendingClickTimerId = -1;
      this.toggleControls();
    }, 250);
  }

  toggleControls() {
    // 优先关闭已打开的悬浮弹框，保留控制栏
    if (this.showLinePicker || this.showTimeoutPicker || this.showLiveSourceDialog) {
      this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => {
        this.showLinePicker = false;
        this.showTimeoutPicker = false;
        this.showLiveSourceDialog = false;
      });
      this.showControlsAutoHide();
      return;
    }
    if (this.showControls || this.showChannelList) {
      this.getUIContext()?.animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
        this.showControls = false;
        this.showChannelList = false;
      });
      if (this.hideTimerId !== -1) {
        clearTimeout(this.hideTimerId);
        this.hideTimerId = -1;
      }
    } else {
      this.showControlsAutoHide();
    }
  }

  showControlsAutoHide() {
    this.showControls = true;
    this.startHideTimer();
  }

  /** 竖屏悬浮控件：显示并重置自动隐藏计时 */
  showPortraitControls(): void {
    this.portraitControlsVisible = true;
    this.startPortraitHideTimer();
  }

  private startPortraitHideTimer(): void {
    if (this.portraitHideTimerId !== -1) {
      clearTimeout(this.portraitHideTimerId);
    }
    this.portraitHideTimerId = setTimeout((): void => {
      // 弹框打开时不隐藏
      if (this.showLinePicker || this.showTimeoutPicker || this.showLiveSourceDialog || this.castPickerOpen ||
        this.showLiveSettings || this.showInfoSheet) {
        this.startPortraitHideTimer();
        return;
      }
      this.portraitHideTimerId = -1;
      if (!this.windowLandscape) {
        this.portraitControlsVisible = false;
      }
    }, AUTO_HIDE_MS);
  }

  startHideTimer() {
    if (this.hideTimerId !== -1) {
      clearTimeout(this.hideTimerId);
    }
    this.hideTimerId = setTimeout((): void => {
      // 弹框打开时不隐藏控制栏
      if (this.showLinePicker || this.showTimeoutPicker || this.showLiveSourceDialog || this.castPickerOpen ||
        this.showLiveSettings || this.showInfoSheet) {
        this.startHideTimer();
        return;
      }
      this.showControls = false;
      this.hideTimerId = -1;
    }, AUTO_HIDE_MS);
  }

  private initSystemVolume(): void {
    try {
      const am = audio.getAudioManager();
      const vgm = am.getVolumeManager().getVolumeGroupManagerSync(audio.DEFAULT_VOLUME_GROUP_ID);
      this.sysMaxVolume = vgm.getMaxVolumeSync(audio.AudioVolumeType.MEDIA);
      this.sysVolume = vgm.getVolumeSync(audio.AudioVolumeType.MEDIA);
      const cb: (e: audio.VolumeEvent) => void = (e: audio.VolumeEvent): void => {
        if (e.volumeType === audio.AudioVolumeType.MEDIA) { this.sysVolume = e.volume; }
      };
      this.volumeCb = cb;
      am.getVolumeManager().on('volumeChange', cb);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'initSystemVolume failed: %{public}s', JSON.stringify(e) ?? '');
    }
  }

  private setSystemVolume(level: number): void {
    if (this.sysMaxVolume <= 0) return;
    const clamped: number = level < 0 ? 0 : (level > this.sysMaxVolume ? this.sysMaxVolume : level);
    if (clamped === this.sysVolume) return;
    try {
      const am = audio.getAudioManager();
      am.setVolume(audio.AudioVolumeType.MEDIA, clamped).catch((e: Object): void => {
        hilog.warn(DOMAIN, TAG, 'setSystemVolume failed: %{public}s', JSON.stringify(e) ?? '');
      });
      this.sysVolume = clamped;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setSystemVolume failed: %{public}s', JSON.stringify(e) ?? '');
    }
  }

  private onVerticalPanStart(fingerX: number, fingerY: number): void {
    // 规避系统手势区域：顶部下拉状态栏、底部上滑返回桌面
    if (fingerY >= 0) {
      const topBound: number = Math.max(this.topSafe, 48);
      const bottomBound: number = this.containerH > 0 ? this.containerH - Math.max(this.bottomSafe, 48) : 99999;
      if (fingerY < topBound || fingerY > bottomBound) { return; }
    }
    this.panAxis = 'v';
    if (this.pendingClickTimerId !== -1) { clearTimeout(this.pendingClickTimerId); this.pendingClickTimerId = -1; }
    // 手势开始：关闭所有悬浮弹框（一次只能开一个弹框）
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups(''); });
    this.gestureIsLeft = this.containerW > 0 ? (fingerX < this.containerW / 2) : true;
    this.gestureStartBrightness = this.screenBrightness;
    this.gestureStartVolume = this.sysVolume;
  }

  private onVerticalPanUpdate(dy: number): void {
    if (this.panAxis !== 'v') return;
    const range: number = this.containerH > 0 ? this.containerH : 720;
    const delta: number = -dy / range;
    if (this.gestureIsLeft) {
      let b: number = this.gestureStartBrightness + delta;
      b = b < 0 ? 0 : (b > 1 ? 1 : b);
      this.screenBrightness = b;
      this.applyBrightness(b);
      this.showGestureFeedback('', '亮度 ' + Math.round(b * 100) + '%');
    } else {
      // 系统音量调节：手势映射到系统媒体音量等级
      const deltaSteps: number = Math.round(delta * this.sysMaxVolume);
      let lvl: number = this.gestureStartVolume + deltaSteps;
      lvl = lvl < 0 ? 0 : (lvl > this.sysMaxVolume ? this.sysMaxVolume : lvl);
      this.setSystemVolume(lvl);
      const pct: number = this.sysMaxVolume > 0 ? Math.round(lvl / this.sysMaxVolume * 100) : 0;
      this.showGestureFeedback('', '音量 ' + pct + '%');
    }
  }

  private applyBrightness(b: number): void {
    try {
      this.brightTouched = true;
      // 缓存窗口：手势 onVerticalPanUpdate 每帧都会进来，每次都 getLastWindow + IPC 会明显卡顿
      if (this.brightWin) {
        this.brightWin.setWindowBrightness(b).catch((e: Object): void => {});
        return;
      }
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window): void => {
        this.brightWin = win;
        win.setWindowBrightness(b).catch((e: Object): void => {});
      }).catch((e: Object): void => {});
    } catch (e) {
    }
  }

  private showGestureFeedback(icon: string, text: string): void {
    this.gestureHudIcon = icon;
    this.gestureHudText = text;
    this.showGestureHud = true;
    if (this.gestureHudTimer !== -1) {
      clearTimeout(this.gestureHudTimer);
    }
    this.gestureHudTimer = setTimeout((): void => {
      this.showGestureHud = false;
      this.gestureHudTimer = -1;
    }, 600);
  }

  async toggleFullscreen(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (this.manualLandscape) {
        const mode = OrientationManager.getSavedMode();
        await OrientationManager.applyWindowMode(ctx, mode);
        this.manualLandscape = false;
        this.fullscreenFromPortrait = false;
        this.orientationLocked = false;
      } else {
        // 仅临时切横屏，不改写用户全局方向偏好；退出全屏时按原偏好恢复
        await OrientationManager.applyOrientation(ctx, window.Orientation.AUTO_ROTATION_LANDSCAPE);
        this.manualLandscape = true;
        this.fullscreenFromPortrait = true;
        this.orientationLocked = false;
      }
      await this.syncSystemBarsWithOrientation();
      await this.refreshSafeAreas();
      if (!this.windowLandscape) {
        this.loadGroupEpg(this.browsingGroupIndex);
        this.loadCurrentChannelEpg();
      }
    } catch (e) {
      hilog.error(0x0001, 'YSC', 'toggleFullscreen failed: %{public}s', JSON.stringify(e));
    }
    this.showControlsAutoHide();
  }

  /** 横屏左侧「收起」按钮：回到竖屏布局（不改写用户全局方向偏好） */
  private async collapseToPortrait(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await OrientationManager.applyOrientation(ctx, window.Orientation.AUTO_ROTATION_PORTRAIT);
      this.manualLandscape = false;
      this.fullscreenFromPortrait = false;
      this.orientationLocked = false;
      this.closeOtherPopups('');
      await this.syncSystemBarsWithOrientation();
      await this.refreshSafeAreas();
      this.loadGroupEpg(this.browsingGroupIndex);
      this.loadCurrentChannelEpg();
    } catch (e) {
      hilog.error(0x0001, 'YSC', 'collapseToPortrait failed: %{public}s', JSON.stringify(e));
    }
  }

  /** 横屏右侧「旋转锁」：锁定横屏 / 解锁跟随设备旋转 */
  private async toggleOrientationLock(): Promise<void> {
    this.orientationLocked = !this.orientationLocked;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (this.orientationLocked) {
        await OrientationManager.applyOrientation(ctx, window.Orientation.AUTO_ROTATION_LANDSCAPE);
      } else {
        await OrientationManager.applyOrientation(ctx, window.Orientation.AUTO_ROTATION);
      }
    } catch (e) {
      hilog.warn(0x0001, 'YSC', 'toggleOrientationLock failed: %{public}s', JSON.stringify(e));
    }
    promptAction.showToast({
      message: this.orientationLocked ? '已锁定横屏' : '已解锁，旋转设备可切换方向',
      duration: 1400
    });
    // 锁定/解锁后控制层同样按无操作自动隐藏，避免遮挡画面
    this.showControlsAutoHide();
  }

  /**
   * 与点播一致：返回桌面自动进入系统画中画。
   * 只启用 setAutoStartEnabled(true)，不在应用内手动 startPiP()（手动拉起会夺走 surface 导致不播放）。
   */
  private async ensureLivePiP(): Promise<boolean> {
    if (this.disposed || !PiPWindow.isPiPEnabled()) { return false; }
    if (!PreferencesUtil.getBoolSync('float_play_enabled', true)) { return false; }
    if (this.pipController !== null) { return true; }
    if (this.pipInited) { return false; }
    this.pipInited = true;
    try {
      const w: number = this.videoWidth > 0 ? this.videoWidth : 1280;
      const h: number = this.videoHeight > 0 ? this.videoHeight : 720;
      const config: PiPWindow.PiPConfiguration = {
        context: this.getUIContext().getHostContext() as common.UIAbilityContext,
        componentController: this.xComponentController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
        contentWidth: w,
        contentHeight: h
      };
      const c: PiPWindow.PiPController = await PiPWindow.create(config);
      if (this.disposed) {
        try { c.setAutoStartEnabled(false); } catch (_e) {}
        this.pipInited = false;
        return false;
      }
      this.pipController = c;
      c.setAutoStartEnabled(true);
      c.on('controlEvent', (event: PiPWindow.ControlEventParam): void => {
        if (event.controlType === PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE) {
          this.applyPlayToggle();
          this.syncLivePiPStatus();
        }
      });
      c.on('stateChange', (state: PiPWindow.PiPState, reason: string): void => {
        hilog.info(0x0001, 'YSC', 'live pip state=%{public}d reason=%{public}s', state, reason);
        if (state === PiPWindow.PiPState.STARTED) {
          this.pipActive = true;
          AppStorage.setOrCreate<boolean>('pipActiveGlobal', true);
          AppStorage.setOrCreate<boolean>('floatPipActive', false);
          this.syncLivePiPStatus();
        } else if (state === PiPWindow.PiPState.ABOUT_TO_RESTORE) {
          AppStorage.setOrCreate<boolean>('floatPipActive', false);
          this.syncSystemBarsWithOrientation().catch((): void => {});
        } else if (state === PiPWindow.PiPState.STOPPED) {
          this.pipActive = false;
          AppStorage.setOrCreate<boolean>('pipActiveGlobal', false);
          AppStorage.setOrCreate<boolean>('floatPipActive', false);
          const oldController: PiPWindow.PiPController | null = this.pipController;
          this.pipController = null;
          this.pipInited = false;
          if (oldController !== null) {
            try { oldController.setAutoStartEnabled(false); } catch (_e) {}
            try { oldController.off('stateChange'); oldController.off('controlEvent'); } catch (_e) {}
          }
          // 用户点小窗关闭/拖入垃圾桶：暂停播放，避免后台继续出声
          const userClosed: boolean = reason === 'panelActionDelete' || reason === 'dragDelete'
            || ((reason === '0' || reason.length === 0) && !this.pipStopRequestedByApp);
          this.pipStopRequestedByApp = false;
          if (userClosed) {
            if (this.isPlaying) { this.applyPlayToggle(); }
            return;
          }
          // 返回应用/系统收起小窗后再次武装，供下次退桌面自动 PiP（含 requestDelete 主动收起）
          this.syncSystemBarsWithOrientation().catch((): void => {});
          if (this.isPlaying && !this.disposed) {
            setTimeout((): void => { if (!this.disposed) { this.ensureLivePiP(); } }, 300);
          }
        }
      });
      this.syncLivePiPStatus();
      return true;
    } catch (e) {
      this.pipInited = false;
      this.pipController = null;
      hilog.warn(0x0001, 'YSC', 'ensureLivePiP failed: %{public}s', String(e));
      return false;
    }
  }

  private startLivePipStopWatcher(): void {
    this.pipStopWatcher.start((): void => {
      if (!this.pipActive) { return; }
      const c: PiPWindow.PiPController | null = this.pipController;
      if (c !== null) {
        this.pipStopRequestedByApp = true;
        try { c.stopPiP().catch((_e: Object): void => {}); } catch (_e) {}
      }
    });
  }

  private syncLivePiPStatus(): void {
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c === null) { return; }
    try {
      c.updatePiPControlStatus(PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE,
        this.isPlaying ? PiPWindow.PiPControlStatus.PLAY : PiPWindow.PiPControlStatus.PAUSE);
    } catch (_e) {}
  }

  private stopLivePiP(): void {
    this.setLivePiPAutoStart(false);
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c !== null && this.pipActive) {
      this.pipStopRequestedByApp = true;
      try { c.stopPiP().catch((_e: Object): void => {}); } catch (_e) {}
    }
    this.pipActive = false;
  }

  private setLivePiPAutoStart(enabled: boolean): void {
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c === null) { return; }
    try { c.setAutoStartEnabled(enabled); } catch (_e) {}
  }

  private async restoreAutoRotation(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await OrientationManager.resetToSystem(ctx);
    } catch (_e) {}
  }

  // 顶栏返回按钮：始终退出播放页（不受悬浮弹框拦截）
  exitPlayback(): void {
    this.stopLivePiP();
    // 先关闭所有悬浮弹框，避免动画残留
    this.getUIContext()?.animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
      this.closeOtherPopups('');
      this.showControls = false;
    });
    router.back();
  }

  goBack() {
    if (this.onBackPress()) { return; }
    router.back();
  }

  // ==================== Key Event Handling ====================

  onBackPress(): boolean {
    if (this.showInfoSheet) {
      this.showInfoSheet = false;
      return true;
    }
    if (this.showLiveSettings) {
      this.showLiveSettings = false;
      return true;
    }
    if (this.showLiveSourceDialog) {
      this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.showLiveSourceDialog = false; });
      return true;
    }
    if (this.showLinePicker) {
      this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.showLinePicker = false; });
      return true;
    }
    if (this.showTimeoutPicker) {
      this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.showTimeoutPicker = false; });
      return true;
    }
    if (this.showChannelList) {
      this.getUIContext()?.animateTo({ duration: 220, curve: Curve.EaseOut }, () => { this.showChannelList = false; });
      return true;
    }
    if (this.showControls) {
      this.showControls = false;
      return true;
    }
    if (this.windowLandscape && this.fullscreenFromPortrait) {
      this.collapseToPortrait();
      return true;
    }
    return false;
  }


  handleKeyDown(keyCode: number): boolean {
    // Number keys 0-9
    if (keyCode >= 2000 && keyCode <= 2009) {
      const digit: string = String(keyCode - 2000);
      this.handleNumericKey(digit);
      return true;
    }

    switch (keyCode) {
      case 2012:
        this.prevChannel();
        return true;
      case 2013:
        this.nextChannel();
        return true;
      case 2014:
        if (this.sourceNum > 1) {
          this.prevSource();
        }
        return true;
      case 2015:
        if (this.sourceNum > 1) {
          this.switchSource();
        }
        return true;
      case 2017:
      case 2016:
        this.toggleControls();
        return true;
      case 2019:
        return this.onBackPress();
      case 2062:
        this.togglePlay();
        return true;
      case 2034:
        this.toggleChannelList();
        return true;
      default:
        break;
    }
    return false;
  }

  handleNumericKey(digit: string): void {
    // Limit to 4 digits
    if (this.channelNumInput.length >= 4) {
      this.channelNumInput = '';
    }
    this.channelNumInput += digit;
    this.showChannelNumInput = true;
    this.showChannelNum = false;
    this.channelNum = parseInt(this.channelNumInput);

    if (this.channelNumInputTimer !== -1) {
      clearTimeout(this.channelNumInputTimer);
    }
    this.channelNumInputTimer = setTimeout((): void => {
      const num: number = parseInt(this.channelNumInput);
      this.channelNumInput = '';
      this.showChannelNumInput = false;
      this.channelNumInputTimer = -1;
      if (!isNaN(num)) {
        this.jumpToChannelNum(num);
      }
    }, CHANNEL_NUM_INPUT_TIMEOUT_MS);
  }

  jumpToChannelNum(num: number) {
    for (const group of this.groupList) {
      for (let i = 0; i < group.liveChannelItems.length; i++) {
        if (group.liveChannelItems[i].channelNum === num) {
          this.currentGroupIndex = group.groupIndex;
          this.currentChannelIndex = i;
          this.playCurrentChannel();
          return;
        }
      }
    }
    hilog.info(DOMAIN, TAG, 'jumpToChannelNum: channel %{public}d not found', num);
  }

  // ==================== Video Error Handling ====================

  onPlayError() {
    hilog.error(DOMAIN, TAG, 'playError: %{public}s source=%{public}d/%{public}d hasStarted=%{public}s',
      this.channelName, this.sourceIndex + 1, this.sourceNum, String(this.hasStartedPlaying));
    // If playback already started successfully, ignore transient errors (the
    // HarmonyOS Video component can emit a spurious onError even while playing).
    if (this.hasStartedPlaying) {
      hilog.info(DOMAIN, TAG, 'ignore transient error, already playing: %{public}s', this.channelName);
      return;
    }
    // 若已开启"超时换线路"，交由超时定时器统一处理，避免错误触发的秒切；
    // 定时器到点后（timeoutSec 秒），仍未起播则自动换线路。
    if (this.timeoutEnabled && this.sourceNum > 1) {
      hilog.info(DOMAIN, TAG, 'error occurred, defer to timeout (%{public}ds): %{public}s', this.timeoutSec, this.channelName);
      // 保证定时器仍在运行；若已到期则由其分支自行切换
      if (this.loadTimeoutId === -1) {
        this.startLoadTimeout();
      }
      return;
    }
    this.loading = false;
    this.errorSourceCount++;

    // 用户已明确关闭"超时切换线路"：不做自动切换，直接停在错误状态；
    // 只有开启了超时切换的分支才会走 switchSource（那部分逻辑在上面的 timeoutEnabled 分支里已处理）
    this.hasError = true;
    this.errorMsg = '播放失败: ' + this.channelName;
  }


  // ==================== 竖屏布局辅助 ====================

  private getBrowsingChannels(): LiveChannelItem[] {
    const g: LiveChannelGroup | null = this.getBrowsingGroup();
    return g ? g.liveChannelItems : [];
  }

  private getHeaderSubtitle(): string {
    const g: LiveChannelGroup | null = this.getBrowsingGroup();
    if (g && g.groupName.length > 0) { return g.groupName; }
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    if (ch && ch.channelTvgName.length > 0) { return ch.channelTvgName; }
    return '直播';
  }

  private onPortraitTabClick(index: number): void {
    this.portraitTab = index;
    if (index === 1) {
      this.loadGroupEpg(this.browsingGroupIndex);
      this.loadCurrentChannelEpg();
    } else if (index === 2) {
      this.loadCurrentChannelEpg();
      this.scheduleProgramScrollToNow();
    }
  }

  private onPortraitGroupClick(index: number): void {
    if (index !== this.browsingGroupIndex) { this.onGroupClick(index); }
    this.portraitTab = 1;
  }

  private onPortraitChannelClick(index: number): void {
    this.onChannelClick(index);
  }

  private cycleScaleMode(): void {
    this.scaleModeIndex = (this.scaleModeIndex + 1) % LIVE_SCALE_MODES.length;
    this.applyAvScaleType();
    this.applyMpvScaleProps();
    const layer: LiveSizeResult = this.getVideoLayerSize();
    hilog.info(DOMAIN, TAG, 'live scale mode=%{public}s useMpv=%{public}s cw=%{public}d ch=%{public}d layer=%{public}sx%{public}s dispAsp=%{public}s',
      LIVE_SCALE_MODES[this.scaleModeIndex], `${this.useMpv}`, this.containerW, this.containerH,
      `${layer.w}`, `${layer.h}`, `${this.displayAspect()}`);
    promptAction.showToast({ message: '画面比例：' + LIVE_SCALE_MODES[this.scaleModeIndex], duration: 1200 });
    if (this.windowLandscape) { this.showControlsAutoHide(); } else { this.showPortraitControls(); }
  }

  private openLiveSettings(): void {
    this.closeOtherPopups('settings');
    this.showLiveSettings = true;
    if (this.windowLandscape) { this.showControlsAutoHide(); } else { this.showPortraitControls(); }
  }

  private openInfoSheet(): void {
    this.closeOtherPopups('info');
    this.showInfoSheet = true;
  }

  private openFromSettings(which: string): void {
    this.showLiveSettings = false;
    setTimeout((): void => {
      if (this.disposed) { return; }
      if (which === 'line') {
        this.showLinePicker = true;
      } else if (which === 'timeout') {
        this.showTimeoutPicker = true;
      } else if (which === 'source') {
        this.showLiveSourceDialog = true;
      }
    }, 280);
  }

  getLineTabLabel(): string {
    if (this.sourceNum > 0) {
      return (this.sourceIndex + 1) + '/' + this.sourceNum + ' 线路';
    }
    return '线路';
  }

  getChannelBadge(name: string): string {
    const s: string = name.trim();
    if (s.length === 0) { return 'TV'; }
    return s.length > 5 ? s.substring(0, 5) : s;
  }

  /** 解析频道台标：按频道名匹配 51zmt 台标库（CCTV / 省级卫视），未命中时回退源自带 logo（跳过已失效的 gitee 仓库） */
  private resolveChannelLogo(item: LiveChannelItem): string {
    const fallback: string = item.channelLogo.indexOf('gitee.com/suxuang/logo') >= 0 ? '' : item.channelLogo;
    const raw: string = item.channelTvgName.length > 0 ? item.channelTvgName : item.channelName;
    if (raw.length === 0) { return fallback; }
    if (/CCTV4K/i.test(raw)) { return 'https://dl.51zmt.top/tb1/CCTV/CCTV4K.png'; }
    const norm: string = this.normalizeEpgName(raw);
    const cctv: RegExpMatchArray | null = norm.match(/^CCTV(\d+\+?)/i);
    if (cctv !== null) {
      return 'https://dl.51zmt.top/tb1/CCTV/CCTV' + cctv[1].toUpperCase() + '.png';
    }
    const keys: string[] = ['东方', '东南', '安徽', '北京', '重庆', '福建', '甘肃', '广东', '广西', '贵州',
      '海南', '河北', '河南', '黑龙江', '湖北', '湖南', '江苏', '江西', '吉林', '辽宁', '内蒙古', '宁夏',
      '青海', '山东', '陕西', '山西', '四川', '深圳', '天津', '厦门', '新疆', '西藏', '云南', '浙江'];
    const files: string[] = ['dongfang', 'dongnan', 'anhui', 'beijing', 'chongqing', 'fujian', 'gansu', 'guangdong', 'guangxi', 'guizhou',
      'hainan', 'hebei', 'henan', 'heilongjiang', 'hubei', 'hunan', 'jiangsu', 'jiangxi', 'jilin', 'liaoning', 'neimeng', 'ningxia',
      'qinghai', 'shandong', 'shanxi', 'shanxi_', 'sichuan', 'shenzhen', 'tianjin', 'xiamen', 'xinjiang', 'xizang', 'yunnan', 'zhejiang'];
    for (let i: number = 0; i < keys.length; i++) {
      if (norm.includes(keys[i])) {
        return 'https://dl.51zmt.top/tb1/ws/' + files[i] + '.png';
      }
    }
    return fallback;
  }

  getResolutionText(): string {
    if (this.videoWidth > 0 && this.videoHeight > 0) {
      return this.videoWidth + '×' + this.videoHeight;
    }
    return '未知';
  }

  getPlayEngineText(): string {
    return this.useMpv ? 'mpv 内核' : '系统内核';
  }

  getCurrentLineText(): string {
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    if (!ch || ch.sourceNum <= 0) { return '-'; }
    return (this.sourceIndex + 1) + '/' + ch.sourceNum + ' · ' + this.getLineName(this.sourceIndex);
  }

  // ==================== 竖屏 EPG ====================

  private setEpgList(name: string, list: EpgInfo[]): void {
    const next: Map<string, EpgInfo[]> = new Map<string, EpgInfo[]>();
    this.epgLists.forEach((v: EpgInfo[], k: string): void => { next.set(k, v); });
    next.set(name, list);
    this.epgLists = next;
    const cur: LiveChannelItem | null = this.getCurrentChannel();
    if (cur !== null && cur.channelName === name) {
      this.scheduleProgramScrollToNow();
    }
  }

  /** 归一化 EPG 查询名：去掉清晰度/画质后缀与空格，CCTV 统一成 CCTV1 / CCTV5+ 形态 */
  private normalizeEpgName(name: string): string {
    let s: string = name.replace(/高清|超清|蓝光|标清|原画|HD|FHD|UHD|4K|8K/gi, '').replace(/\s+/g, '').trim();
    // CCTV 系：CCTV-1高清 / CCTV1 综合 → CCTV1；保留 5+ 这类带加号的频道
    const cctvMatch: RegExpMatchArray | null = s.match(/^CCTV[-_]?(\d+\+?)/i);
    if (cctvMatch !== null) { return 'CCTV' + cctvMatch[1]; }
    s = s.replace(/[（(].*?[)）]/g, '').replace(/[-_·]/g, '');
    return s;
  }

  private findChannelByEpgName(name: string): LiveChannelItem | null {
    for (let gi: number = 0; gi < this.groupList.length; gi++) {
      const items: LiveChannelItem[] = this.groupList[gi].liveChannelItems;
      for (let i: number = 0; i < items.length; i++) {
        if (items[i].channelName === name) { return items[i]; }
      }
    }
    return null;
  }

  private async fetchOneEpg(name: string, date: string, token: number): Promise<void> {
    if (this.epgLoading.has(name)) { return; }
    this.epgLoading.add(name);
    try {
      // 优先用源里的 tvg-name / epg 标识，再退回频道名；去掉清晰度后缀提高匹配率
      const ch: LiveChannelItem | null = this.findChannelByEpgName(name);
      let rawKey: string = name;
      if (ch !== null) {
        if (ch.channelTvgName.length > 0) {
          rawKey = ch.channelTvgName;
        } else if (ch.channelEpg.length > 0) {
          rawKey = ch.channelEpg;
        }
      }
      const normalized: string = this.normalizeEpgName(rawKey);
      const epgId: string = normalized.length > 0 ? normalized : rawKey.trim();
      if (epgId.length === 0) { return; }
      const list: EpgInfo[] = await EpgUtil.fetchEpg(epgId, date);
      if (token !== this.epgToken || this.disposed) { return; }
      this.setEpgList(name, list);
    } catch (_e) {
    } finally {
      this.epgLoading.delete(name);
    }
  }

  private async loadEpgNames(names: string[], token: number): Promise<void> {
    const date: string = EpgUtil.getTodayStr();
    for (let i: number = 0; i < names.length; i += 3) {
      if (token !== this.epgToken || this.disposed) { return; }
      const batch: string[] = names.slice(i, i + 3);
      const tasks: Promise<void>[] = [];
      for (let j: number = 0; j < batch.length; j++) {
        tasks.push(this.fetchOneEpg(batch[j], date, token));
      }
      await Promise.all(tasks);
      // 批间留间隔，避免瞬间打满免费服务额度
      if (i + 3 < names.length) {
        await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 150); });
      }
    }
  }

  /** 加载某分组频道 EPG（竖屏频道列表的当前节目与结束时间），限制并发与数量避免拖慢起播 */
  private loadGroupEpg(gi: number): void {
    if (gi < 0 || gi >= this.groupList.length) { return; }
    const g: LiveChannelGroup = this.groupList[gi];
    const names: string[] = [];
    for (let i: number = 0; i < g.liveChannelItems.length && names.length < 12; i++) {
      const n: string = g.liveChannelItems[i].channelName;
      if (n.length > 0 && !this.epgLists.has(n)) { names.push(n); }
    }
    if (names.length === 0) { return; }
    const token: number = ++this.epgToken;
    this.loadEpgNames(names, token);
  }

  private loadCurrentChannelEpg(): void {
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    if (!ch || ch.channelName.length === 0 || this.epgLists.has(ch.channelName)) { return; }
    this.loadEpgNames([ch.channelName], ++this.epgToken);
  }

  getNowEpg(ch: LiveChannelItem | null): EpgInfo | null {
    if (!ch) { return null; }
    const list: EpgInfo[] | undefined = this.epgLists.get(ch.channelName);
    if (!list || list.length === 0) { return null; }
    return EpgUtil.getCurrentProgram(list, Date.now());
  }

  getChannelNowTitle(ch: LiveChannelItem): string {
    const epg: EpgInfo | null = this.getNowEpg(ch);
    return epg ? epg.title : '暂无节目信息';
  }

  getChannelNowEnd(ch: LiveChannelItem): string {
    const epg: EpgInfo | null = this.getNowEpg(ch);
    return epg ? epg.endStr : '';
  }

  getCurrentEpgList(): EpgInfo[] {
    const ch: LiveChannelItem | null = this.getCurrentChannel();
    if (!ch) { return []; }
    const list: EpgInfo[] | undefined = this.epgLists.get(ch.channelName);
    return list ? list : [];
  }

  /** 当前时间正在播放的节目在节目单中的索引，未匹配返回 -1 */
  private currentProgramIndex(): number {
    const list: EpgInfo[] = this.getCurrentEpgList();
    for (let i: number = 0; i < list.length; i++) {
      if (this.isNowEpg(list[i])) { return i; }
    }
    return -1;
  }

  /** 切到节目单 / 横屏菜单展开节目栏 / 节目单数据刷新后，自动滚到当前时间节目并居中 */
  private scheduleProgramScrollToNow(): void {
    if (this.programScrollTimerId !== -1) {
      clearTimeout(this.programScrollTimerId);
    }
    this.programScrollTimerId = setTimeout((): void => {
      this.programScrollTimerId = -1;
      if (this.disposed) { return; }
      const idx: number = this.currentProgramIndex();
      if (idx < 0) { return; }
      if (!this.windowLandscape && this.portraitTab === 2) {
        try {
          this.portraitProgramScroller.scrollToIndex(idx, true, ScrollAlign.CENTER);
        } catch (_e) {}
      }
      if (this.windowLandscape && this.showChannelList && !this.programPanelCollapsed) {
        try {
          this.landscapeProgramScroller.scrollToIndex(idx, true, ScrollAlign.CENTER);
        } catch (_e) {}
      }
    }, 100);
  }

  isNowEpg(epg: EpgInfo): boolean {
    const nowEpg: EpgInfo | null = this.getNowEpg(this.getCurrentChannel());
    return nowEpg !== null && nowEpg.start === epg.start && nowEpg.title === epg.title;
  }

  getNowEpgText(): string {
    const epg: EpgInfo | null = this.getNowEpg(this.getCurrentChannel());
    if (!epg) { return '暂无节目信息'; }
    return epg.title + '（' + epg.startStr + '-' + epg.endStr + '）';
  }

  // ==================== 竖屏截图 ====================

  private pad2(n: number): string {
    return (n < 10 ? '0' : '') + String(n);
  }

  private takeLiveScreenshot(): void {
    if (!this.windowLandscape) { this.showPortraitControls(); }
    if (this.playUrl.length === 0) {
      promptAction.showToast({ message: '请先开始播放', duration: 1200 });
      return;
    }
    if (!this.hasStartedPlaying) {
      promptAction.showToast({ message: '画面尚未就绪，请稍后再试', duration: 1200 });
      return;
    }
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const dir: string = `${ctx.filesDir}/screenshots`;
      if (!fs.accessSync(dir)) { fs.mkdirSync(dir, true); }
      const now: Date = new Date();
      const stamp: string = `${now.getFullYear()}${this.pad2(now.getMonth() + 1)}${this.pad2(now.getDate())}` +
        `_${this.pad2(now.getHours())}${this.pad2(now.getMinutes())}${this.pad2(now.getSeconds())}`;
      const path: string = `${dir}/live_${stamp}.png`;
      if (this.useMpv) {
        this.captureMpvScreenshot(path, stamp);
      } else {
        this.captureAvScreenshot(path, stamp);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'live screenshot failed: %{public}s', String(e));
      promptAction.showToast({ message: '截图失败', duration: 1200 });
    }
  }

  private captureMpvScreenshot(path: string, stamp: string): void {
    try {
      this.mpvPlayer.native.command(['screenshot-to-file', path, 'video']);
      const startAt: number = Date.now();
      const poll = (): void => {
        if (this.disposed) { return; }
        let size: number = 0;
        try { size = fs.statSync(path).size; } catch (_e) {}
        if (size > 0) {
          this.saveLiveScreenshotToGallery(path, '鸿视直播_' + stamp);
          return;
        }
        if (Date.now() - startAt < 3500) {
          setTimeout(poll, 200);
        } else {
          promptAction.showToast({ message: '截图失败，请稍后重试', duration: 1500 });
        }
      };
      setTimeout(poll, 200);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'mpv live screenshot failed: %{public}s', String(e));
      promptAction.showToast({ message: '截图失败', duration: 1200 });
    }
  }

  private async captureAvScreenshot(path: string, stamp: string): Promise<void> {
    try {
      const pm: image.PixelMap = await this.getUIContext().getComponentSnapshot().get('live_video_box');
      const packer: image.ImagePacker = image.createImagePacker();
      const opts: image.PackingOption = { format: 'image/png', quality: 100 };
      const data: ArrayBuffer = await packer.packToData(pm, opts);
      try { packer.release(); } catch (_eP) {}
      try { pm.release(); } catch (_eM) {}
      const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, data);
      } finally {
        fs.closeSync(f.fd);
      }
      this.saveLiveScreenshotToGallery(path, '鸿视直播_' + stamp);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'av live screenshot failed: %{public}s', String(e));
      promptAction.showToast({ message: '截图失败', duration: 1200 });
    }
  }

  private async saveLiveScreenshotToGallery(path: string, title: string): Promise<void> {
    let saved: boolean = false;
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const helper: photoAccessHelper.PhotoAccessHelper = photoAccessHelper.getPhotoAccessHelper(ctx);
      const srcUri: string = fileUri.getUriFromPath(path);
      const configs: photoAccessHelper.PhotoCreationConfig[] = [{
        title: title,
        fileNameExtension: 'png',
        photoType: photoAccessHelper.PhotoType.IMAGE,
        subtype: photoAccessHelper.PhotoSubtype.DEFAULT
      }];
      const destUris: string[] = await helper.showAssetsCreationDialog([srcUri], configs);
      if (destUris.length > 0) {
        const srcFile: fileIo.File = await fileIo.open(srcUri, fileIo.OpenMode.READ_ONLY);
        const destFile: fileIo.File = await fileIo.open(destUris[0], fileIo.OpenMode.WRITE_ONLY);
        try {
          await fileIo.copyFile(srcFile.fd, destFile.fd);
          saved = true;
        } finally {
          await fileIo.close(srcFile);
          await fileIo.close(destFile);
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'live screenshot save failed: %{public}s', String(e));
    }
    try { fs.unlinkSync(path); } catch (_e) {}
    promptAction.showToast({ message: saved ? '截图已保存到相册' : '已取消保存截图', duration: 1500 });
  }

  // ==================== Build ====================

  // 统一页面转场：淡入淡出替代系统默认滑动，消除大屏切换跳切感
  pageTransition() {
    PageTransitionEnter({ type: RouteType.None, duration: 150, curve: Curve.EaseOut })
      .opacity(0)
    PageTransitionExit({ type: RouteType.None, duration: 120, curve: Curve.EaseIn })
      .opacity(0)
  }

  // ==================== 竖屏布局 Builders ====================

  @Builder
  portraitRoot() {
    Stack() {
      Column() {
        this.portraitTopBar()
        this.portraitVideoArea()
        this.portraitPanel()
      }
      .width('100%')
      .height('100%')
      .backgroundColor(Palette.bg(this.isDark))

      this.liveSheets()
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  portraitTopBar() {
    Row() {
      Row() {
        SymbolGlyph($r('sys.symbol.chevron_left'))
          .fontSize(24)
          .fontColor([Palette.textPrimary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(44)
      .height(44)
      .borderRadius(22)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .accessibilityDescription('退出直播')
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .onClick(() => this.exitPlayback())

      Column() {
        Text(this.channelName.length > 0 ? this.channelName : '直播')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.getHeaderSubtitle())
          .fontSize(12)
          .fontColor(Palette.textSecondary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 1 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: 2 })

      Row() {
        AVCastPicker({
          normalColor: this.isDark ? ColorHex.white : ColorHex.black,
          activeColor: this.isDark ? ColorHex.brandDark : ColorHex.brand,
          sessionType: 'video',
          onStateChange: (state: AVCastPickerState): void => {
            if (state === AVCastPickerState.STATE_APPEARING) {
              this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups(''); });
              this.castPickerOpen = true;
              this.showControls = true;
              if (this.hideTimerId !== -1) { clearTimeout(this.hideTimerId); this.hideTimerId = -1; }
            } else if (state === AVCastPickerState.STATE_DISAPPEARING) {
              this.castPickerOpen = false;
              this.showControlsAutoHide();
            }
          }
        })
          .width(24)
          .height(24)
      }
      .width(44)
      .height(44)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)

      Row() {
        SymbolGlyph($r('sys.symbol.info_circle'))
          .fontSize(22)
          .fontColor([Palette.textPrimary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(44)
      .height(44)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .accessibilityDescription('直播信息')
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .onClick(() => this.openInfoSheet())
    }
    .width('100%')
    .height(56 + this.topSafe)
    .padding({ left: 4 + this.leftSafe, right: 4 + this.rightSafe, top: this.topSafe })
    .alignItems(VerticalAlign.Center)
    .backgroundColor(Palette.surface(this.isDark))
    .border({ width: { bottom: 0.5 }, color: Palette.border(this.isDark) })
  }

  @Builder
  portraitVideoArea() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.playUrl.length > 0) {
        XComponent({
          id: 'live_surface',
          type: XComponentType.SURFACE,
          controller: this.xComponentController
        })
          .onLoad(() => {
            try {
              const id: string = this.xComponentController.getXComponentSurfaceId();
              hilog.info(DOMAIN, TAG, 'XComponent surfaceId: %{public}s', id);
              this.surfaceId = id;
              this.bindSurfaceToPlayer(id);
            } catch (e) {
              hilog.error(DOMAIN, TAG, 'getXComponentSurfaceId failed: %{public}s', JSON.stringify(e));
            }
          })
          .width(this.getVideoLayerSize().w)
          .height(this.getVideoLayerSize().h)
          .onAreaChange((_o: Area, n: Area): void => {
            const wPx: number = Math.round(vp2px(n.width as number));
            const hPx: number = Math.round(vp2px(n.height as number));
            if (wPx > 0 && hPx > 0) {
              this.liveSurfaceW = wPx;
              this.liveSurfaceH = hPx;
              this.pushMpvSurfaceSize(wPx, hPx);
            }
          })
      }

      if (this.loading) {
        Column() {
          LoadingProgress()
            .width(48)
            .height(48)
            .color($r('app.color.media_text'))
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .hitTestBehavior(HitTestMode.None)
      }

      if (this.hasError) {
        Column({ space: 8 }) {
          Text('直播加载失败')
            .fontSize(16)
            .fontColor($r('app.color.warning'))
            .fontWeight(FontWeight.Bold)
          Text(this.errorMsg)
            .fontSize(13)
            .fontColor($r('app.color.media_text_secondary'))
            .textAlign(TextAlign.Center)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('重试')
            .fontSize(13)
            .fontColor($r('app.color.media_text'))
            .backgroundColor(Palette.accentFill())
            .borderRadius(8)
            .padding({ left: 20, right: 20, top: 8, bottom: 8 })
            .margin({ top: 4 })
            .onClick(() => this.loadLiveContent())
        }
        .alignItems(HorizontalAlign.Center)
        .padding({ left: 24, right: 24 })
      }

      if (this.portraitControlsVisible) {
      // 顶部：台名 + 画面比例切换
      Column() {
        Row() {
          Text(this.channelName)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.media_text'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          Row() {
            SymbolGlyph($r('sys.symbol.aspect_ratio'))
              .fontSize(18)
              .fontColor([$r('app.color.media_text')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(34)
          .height(34)
          .borderRadius(10)
          .backgroundColor($r('app.color.media_overlay'))
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
          .margin({ left: 8 })
          .accessibilityDescription('画面比例')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .onClick(() => this.cycleScaleMode())
        }
        .width('100%')
        .padding({ left: 12, right: 10, top: 10 })
        .alignItems(VerticalAlign.Center)
        .hitTestBehavior(HitTestMode.Transparent)
        Blank()
      }
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.Transparent)

      // 左侧：全屏横屏
      Row() {
        Row() {
          SymbolGlyph($r('sys.symbol.fullscreen'))
            .fontSize(22)
            .fontColor([$r('app.color.media_text')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(44)
        .height(44)
        .borderRadius(22)
        .backgroundColor($r('app.color.media_overlay'))
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription('全屏横屏')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { this.toggleFullscreen(); })
        Blank()
      }
      .width('100%')
      .height('100%')
      .padding({ left: 12 })
      .alignItems(VerticalAlign.Center)
      .hitTestBehavior(HitTestMode.Transparent)

      // 中间：播放 / 暂停
      Column() {
        Row() {
          SymbolGlyph(this.isPlaying ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'))
            .fontSize(54)
            .fontColor([$r('app.color.media_text')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(72)
        .height(72)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription(this.isPlaying ? '暂停' : '播放')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => this.togglePlay())
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .hitTestBehavior(HitTestMode.Transparent)

      // 右侧：截图
      Row() {
        Blank()
        Row() {
          SymbolGlyph($r('sys.symbol.camera'))
            .fontSize(22)
            .fontColor([$r('app.color.media_text')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(44)
        .height(44)
        .borderRadius(22)
        .backgroundColor($r('app.color.media_overlay'))
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription('截图')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => this.takeLiveScreenshot())
      }
      .width('100%')
      .height('100%')
      .padding({ right: 10 })
      .alignItems(VerticalAlign.Center)
      .hitTestBehavior(HitTestMode.Transparent)

      // 右下：直播设置
      Column() {
        Row() {
          SymbolGlyph($r('sys.symbol.gearshape'))
            .fontSize(22)
            .fontColor([$r('app.color.media_text')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(44)
        .height(44)
        .borderRadius(22)
        .backgroundColor($r('app.color.media_overlay'))
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription('直播设置')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => this.openLiveSettings())
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.End)
      .alignItems(HorizontalAlign.End)
      .padding({ right: 10, bottom: 10 })
      .hitTestBehavior(HitTestMode.Transparent)
      }
    }
    .id('live_video_box')
    .width('100%')
    .aspectRatio(16 / 9)
    .backgroundColor($r('app.color.media_background'))
    .clip(true)
    .onAreaChange((_o: Area, n: Area) => {
      this.containerW = n.width as number;
      this.containerH = n.height as number;
    })
    .gesture(
      GestureGroup(GestureMode.Parallel,
        TapGesture({ count: 2 })
          .onAction((_e: GestureEvent): void => { this.onLiveDoubleClick(); }),
        TapGesture({ count: 1 })
          .onAction((_e: GestureEvent): void => { this.onLiveClick(); }),
        PanGesture({ direction: PanDirection.Vertical, distance: 8 })
          .onActionStart((e: GestureEvent): void => { this.onVerticalPanStart(e.fingerList[0]?.localX ?? 0, e.fingerList[0]?.localY ?? -1); })
          .onActionUpdate((e: GestureEvent): void => { this.onVerticalPanUpdate(e.offsetY); })
          .onActionEnd((_e: GestureEvent): void => { if (this.panAxis === 'v') { this.panAxis = ''; this.lastPanEndTime = Date.now(); } })
          .onActionCancel((): void => { if (this.panAxis === 'v') { this.panAxis = ''; this.lastPanEndTime = Date.now(); } })
      )
    )
    .onKeyEvent((event: KeyEvent) => { if (event.type === KeyType.Down) { this.handleKeyDown(event.keyCode); } })
  }

  @Builder
  portraitPanel() {
    Column() {
      Row() {
        Row() {
          this.portraitTabItem(0, '分组')
          this.portraitTabItem(1, '频道')
          this.portraitTabItem(2, '节目')
          this.portraitTabItem(3, this.getLineTabLabel())
        }
        .width('100%')
        .height(44)
        .padding(4)
        .backgroundColor($r('app.color.comp_background_chip'))
        .borderRadius(22)
      }
      .width('100%')
      .padding({ left: 12 + this.leftSafe, right: 12 + this.rightSafe, top: 10, bottom: 8 })

      if (this.portraitTab === 0) {
        this.portraitGroupList()
      } else if (this.portraitTab === 1) {
        this.portraitChannelList()
      } else if (this.portraitTab === 2) {
        this.portraitProgramList()
      } else {
        this.portraitLineList()
      }
    }
    .width('100%')
    .layoutWeight(1)
    .backgroundColor(Palette.bg(this.isDark))
  }

  @Builder
  portraitTabItem(index: number, label: string) {
    Row() {
      Text(label)
        .fontSize(14)
        .fontWeight(this.portraitTab === index ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.portraitTab === index ? Palette.textPrimary(this.isDark) : Palette.textSecondary(this.isDark))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .layoutWeight(1)
    .height(36)
    .borderRadius(18)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .backgroundColor(this.portraitTab === index ? Palette.surface(this.isDark) : $r('app.color.transparent'))
    .accessibilityDescription(label)
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .onClick(() => this.onPortraitTabClick(index))
  }

  @Builder
  portraitGroupList() {
    List() {
      ForEach(this.groupList, (group: LiveChannelGroup, gIndex: number) => {
        ListItem() {
          Row() {
            Text(group.groupName)
              .fontSize(15)
              .fontWeight(gIndex === this.browsingGroupIndex ? FontWeight.Bold : FontWeight.Normal)
              .fontColor(gIndex === this.browsingGroupIndex ? Palette.accent() : Palette.textPrimary(this.isDark))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            if (gIndex === this.browsingGroupIndex) {
              SymbolGlyph($r('sys.symbol.checkmark'))
                .fontSize(18)
                .fontColor([Palette.accent()])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .margin({ left: 8 })
            }
          }
          .width('100%')
          .height(52)
          .padding({ left: 16 + this.leftSafe, right: 16 + this.rightSafe })
          .alignItems(VerticalAlign.Center)
          .backgroundColor(gIndex === this.browsingGroupIndex ? $r('app.color.comp_background_chip') : $r('app.color.transparent'))
          .onClick(() => this.onPortraitGroupClick(gIndex))
        }
      }, (group: LiveChannelGroup, gIndex: number): string => 'pg_' + gIndex + '_' + group.groupName)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .divider({ strokeWidth: 0.5, color: Palette.border(this.isDark), startMargin: 16, endMargin: 16 })
    .edgeEffect(EdgeEffect.Spring)
    .padding({ bottom: this.bottomSafe })
  }

  @Builder
  portraitChannelList() {
    List() {
      LazyForEach(this.channelDS,
        (item: LiveChannelItem, idx: number) => {
          ListItem() {
            Row() {
              Stack() {
                if (this.resolveChannelLogo(item).length > 0) {
                  Image(this.resolveChannelLogo(item))
                    .width(56)
                    .height(40)
                    .objectFit(ImageFit.Contain)
                } else {
                  Text(this.getChannelBadge(item.channelName))
                    .fontSize(10)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Palette.textSecondary(this.isDark))
                    .maxLines(1)
                }
              }
              .width(56)
              .height(40)
              .borderRadius(8)
              .backgroundColor($r('app.color.comp_background_elevated'))
              .alignContent(Alignment.Center)
              .clip(true)
              .margin({ right: 12 })

              Column() {
                Text(item.channelName)
                  .fontSize(16)
                  .fontWeight(FontWeight.Bold)
                  .fontColor((this.browsingGroupIndex === this.currentGroupIndex && idx === this.currentChannelIndex) ? Palette.accent() : Palette.textPrimary(this.isDark))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(this.getChannelNowTitle(item))
                  .fontSize(12)
                  .fontColor(Palette.textSecondary(this.isDark))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .margin({ top: 2 })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              if (this.getChannelNowEnd(item).length > 0) {
                Text(this.getChannelNowEnd(item) + ' 结束')
                  .fontSize(12)
                  .fontColor(Palette.textTertiary(this.isDark))
                  .margin({ left: 8 })
              }
            }
            .width('100%')
            .padding({ left: 16 + this.leftSafe, right: 16 + this.rightSafe, top: 12, bottom: 12 })
            .alignItems(VerticalAlign.Center)
            .backgroundColor((this.browsingGroupIndex === this.currentGroupIndex && idx === this.currentChannelIndex) ? $r('app.color.comp_background_chip') : $r('app.color.transparent'))
            .onClick(() => this.onPortraitChannelClick(idx))
          }
        }, (item: LiveChannelItem, idx: number): string => 'plc_' + this.browsingGroupIndex + '_' + idx + '_' + item.channelName + '_' + this.getChannelNowTitle(item))
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .divider({ strokeWidth: 0.5, color: Palette.border(this.isDark), startMargin: 84, endMargin: 16 })
    .edgeEffect(EdgeEffect.Spring)
    .padding({ bottom: this.bottomSafe })
  }

  @Builder
  portraitProgramList() {
    if (this.getCurrentEpgList().length === 0) {
      Column({ space: 6 }) {
        Text('暂无节目单')
          .fontSize(15)
          .fontColor(Palette.textSecondary(this.isDark))
        Text('未匹配到当前频道的 EPG 节目源')
          .fontSize(12)
          .fontColor(Palette.textTertiary(this.isDark))
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
    } else {
      List({ scroller: this.portraitProgramScroller }) {
        ForEach(this.getCurrentEpgList(), (epg: EpgInfo, index: number) => {
          ListItem() {
            Row() {
              Text(epg.startStr + '-' + epg.endStr)
                .fontSize(12)
                .fontColor(this.isNowEpg(epg) ? Palette.accent() : Palette.textSecondary(this.isDark))
                .width(88)
              Text(epg.title)
                .fontSize(15)
                .fontWeight(this.isNowEpg(epg) ? FontWeight.Bold : FontWeight.Normal)
                .fontColor(this.isNowEpg(epg) ? Palette.accent() : Palette.textPrimary(this.isDark))
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              if (this.isNowEpg(epg)) {
                Text('直播中')
                  .fontSize(11)
                  .fontColor($r('app.color.font_on_brand'))
                  .backgroundColor(Palette.accentFill())
                  .borderRadius(4)
                  .padding({ left: 5, right: 5, top: 2, bottom: 2 })
                  .margin({ left: 8 })
              }
            }
            .width('100%')
            .padding({ left: 16 + this.leftSafe, right: 16 + this.rightSafe, top: 12, bottom: 12 })
            .alignItems(VerticalAlign.Center)
            .backgroundColor(this.isNowEpg(epg) ? $r('app.color.interactive_select') : $r('app.color.transparent'))
          }
        }, (epg: EpgInfo, index: number): string => 'pe_' + index + '_' + epg.startStr + '_' + epg.title)
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .divider({ strokeWidth: 0.5, color: Palette.border(this.isDark), startMargin: 16, endMargin: 16 })
      .edgeEffect(EdgeEffect.Spring)
      .padding({ bottom: this.bottomSafe })
    }
  }

  @Builder
  portraitLineList() {
    List() {
      ForEach(this.getLineUrls(), (url: string, idx: number) => {
        ListItem() {
          Row() {
            SymbolGlyph(idx === this.sourceIndex ? $r('sys.symbol.checkmark_circle_fill') : $r('sys.symbol.circle'))
              .fontSize(20)
              .fontColor([idx === this.sourceIndex ? Palette.accent() : Palette.textSecondary(this.isDark)])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .margin({ right: 10 })
            Column() {
              Text(this.getLineName(idx))
                .fontSize(15)
                .fontWeight(idx === this.sourceIndex ? FontWeight.Bold : FontWeight.Normal)
                .fontColor(idx === this.sourceIndex ? Palette.accent() : Palette.textPrimary(this.isDark))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(idx === this.sourceIndex ? '当前线路' : '点击切换')
                .fontSize(12)
                .fontColor(Palette.textSecondary(this.isDark))
                .margin({ top: 2 })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
          }
          .width('100%')
          .padding({ left: 16 + this.leftSafe, right: 16 + this.rightSafe, top: 12, bottom: 12 })
          .alignItems(VerticalAlign.Center)
          .onClick(() => this.selectSource(idx))
        }
      }, (url: string, idx: number): string => 'pll_' + idx + '_' + url)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .divider({ strokeWidth: 0.5, color: Palette.border(this.isDark), startMargin: 16, endMargin: 16 })
    .edgeEffect(EdgeEffect.Spring)
    .padding({ bottom: this.bottomSafe })
  }

  // ==================== 横屏悬浮控制层 ====================

  /** 锁屏（锁定横屏）状态：只显示右侧解锁按钮，避免误触其它控制项 */
  @Builder
  landscapeLockOverlay() {
    Row() {
      Blank()
      Row() {
        SymbolGlyph($r('sys.symbol.lock'))
          .fontSize(22)
          .fontColor([$r('app.color.media_text')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(48)
      .height(48)
      .borderRadius(24)
      .backgroundColor($r('app.color.media_overlay'))
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .accessibilityDescription('解锁旋转')
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .onClick(() => { this.toggleOrientationLock(); })
    }
    .width('100%')
    .height('100%')
    .padding({ right: 14 + this.rightSafe })
    .alignItems(VerticalAlign.Center)
    .hitTestBehavior(HitTestMode.Transparent)
  }

  /** 横屏面板宽度：按折叠栏数收缩，展开栏保持原比例宽度 */
  private landscapePanelWidth(): number {
    const full: number = this.containerW > 0 ? this.containerW * 0.7 : 560;
    const stripW: number = 46;
    const groupW: number = 95;
    const channelW: number = 105;
    const programW: number = 100;
    let collapsedCount: number = 0;
    let collapsedWeight: number = 0;
    if (this.groupPanelCollapsed) { collapsedCount++; collapsedWeight += groupW; }
    if (this.channelPanelCollapsed) { collapsedCount++; collapsedWeight += channelW; }
    if (this.programPanelCollapsed) { collapsedCount++; collapsedWeight += programW; }
    if (collapsedCount === 0) { return full; }
    const totalWeight: number = groupW + channelW + programW;
    const width: number = full * (1 - collapsedWeight / totalWeight) + collapsedCount * stripW;
    return Math.max(collapsedCount * stripW, width);
  }

  private setLandscapeSectionCollapsed(section: number, collapsed: boolean): void {
    this.getUIContext()?.animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
      if (section === 0) {
        this.groupPanelCollapsed = collapsed;
      } else if (section === 1) {
        this.channelPanelCollapsed = collapsed;
      } else {
        this.programPanelCollapsed = collapsed;
      }
    });
    if (section === 2 && !collapsed) {
      this.scheduleProgramScrollToNow();
    }
  }

  /** 横屏栏目标题行（右侧收起箭头） */
  @Builder
  landscapeSectionHeader(title: string, section: number) {
    Row() {
      Text(title)
        .fontSize(15)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.media_text'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      SymbolGlyph($r('sys.symbol.chevron_left'))
        .fontSize(16)
        .fontColor([$r('app.color.media_text_secondary')])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .margin({ left: 4 })
    }
    .width('100%')
    .padding({ left: 12, right: 6, top: 8, bottom: 6 })
    .alignItems(VerticalAlign.Center)
    .stateStyles({ pressed: { opacity: 0.6 } })
    .accessibilityDescription('收起' + title)
    .onClick(() => { this.setLandscapeSectionCollapsed(section, true); })
  }

  /** 已收缩的窄条：竖排标题，点击展开 */
  @Builder
  landscapeCollapsedStrip(verticalLabel: string, section: number) {
    Column() {
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(16)
        .fontColor([$r('app.color.media_text_secondary')])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      Text(verticalLabel)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.media_text'))
        .textAlign(TextAlign.Center)
        .lineHeight(18)
        .margin({ top: 6 })
    }
    .width(46)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor($r('app.color.transparent'))
    .border({ width: { right: 0.5 }, color: $r('app.color.media_border') })
    .stateStyles({ pressed: { opacity: 0.6 } })
    .accessibilityDescription('展开' + verticalLabel)
    .onClick(() => { this.setLandscapeSectionCollapsed(section, false); })
  }

  /** 横屏频道菜单：分组 / 频道 / 节目三栏联动，可分别收缩；底色与点播选集侧栏一致 */
  @Builder
  landscapeChannelPanel() {
    Row() {
      // 第一栏：频道分组
      if (this.groupPanelCollapsed) {
        this.landscapeCollapsedStrip('分\n组', 0)
      } else {
        Column() {
          this.landscapeSectionHeader('频道分组', 0)
          List() {
            ForEach(this.groupList, (group: LiveChannelGroup, gIndex: number) => {
              ListItem() {
                Row() {
                  Text(group.groupName)
                    .fontSize(13)
                    .fontWeight(gIndex === this.browsingGroupIndex ? FontWeight.Bold : FontWeight.Normal)
                    .fontColor(gIndex === this.browsingGroupIndex ? $r('app.color.font_on_brand') : $r('app.color.media_text'))
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  Text(String(group.liveChannelItems.length) + '个频道')
                    .fontSize(10)
                    .fontColor(gIndex === this.browsingGroupIndex ? $r('app.color.font_on_brand') : $r('app.color.media_text_tertiary'))
                    .margin({ left: 4 })
                }
                .width('100%')
                .padding({ left: 12, right: 8, top: 10, bottom: 10 })
                .alignItems(VerticalAlign.Center)
                .backgroundColor(gIndex === this.browsingGroupIndex ? Palette.accentFill() : $r('app.color.transparent'))
                .onClick(() => this.onGroupClick(gIndex))
              }
            }, (group: LiveChannelGroup, gIndex: number): string => 'lg_' + gIndex + '_' + group.groupName)
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .divider({ strokeWidth: 0.5, color: $r('app.color.media_border'), startMargin: 10, endMargin: 10 })
          .edgeEffect(EdgeEffect.Spring)
        }
        .layoutWeight(95)
        .height('100%')
        .backgroundColor($r('app.color.transparent'))
        .border({ width: { right: 0.5 }, color: $r('app.color.media_border') })
      }

      // 第二栏：当前分组频道（含台标与当前节目）
      if (this.channelPanelCollapsed) {
        this.landscapeCollapsedStrip('频\n道', 1)
      } else {
        Column() {
          this.landscapeSectionHeader(this.getBrowsingGroup()?.groupName ?? '频道', 1)
          List() {
            ForEach(this.getBrowsingChannels(), (item: LiveChannelItem, idx: number) => {
              ListItem() {
                Row() {
                  Stack() {
                    if (this.resolveChannelLogo(item).length > 0) {
                      Image(this.resolveChannelLogo(item))
                        .width(44)
                        .height(32)
                        .objectFit(ImageFit.Contain)
                    } else {
                      Text(this.getChannelBadge(item.channelName))
                        .fontSize(9)
                        .fontWeight(FontWeight.Bold)
                        .fontColor($r('app.color.media_text_secondary'))
                        .maxLines(1)
                    }
                  }
                  .width(44)
                  .height(32)
                  .borderRadius(6)
                  .backgroundColor($r('app.color.media_overlay_light'))
                  .alignContent(Alignment.Center)
                  .clip(true)
                  .margin({ right: 8 })

                  Column() {
                    Text(item.channelName)
                      .fontSize(13)
                      .fontWeight((this.browsingGroupIndex === this.currentGroupIndex && idx === this.currentChannelIndex) ? FontWeight.Bold : FontWeight.Normal)
                      .fontColor((this.browsingGroupIndex === this.currentGroupIndex && idx === this.currentChannelIndex) ? $r('app.color.media_selected') : $r('app.color.media_text'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(this.getChannelNowTitle(item))
                      .fontSize(10)
                      .fontColor($r('app.color.media_text_tertiary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .margin({ top: 1 })
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                }
                .width('100%')
                .padding({ left: 12, right: 8, top: 8, bottom: 8 })
                .alignItems(VerticalAlign.Center)
                .backgroundColor((this.browsingGroupIndex === this.currentGroupIndex && idx === this.currentChannelIndex) ? $r('app.color.media_overlay') : $r('app.color.transparent'))
                .onClick(() => this.onPortraitChannelClick(idx))
              }
            }, (item: LiveChannelItem, idx: number): string => 'lmc_' + this.browsingGroupIndex + '_' + idx + '_' + item.channelName + '_' + this.getChannelNowTitle(item))
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .divider({ strokeWidth: 0.5, color: $r('app.color.media_border'), startMargin: 60, endMargin: 10 })
          .edgeEffect(EdgeEffect.Spring)
        }
        .layoutWeight(105)
        .height('100%')
        .backgroundColor($r('app.color.transparent'))
        .border({ width: { right: 0.5 }, color: $r('app.color.media_border') })
      }

      // 第三栏：当前频道节目单（随换台联动刷新）
      if (this.programPanelCollapsed) {
        this.landscapeCollapsedStrip('节\n目', 2)
      } else {
        Column() {
          this.landscapeSectionHeader('节目单', 2)
          if (this.getCurrentEpgList().length === 0) {
            Column({ space: 4 }) {
              Text('暂无节目单')
                .fontSize(13)
                .fontColor($r('app.color.media_text_secondary'))
              Text('当前频道未匹配到 EPG')
                .fontSize(10)
                .fontColor($r('app.color.media_text_tertiary'))
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          } else {
            List({ scroller: this.landscapeProgramScroller }) {
              ForEach(this.getCurrentEpgList(), (epg: EpgInfo, index: number) => {
                ListItem() {
                  Column() {
                    Row() {
                      Text(epg.startStr + '-' + epg.endStr)
                        .fontSize(10)
                        .fontColor(this.isNowEpg(epg) ? $r('app.color.media_selected') : $r('app.color.media_text_tertiary'))
                      if (this.isNowEpg(epg)) {
                        Text('直播中')
                          .fontSize(9)
                          .fontColor($r('app.color.font_on_brand'))
                          .backgroundColor(Palette.accentFill())
                          .borderRadius(3)
                          .padding({ left: 4, right: 4, top: 1, bottom: 1 })
                          .margin({ left: 4 })
                      }
                    }
                    .width('100%')
                    Text(epg.title)
                      .fontSize(12)
                      .fontWeight(this.isNowEpg(epg) ? FontWeight.Bold : FontWeight.Normal)
                      .fontColor(this.isNowEpg(epg) ? $r('app.color.media_selected') : $r('app.color.media_text'))
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .margin({ top: 2 })
                  }
                  .width('100%')
                  .padding({ left: 12, right: 8, top: 8, bottom: 8 })
                  .alignItems(HorizontalAlign.Start)
                  .backgroundColor(this.isNowEpg(epg) ? $r('app.color.media_overlay') : $r('app.color.transparent'))
                }
              }, (epg: EpgInfo, index: number): string => 'lme_' + index + '_' + epg.startStr + '_' + epg.title)
            }
            .width('100%')
            .layoutWeight(1)
            .scrollBar(BarState.Off)
            .divider({ strokeWidth: 0.5, color: $r('app.color.media_border'), startMargin: 10, endMargin: 10 })
            .edgeEffect(EdgeEffect.Spring)
          }
        }
        .layoutWeight(100)
        .height('100%')
        .backgroundColor($r('app.color.transparent'))
      }
    }
    .width(this.landscapePanelWidth())
    .height('100%')
    .padding({ top: this.topSafe, bottom: this.bottomSafe })
    .backgroundColor($r('app.color.media_panel'))
    .linearGradient({
      angle: 90,
      colors: [[$r('app.color.transparent'), 0.0], [$r('app.color.media_gradient_start'), 0.45], [$r('app.color.media_side_scrim_2'), 0.85], [$r('app.color.media_side_scrim_3'), 1.0]]
    })
    .borderRadius({ topRight: 16, bottomRight: 16 })
    .clip(true)
  }

  @Builder
  landscapeOverlay() {
    // 顶部：左上频道名 + 右上投屏/小窗胶囊
    Column() {
      Row() {
        Text(this.channelName.length > 0 ? this.channelName : '直播')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.media_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .margin({ right: 12 })

        Row() {
          Row() {
            AVCastPicker({
              normalColor: ColorHex.white,
              activeColor: this.isDark ? ColorHex.brandDark : ColorHex.brand,
              sessionType: 'video',
              onStateChange: (state: AVCastPickerState): void => {
                if (state === AVCastPickerState.STATE_APPEARING) {
                  this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups(''); });
                  this.castPickerOpen = true;
                  this.showControls = true;
                  if (this.hideTimerId !== -1) { clearTimeout(this.hideTimerId); this.hideTimerId = -1; }
                } else if (state === AVCastPickerState.STATE_DISAPPEARING) {
                  this.castPickerOpen = false;
                  this.showControlsAutoHide();
                }
              }
            })
              .width(24)
              .height(24)
          }
          .width(44)
          .height(44)
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Center)
        }
        .height(48)
        .padding({ left: 2, right: 2 })
        .borderRadius(24)
        .backgroundColor($r('app.color.media_overlay'))
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding({ left: 20 + this.leftSafe, right: 16 + this.rightSafe, top: 10 + this.topSafe })
      .alignItems(VerticalAlign.Center)
      .hitTestBehavior(HitTestMode.Transparent)
      Blank()
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.Transparent)

    // 左侧：频道列表 + 收起全屏
    Row() {
      Column({ space: 10 }) {
        Row() {
          SymbolGlyph($r('sys.symbol.list_bullet_square'))
            .fontSize(22)
            .fontColor([$r('app.color.media_text')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(48)
        .height(48)
        .borderRadius(24)
        .backgroundColor($r('app.color.media_overlay'))
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription('频道列表')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => this.toggleChannelList())

        Row() {
          SymbolGlyph($r('sys.symbol.arrow_down_right_and_arrow_up_left'))
            .fontSize(22)
            .fontColor([$r('app.color.media_text')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(48)
        .height(48)
        .borderRadius(24)
        .backgroundColor($r('app.color.media_overlay'))
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription('退出全屏')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { this.collapseToPortrait(); })
      }
      .alignItems(HorizontalAlign.Center)
      Blank()
    }
    .width('100%')
    .height('100%')
    .padding({ left: 14 + this.leftSafe })
    .alignItems(VerticalAlign.Center)
    .hitTestBehavior(HitTestMode.Transparent)

    // 中间：播放 / 暂停
    Column() {
      Row() {
        SymbolGlyph(this.isPlaying ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'))
          .fontSize(56)
          .fontColor([$r('app.color.media_text')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(76)
      .height(76)
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .accessibilityDescription(this.isPlaying ? '暂停' : '播放')
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .onClick(() => this.togglePlay())
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .hitTestBehavior(HitTestMode.Transparent)

    // 右侧：旋转锁定 + 截图
    Row() {
      Blank()
      Column({ space: 10 }) {
        Row() {
          SymbolGlyph(this.orientationLocked ? $r('sys.symbol.lock') : $r('sys.symbol.lock_open'))
            .fontSize(22)
            .fontColor([$r('app.color.media_text')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(48)
        .height(48)
        .borderRadius(24)
        .backgroundColor($r('app.color.media_overlay'))
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription(this.orientationLocked ? '解锁旋转' : '锁定横屏')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { this.toggleOrientationLock(); })

        Row() {
          SymbolGlyph($r('sys.symbol.camera'))
            .fontSize(22)
            .fontColor([$r('app.color.media_text')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(48)
        .height(48)
        .borderRadius(24)
        .backgroundColor($r('app.color.media_overlay'))
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription('截图')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => this.takeLiveScreenshot())
      }
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .padding({ right: 14 + this.rightSafe })
    .alignItems(VerticalAlign.Center)
    .hitTestBehavior(HitTestMode.Transparent)

    // 左下：线路切换
    Column() {
      Row() {
        Text(this.sourceNum > 0 ? '线路 ' + (this.sourceIndex + 1) + '/' + this.sourceNum : '线路')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.media_text'))
          .maxLines(1)
      }
      .height(40)
      .padding({ left: 18, right: 18 })
      .borderRadius(20)
      .backgroundColor($r('app.color.media_overlay'))
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .accessibilityDescription('切换线路')
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .onClick(() => {
        if (this.sourceNum <= 1) {
          promptAction.showToast({ message: '当前频道只有一条线路', duration: 1200 });
          return;
        }
        this.showLinePicker = true;
      })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.End)
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 16 + this.leftSafe, bottom: 16 + this.bottomSafe })
    .hitTestBehavior(HitTestMode.Transparent)

    // 右下：画面比例 + 设置
    Column() {
      Row() {
        Row() {
          SymbolGlyph($r('sys.symbol.aspect_ratio'))
            .fontSize(22)
            .fontColor([$r('app.color.media_text')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(44)
        .height(44)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription('画面比例')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => this.cycleScaleMode())

        Row() {
          SymbolGlyph($r('sys.symbol.gearshape'))
            .fontSize(22)
            .fontColor([$r('app.color.media_text')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(44)
        .height(44)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .accessibilityDescription('直播设置')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => this.openLiveSettings())
      }
      .height(48)
      .padding({ left: 2, right: 2 })
      .borderRadius(24)
      .backgroundColor($r('app.color.media_overlay'))
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.End)
    .alignItems(HorizontalAlign.End)
    .padding({ right: 16 + this.rightSafe, bottom: 16 + this.bottomSafe })
    .hitTestBehavior(HitTestMode.Transparent)
  }

  @Builder
  liveInfoRow(label: string, value: string) {
    Row() {
      Text(label)
        .fontSize(13)
        .fontColor($r('app.color.media_text_secondary'))
        .width(82)
      Text(value.length > 0 ? value : '-')
        .fontSize(14)
        .fontColor($r('app.color.media_text'))
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  liveSheets() {
    // 选择线路悬浮弹框：从底部控制栏上方弹出，不遮掩画面也不隐藏播放器UI
    if (this.showLinePicker) {
      BottomSheet({
        show: true,
        title: '选择线路',
        sheetHeight: 0,
        mediaStyle: true,
        onClose: () => { this.showLinePicker = false; }
      }) {
        Column() {
          List() {
            LazyForEach(this.lineDS, (url: string, idx: number) => {
              ListItem() {
                Row() {
                  SymbolGlyph($r(idx === this.sourceIndex ? 'sys.symbol.checkmark_circle_fill' : 'sys.symbol.circle'))
                    .fontSize(18)
                    .fontColor([idx === this.sourceIndex ? Palette.accent() : $r('app.color.media_text_secondary')])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .margin({ right: 10 })
                  Text(this.getLineName(idx))
                    .fontSize(14)
                    .fontColor(idx === this.sourceIndex ? Palette.accent() : $r('app.color.media_text'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                .onClick(() => this.selectSource(idx))
              }
            }, (url: string, idx: number): string => 'lp_' + idx)
          }
          .width('100%')
          .scrollBar(BarState.Off)
          .divider({ strokeWidth: 0.5, color: $r('app.color.media_border'), startMargin: 12, endMargin: 12 })
          .constraintSize({ maxHeight: 220 })
          .edgeEffect(EdgeEffect.Spring)
        }
        .width('100%')
      }
    }

    // 超时换线路悬浮弹框：从母菜单上方弹出，无遮罩，保留播放器UI
    if (this.showTimeoutPicker) {
      BottomSheet({
        show: true,
        title: '超时换线路',
        sheetHeight: 0,
        mediaStyle: true,
        onClose: () => { this.showTimeoutPicker = false; }
      }) {
        Column() {
          Row() {
            Text('启用超时换线路')
              .fontSize(14)
              .fontColor($r('app.color.media_text'))
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.timeoutEnabled })
              .systemMaterial(materialFor(GlassScene.FLOATING_PILL))
              .selectedColor(Palette.accentFill())
              .onChange((isOn: boolean): void => { this.setTimeoutEnabled(isOn); })
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 2, bottom: 2 })
          .alignItems(VerticalAlign.Center)

          if (this.timeoutEnabled) {
            Row() {
              ForEach(LIVE_TIMEOUT_OPTIONS, (sec: number, index: number) => {
                Text(sec + 's')
                  .fontSize(14)
                  .fontColor(sec === this.timeoutSec ? Palette.accent() : $r('app.color.media_text_secondary'))
                  .fontWeight(sec === this.timeoutSec ? FontWeight.Bold : FontWeight.Normal)
                  .backgroundColor(sec === this.timeoutSec ? ($r('app.color.media_border')) : ($r('app.color.media_overlay')))
                  .borderRadius(8)
                  .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                  .margin({ right: 4 })
                  .onClick(() => this.setTimeoutSec(sec))
              }, (sec: number, index: number): string => 'tp_' + sec)
            }
            .width('100%')
            .padding({ left: 12, right: 12, bottom: 8 })
            .justifyContent(FlexAlign.Center)
          }
        }
        .width('100%')
      }
    }

    // 切换直播源悬浮弹框：从底部控制栏正上方弹出，无遮罩，保留播放器 UI
    if (this.showLiveSourceDialog) {
      BottomSheet({
        show: true,
        title: '切换直播源',
        sheetHeight: 0,
        mediaStyle: true,
        onClose: () => { this.showLiveSourceDialog = false; }
      }) {
        Column() {
          List() {
            LazyForEach(this.historyDS, (url: string, index: number) => {
              ListItem() {
                Row() {
                  SymbolGlyph($r(url === this.liveUrl ? 'sys.symbol.checkmark_circle_fill' : 'sys.symbol.circle'))
                    .fontSize(18)
                    .fontColor([url === this.liveUrl ? Palette.accent() : $r('app.color.media_text_secondary')])
                    .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                    .margin({ right: 10 })
                  Text(url)
                    .fontSize(14)
                    .fontColor(url === this.liveUrl ? Palette.accent() : $r('app.color.media_text'))
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                }
                .width('100%')
                .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                .onClick(() => { this.switchLiveSource(url); })
              }
            }, (url: string, index: number): string => 'lh_' + index + '_' + url)
          }
          .width('100%')
          .scrollBar(BarState.Off)
          .divider({ strokeWidth: 0.5, color: $r('app.color.media_border'), startMargin: 12, endMargin: 12 })
          .constraintSize({ maxHeight: 260 })
          .edgeEffect(EdgeEffect.Spring)
        }
        .width('100%')
      }
    }

    // 竖屏：直播设置（由画面右下角齿轮打开）
    if (this.showLiveSettings) {
      BottomSheet({
        show: true,
        title: '直播设置',
        sheetHeight: 0,
        mediaStyle: true,
        onClose: () => { this.showLiveSettings = false; }
      }) {
        Column() {
          Row() {
            Text('画面比例')
              .fontSize(14)
              .fontColor($r('app.color.media_text'))
              .layoutWeight(1)
            Text(this.getScaleModeText())
              .fontSize(14)
              .fontColor($r('app.color.media_text_secondary'))
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(18)
              .fontColor([$r('app.color.media_text_secondary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .margin({ left: 4 })
          }
          .width('100%')
          .height(48)
          .padding({ left: 12, right: 12 })
          .alignItems(VerticalAlign.Center)
          .onClick(() => this.cycleScaleMode())

          Row() {
            Text('切换线路')
              .fontSize(14)
              .fontColor($r('app.color.media_text'))
              .layoutWeight(1)
            Text(this.getLineTabLabel())
              .fontSize(14)
              .fontColor($r('app.color.media_text_secondary'))
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(18)
              .fontColor([$r('app.color.media_text_secondary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .margin({ left: 4 })
          }
          .width('100%')
          .height(48)
          .padding({ left: 12, right: 12 })
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            if (this.sourceNum <= 1) {
              promptAction.showToast({ message: '当前频道只有一条线路', duration: 1200 });
              return;
            }
            this.openFromSettings('line');
          })

          Row() {
            Text('超时换线路')
              .fontSize(14)
              .fontColor($r('app.color.media_text'))
              .layoutWeight(1)
            Text(this.timeoutEnabled ? this.timeoutSec + 's' : '关闭')
              .fontSize(14)
              .fontColor($r('app.color.media_text_secondary'))
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(18)
              .fontColor([$r('app.color.media_text_secondary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .margin({ left: 4 })
          }
          .width('100%')
          .height(48)
          .padding({ left: 12, right: 12 })
          .alignItems(VerticalAlign.Center)
          .onClick(() => this.openFromSettings('timeout'))

          Row() {
            Text('切换直播源')
              .fontSize(14)
              .fontColor($r('app.color.media_text'))
              .layoutWeight(1)
            Text(this.liveHistoryList.length > 0 ? this.liveHistoryList.length + ' 个历史源' : '暂无历史源')
              .fontSize(14)
              .fontColor($r('app.color.media_text_secondary'))
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(18)
              .fontColor([$r('app.color.media_text_secondary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .margin({ left: 4 })
          }
          .width('100%')
          .height(48)
          .padding({ left: 12, right: 12 })
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            if (this.liveHistoryList.length === 0) {
              promptAction.showToast({ message: '暂无历史直播源，请在设置中添加', duration: 1500 });
              return;
            }
            this.openFromSettings('source');
          })

          Row() {
            Text(this.windowLandscape ? '退出全屏' : '横屏全屏')
              .fontSize(14)
              .fontColor($r('app.color.media_text'))
              .layoutWeight(1)
            SymbolGlyph(this.windowLandscape ? $r('sys.symbol.arrow_down_right_and_arrow_up_left') : $r('sys.symbol.fullscreen'))
              .fontSize(18)
              .fontColor([$r('app.color.media_text_secondary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width('100%')
          .height(48)
          .padding({ left: 12, right: 12 })
          .alignItems(VerticalAlign.Center)
          .onClick(() => {
            this.showLiveSettings = false;
            if (this.windowLandscape) {
              this.collapseToPortrait();
            } else {
              this.toggleFullscreen();
            }
          })
        }
        .width('100%')
      }
    }

    // 竖屏：直播信息（由顶栏 info 按钮打开）
    if (this.showInfoSheet) {
      BottomSheet({
        show: true,
        title: '直播信息',
        sheetHeight: 0,
        mediaStyle: true,
        onClose: () => { this.showInfoSheet = false; }
      }) {
        Column() {
          this.liveInfoRow('频道', (this.channelNum > 0 ? this.channelName + '（' + this.channelNum + '）' : this.channelName))
          this.liveInfoRow('分组', this.getHeaderSubtitle())
          this.liveInfoRow('当前节目', this.getNowEpgText())
          this.liveInfoRow('线路', this.getCurrentLineText())
          this.liveInfoRow('分辨率', this.getResolutionText())
          this.liveInfoRow('实时网速', this.netSpeed)
          this.liveInfoRow('播放内核', this.getPlayEngineText())
          this.liveInfoRow('画面比例', this.getScaleModeText())
          this.liveInfoRow('直播地址', this.playUrl)
        }
        .width('100%')
      }
    }
  }

  build() {
    Stack() {
      PageNav({ hideTitleBar: true, showBack: false, isDark: this.isDark }) {
          if (this.windowLandscape) {
        Stack({ alignContent: Alignment.Center }) {
          // Full-screen video base layer (AVPlayer + XComponent)
          Stack({ alignContent: Alignment.Center }) {
            if (this.playUrl.length > 0) {
              // 视频层：Column 居中 + 裁剪，配合 getVideoLayerSize() 的 cover/fit
              XComponent({
                id: 'live_surface',
                type: XComponentType.SURFACE,
                controller: this.xComponentController
              })
                .onLoad(() => {
                  try {
                    const id: string = this.xComponentController.getXComponentSurfaceId();
                    hilog.info(DOMAIN, TAG, 'XComponent surfaceId: %{public}s', id);
                    this.surfaceId = id;
                    this.bindSurfaceToPlayer(id);
                  } catch (e) {
                    hilog.error(DOMAIN, TAG, 'getXComponentSurfaceId failed: %{public}s', JSON.stringify(e));
                  }
                })
                .width(this.getVideoLayerSize().w)
                .height(this.getVideoLayerSize().h)
                .onAreaChange((_o: Area, n: Area): void => {
                  const wPx: number = Math.round(vp2px(n.width as number));
                  const hPx: number = Math.round(vp2px(n.height as number));
                  if (wPx > 0 && hPx > 0) {
                    this.liveSurfaceW = wPx;
                    this.liveSurfaceH = hPx;
                    this.pushMpvSurfaceSize(wPx, hPx);
                  }
                })
            }
          }
          .id('live_video_box')
          .width('100%')
          .height('100%')
          .clip(true)
          .backgroundColor($r('app.color.media_background'))
          .onAreaChange((_o: Area, n: Area) => {
            this.containerW = n.width as number;
            this.containerH = n.height as number;
          })
          .gesture(
            GestureGroup(GestureMode.Parallel,
              TapGesture({ count: 2 })
                .onAction((_e: GestureEvent): void => { this.onLiveDoubleClick(); }),
              TapGesture({ count: 1 })
                .onAction((_e: GestureEvent): void => { this.onLiveClick(); }),
              PanGesture({ direction: PanDirection.Vertical, distance: 8 })
                .onActionStart((e: GestureEvent): void => { this.onVerticalPanStart(e.fingerList[0]?.localX ?? 0, e.fingerList[0]?.localY ?? -1); })
                .onActionUpdate((e: GestureEvent): void => { this.onVerticalPanUpdate(e.offsetY); })
                .onActionEnd((_e: GestureEvent): void => { if (this.panAxis === 'v') { this.panAxis = ''; this.lastPanEndTime = Date.now(); } })
                .onActionCancel((): void => { if (this.panAxis === 'v') { this.panAxis = ''; this.lastPanEndTime = Date.now(); } })
            )
          )
          .onKeyEvent((event: KeyEvent) => { if (event.type === KeyType.Down) { this.handleKeyDown(event.keyCode); } })

          // Loading indicator（仅居中 spinner，无文字，与首页/搜索保持一致）
          if (this.loading) {
            Column() {
              LoadingProgress()
                .width(56)
                .height(56)
                .color(Palette.textPrimary(this.isDark))
            }
            .width('100%')
            .height('100%')
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .hitTestBehavior(HitTestMode.None)
            .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
          }

          // Error overlay
          if (this.hasError) {
            Column({ space: 8 }) {
              Text('直播加载失败')
                .fontSize(18)
                .fontColor($r('app.color.warning'))
                .fontWeight(FontWeight.Bold)
              Text(this.errorMsg)
                .fontSize(14)
                .fontColor($r('app.color.media_text_secondary'))
                .textAlign(TextAlign.Center)
                .maxLines(3)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text('重试')
                .fontSize(14)
                .fontColor($r('app.color.media_text'))
                .backgroundColor(Palette.accentFill())
                .borderRadius(8)
                .padding({ left: 24, right: 24, top: 10, bottom: 10 })
                .margin({ top: 12 })
                .onClick(() => this.loadLiveContent())
            }
            .alignItems(HorizontalAlign.Center)
            .width('50%')
          }

          // Channel number input indicator (top-right, shows digits being typed)
          if (this.showChannelNumInput) {
            Text(this.channelNumInput)
              .fontSize(56)
              .fontColor($r('app.color.media_text'))
              .fontWeight(FontWeight.Bold)
              .position({ x: '100%', y: 20 })
              .markAnchor({ x: '100%', y: 0 })
              .margin({ right: 24 })
              .hitTestBehavior(HitTestMode.None)
          }

          // 横屏频道菜单：复用竖屏「分组 / 频道 / 节目 / 线路」四段面板，占屏幕左半
          if (this.showChannelList) {
            Row() {
              this.landscapeChannelPanel()
              // 点击右侧空白区域收起频道菜单
              Column()
                .layoutWeight(1)
                .height('100%')
                .backgroundColor($r('app.color.transparent'))
                .onClick(() => this.toggleChannelList())
            }
            .width('100%')
            .height('100%')
            .alignItems(VerticalAlign.Top)
            .transition(TransitionEffect.asymmetric(
              TransitionEffect.OPACITY.combine(TransitionEffect.translate({ x: -60 })).animation({ duration: 260, curve: Curve.Friction }),
              TransitionEffect.OPACITY.combine(TransitionEffect.translate({ x: -60 })).animation({ duration: 200, curve: Curve.EaseIn })
            ))
          }

          // 横屏悬浮控制层：与竖屏一致的图标化控件，5s 无操作自动隐藏，点画面重新唤出；
          // 锁定横屏后仅保留解锁按钮，其余按钮不渲染、不可操作
          if (!this.showChannelList && this.showControls) {
            if (this.orientationLocked) {
              this.landscapeLockOverlay()
            } else {
              this.landscapeOverlay()
            }
          }

          // 手势反馈 HUD（亮度/音量）- 与 PlayerPage 一致：仅文字，不显示图标
          if (this.showGestureHud) {
            Column() {
              Text(this.gestureHudText)
                .fontSize(16)
                .fontColor($r('app.color.media_text'))
            }
            .padding({ left: 22, right: 22, top: 12, bottom: 12 })
            .backgroundColor($r('app.color.media_overlay_strong'))
            .borderRadius(16)
          }

          this.liveSheets()
        }
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.media_background'))
          } else {
            this.portraitRoot()
          }
      }
    }
    .width('100%')
    .height('100%')  }
}
