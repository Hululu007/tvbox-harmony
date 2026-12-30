/**
 * 播放�?
 * 视频播放、剧集切换、播放进度保�?
 */
import { ColorHex } from '../utils/ColorHex';
import { openMpvPlayer } from '../utils/MpvLaunchHelper';
import { PlaybackTimerBag } from '../utils/PlaybackTimerBag';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor } from '../utils/MaterialSpec';
import { router, PiPWindow } from '@kit.ArkUI';
import { promptAction } from '@kit.ArkUI';
import { pasteboard, BusinessError } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { OrientationManager } from '../utils/OrientationManager';
import { PlayerSystemBars } from '../utils/PlayerSystemBars';
import { VB_LG, VB_MD, VB_SM, VerticalBreakpoint, getTopSafeAreaVp, getTopSafeAreaSync, getBottomSafeAreaVp, getLeftSafeAreaVp, getRightSafeAreaVp, Breakpoint, BP_XS, BP_SM, BP_MD, BP_LG, BP_XL, getBreakpoint, isLandscape, isWide } from '../utils/ScreenAdapter';
import { ResponsiveWindowObserver } from '../utils/ResponsiveWindowObserver';
import { DS, Motion } from '../utils/DesignSystem';
import { display } from '@kit.ArkUI';
import { audio } from '@kit.AudioKit';
import { SourceViewModel } from '../viewmodel/SourceViewModel';
import { VodInfo, VodSeries, VodSeriesFlag, PlayInfo } from '../model/Movie';
import { HistoryRepository, HistoryRecord } from '../data/Database';
import { formatError, httpGet } from '../utils/HttpUtil';
import { media } from '@kit.MediaKit';
import { statistics } from '@kit.NetworkKit';
import { bundleManager } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PanResolver } from '../api/pan/PanResolver';
import { PanPlayItem } from '../api/pan/PanTypes';
import { detectPan, PanHit } from '../util/PanDetector';
import { PanConfig, PanCredential, PanKind, PanCredentialSource } from '../utils/PanConfig';
import { AVCastPicker } from '@kit.AVSessionKit';
import { AVCastPickerState } from '@ohos.multimedia.avCastPickerParam';
import { CastSessionHelper } from '../utils/CastSessionHelper';
import { DanmakuService, DanmakuItem, DEFAULT_DANMAKU_API } from '../utils/DanmakuService';
import { DanmakuView } from '../components/DanmakuView';
import { PlayerProgressControl, PlayerProgressState } from '../components/PlayerProgressControl';
import { PlaybackClock } from '../utils/PlaybackClock';
import { MagnetTaskManager } from '../service/MagnetTaskManager';
import { loadDanmakuPrefs, DanmakuPrefs } from '../utils/PlayerPreferenceLoader';
import { PiPStopWatcher } from '../utils/PiPStopWatcher';
import { PlayerHistorySaver } from '../utils/PlayerHistorySaver';
import { decideSkipSeek, SkipSeekDecision } from '../utils/VideoSkipDecision';
import { SubtitleSession } from '../utils/SubtitleSession';
import { PlaybackManager } from '../utils/PlaybackManager';
import { SeriesDataSource } from '../components/SeriesDataSource';
import { EpisodeSidePanel } from '../components/EpisodeSidePanel';
import { OrientationToggle } from '../components/OrientationToggle';
import { DanmakuToggle } from '../components/DanmakuToggle';
import { PlayerTopBar } from '../components/PlayerTopBar';
import { PlayerErrorState } from '../components/PlayerErrorState';
import { appendCrashLog } from '../utils/CrashLog';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { showPlayerGestureHintOnce } from '../utils/PlayerGestureHint';
import { VideoSkipConfig, loadVideoSkipConfig as loadSkipCfg, saveVideoSkipConfig as saveSkipCfg } from '../utils/VideoSkipConfig';
import { FloatPlayerService, FloatPlayParams, FloatEpisode } from '../utils/FloatPlayerService';
import { registerPanProxy, getLocalProxyServer } from '../util/LocalProxyServer';
import { isUnsafePlaybackUrl, resolvePlaybackUrl } from '../utils/PlaybackUrlResolver';
import fs from '@ohos.file.fs';
import { image } from '@kit.ImageKit';
import { SubtitleService, SubtitleCandidate } from '../utils/SubtitleService';
import { PageNav } from '../components/PageNav';
import { BottomSheet } from '../components/BottomSheet';
import { PlayerTrackOption, buildTrackLabel } from '../model/PlayerTrack';
import { AudioMediaSessionBridge, AudioMediaSessionHooks, AudioMediaPlaybackState } from '../playback/AudioMediaSessionBridge';
import { AudioSessionHolder } from '../playback/AudioSession';
import { isListenVideoEnabled } from '../utils/ListenVideoMode';

interface PlayerParams {
  vodId: string;
  sourceKey: string;
  name: string;
  flag: string;
  epIndex: number;
  epName: string;
  epUrl: string;
  pic?: string;
  resumeMs?: number;
  directUrl?: string;
  directTitle?: string;
  /** 由 mpv 失败页回退拉起时强制使用系统内核，避免再次被默认 mpv 接管 */
  forceSystemEngine?: boolean;
  /** 直链播放时携带的请求头（如 mpv 回退时保留已解析的 headers） */
  directHeaders?: Record<string, string>;
  /** 拉起时继承的播放速度（mpv 回退时保持当前倍速） */
  speed?: number;
}

interface MpvEpisodeParam {
  name: string;
  url: string;
}

interface SizeResult {
  w: number | string;
  h: number | string;
}

const SPEED_OPTIONS: number[] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];
const SCALE_MODES: string[] = ['默认', '拉伸', '平铺'];
const AV_GAIN_PRESETS: string[] = ['原声', '轻柔', '增强', '响亮'];
const AV_AB_LOOP_COUNTS: number[] = [0, 1, 3, 5];
const AV_LOOP_MODES: string[] = ['不循环', '单集循环', '列表循环'];
const AUTO_HIDE_MS: number = 5000;

@Entry
@Component
struct PlayerPage {
  @State vodId: string = '';
  @State sourceKey: string = '';
  @State name: string = '';
  @State flag: string = '';
  @State epIndex: number = 0;
  @State epName: string = '';
  @State epUrl: string = '';
  @State playUrl: string = '';
  /** 源解析结果是需复制的链接/口令（如磁力），而非可播放媒体地址 */
  private copyPayload: boolean = false;
  @State loading: boolean = false;
  @State bufferingHint: boolean = false;
  @State hasError: boolean = false;
  @State engineResolved: boolean = false;
  @State mpvBridge: boolean = false;
  @State errorMsg: string = '';
  @State vodInfo: VodInfo | null = null;
  @State currentFlagIndex: number = 0;
  @State showControls: boolean = true;
  @State screenLocked: boolean = false;
  /** 锁屏状态下锁屏按钮是否可见：锁屏后自动隐藏，再点屏幕重新显示解锁按钮 */
  @State lockButtonVisible: boolean = true;
  @State manualLandscape: boolean = false;
  private avPlayer: media.AVPlayer | null = null;
  private castHelper: CastSessionHelper = new CastSessionHelper();
  private preparing: boolean = false;
  private playStarted: boolean = false;
  /** 小窗进入只触发一次，避免 UI 返回键与硬件返回键重复调用 */
  private floatEnterTriggered: boolean = false;
  private pipController: PiPWindow.PiPController | null = null;
  private pipInited: boolean = false;
  private pipInitializing: boolean = false;
  private pipActive: boolean = false;
  private pipRestoring: boolean = false;
  private pipVideoWidth: number = 0;
  private pipVideoHeight: number = 0;
  private pipStopWatcher: PiPStopWatcher = new PiPStopWatcher();
  private prepRetryCount: number = 0;
  private xComponentController: XComponentController = new XComponentController();
  private surfaceId: string = '';
  @State playHeaders: Map<string, string> = new Map();
  @State panItems: PanPlayItem[] = [];
  private panItemIndex: number = -1;
  private basePlayHeaders: Map<string, string> = new Map();
  @State showResumeDialog: boolean = false;
  @State resumePosition: number = 0;
  // 已看过的集合�?flag|epIndex' 集合，用于详情页/播放器区分已看集�?
  @State watchedEps: Set<string> = new Set<string>();
  // 每集播放进度�?flag|epIndex' �?'position|duration'（ms�?
  @State epProgress: Map<string, string> = new Map<string, string>();
  // 起播时自动跳转的记忆位置(ms)；用户点�?从头播放'后清 0；点�?恢复播放'再恢�?
  @State savedResumeMs: number = 0;
  @State savedResumeEpIndex: number = -1;
  private incomingResumeMs: number = 0;
  private directUrl: string = '';
  private directHeaders: Map<string, string> = new Map<string, string>();
  private forceSystemEngine: boolean = false;
  private incomingSpeed: number = 0;
  private paramPic: string = '';
  @State transCoverOpacity: number = 1;
  @State transCoverVisible: boolean = false;
  @State transCoverPixel: image.PixelMap | null = null;
  private transTimer: number = -1;
  @State restartFromZero: boolean = false;
  private progressSaveTimerId: number = -1;
  private historySaver: PlayerHistorySaver = new PlayerHistorySaver();
  private prefetchedNextKey: string = '';
  private loadingWatchdogId: number = -1;
  private restartRevertTimerId: number = -1;
  @State playbackSpeed: number = 1.0;
  @State showSpeedMenu: boolean = false;
  @State showSkipSettings: boolean = false;
  @State showSubtitleMenu: boolean = false;
  @State showAudioMenu: boolean = false;
  @State showAudioGainMenu: boolean = false;
  @State showInfoPanel: boolean = false;
  @State showAbLoopMenu: boolean = false;
  @State showLoopMenu: boolean = false;
  @State loudnessDb: number = 0;
  @State abLoopA: number = -1;
  @State abLoopB: number = -1;
  @State abLoopCount: number = 0;
  private abLoopPlayed: number = 0;
  private infoRefreshSeq: number = 0;
  @State loopMode: string = '不循环';
  @State shuffleEnabled: boolean = false;
  @State playbackInfoText: string = '';
  @State subtitleLabel: string = '字幕';
  @State subtitleBusy: boolean = false;
  @State subtitleCandidates: SubtitleCandidate[] = [];
  private subtitlePath: string = '';
  private subtitleFd: number = -1;
  /** 用户通过统一开关关闭了所有字幕；同时阻止自动加载本地字幕 */
  @State private subtitleUserDisabled: boolean = false;
  /** 本地磁力 Range 流 + 无音轨/多内嵌字幕已自动跳过内嵌字幕，避免重复提示 */
  private magnetSubtitleSkipApplied: boolean = false;
  private subtitleService: SubtitleService = new SubtitleService();
  @State audioLabel: string = '音轨';
  @State audioTracks: PlayerTrackOption[] = [];
  @State embeddedSubtitleTracks: PlayerTrackOption[] = [];
  private trackRefreshSeq: number = 0;
  /** 用户显式选择的音轨/字幕 id：优先于播放器异步查询，保证再次打开菜单回显当前选中项。'' = 尚未显式选择（按播放器查询结果）；'off' = 显式关闭字幕 */
  private selectedAudioTrackId: string = '';
  private selectedSubtitleTrackId: string = '';
  @State videoSkipEnabled: boolean = false;
  @State videoSkipIntroSec: number = 0;
  @State videoSkipOutroSec: number = 0;
  @State videoSkipIntroMin: number = 0;
  @State videoSkipIntroSecPart: number = 0;
  @State videoSkipOutroMin: number = 0;
  @State videoSkipOutroSecPart: number = 0;
  private skipSaveSeq: number = 0;
  @State isPlaying: boolean = true;
  @State progress: PlayerProgressState = new PlayerProgressState();
  @State danmakuItems: DanmakuItem[] = [];
  private danmakuLoading: boolean = false;

  @State danmakuPlaying: boolean = true;
  @State danmakuEnabled: boolean = false;
  @State danmakuOpacity: number = 1;
  @State danmakuFontSize: number = 25;
  @State danmakuSpeed: number = 1;
  @State danmakuArea: number = 0.75;
  @State danmakuRandomColor: boolean = false;
  @State duration: number = 0;

  @State isSeeking: boolean = false;
  @State netSpeed: string = '0KB/s';
  @State showNetSpeed: boolean = true;
  @State videoWidth: number = 0;
  @State videoHeight: number = 0;
  @State sysTime: string = '';
  @State scaleModeIndex: number = 0;
  @State containerW: number = 0;
  @State containerH: number = 0;
  @State topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @State bottomSafe: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State leftSafe: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightSafe: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  @State screenBrightness: number = 0.5;
  @State sysVolume: number = 0;
  @State sysMaxVolume: number = 15;
  @State playerVolume: number = 1;
  @State showGestureHud: boolean = false;
  @State gestureHudIcon: string = '';
  @State gestureHudText: string = '';
  private gestureIsLeft: boolean = false;
  private panAxis: string = '';
  private gestureStartBrightness: number = 0.5;
  private gestureStartVolume: number = 1.0;
  private pendingVolume: number = -1;
  private volumeSetInFlight: boolean = false;
  private volumeQueued: number = -1;
  private volumeCb: ((e: audio.VolumeEvent) => void) | null = null;
  private gestureHudTimer: number = -1;
  private surfaceTimerId: number = -1;
  private lastDoubleTapTime: number = 0;
  private lastPanEndTime: number = 0;
  private pendingClickTimerId: number = -1;
  private longPressActive: boolean = false;
  private speedBeforeLongPress: number = 1.0;
  private skipIntroOutro: boolean = false;
  private skipIntroMs: number = 0;
  private skipOutroMs: number = 0;
  private skipIntroDone: boolean = false;
  private skipOutroDone: boolean = false;
  private skipConfigSeq: number = 0;
  private lastSkipSeekAt: number = 0;
  private skipCheckTimerId: number = -1;
  private horizSeeking: boolean = false;
  private gestureStartSeekTime: number = 0;
  private gestureSeekTarget: number = 0;
  @State showEpisodes: boolean = false;
  @StorageProp('isDarkMode') isDark: boolean = true;
  @State castPickerOpen: boolean = false;
  @State bp: Breakpoint = BP_SM;
  @State vbp: VerticalBreakpoint = VB_LG;
  private responsiveObserver = new ResponsiveWindowObserver((bp: Breakpoint, isLand: boolean, vbp: VerticalBreakpoint): void => {
    this.bp = bp;
    this.isLand = isLand;
    this.vbp = vbp;
  });

  @State isLand: boolean = false;
  @State orientationMode: 'system' | 'landscape' | 'portrait' = 'system';
  /** 剧集 LazyForEach 数据源；状态变化时 setData */
  private seriesDS: SeriesDataSource = new SeriesDataSource();
    private foldListener: (s: display.FoldStatus) => void = (_s: display.FoldStatus): void => { this.displayListener(0); };
  private displayListener: (id: number) => void = (id: number) => { this.isLand = isLandscape(); };
  private hideTimerId: number = -1;
  private lockHideTimerId: number = -1;
  private netTimerId: number = -1;
  private lastRxBytes: number = -1;
  private appUid: number = -1;
  private errorRetryCount: number = 0;
  private mpvFallbackTried: boolean = false;
  private maxRetryCount: number = 3;
  private playbackStartTime: number = 0;
  private hasActuallyPlayed: boolean = false;
  private isRetrying: boolean = false;
  private autoSwitchTriedFlags: Set<string> = new Set<string>();
  private lastRetryAt: number = 0;
  private pendingSeek: number = -1;
  private retryResetTimerId: number = -1;
  private seekBufferingTimerId: number = -1;
  private seekBufferTargetMs: number = 0;
  private bgResumeMs: number = 0;
  private pausedForBackground: boolean = false;
  private listenBgActive: boolean = false;
  private listenLastSyncAt: number = 0;
  private listenCoverUrl: string = '';
  private listenQueueKey: string = '';
  private winInstance: window.Window | null = null;
  /** avoidAreaChange 回调引用：匿名回调无法 off，会导致监听随进出页面累积并钉住整个页面实例 */
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;
  /** 注册监听时用的窗口实例，供 aboutToDisappear 里 off 用 */
  private avoidWin: window.Window | null = null;
  /** 亮度手势用的窗口缓存：每帧 getLastWindow + IPC 太贵，且退出时必须复位亮度 */
  private brightWin: window.Window | null = null;
  /** 是否动过亮度（动过才需要在退出时复位，否则会把用户原设置改成 -1 语义） */
  private brightTouched: boolean = false;
  /**
   * app-background / app-foreground 的回调引用。
   * off 时必须带上自己的回调 —— 不带会把同一个 context 上其他页面注册的
   * 同名监听一起清掉（与下面 volumeChange 的处理是同一个道理）。
   */
  private appBgCb: (() => void) | null = null;
  private appFgCb: (() => void) | null = null;
  private disposed: boolean = false;
  private pageVisible: boolean = true;
  private playRequestSeq: number = 0;
  private initPlayerPromise: Promise<void> | null = null;
  private windowEventCb: ((event: window.WindowEventType) => void) | null = null;
  private timerBag: PlaybackTimerBag = new PlaybackTimerBag();
  private floatPauseFallbackId: number = -1;
  private lastUiTickAt: number = 0;
  private netReadInFlight: boolean = false;
  private lastNetReadAt: number = 0;

  private applyDanmakuPrefs(p: DanmakuPrefs): void {
    this.danmakuEnabled = p.enabled;
    this.danmakuOpacity = p.opacity;
    this.danmakuFontSize = p.fontSize;
    this.danmakuRandomColor = p.randomColor;
    this.danmakuSpeed = p.speed;
    this.danmakuArea = p.area;
  }

  private scheduleTimer(fn: () => void, delay: number): number {
    return this.timerBag.schedule(fn, delay);
  }

  private clearPendingTimers(): void {
    this.timerBag.clear();
  }



  async aboutToAppear() {
    this.disposed = false;
    PlaybackClock.reset();
    this.timerBag.reset();
    this.pageVisible = true;
    this.loadPlaybackModePrefs();
    showPlayerGestureHintOnce();
    try { this.responsiveObserver.attach(this.getUIContext().getHostContext() as common.UIAbilityContext); } catch (_eResp) {}
    AppStorage.setOrCreate<boolean>('pipSuppressed', false);
    this.startPipStopWatcher();
    const params = router.getParams() as PlayerParams;
    if (params) {
      this.vodId = params.vodId;
      this.sourceKey = params.sourceKey;
      this.name = params.name;
      this.flag = params.flag;
      this.epIndex = params.epIndex;
      this.epName = params.epName;
      this.epUrl = params.epUrl;
      this.incomingResumeMs = params.resumeMs !== undefined ? params.resumeMs : 0;
      this.paramPic = params.pic !== undefined ? params.pic : '';
      this.directUrl = params.directUrl !== undefined ? params.directUrl : '';
      this.forceSystemEngine = params.forceSystemEngine === true;
      this.incomingSpeed = params.speed !== undefined && params.speed > 0 ? params.speed : 0;
      this.directHeaders = new Map<string, string>();
      if (params.directHeaders !== undefined) {
        const record: Record<string, string> = params.directHeaders;
        Object.keys(record).forEach((key: string): void => { this.directHeaders.set(key, record[key]); });
      }
      this.transCoverPixel = this.loadCachedCover(this.coverPicUrl());
      this.startCoverTransition();
      if (this.directUrl.length > 0) {
        this.name = params.directTitle !== undefined ? params.directTitle : this.name;
        this.playUrl = this.directUrl;
        this.epName = this.epName.length > 0 ? this.epName : (params.directTitle === undefined ? '预告片' : '');
      }
    }
    const engine: string = this.forceSystemEngine
      ? '系统内核'
      : await PreferencesUtil.get('player_engine', 'mpv 内核');
    this.mpvBridge = engine === 'mpv 内核';
    this.engineResolved = true;
    if (this.mpvBridge) {
      // 不创建 AVPlayer、不渲染播放器 UI：只解析播放地址后直接切到 mpv
      this.castHelper.ensure(this.getUIContext().getHostContext() as common.UIAbilityContext).catch((): void => {});
      // 走 mpv 桥接前也必须隐藏主窗口状态栏：从画中画/悬浮窗返回全屏时会重建本页
      this.hideSystemBars();
      this.loadDetail();
      this.loadPlayUrl();
      return;
    }
    this.initNormalPlayer();
  }

  private initNormalPlayer(): void {
    this.updateSysTime();
    this.showNetSpeed = PreferencesUtil.getBoolSync('show_net_speed', true);
    this.startNetSpeedTimer();
    this.initSafeArea();
    this.applyPlayOrientation();
    this.hideSystemBars();
    this.keepScreenOn(true);
    this.isLand = isLandscape();
    try { display.on('change', this.displayListener); display.on('foldStatusChange', this.foldListener); } catch (_e) {}
    this.initSystemVolume();
    const initPromise: Promise<void> = this.initAVPlayer();
    if (this.skipCheckTimerId === -1) {
      this.skipCheckTimerId = setInterval((): void => {
        if (this.isPlaying) { this.applySkipIntroOutro(this.progress.currentMs); }
      }, 500);
    }
    loadDanmakuPrefs().then((p: DanmakuPrefs): void => { this.applyDanmakuPrefs(p); }).catch((): void => {});
    const savedSpeed: number = this.incomingSpeed > 0
      ? this.incomingSpeed
      : (Number(PreferencesUtil.getSync('default_play_speed', '1')) || 1);
    this.playbackSpeed = savedSpeed;
    this.setPlayerSpeed(savedSpeed);
    this.castHelper.ensure(this.getUIContext().getHostContext() as common.UIAbilityContext).then((): void => { this.updateCastMetadata(); });
    this.loadDetail();
    // 先恢复历史进度再解析/起播，避免 onPrepared 早于 checkResume 导致续播位置丢失
    const loadAfterInit = (): void => {
      initPromise.then((): void => {
        if (!this.disposed && this.avPlayer) { this.loadPlayUrl(); }
      }).catch((): void => {
        if (!this.disposed && this.avPlayer) { this.loadPlayUrl(); }
      });
    };
    this.checkResume().then((): void => { loadAfterInit(); }).catch((): void => { loadAfterInit(); });
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.appBgCb = (): void => { this.onPageHide(); };
    this.appFgCb = (): void => { this.onPageShow(); };
    ctx.eventHub.on('app-background', this.appBgCb);
    ctx.eventHub.on('app-foreground', this.appFgCb);
    PlaybackManager.setCallbacks((): void => { this.onPageHide(); }, (): void => { this.onPageShow(); });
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
      hilog.warn(0x0001, 'YSC', 'initSystemVolume failed: %{public}s', JSON.stringify(e) ?? '');
    }
  }

  private setSystemVolume(level: number): void {
    if (this.sysMaxVolume <= 0) return;
    const clamped: number = level < 0 ? 0 : (level > this.sysMaxVolume ? this.sysMaxVolume : level);
    if (clamped === this.sysVolume) return;
    try {
      const am = audio.getAudioManager();
      am.setVolume(audio.AudioVolumeType.MEDIA, clamped).catch((e: Object): void => {
        hilog.warn(0x0001, 'YSC', 'setSystemVolume failed: %{public}s', JSON.stringify(e) ?? '');
      });
      this.sysVolume = clamped;
    } catch (e) {
      hilog.warn(0x0001, 'YSC', 'setSystemVolume failed: %{public}s', JSON.stringify(e) ?? '');
    }
  }

  private toggleScreenLock(): void {
    this.screenLocked = !this.screenLocked;
    if (this.screenLocked) {
      this.showControls = false;
      this.closeOtherPopups('');
      if (this.hideTimerId !== -1) {
        clearTimeout(this.hideTimerId);
        this.hideTimerId = -1;
      }
      // 锁屏后锁屏按钮短暂展示后自动隐藏；再次点击屏幕重新显示解锁按钮
      this.showLockButtonAutoHide();
    } else {
      this.clearLockButtonTimer();
      this.lockButtonVisible = true;
      this.showControlsAutoHide();
    }
    this.showGestureFeedback('', this.screenLocked ? '已锁定屏幕' : '已解锁屏幕');
  }

  private async toggleOrientation(): Promise<void> {
    const modes: ('system' | 'portrait' | 'landscape')[] = ['portrait', 'landscape', 'system'];
    const next: 'system' | 'portrait' | 'landscape' = modes[(modes.indexOf(this.orientationMode) + 1) % modes.length];
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // 播放器方向切换只作用于当前窗口，不改写「设置-通用」的全局方向偏好
      await OrientationManager.applyWindowMode(ctx, next);
      this.orientationMode = next;
      this.isLand = next === 'landscape' || (next === 'system' && isLandscape());
      this.manualLandscape = (next === 'landscape');
      this.showGestureFeedback('', next === 'portrait' ? '已强制竖屏' : next === 'landscape' ? '已强制横屏' : '已自适应横竖屏');
    } catch (e) {
      hilog.error(0x0001, 'YSC', 'toggleOrientation failed: %{public}s', JSON.stringify(e));
    }
  }

  // 播放页不再强制横屏：按用户在「横竖屏设置」里的选择应用，默认「跟随系统」随屏幕旋转变化
  private episodeColumns(): number {
    if (this.bp === BP_XS) return 2;
    if (this.bp === BP_SM) return 3;
    if (this.bp === BP_MD) return 4;
    if (this.bp === BP_XL) return 6;
    return 5;
  }

  private async applyPlayOrientation(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const mode = OrientationManager.getSavedMode();
      await OrientationManager.applyWindowMode(ctx, mode);
      this.orientationMode = mode;
      this.manualLandscape = (mode === 'landscape');
      this.topSafe = 0;
      this.leftSafe = 0;
      this.rightSafe = 0;
    } catch (e) {
      hilog.error(0x0001, 'YSC', 'applyPlayOrientation failed: %{public}s', JSON.stringify(e));
    }
  }

  private async hideSystemBars(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      PlayerSystemBars.hideStatus(ctx);
      this.topSafe = 0;
      this.leftSafe = 0;
      this.rightSafe = 0;
    } catch (_e) {}
  }

  private async restoreSystemBars(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      PlayerSystemBars.restore(ctx, this.isDark);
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
    // 动态监听安全区：就�?横竖屏切换时更新，避免控制栏压住状态栏或小白条
    try {
      const win = await window.getLastWindow(ctx);
      this.winInstance = win;
      this.windowEventCb = (event: window.WindowEventType): void => {
        if (this.disposed) { return; }
        if (event === window.WindowEventType.WINDOW_INACTIVE || event === window.WindowEventType.WINDOW_HIDDEN) {
          this.onPageHide();
        } else if (event === window.WindowEventType.WINDOW_ACTIVE || event === window.WindowEventType.WINDOW_SHOWN) {
          this.onPageShow();
        }
      };
      win.on('windowEvent', this.windowEventCb);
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
    } catch (_e) {}
  }

  updateSysTime() {
    const now: Date = new Date();
    const h: number = now.getHours();
    const m: number = now.getMinutes();
    const hStr: string = h < 10 ? '0' + h.toString() : h.toString();
    const mStr: string = m < 10 ? '0' + m.toString() : m.toString();
    this.sysTime = hStr + ':' + mStr;
  }

  private resolveAppUid(): void {
    if (this.appUid >= 0) {
      return;
    }
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      this.appUid = info.appInfo.uid;
      hilog.info(0x0001, 'YSC', 'net speed appUid=%{public}d', this.appUid);
    } catch (e) {
      hilog.error(0x0001, 'YSC', 'resolveAppUid failed: %{public}s', JSON.stringify(e) ?? '');
    }
  }

  private async readRxBytes(): Promise<number> {
    // 优先统计本应�?UID 的下行流量（更精准），失败时回退设备总量
    if (this.appUid >= 0) {
      try {
        return await statistics.getUidRxBytes(this.appUid);
      } catch (e) {
        hilog.warn(0x0001, 'YSC', 'getUidRxBytes failed, fallback: %{public}s', JSON.stringify(e) ?? '');
      }
    }
    return await statistics.getAllRxBytes();
  }

  startNetSpeedTimer(): void {
    this.stopNetSpeedTimer();
    this.lastRxBytes = -1;
    this.netReadInFlight = false;
    this.lastNetReadAt = 0;
    this.resolveAppUid();
    this.netTimerId = setInterval((): void => {
      if (this.disposed || this.netReadInFlight) { return; }
      this.netReadInFlight = true;
      this.updateSysTime();
      const now: number = Date.now();
      this.readRxBytes().then((total: number): void => {
        const elapsed: number = this.lastNetReadAt > 0 ? Math.max(0.2, (now - this.lastNetReadAt) / 1000) : 1;
        this.lastNetReadAt = now;
        if (this.lastRxBytes >= 0 && total >= this.lastRxBytes) {
          const diff: number = total - this.lastRxBytes;
          this.netSpeed = this.formatSpeed(diff / elapsed);
        }
        this.lastRxBytes = total;
        this.netReadInFlight = false;
      }).catch((err: Object): void => {
        this.netReadInFlight = false;
        hilog.warn(0x0001, 'YSC', 'readRxBytes error: %{public}s', JSON.stringify(err) ?? '');
      });
    }, 1000);
  }

  stopNetSpeedTimer(): void {
    if (this.netTimerId !== -1) {
      clearInterval(this.netTimerId);
      this.netTimerId = -1;
    }
  }

  formatSpeed(bytesPerSec: number): string {
    if (bytesPerSec >= 1024 * 1024) {
      return (bytesPerSec / (1024 * 1024)).toFixed(1) + 'MB/s';
    } else if (bytesPerSec >= 1024) {
      return (bytesPerSec / 1024).toFixed(0) + 'KB/s';
    }
    return Math.round(bytesPerSec) + 'B/s';
  }

  aboutToDisappear() {
    this.disposed = true;
    this.pageVisible = false;
    if (this.listenBgActive) {
      this.listenBgActive = false;
      AppStorage.setOrCreate<boolean>('listenVideoBgActive', false);
      AudioMediaSessionBridge.shared().destroy(AudioMediaSessionBridge.TAG_VIDEO_LISTEN).catch((): void => {});
    }
    this.pipStopWatcher.stop();
    this.timerBag.dispose();
    this.playRequestSeq++;
    this.responsiveObserver.detach();
    if (this.subtitleFd >= 0) { try { fs.closeSync(this.subtitleFd); } catch (_e) {} this.subtitleFd = -1; }
    // 亮度必须复位：手势把窗口亮度改成了具体值，不还原的话
    // 返回首页/设置页仍是那个暗度，用户观感就是"应用永久变暗"。
    if (this.brightTouched && this.brightWin) {
      try { this.brightWin.setWindowBrightness(-1).catch((e: Object): void => {}); } catch (_eBr) {}
      this.brightTouched = false;
    }

    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_eOff) {}
      this.avoidCb = null;
      this.avoidWin = null;
    }

    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (this.appBgCb !== null) { ctx.eventHub.off('app-background', this.appBgCb); this.appBgCb = null; }
    if (this.appFgCb !== null) { ctx.eventHub.off('app-foreground', this.appFgCb); this.appFgCb = null; }
    PlaybackManager.setCallbacks(null, null);
    this.pausedForBackground = false;
    if (this.winInstance) {
      if (this.windowEventCb !== null) {
        try { this.winInstance.off('windowEvent', this.windowEventCb); } catch (_e) {}
        this.windowEventCb = null;
      }
      this.winInstance = null;
    }
    try { display.off('change', this.displayListener); display.off('foldStatusChange', this.foldListener); } catch (_e) {}
    try {
      if (this.volumeCb) {
        // 必须带上自己的回调：不带参数会把整个应用的 volumeChange 监听一起清掉，
        // 带错了则删不掉自己那个，回调继续对已销毁页面写 sysVolume。
        audio.getAudioManager().getVolumeManager().off('volumeChange', this.volumeCb);
        this.volumeCb = null;
      }
    } catch (_eVol) {}
    if (this.manualLandscape) { this.restoreAutoRotation(); }
    this.keepScreenOn(false);
    this.restoreSystemBars();
    if (this.surfaceTimerId !== -1) { clearInterval(this.surfaceTimerId); this.surfaceTimerId = -1; }
    if (this.skipCheckTimerId !== -1) { clearInterval(this.skipCheckTimerId); this.skipCheckTimerId = -1; }
    if (this.gestureHudTimer !== -1) { clearTimeout(this.gestureHudTimer); this.gestureHudTimer = -1; }
    this.stopNetSpeedTimer();
    this.stopProgressSaveTimer();
    this.clearLoadingWatchdog();
    this.clearRestartRevertTimer();
    this.clearRetryResetTimer();
    this.clearSeekBuffering();
    // 关闭前再保存一次进�?
    if (this.hasActuallyPlayed && this.progress.currentMs > 3000) {
      this.updateCurrentEpProgress(this.progress.currentMs, this.duration);
      this.saveHistory(this.progress.currentMs, this.duration);
    }
    if (this.hideTimerId !== -1) { clearTimeout(this.hideTimerId); this.hideTimerId = -1; }
    this.clearLockButtonTimer();
    if (this.pendingClickTimerId !== -1) { clearTimeout(this.pendingClickTimerId); this.pendingClickTimerId = -1; }
    this.setPiPAutoStart(false);
    try {
      OrientationManager.resetToSystem(this.getUIContext().getHostContext() as common.UIAbilityContext).catch((): void => {});
    } catch (_eOrient) {}
    this.releaseAVPlayer().catch((): void => {});
    if (!this.castHelper.isCasting) {
      this.castHelper.release();
    }
  }

  private listenVideoTitle(): string {
    return this.name.length > 0 ? this.name : (this.vodId.length > 0 ? this.vodId : '视频');
  }

  private listenVideoEpisode(): string {
    return this.epName.length > 0 ? this.epName : '正在播放';
  }

  private pushListenVideoMetadata(): void {
    if (!this.listenBgActive) { return; }
    const bridge: AudioMediaSessionBridge = AudioMediaSessionBridge.shared();
    if (!bridge.isActive()) { return; }
    const title: string = this.listenVideoTitle();
    const ep: string = this.listenVideoEpisode();
    const durMs: number = this.duration > 0 ? Math.round(this.duration) : 0;
    const assetId: string = this.vodId + '|' + this.flag + '|' + String(this.epIndex);
    bridge.setMetadata(assetId, title, ep, this.transCoverPixel, durMs).catch((): void => {});
    const series: VodSeries[] = this.getCurrentSeries();
    if (series.length > 0) {
      const names: string[] = [];
      for (let i: number = 0; i < series.length; i++) {
        names.push(series[i].name);
      }
      const qkey: string = title + '|' + String(series.length) + '|' + (names.length > 0 ? names[0] : '');
      if (this.listenQueueKey !== qkey) {
        this.listenQueueKey = qkey;
        bridge.setQueue(title, names).catch((): void => {});
      }
    }
    const coverUrl: string = this.coverPicUrl();
    if (coverUrl.length > 0 && this.listenCoverUrl !== coverUrl) {
      this.listenCoverUrl = coverUrl;
      bridge.loadCover(coverUrl).then((pm: image.PixelMap | null): void => {
        if (pm !== null && this.listenBgActive) {
          bridge.setMetadata(assetId, title, this.listenVideoEpisode(), pm,
            this.duration > 0 ? Math.round(this.duration) : 0).catch((): void => {});
        }
      }).catch((): void => {});
    }
  }

  private syncListenVideoState(force: boolean = false): void {
    if (!this.listenBgActive) { return; }
    const now: number = Date.now();
    if (!force && now - this.listenLastSyncAt < 1000) { return; }
    this.listenLastSyncAt = now;
    const bridge: AudioMediaSessionBridge = AudioMediaSessionBridge.shared();
    if (!bridge.isActive()) { return; }
    const state: AudioMediaPlaybackState = this.isPlaying
      ? AudioMediaPlaybackState.PLAYING : AudioMediaPlaybackState.PAUSED;
    bridge.setState(state, Math.max(0, Math.round(this.progress.currentMs)), this.playbackSpeed,
      this.epIndex).catch((): void => {});
  }

  private seekListenVideo(deltaMs: number): void {
    if (!this.listenBgActive) { return; }
    const p: media.AVPlayer | null = this.avPlayer;
    if (p === null || this.duration <= 0) { return; }
    const target: number = Math.max(0, Math.min(this.duration, this.progress.currentMs + deltaMs));
    this.progress.currentMs = target;
    this.progress.sliderMs = target;
    try {
      p.seek(Math.round(target));
    } catch (_e) {}
    this.syncListenVideoState(true);
  }

  private async startListenVideoSession(): Promise<void> {
    const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 听视频要独占 AVSession：先释放投屏用的 video_cast 会话，否则 createAVSession 报 6600101
    try {
      await this.castHelper.release();
    } catch (_eCastRel) {}
    try {
      if (AudioSessionHolder.has()) {
        AudioSessionHolder.release();
      }
    } catch (_eRel) {}
    const hooks: AudioMediaSessionHooks = new AudioMediaSessionHooks();
    hooks.onPlay = (): void => {
      if (!this.listenBgActive) { return; }
      const p: media.AVPlayer | null = this.avPlayer;
      if (p !== null && p.state !== 'playing') {
        try { p.play().catch((_e: Object): void => {}); } catch (_e) {}
      }
      this.isPlaying = true;
      this.syncListenVideoState(true);
    };
    hooks.onPause = (): void => {
      if (!this.listenBgActive) { return; }
      const p: media.AVPlayer | null = this.avPlayer;
      if (p !== null) {
        try { p.pause().catch((_e: Object): void => {}); } catch (_e) {}
      }
      this.isPlaying = false;
      this.syncListenVideoState(true);
    };
    hooks.onStop = (): void => {
      this.listenBgActive = false;
      AppStorage.setOrCreate<boolean>('listenVideoBgActive', false);
      const p: media.AVPlayer | null = this.avPlayer;
      if (p !== null) {
        try { p.pause().catch((_e: Object): void => {}); } catch (_e) {}
      }
      this.isPlaying = false;
      AudioMediaSessionBridge.shared().destroy(AudioMediaSessionBridge.TAG_VIDEO_LISTEN).catch((): void => {});
    };
    hooks.onNext = (): void => {
      if (!this.listenBgActive) { return; }
      const series: VodSeries[] = this.getCurrentSeries();
      if (this.epIndex < series.length - 1) {
        this.playEpisode(this.epIndex + 1);
      }
    };
    hooks.onPrevious = (): void => {
      if (!this.listenBgActive) { return; }
      if (this.epIndex > 0) {
        this.playEpisode(this.epIndex - 1);
      }
    };
    hooks.onFastForward = (seconds: number): void => {
      this.seekListenVideo(seconds * 1000);
    };
    hooks.onRewind = (seconds: number): void => {
      this.seekListenVideo(-seconds * 1000);
    };
    const bridge: AudioMediaSessionBridge = AudioMediaSessionBridge.shared();
    const ok: boolean = await bridge.start(ctx, hooks, AudioMediaSessionBridge.TAG_VIDEO_LISTEN);
    if (!ok) {
      hilog.warn(0x0001, 'YSC', 'listen video: AVSession start failed: %{public}s', bridge.lastError());
      this.listenBgActive = false;
      this.isPlaying = false;
      const p: media.AVPlayer | null = this.avPlayer;
      if (p !== null) {
        try { p.pause().catch((_e: Object): void => {}); } catch (_e) {}
      }
      return;
    }
    if (!this.listenBgActive || this.disposed) {
      await bridge.destroy(AudioMediaSessionBridge.TAG_VIDEO_LISTEN).catch((): void => {});
      return;
    }
    this.pushListenVideoMetadata();
    this.syncListenVideoState(true);
  }

  private enterListenVideoBackground(): void {
    if (this.listenBgActive) { return; }
    this.listenBgActive = true;
    AppStorage.setOrCreate<boolean>('listenVideoBgActive', true);
    this.listenLastSyncAt = 0;
    this.listenCoverUrl = '';
    this.bgResumeMs = this.progress.currentMs;
    this.setPiPAutoStart(false);
    this.disablePiP();
    if (this.progress.currentMs > 3000) {
      this.updateCurrentEpProgress(this.progress.currentMs, this.duration);
      this.saveHistory(this.progress.currentMs, this.duration);
    }
    hilog.info(0x0001, 'YSC', 'listen video background: enter, pos=%{public}d', Math.round(this.progress.currentMs));
    this.startListenVideoSession().catch((e: Object): void => {
      hilog.warn(0x0001, 'YSC', 'listen video start error: %{public}s', String(e));
    });
  }

  private exitListenVideoBackground(): void {
    if (!this.listenBgActive) { return; }
    this.listenBgActive = false;
    AppStorage.setOrCreate<boolean>('listenVideoBgActive', false);
    this.listenLastSyncAt = 0;
    const ctxExit: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    AudioMediaSessionBridge.shared().destroy(AudioMediaSessionBridge.TAG_VIDEO_LISTEN).then((): void => {
      if (this.disposed) { return; }
      try {
        this.castHelper.ensure(ctxExit).then((): void => { this.updateCastMetadata(); }).catch((): void => {});
      } catch (_eCast) {}
    }).catch((): void => {});
    const p: media.AVPlayer | null = this.avPlayer;
    if (p !== null) {
      try {
        if (this.surfaceId.length > 0 && p.surfaceId !== this.surfaceId) {
          p.surfaceId = this.surfaceId;
        }
      } catch (_eSurf) {}
      if (this.isPlaying && p.state === 'paused') {
        try { p.play().catch((_e: Object): void => {}); } catch (_e) {}
      }
    }
    this.startProgressSaveTimer();
    this.startNetSpeedTimer();
    hilog.info(0x0001, 'YSC', 'listen video background: exit, playing=%{public}s',
      String(this.isPlaying));
  }

  onPageHide() {
    this.pageVisible = false;
    if (this.pausedForBackground) return;
    if (isListenVideoEnabled()) {
      if (this.listenBgActive) { return; }
      this.setPiPAutoStart(false);
      this.disablePiP();
      if (this.hasActuallyPlayed && this.avPlayer !== null
        && (this.isPlaying || this.avPlayer.state === 'playing')) {
        this.enterListenVideoBackground();
        return;
      }
    }
    const floatEnabled: boolean = !isListenVideoEnabled()
      && PreferencesUtil.getBoolSync('float_play_enabled', true);
    const pipSuppressed: boolean = AppStorage.get<boolean>('pipSuppressed') === true;
    if (floatEnabled && !pipSuppressed && this.hasActuallyPlayed && this.pipController !== null) {
      this.bgResumeMs = this.progress.currentMs;
      // 若系统 PiP 没有真正启动，兜底暂停，避免无界面后台播放
      if (this.floatPauseFallbackId !== -1) { clearTimeout(this.floatPauseFallbackId); }
      this.floatPauseFallbackId = this.scheduleTimer((): void => {
        this.floatPauseFallbackId = -1;
        if (this.pageVisible || this.pipActive || this.disposed || !this.avPlayer) { return; }
        if (this.progress.currentMs > 3000) {
          this.updateCurrentEpProgress(this.progress.currentMs, this.duration);
          this.saveHistory(this.progress.currentMs, this.duration);
        }
        try { this.avPlayer.pause(); } catch (_e) {}
        this.isPlaying = false;
        this.pausedForBackground = true;
      }, 2500);
      return;
    }
    if (this.avPlayer && this.hasActuallyPlayed) {
      if (this.progress.currentMs > 3000) {
        this.updateCurrentEpProgress(this.progress.currentMs, this.duration);
        this.saveHistory(this.progress.currentMs, this.duration);
      }
      this.bgResumeMs = this.progress.currentMs;
      this.stopProgressSaveTimer();
      this.stopNetSpeedTimer();
      this.clearLoadingWatchdog();
      // 暂停本地播放器，保留缓冲数据供返回时续播
      try { this.avPlayer.pause(); } catch (_e) {}
      this.isPlaying = false;
      if (!this.castHelper.isCasting) {
        this.castHelper.release();
      }
      this.pausedForBackground = true;
      hilog.info(0x0001, 'YSC', 'onPageHide: background, isCasting=%{public}s, resumeMs=%{public}d', this.castHelper.isCasting.toString(), this.bgResumeMs);
    }
  }

  onPageShow() {
    this.pageVisible = true;
    // 画中画返回全屏 / 后台回前台时系统可能重开状态栏，重新隐藏并延时复刷
    try {
      PlayerSystemBars.hideStatusAfterRestore(this.getUIContext().getHostContext() as common.UIAbilityContext);
    } catch (_eBars) {}
    const restoringListen: boolean = this.listenBgActive;
    if (restoringListen) { this.exitListenVideoBackground(); }
    if (!restoringListen) {
      try {
        const ctxCast: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
        this.castHelper.ensure(ctxCast).then((): void => { this.updateCastMetadata(); }).catch((): void => {});
      } catch (_eCastShow) {}
    }
    if (this.floatPauseFallbackId !== -1) { clearTimeout(this.floatPauseFallbackId); this.floatPauseFallbackId = -1; }
    this.reloadDanmakuStyle();
    if (this.pausedForBackground && this.playUrl.length > 0) {
      this.pausedForBackground = false;
      // 始终恢复本地播放器
      this.startNetSpeedTimer();
      if (this.avPlayer) {
        const state: string = this.avPlayer.state;
        if (state === 'paused' || state === 'prepared' || state === 'playing' || state === 'completed') {
          this.isPlaying = true;
          this.startProgressSaveTimer();
          this.avPlayer.play().then(() => {
          }).catch((err: Error) => {
            console.error('[Player] AVPlayer resume failed, recreating: ' + err.message);
            this.recreatePlayerForResume();
          });
          hilog.info(0x0001, 'YSC', 'onPageShow: resuming existing player, state=%{public}s', state);
          this.castHelper.ensure(this.getUIContext().getHostContext() as common.UIAbilityContext).then((): void => { this.updateCastMetadata(); });
          return;
        } else if (state === 'stopped') {
          this.loading = true;
          this.playStarted = false;
          this.pendingSeek = this.bgResumeMs;
          this.startProgressSaveTimer();
          this.avPlayer.prepare().then(() => {
            hilog.info(0x0001, 'YSC', 'AVPlayer re-prepared after background');
          }).catch((err: Error) => {
            hilog.error(0x0001, 'YSC', 'AVPlayer re-prepare failed, recreating: %{public}s', err.message);
            this.recreatePlayerForResume();
          });
          this.castHelper.ensure(this.getUIContext().getHostContext() as common.UIAbilityContext).then((): void => { this.updateCastMetadata(); });
          return;
        }
      }
      this.recreatePlayerForResume();
    }
  }

  private recreatePlayerForResume(): void {
    this.pendingSeek = this.bgResumeMs;
    this.loading = true;
    this.isPlaying = false;
    this.playStarted = false;
    this.hasActuallyPlayed = false;
    this.releaseAVPlayer().then((): Promise<void> => {
      if (this.disposed) { return Promise.resolve(); }
      return this.initAVPlayer();
    }).then((): void => {
      if (!this.disposed) { this.startPlayback(); }
    }).catch((e: Error): void => {
      hilog.error(0x0001, 'YSC', 'recreate player failed: %{public}s', e.message);
    });
    hilog.info(0x0001, 'YSC', 'onPageShow: recreating player, seekMs=%{public}d', this.bgResumeMs);
    this.castHelper.ensure(this.getUIContext().getHostContext() as common.UIAbilityContext).then((): void => { this.updateCastMetadata(); });
  }

  async initAVPlayer(): Promise<void> {
    if (this.initPlayerPromise !== null) { return this.initPlayerPromise; }
    const task: Promise<void> = this.createAVPlayerInternal();
    this.initPlayerPromise = task;
    try {
      await task;
    } finally {
      this.initPlayerPromise = null;
    }
  }

  private async createAVPlayerInternal(): Promise<void> {
    try {
      await this.releaseAVPlayer();
      const player: media.AVPlayer = await media.createAVPlayer();
      if (this.disposed) {
        try { await player.release(); } catch (_eRelease) {}
        return;
      }
      this.avPlayer = player;
      try {
        const effectOn: boolean = PreferencesUtil.getBoolSync('audio_effect_enabled', true);
        player.audioEffectMode = effectOn ? audio.AudioEffectMode.EFFECT_DEFAULT : audio.AudioEffectMode.EFFECT_NONE;
      } catch (_e) {}
      this.setupAVPlayerEvents();
    } catch (e) {
      console.error('[Player] createAVPlayer failed');
      this.loading = false;
      this.hasError = true;
      this.errorMsg = '播放器初始化失败，请稍后重试';
    }
  }

  private async updateCastMetadata(): Promise<void> {
    const pic: string = this.vodInfo ? this.vodInfo.pic : '';
    const title: string = this.name.length > 0 ? this.name : (this.vodInfo ? this.vodInfo.name : '');
    await this.castHelper.updateMetadata(title, pic, this.epName, this.playUrl);
  }

  async releaseAVPlayer(): Promise<void> {
    const player: media.AVPlayer | null = this.avPlayer;
    this.avPlayer = null;
    if (player !== null) {
      try { await player.release(); } catch (_eRelease) {}
    }
  }

  private stopCurrentPlayer(): void {
    const player: media.AVPlayer | null = this.avPlayer;
    if (player === null) { return; }
    try {
      const ret: Promise<void> = player.stop();
      ret.catch((): void => {});
    } catch (_eStop) {}
  }

  /** 起播逻辑：seek/倍�?play，带 guard 防止 stateChange �?prepare.then 重复触发 */
  onPrepared(force: boolean = false): void {
    const player = this.avPlayer;
    if (!player) return;
    if (this.playStarted) {
      return;
    }
    const st: string = player.state;
    if (!force && st !== 'prepared' && st !== 'paused' && st !== 'completed') {
      return;
    }
    // 视频缩放设为 FIT(拉伸铺满 surface，不保持比例)，只能在 prepared/playing/paused/completed 状态下设置
    try { player.videoScaleType = media.VideoScaleType.VIDEO_SCALE_TYPE_FIT; } catch (_eScale) {}
    this.playStarted = true;
    if (this.pendingSeek >= 0) {
      player.seek(this.pendingSeek);
      this.pendingSeek = -1;
    }
    // AVPlayer 始终满增益，实际音量由系统媒体音量控�?
    try { player.setVolume(1.0); this.playerVolume = 1.0; } catch (_e) {}
    this.applyLoudness();
    if (this.playbackSpeed !== 1.0) {
      this.setPlayerSpeed(this.playbackSpeed);
    }
    player.play().then(() => {
      this.isPlaying = true;
      this.hasActuallyPlayed = true;
      this.playbackStartTime = Date.now();
      this.applySavedResumeIfNeeded();
      this.startProgressSaveTimer();
      this.scheduleTimer((): void => { this.refreshTracks(); }, 300);
    }).catch((err: Error) => {
      this.playStarted = false;
      if (force) {
        // 状态还没切到 prepared：短间隔重试（最多 ~12s，看门狗 15s），同时也等 stateChange('prepared')
        if (this.prepRetryCount < 15) {
          this.prepRetryCount++;
          this.scheduleTimer((): void => {
            if (!this.playStarted && this.avPlayer) this.onPrepared(true);
          }, 800);
        }
        return;
      }
      console.error('[Player] AVPlayer play failed');
      this.handlePlaybackError();
    });
  }

    /** 统一�?prepare 入口，带重入保护，避�?onLoad �?stateChange 双重 prepare 导致卡死 */
  tryPrepare(): void {
    const player = this.avPlayer;
    if (!player) return;
    if (this.preparing) {
      return;
    }
    if (player.state !== 'initialized') {
      return;
    }
    this.preparing = true;
    player.prepare().then(() => {
      this.preparing = false;
      this.autoLoadLocalSubtitle();
      // prepare() resolve 即资源就绪，立即起播；DASH 的 stateChange('prepared') 事件可能延迟十几秒，
      // 不能等它（否则会被 15s loading 看门狗判超时切源）
      if (!this.playStarted) {
        this.onPrepared(true);
      }
      this.scheduleTimer((): void => {
        if (!this.playStarted) {
          this.onPrepared(true);
        }
      }, 1200);
    }).catch((err: Error) => {
      this.preparing = false;
      console.error('[Player] AVPlayer prepare failed: ' + err.message);
      this.handlePlaybackError();
    });
  }

  setupAVPlayerEvents(): void {
    if (!this.avPlayer) return;
    const player = this.avPlayer;

    player.on('videoSizeChange', (width: number, height: number): void => {
      if (this.disposed) { return; }
      this.videoWidth = width;
      this.videoHeight = height;
      this.pipVideoWidth = width;
      this.pipVideoHeight = height;
      const c: PiPWindow.PiPController | null = this.pipController;
      if (c !== null && width > 0 && height > 0) {
        try { c.updateContentSize(width, height); } catch (_e) {}
      }
    });
    player.on('stateChange', (state: string, reason: media.StateChangeReason) => {
      if (this.disposed) { return; }
      switch (state) {
        case 'initialized':
          // 设置音频渲染信息，确�?AVPlayer.setVolume 的软件增益在平板/HarmonyOS 6 上能作用�?AudioRenderer
          try {
            player.audioRendererInfo = { usage: audio.StreamUsage.STREAM_USAGE_MOVIE, rendererFlags: 0 };
          } catch (_eAri) {}
          // Wait for surfaceId to be available before preparing
          if (this.surfaceId.length === 0) {
            let surfaceWait: number = 0;
            if (this.surfaceTimerId !== -1) clearInterval(this.surfaceTimerId);
            this.surfaceTimerId = setInterval(() => {
              surfaceWait += 100;
              if (this.surfaceId.length > 0) {
                clearInterval(this.surfaceTimerId);
                this.surfaceTimerId = -1;
                this.tryPrepare();
              } else if (surfaceWait >= 3000) {
                clearInterval(this.surfaceTimerId);
                this.surfaceTimerId = -1;
                console.error('[Player] surfaceId timeout, preparing without surface');
                this.tryPrepare();
              }
            }, 100);
          } else {
            player.surfaceId = this.surfaceId;
            this.tryPrepare();
          }
          break;
        case 'prepared':
          this.onPrepared();
          break;
        case 'playing':
          this.isPlaying = true;
          this.hasActuallyPlayed = true;
          this.loading = false;
          this.startRetryResetTimer();
          // 起播成功：清掉加载/重试阶段留下的错误态，否则平板等慢启动场景会一直挂着“播放失败”。
          this.hasError = false;
          this.errorMsg = '';
          this.ensurePiP();
          this.setPiPAutoStart(true);
          this.syncPiPControlStatus();
          this.clearLoadingWatchdog();
          this.castHelper.setPlaying(true);
          if (this.listenBgActive) {
            this.pushListenVideoMetadata();
            this.syncListenVideoState(true);
          }
          // 起播后若控制栏正显示，启动自动隐藏计时（修复首次进入不自动隐藏）
          if (this.showControls) {
            this.startHideTimer();
          }
          break;
        case 'paused':
          this.isPlaying = false;
          this.clearRetryResetTimer();
          this.setPiPAutoStart(false);
          this.syncPiPControlStatus();
          this.castHelper.setPlaying(false);
          if (this.listenBgActive) {
            this.syncListenVideoState(true);
          }
          break;
        case 'completed':
          this.clearSeekBuffering();
          if (this.hasActuallyPlayed && this.duration > 5000) {
            this.markCurrentWatched();
            if (this.duration > 0) { this.updateCurrentEpProgress(this.duration, this.duration); }
            this.saveHistory(0, this.duration);
          }
          if (this.handleAvLoopCompletion()) { break; }
          if (this.hasActuallyPlayed && this.duration > 5000) {
            this.nextEpisode(true);
          } else if (this.hasActuallyPlayed) {
            this.isPlaying = false;
          } else {
            this.handlePlaybackError();
          }
          break;
        case 'error':
          this.clearSeekBuffering();
          if (this.hasActuallyPlayed) {
            break;
          }
          this.handlePlaybackError();
          break;
        default:
          break;
      }
    });

    player.on('error', (err: Error) => {
      const msg: string = err.message || '';
      const code: number = (err as BusinessError).code ?? 0;
      console.error('[Player] AVPlayer error: ' + msg + ' code=' + String(code) + ' hasActuallyPlayed=' + this.hasActuallyPlayed);
      if (this.isNonFatalAvError(msg, code)) { return; }
      const midPlayRecoverable: boolean = this.isTerminalAvError(msg, code) || code === 5400103 || code === 5400104;
      if (!this.hasActuallyPlayed || midPlayRecoverable) {
        this.handlePlaybackError(msg, code);
      }
    });

    player.on('timeUpdate', (time: number) => {
      if (this.disposed) { return; }
      if (!this.isSeeking) {
        if (this.bufferingHint && this.seekBufferTargetMs >= 0 && this.duration > 0 && Math.abs(time - this.seekBufferTargetMs) <= 1500) {
          this.clearSeekBuffering();
        }
        PlaybackClock.setPosition(time / 1000);
        this.applySkipIntroOutro(time);
        this.maybePrefetchNextEpisode(time);
        const now: number = Date.now();
        if (now - this.lastUiTickAt >= 250) {
          this.lastUiTickAt = now;
          this.progress.currentMs = time;
          this.progress.sliderMs = time;
        }
      }
      if (this.listenBgActive) {
        this.syncListenVideoState(false);
      }
    });

    player.on('durationUpdate', (duration: number) => {
      if (this.disposed) { return; }
      this.duration = duration;
      this.applySkipIntroOutro(this.progress.currentMs);
      if (this.listenBgActive) {
        this.pushListenVideoMetadata();
        this.syncListenVideoState(true);
      }
    });


    player.on('bufferingUpdate', (infoType: media.BufferingInfoType, value: number) => {
      if (this.disposed) { return; }
      if (this.hasError) { this.loading = false; return; }
      if (infoType === media.BufferingInfoType.BUFFERING_START) {
        this.loading = true;
        this.bufferingHint = true;
        this.seekBufferTargetMs = -1;
        if (this.seekBufferingTimerId !== -1) { clearTimeout(this.seekBufferingTimerId); }
        this.seekBufferingTimerId = setTimeout((): void => {
          this.seekBufferingTimerId = -1;
          this.bufferingHint = false;
        }, 15000);
      } else if (infoType === media.BufferingInfoType.BUFFERING_END) {
        this.loading = false;
        this.clearSeekBuffering();
      }
    });
    // 音量设置回调
    try {
      player.on('volumeChange', (_vol: number) => {
        this.volumeSetInFlight = false;
      });
    } catch (_eOn) {}
  }

  private async loadVideoSkipConfig(): Promise<void> {
    const seq: number = ++this.skipConfigSeq;
    const cfg: VideoSkipConfig = await loadSkipCfg(this.sourceKey, this.vodId, this.playUrl, this.name);
    if (seq !== this.skipConfigSeq) return;
    this.applyVideoSkipConfig(cfg);
  }

  private applyVideoSkipConfig(cfg: VideoSkipConfig): void {
    this.videoSkipEnabled = cfg.enabled;
    this.videoSkipIntroSec = cfg.introSec;
    this.videoSkipOutroSec = cfg.outroSec;
    this.videoSkipIntroMin = Math.floor(cfg.introSec / 60);
    this.videoSkipIntroSecPart = cfg.introSec % 60;
    this.videoSkipOutroMin = Math.floor(cfg.outroSec / 60);
    this.videoSkipOutroSecPart = cfg.outroSec % 60;
    this.skipIntroOutro = cfg.enabled;
    this.skipIntroMs = cfg.introSec * 1000;
    this.skipOutroMs = cfg.outroSec * 1000;
    this.resetSkipFlags();
  }

  private async saveVideoSkipConfig(): Promise<void> {
    await this.persistVideoSkipConfig(true);
  }

  private async persistVideoSkipConfig(showToast: boolean): Promise<void> {
    const cfg: VideoSkipConfig = {
      enabled: this.videoSkipEnabled,
      introSec: this.videoSkipIntroSec,
      outroSec: this.videoSkipOutroSec
    };
    const seq: number = ++this.skipSaveSeq;
    const ok: boolean = await saveSkipCfg(this.sourceKey, this.vodId, this.playUrl, this.name, cfg);
    if (seq !== this.skipSaveSeq) return;
    if (ok) {
      if (showToast) {
        this.applyVideoSkipConfig(cfg);
        promptAction.showToast({ message: '片头片尾设置已保存（本剧所有集）', duration: 1600 });
      }
    } else if (showToast) {
      promptAction.showToast({ message: '片头片尾设置保存失败', duration: 2000 });
    }
  }

  private setVideoIntroSec(sec: number): void {
    this.videoSkipIntroSec = sec;
    this.videoSkipIntroMin = Math.floor(sec / 60);
    this.videoSkipIntroSecPart = sec % 60;
    this.skipIntroMs = sec > 0 ? sec * 1000 : 0;
    if (this.videoSkipEnabled) { this.resetSkipFlags(); }
    this.saveVideoSkipConfig().catch((): void => {});
  }

  private setVideoOutroSec(sec: number): void {
    this.videoSkipOutroSec = sec;
    this.videoSkipOutroMin = Math.floor(sec / 60);
    this.videoSkipOutroSecPart = sec % 60;
    this.skipOutroMs = sec > 0 ? sec * 1000 : 0;
    if (this.videoSkipEnabled) { this.resetSkipFlags(); }
    this.saveVideoSkipConfig().catch((): void => {});
  }

  private adjustIntroMin(delta: number): void {
    this.videoSkipIntroMin = Math.max(0, Math.min(99, this.videoSkipIntroMin + delta));
    this.commitIntroTime();
  }

  private adjustIntroSec(delta: number): void {
    this.videoSkipIntroSecPart = Math.max(0, Math.min(59, this.videoSkipIntroSecPart + delta));
    this.commitIntroTime();
  }

  private adjustOutroMin(delta: number): void {
    this.videoSkipOutroMin = Math.max(0, Math.min(99, this.videoSkipOutroMin + delta));
    this.commitOutroTime();
  }

  private adjustOutroSec(delta: number): void {
    this.videoSkipOutroSecPart = Math.max(0, Math.min(59, this.videoSkipOutroSecPart + delta));
    this.commitOutroTime();
  }

  private commitIntroTime(): void {
    const total: number = this.videoSkipIntroMin * 60 + this.videoSkipIntroSecPart;
    this.videoSkipIntroSec = total;
    this.skipIntroMs = total > 0 ? total * 1000 : 0;
    if (this.videoSkipEnabled) { this.resetSkipFlags(); }
    this.persistVideoSkipConfig(false).catch((): void => {});
  }

  private commitOutroTime(): void {
    const total: number = this.videoSkipOutroMin * 60 + this.videoSkipOutroSecPart;
    this.videoSkipOutroSec = total;
    this.skipOutroMs = total > 0 ? total * 1000 : 0;
    if (this.videoSkipEnabled) { this.resetSkipFlags(); }
    this.persistVideoSkipConfig(false).catch((): void => {});
  }

  private resetSkipFlags(): void {
    this.skipConfigSeq++;
    this.skipIntroDone = false;
    this.skipOutroDone = false;
    this.lastSkipSeekAt = 0;
  }

  private canSeekForSkip(): boolean {
    if (!this.avPlayer || this.isSeeking) return false;
    const st: string = this.avPlayer.state;
    return st === 'prepared' || st === 'playing' || st === 'paused' || st === 'completed';
  }

  private applySkipIntroOutro(timeMs: number): void {
    if (!this.skipIntroOutro || this.duration <= 0) { return; }
    if (!this.canSeekForSkip()) { return; }
    const decision: SkipSeekDecision = decideSkipSeek(
      timeMs / 1000, this.duration / 1000, this.skipIntroOutro,
      this.skipIntroMs / 1000, this.skipOutroMs / 1000,
      this.skipIntroDone, this.skipOutroDone, this.lastSkipSeekAt, Date.now());
    if (decision.markIntroDone) { this.skipIntroDone = true; }
    if (decision.targetSec < 0) { return; }
    try {
      this.avPlayer!.seek(decision.targetSec * 1000);
      if (decision.kind === 'intro') { this.skipIntroDone = true; }
      if (decision.kind === 'outro') { this.skipOutroDone = true; }
      this.lastSkipSeekAt = Date.now();
    } catch (_e) {}
  }

  setPlayerSpeed(speed: number): void {
    if (!this.avPlayer) return;
    let ps: media.PlaybackSpeed = media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
    if (speed === 0.5) ps = media.PlaybackSpeed.SPEED_FORWARD_0_50_X;
    else if (speed === 0.75) ps = media.PlaybackSpeed.SPEED_FORWARD_0_75_X;
    else if (speed === 1.0) ps = media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
    else if (speed === 1.25) ps = media.PlaybackSpeed.SPEED_FORWARD_1_25_X;
    else if (speed === 1.5) ps = media.PlaybackSpeed.SPEED_FORWARD_1_50_X;
    else if (speed === 1.75) ps = media.PlaybackSpeed.SPEED_FORWARD_1_75_X;
    else if (speed === 2.0) ps = media.PlaybackSpeed.SPEED_FORWARD_2_00_X;
    else if (speed === 3.0) ps = media.PlaybackSpeed.SPEED_FORWARD_3_00_X;
    this.avPlayer.setSpeed(ps);
  }

  private autoSwitchSource(reason: string): boolean {
    const info = this.vodInfo;
    if (!info || info.seriesFlags.length <= 1) return false;
    // 失败线路记到 AppStorage，详情页下次进入时自动降权
    try {
      const key = 'line_failed_' + this.sourceKey + '_' + this.vodId;
      const old: string = AppStorage.get<string>(key) ?? '';
      const parts: string[] = old.length > 0 ? old.split('|') : [];
      if (parts.indexOf(this.flag) < 0) parts.push(this.flag);
      AppStorage.setOrCreate<string>(key, parts.join('|'));
    } catch (_e) {}
    this.autoSwitchTriedFlags.add(this.flag);
    hilog.info(0x0001, 'YSC', 'autoSwitchSource: reason=%{public}s triedCount=%{public}d totalFlags=%{public}d', reason, this.autoSwitchTriedFlags.size, info.seriesFlags.length);
    for (let i = 0; i < info.seriesFlags.length; i++) {
      const nextFlag = info.seriesFlags[i];
      if (this.autoSwitchTriedFlags.has(nextFlag.name)) continue;
      const series = info.seriesMap.get(nextFlag.name);
      if (!series || this.epIndex >= series.length) continue;
      this.currentFlagIndex = i;
      this.seriesDS.setData(this.getCurrentSeries());
      this.flag = nextFlag.name;
      this.epName = series[this.epIndex].name;
      this.epUrl = series[this.epIndex].url;
      this.hasError = false;
      this.errorRetryCount = 0;
      this.hasActuallyPlayed = false;
      this.isRetrying = false;
      this.clearLoadingWatchdog();
      this.stopCurrentPlayer();
      try {
        promptAction.showToast({ message: reason + '，正在尝试线路：' + nextFlag.name, duration: 3000 });
      } catch (_e) {}
      this.loadPlayUrl();
      return true;
    }
    return false;
  }

  private startLoadingWatchdog(): void {
    this.clearLoadingWatchdog();
    this.loadingWatchdogId = setTimeout((): void => {
      this.loadingWatchdogId = -1;
      if (!this.hasActuallyPlayed && !this.hasError && !this.isRetrying) {
        if (this.autoSwitchSource('当前线路加载超时')) {
          return;
        }
        this.loading = false;
        this.hasError = true;
        this.isRetrying = false;
        this.errorRetryCount = 0;
        this.errorMsg = '视频资源加载超时，已尝试所有线路';
        this.playStarted = false;
        this.preparing = false;
        this.stopCurrentPlayer();
      }
    }, 15000);
  }

  private clearLoadingWatchdog(): void {
    if (this.loadingWatchdogId !== -1) {
      clearTimeout(this.loadingWatchdogId);
      this.loadingWatchdogId = -1;
    }
  }

  private async applyPanItem(index: number): Promise<void> {
    if (index < 0 || index >= this.panItems.length) { return; }
    const item: PanPlayItem = this.panItems[index];
    this.panItemIndex = index;
    const merged: Map<string, string> = new Map<string, string>();
    this.basePlayHeaders.forEach((v: string, k: string): void => { merged.set(k, v); });
    item.headers.forEach((v: string, k: string): void => { merged.set(k, v); });
    // 代理注册前再次规范化：防止伪直链/网盘令牌被写进本地代理条目
    const normalized = await resolvePlaybackUrl(item.url, merged);
    this.playUrl = normalized.url;
    this.playHeaders = normalized.headers;
    if (item.position !== undefined && item.position > 0) {
      this.savedResumeMs = item.position;
    }
    const useProxy: boolean = await PreferencesUtil.getBool('pan_local_proxy', false);
    if (useProxy) {
      const started: boolean = await getLocalProxyServer().start();
      if (started) {
        this.playUrl = registerPanProxy(this.playUrl, this.playHeaders);
        this.playHeaders = new Map<string, string>();
        hilog.info(0x0001, 'YSC', 'PanResolver via local proxy: %{public}s', this.playUrl);
      }
    }
  }

  /**
   * 磁力链接统一走内置引擎解析元数据并直接在本页 AVPlayer 起播：
   * 解析失败/取消且无元数据时任务由管理器自动移除，不再跳转任务列表留下残留任务。
   */
  private async playMagnetUrl(uri: string): Promise<void> {
    this.clearLoadingWatchdog();
    this.hasError = false;
    this.loading = true;
    this.errorMsg = '';
    const prepared = await MagnetTaskManager.getInstance().prepareForPlayback(
      uri,
      undefined,
      (): boolean => this.disposed
    );
    if (this.disposed) return;
    if (!prepared.ok) {
      this.loading = false;
      this.hasError = true;
      this.errorMsg = prepared.reason === '已取消解析'
        ? '已取消磁力解析'
        : (prepared.reason === '未检测到种子元数据'
          ? '无法解析种子元数据，任务已自动移除'
          : ('磁力解析失败：' + prepared.reason));
      return;
    }
    this.playUrl = prepared.streamUrl;
    this.playHeaders = new Map<string, string>();
    this.basePlayHeaders = new Map<string, string>();
    this.copyPayload = false;
    this.magnetSubtitleSkipApplied = false;
    this.loadVideoSkipConfig().catch((): void => {});
    this.updateCastMetadata();
    this.startPlayback().catch((): void => {});
  }

  async loadPlayUrl(selectedPanIndex: number = -1, autoNextRetryLeft: number = 0, usePrefetch: boolean = true) {
    const seq: number = ++this.playRequestSeq;
    this.loading = true;
    this.copyPayload = false;
    this.magnetSubtitleSkipApplied = false;
    this.hasError = false;
    this.errorRetryCount = 0;
    this.hasActuallyPlayed = false;
    this.startLoadingWatchdog();
    try {
      // 预告片等外部直链：不解析源、不套网盘代理，直接起播；但仍需做伪直链规范化
      if (this.directUrl.length > 0) {
        const normalized = await resolvePlaybackUrl(this.directUrl, new Map<string, string>(this.directHeaders));
        if (seq !== this.playRequestSeq || this.disposed) { return; }
        this.playUrl = normalized.url;
        this.playHeaders = normalized.headers;
        this.basePlayHeaders = new Map<string, string>(normalized.headers);
        if (this.vodId.length > 0) {
          SourceViewModel.setTicketRefreshContext(
            this.sourceKey, this.vodId, this.flag, this.epIndex, this.epName);
        }
        this.loadVideoSkipConfig().catch((): void => {});
        this.updateCastMetadata();
        // 直传/历史记录里的磁力链同样统一走内置引擎解析，不再弹对话框或跳任务列表
        if (/^magnet:\?/i.test(this.playUrl.trim())) {
          if (this.mpvBridge && !this.forceSystemEngine) {
            this.openMpvPage(true);
          } else {
            this.playMagnetUrl(this.playUrl).catch((): void => {});
          }
          return;
        }
        if (this.mpvBridge && !this.forceSystemEngine) { this.openMpvPage(true); } else { this.startPlayback(); }
        return;
      }
      if (this.vodId.length > 0) {
        SourceViewModel.setTicketRefreshContext(
          this.sourceKey, this.vodId, this.flag, this.epIndex, this.epName);
      }
      const playInfo = usePrefetch
        ? await SourceViewModel.getPlayContentWithPrefetch(this.sourceKey, this.flag, this.epUrl)
        : await SourceViewModel.getPlayContent(this.sourceKey, this.flag, this.epUrl);
      if (seq !== this.playRequestSeq || this.disposed) { return; }
      if (playInfo && playInfo.url.length > 0) {
        this.playUrl = playInfo.url;
        this.copyPayload = playInfo.copy === true;
        this.playHeaders = playInfo.header;
        this.basePlayHeaders = new Map<string, string>();
        playInfo.header.forEach((v: string, k: string): void => { this.basePlayHeaders.set(k, v); });
      } else {
        this.playUrl = this.epUrl;
        this.playHeaders = new Map();
        this.basePlayHeaders = new Map();
      }
      // 统一兜底：playInfo 为 null / epUrl 本身是伪直链 / 未经过 SourceViewModel 的地址
      // 在此换成真实 HTTP(S) 直链，失败则给出可读提示，避免丢给 AVPlayer/mpv 报 Filename too long；
      // 复制载荷（磁力/口令）不做直链规范化，保持原样交给下方一键复制弹窗。
      if (!this.copyPayload) {
        try {
          const normalized = await resolvePlaybackUrl(this.playUrl, this.playHeaders);
          this.playUrl = normalized.url;
          this.playHeaders = normalized.headers;
          if (normalized.converted) {
            this.basePlayHeaders = new Map<string, string>(normalized.headers);
          }
        } catch (e) {
          this.scheduleAutoNextRetry(autoNextRetryLeft, seq);
          this.hasError = true;
          this.errorMsg = (e as Error).message;
          this.loading = false;
          return;
        }
      }
      if (seq !== this.playRequestSeq || this.disposed) { return; }
      this.loadVideoSkipConfig().catch((): void => {});
      this.updateCastMetadata();
      // 磁力链走本地 libtorrent 边下边播；thunder:/ed2k:/规则复制口令仍保留复制提示
      const isMagnet: boolean = /^magnet:\?/i.test(this.playUrl.trim());
      if (isMagnet) {
        this.loading = false;
        this.hasError = true;
        this.errorMsg = '该源返回磁力链接，可用内置磁力引擎边下边播。';
        promptAction.showDialog({
          title: '磁力链接',
          message: '是否使用内置磁力引擎解析并边下边播？',
          buttons: [
            { text: '取消', color: $r('app.color.font_secondary') },
            { text: '复制链接', color: $r('app.color.font_secondary') },
            { text: '打开任务列表', color: $r('app.color.font_secondary') },
            { text: '磁力引擎播放', color: $r('app.color.font_on_brand') }
          ]
        }).then(async (r): Promise<void> => {
          if (r.index === 1) {
            try {
              const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.playUrl);
              pasteboard.getSystemPasteboard().setDataSync(data);
              promptAction.showToast({ message: '磁力链接已复制' });
            } catch (_e) {}
          } else if (r.index === 2) {
            router.pushUrl({ url: 'pages/MagnetTasksPage' }).catch((): void => {});
          } else if (r.index === 3) {
            this.playMagnetUrl(this.playUrl).catch((): void => {});
          }
        }).catch((): void => {});
        return;
      }
      if (this.copyPayload || /^(thunder:|ed2k:)/i.test(this.playUrl.trim())) {
        this.loading = false;
        this.hasError = true;
        this.errorMsg = '该源返回的是分享口令或下载链接，无法直接播放；请复制到下载工具打开。';
        promptAction.showDialog({
          title: '无法直接播放',
          message: this.errorMsg,
          buttons: [
            { text: '取消', color: $r('app.color.font_secondary') },
            { text: '复制链接', color: $r('app.color.font_on_brand') }
          ]
        }).then((r): void => {
          if (r.index === 1) {
            try {
              const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.playUrl);
              pasteboard.getSystemPasteboard().setDataSync(data);
              promptAction.showToast({ message: '磁力链接已复制' });
            } catch (_e) {}
          }
        }).catch((): void => {});
        return;
      }
      // 网盘播放前：探测 flag/url，未配置 Cookie 时提示去登录
      const panHit: PanHit | null = detectPan(this.flag, this.playUrl);
      if (panHit) {
        try {
          const cred: PanCredential = await PanConfig.get(panHit.kind);
          const hasCred: boolean = PanConfig.isConfigured(cred);
          const credentialSource: PanCredentialSource = await PanConfig.getCredentialSource(panHit.kind);
          if (seq !== this.playRequestSeq || this.disposed) { return; }
          if (!hasCred && credentialSource === 'app') {
            this.loading = false;
            const kindLabel: string = panHit.label;
            const kindKey: PanKind = panHit.kind;
            promptAction.showDialog({
              title: '需要登录网盘',
              message: '当前资源来自' + kindLabel + '，尚未登录该网盘，请先在【设置 > Cookie 配置】完成登录。',
              buttons: [
                { text: '取消', color: $r('app.color.font_secondary') },
                { text: '去登录', color: $r('app.color.font_on_brand') }
              ]
            }).then((r): void => {
              if (r.index === 1) {
                router.pushUrl({ url: 'pages/PanLoginPage', params: { kind: kindKey } });
              }
            }).catch((): void => {});
            return;
          }
        } catch (_pce) {}
      }

      // 网盘直链拦截：识�?ali:// quark:// uc:// 115:// baidu:// 等，换成短时直链
      if (PanResolver.isPanUrl(this.playUrl)) {
        try {
          const panRes = await PanResolver.resolve(this.playUrl);
          if (seq !== this.playRequestSeq || this.disposed) { return; }
          if (panRes.items.length === 0) {
            this.hasError = true;
            this.errorMsg = panRes.error;
            this.loading = false;
            return;
          }
          this.panItems = panRes.items;
          if (panRes.items.length > 1 && selectedPanIndex < 0) {
            const buttons: promptAction.Button[] = [];
            for (let i: number = 0; i < panRes.items.length; i++) {
              const it: PanPlayItem = panRes.items[i];
              buttons.push({ text: it.label, color: $r('app.color.font_on_brand') });
            }
            buttons.push({ text: '取消', color: $r('app.color.font_secondary') });
            promptAction.showDialog({
              title: '选择网盘线路',
              message: '检测到 ' + String(panRes.items.length) + ' 条可用线路',
              buttons: buttons
            }).then((r): void => {
              if (r.index < 0 || r.index >= panRes.items.length) {
                this.loading = false;
                this.hasError = true;
                this.errorMsg = '已取消播放';
                return;
              }
              this.loadPlayUrl(r.index).catch((e: Error): void => {
                this.hasError = true;
                this.errorMsg = e.message;
                this.loading = false;
              });
            }).catch((): void => {});
            return;
          }
          await this.applyPanItem(selectedPanIndex >= 0 ? selectedPanIndex : 0);
          hilog.info(0x0001, 'YSC', 'PanResolver ok, url=%{public}s headers=%{public}d', this.playUrl, this.playHeaders.size);
        } catch (pe) {
          this.hasError = true;
          this.errorMsg = '网盘解析失败：' + formatError(pe);
          this.loading = false;
          return;
        }
      }
      const engine: string = this.forceSystemEngine
        ? '系统内核'
        : await PreferencesUtil.get('player_engine', 'mpv 内核');
      if (seq !== this.playRequestSeq || this.disposed) { return; }
      if (engine === 'mpv 内核') {
        this.loading = false;
        this.openMpvPage(true);
        return;
      }
      if (!this.avPlayer) {
        let waitCount: number = 0;
        while (!this.avPlayer && waitCount < 60) {
          await new Promise<void>((resolve: () => void): void => { setTimeout((): void => { resolve(); }, 50); });
          waitCount++;
          if (seq !== this.playRequestSeq || this.disposed) { return; }
        }
      }
      if (seq !== this.playRequestSeq || this.disposed) { return; }
      this.startPlayback();
    } catch (e) {
      if (seq !== this.playRequestSeq || this.disposed) { return; }
      this.scheduleAutoNextRetry(autoNextRetryLeft, seq);
      this.hasError = true;
      this.errorMsg = formatError(e);
      this.loading = false;
    }
    // Don't clear loading here - it will be cleared when playback actually starts (playing state)
  }

  /** 自动切集无人值守：解析瞬时失败时延迟重解析一次，绕过已消费/过期的预取缓存 */
  private scheduleAutoNextRetry(retryLeft: number, seq: number): void {
    if (retryLeft <= 0 || this.disposed || seq !== this.playRequestSeq) { return; }
    this.scheduleTimer((): void => {
      if (this.disposed || seq !== this.playRequestSeq) { return; }
      hilog.warn(0x0001, 'YSC', 'auto next episode parse failed, retry once ep=%{public}d', this.epIndex);
      this.loadPlayUrl(-1, retryLeft - 1, false).catch((): void => {});
    }, 400);
  }

  async checkResume() {
    const record: HistoryRecord | null = await HistoryRepository.get(this.vodId, this.sourceKey);
    if (record) {
      this.loadWatchedEps(record.watchedEps ?? '');
      this.loadEpProgress(record.epProgress ?? '');
      if (record.position > 10000 && record.epIndex === this.epIndex) {
        this.savedResumeMs = record.position;
        this.savedResumeEpIndex = record.epIndex;
      }
    }
    // 详情页按剧名跨源/跨线路恢复：直接用传入的该集时间点兜底
    if (this.savedResumeMs <= 0 && this.incomingResumeMs > 10000) {
      this.savedResumeMs = this.incomingResumeMs;
      this.savedResumeEpIndex = this.epIndex;
    }
  }

  private loadWatchedEps(raw: string): void {
    const set: Set<string> = new Set<string>();
    if (raw && raw.length > 0) {
      try {
        const arr: Object = JSON.parse(raw) as Object;
        if (Array.isArray(arr)) {
          const list: string[] = arr as string[];
          for (const it of list) { if (typeof it === 'string' && it.length > 0) set.add(it); }
        }
      } catch (_e) {}
    }
    this.watchedEps = set;
  }

  private serializeWatchedEps(): string {
    const arr: string[] = [];
    this.watchedEps.forEach((v: string): void => { arr.push(v); });
    return JSON.stringify(arr);
  }

  private watchedKey(flag: string, epIndex: number): string { return flag + '|' + String(epIndex); }

  private loadEpProgress(raw: string): void {
    const map: Map<string, string> = new Map<string, string>();
    if (raw && raw.length > 0) {
      try {
        const obj: Object = JSON.parse(raw) as Object;
        if (obj && typeof obj === 'object') {
          const rec: Record<string, string> = obj as Record<string, string>;
          for (const k of Object.keys(rec)) {
            const v: string = rec[k];
            if (typeof v === 'string' && v.length > 0) map.set(k, v);
          }
        }
      } catch (_e) {}
    }
    this.epProgress = map;
  }

  private serializeEpProgress(): string {
    const obj: Record<string, string> = {};
    this.epProgress.forEach((v: string, k: string): void => { obj[k] = v; });
    return JSON.stringify(obj);
  }

  private updateCurrentEpProgress(position: number, duration: number): void {
    if (!this.flag || this.epIndex < 0) return;
    if (position < 3000 || duration <= 0) return;
    const key: string = this.watchedKey(this.flag, this.epIndex);
    const next: Map<string, string> = new Map<string, string>();
    this.epProgress.forEach((v: string, k: string): void => { next.set(k, v); });
    next.set(key, String(Math.floor(position)) + '|' + String(Math.floor(duration)));
    this.epProgress = next;
  }

  private markCurrentWatched(): void {
    if (!this.flag || this.epIndex < 0) return;
    const key: string = this.watchedKey(this.flag, this.epIndex);
    if (!this.watchedEps.has(key)) {
      const next: Set<string> = new Set<string>();
      this.watchedEps.forEach((v: string): void => { next.add(v); });
      next.add(key);
      this.watchedEps = next;
    }
  }

  private applySavedResumeIfNeeded(): void {
    if (this.restartFromZero) { return; }
    if (this.savedResumeMs > 10000 && this.savedResumeEpIndex === this.epIndex && this.avPlayer) {
      const target: number = this.savedResumeMs;
      try { this.avPlayer.seek(target); } catch (_e) {}
      this.setProgressDisplay(target);
    }
  }

  private clearSeekBuffering(): void {
    this.bufferingHint = false;
    if (this.seekBufferingTimerId !== -1) {
      clearTimeout(this.seekBufferingTimerId);
      this.seekBufferingTimerId = -1;
    }
  }

  private beginSeekBuffering(targetMs: number): void {
    this.bufferingHint = true;
    this.seekBufferTargetMs = targetMs;
    if (this.seekBufferingTimerId !== -1) { clearTimeout(this.seekBufferingTimerId); }
    this.seekBufferingTimerId = setTimeout((): void => {
      this.seekBufferingTimerId = -1;
      this.bufferingHint = false;
    }, 15000);
  }

  private setProgressDisplay(ms: number): void {
    const value: number = Math.max(0, ms);
    this.progress.currentMs = value;
    this.progress.sliderMs = value;
    PlaybackClock.setPosition(value / 1000);
  }

  restartCurrentEpisode(): void {
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups(''); });
    // 记住原恢复点，允许用户反�?
    if (!this.restartFromZero && this.progress.currentMs > 5000) {
      this.savedResumeMs = this.progress.currentMs;
      this.savedResumeEpIndex = this.epIndex;
    }
    this.restartFromZero = true;
    if (this.avPlayer) { try { this.avPlayer.seek(0); if (this.isPlaying) { this.beginSeekBuffering(0); } } catch (_e) {} }
    this.setProgressDisplay(0);
    this.resetSkipFlags();
    this.startRestartRevertTimer();
    this.showControlsAutoHide();
  }

  private startRestartRevertTimer(): void {
    this.clearRestartRevertTimer();
    this.restartRevertTimerId = setTimeout((): void => {
      this.restartRevertTimerId = -1;
      this.restartFromZero = false;
    }, 5000);
  }

  private clearRestartRevertTimer(): void {
    if (this.restartRevertTimerId !== -1) {
      clearTimeout(this.restartRevertTimerId);
      this.restartRevertTimerId = -1;
    }
  }

  resumeSavedPosition(): void {
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups(''); });
    this.clearRestartRevertTimer();
    if (this.savedResumeMs > 0 && this.avPlayer) {
      const target: number = this.savedResumeMs;
      try { this.avPlayer.seek(target); if (this.isPlaying) { this.beginSeekBuffering(target); } } catch (_e) {}
      this.setProgressDisplay(target);
    }
    this.restartFromZero = false;
    this.showControlsAutoHide();
  }

  resumeFromPosition() {
    if (this.avPlayer && this.savedResumeMs > 0) {
      try { this.avPlayer.seek(this.savedResumeMs); if (this.isPlaying) { this.beginSeekBuffering(this.savedResumeMs); } } catch (_e) {}
      this.setProgressDisplay(this.savedResumeMs);
    }
    this.showResumeDialog = false;
  }

  dismissResume() {
    this.showResumeDialog = false;
  }

  private toggleDanmaku(): void {
    this.danmakuEnabled = !this.danmakuEnabled;
    PreferencesUtil.putBool('danmaku_enabled', this.danmakuEnabled).catch((): void => {});
    if (this.danmakuEnabled && this.danmakuItems.length === 0) {
      this.loadDanmaku().catch((): void => {});
    }
  }

  private reloadDanmakuStyle(): void {
    loadDanmakuPrefs().then((p: DanmakuPrefs): void => { this.applyDanmakuPrefs(p); }).catch((): void => {});
  }

  private async loadDanmaku(): Promise<void> {
    if (this.danmakuLoading) { return; }
    this.danmakuLoading = true;
    try {
      const enabled: boolean = await PreferencesUtil.getBool('danmaku_enabled', false);
      this.danmakuEnabled = enabled;
      if (!enabled) { return; }
      const local: string = await PreferencesUtil.get('danmaku_local_path', '');
      if (local.length > 0) {
        const localItems: DanmakuItem[] = DanmakuService.loadLocal(local);
        if (localItems.length > 0) {
          this.danmakuItems = localItems;
          return;
        }
      }
      const auto: boolean = await PreferencesUtil.getBool('danmaku_auto', false);
      if (!auto) { return; }
      let api: string = await PreferencesUtil.get('danmaku_api_url', DEFAULT_DANMAKU_API);
      if (api.trim().length === 0) { api = DEFAULT_DANMAKU_API; }
      const titleRaw: string = this.name.length > 0 ? this.name : (this.vodInfo ? this.vodInfo.name : '');
      const title: string = DanmakuService.cleanTitle(titleRaw);
      if (title.length === 0) { return; }
      const episode: string = this.epName.length > 0 ? this.epName : ('第' + (this.epIndex + 1) + '集');
      const candidates = await DanmakuService.searchCandidates(api, title, episode);
      if (candidates.length > 0) {
        const items: DanmakuItem[] = await DanmakuService.load(candidates[0].url);
        if (!this.disposed) {
          this.danmakuItems = items;
          hilog.info(0x0001, 'YSC', 'danmaku loaded %{public}d for %{public}s', items.length, title);
        }
      } else {
        hilog.warn(0x0001, 'YSC', 'danmaku no candidate for %{public}s %{public}s', title, episode);
      }
    } catch (e) {
      hilog.warn(0x0001, 'YSC', 'danmaku load failed: %{public}s', String(e));
    } finally {
      this.danmakuLoading = false;
    }
  }

  async loadDetail() {
    try {
      const info = await SourceViewModel.getDetailContent(this.sourceKey, [this.vodId]);
      if (info) {
        if ((info.name.length === 0 || info.name === '片名') && this.name.trim().length > 0) {
          info.name = this.name;
        }
        if (info.pic.length === 0 && this.paramPic.length > 0) {
          info.pic = this.paramPic;
        }
        this.vodInfo = info;
        this.seriesDS.setData(this.getCurrentSeries());
        this.updateCastMetadata();
        for (let i = 0; i < info.seriesFlags.length; i++) {
          if (info.seriesFlags[i].name === this.flag) {
            this.currentFlagIndex = i;
            this.seriesDS.setData(this.getCurrentSeries());
            break;
          }
        }
      }
    } catch (_e) {
    }
    this.loadDanmaku().catch((): void => {});
  }

  async saveHistory(position: number = -1, duration: number = -1) {
    if (this.vodId.length === 0 || this.sourceKey.length === 0) return;
    const savedPosition: number = position >= 0 ? position : this.progress.currentMs;
    const savedDuration: number = duration > 0 ? duration : this.duration;
    const currentPic: string = this.vodInfo !== null && this.vodInfo.pic.length > 0 ? this.vodInfo.pic : this.paramPic;
    this.historySaver.save({
      vodId: this.vodId,
      sourceKey: this.sourceKey,
      name: this.name,
      pic: currentPic,
      epName: this.epName,
      epIndex: this.epIndex,
      flag: this.flag,
      updateTime: Date.now(),
      duration: savedDuration,
      position: savedPosition,
      watchedEps: this.serializeWatchedEps(),
      epProgress: this.serializeEpProgress(),
      epUrl: this.epUrl,
      episodes: JSON.stringify(this.getCurrentSeries().map((s: VodSeries): MpvEpisodeParam => ({ name: s.name, url: s.url }))),
      playerEngine: '系统内核'
    });
  }

  /** 临近当前集结尾时预取下一集播放地址，缩短切集等待 */
  private maybePrefetchNextEpisode(timeMs: number): void {
    if (this.duration <= 0 || timeMs < this.duration - 30000) { return; }
    const nextIdx: number = this.epIndex + 1;
    const series: VodSeries[] = this.getCurrentSeries();
    if (nextIdx >= series.length || nextIdx < 0) { return; }
    const key: string = this.flag + '|' + String(nextIdx);
    if (this.prefetchedNextKey === key) { return; }
    const url: string = series[nextIdx].url;
    if (this.sourceKey.length === 0 || url.length === 0) { return; }
    this.prefetchedNextKey = key;
    SourceViewModel.prefetchPlayContent(this.sourceKey, this.flag, url);
  }

  private startProgressSaveTimer(): void {
    if (this.progressSaveTimerId !== -1) return;
    this.progressSaveTimerId = setInterval((): void => {
      if (this.avPlayer && this.hasActuallyPlayed && this.progress.currentMs > 3000) {
        this.updateCurrentEpProgress(this.progress.currentMs, this.duration);
        this.saveHistory(this.progress.currentMs, this.duration);
      }
    }, 10000);
  }

  private stopProgressSaveTimer(): void {
    if (this.progressSaveTimerId !== -1) {
      clearInterval(this.progressSaveTimerId);
      this.progressSaveTimerId = -1;
    }
  }

  useSidePanel(): boolean {
    return this.isLand || isLandscape() || (this.containerW > 0 && this.containerH > 0 && this.containerW > this.containerH);
  }

  skipDockWidth(): number {
    const w: number = this.containerW;
    return w > 0 ? Math.floor(w * 0.42) : 420;
  }

  rightDockWidth(): number {
    const w: number = this.containerW;
    return w > 0 ? Math.floor(w / 3) : 320;
  }

  episodeNames(): string[] {
    const list: VodSeries[] = this.getCurrentSeries();
    return list.map((s: VodSeries): string => s.name);
  }

  episodeSubtitle(): string {
    const info: VodInfo | null = this.vodInfo;
    if (info !== null && info.note.length > 0) {
      return info.note;
    }
    return '共' + this.getCurrentSeries().length + '集';
  }

  getCurrentSeries(): VodSeries[] {
    const info = this.vodInfo;
    if (!info || info.seriesFlags.length === 0) return [];
    const flag = info.seriesFlags[this.currentFlagIndex];
    if (!flag) return [];
    return info.seriesMap.get(flag.name) || [];
  }

  playEpisode(index: number, auto: boolean = false) {
    const series = this.getCurrentSeries();
    if (index < 0 || index >= series.length) return;
    this.autoSwitchTriedFlags = new Set<string>();
    if (this.hasActuallyPlayed && this.progress.currentMs > 30000) { this.markCurrentWatched(); }
    if (this.hasActuallyPlayed) { this.updateCurrentEpProgress(this.progress.currentMs, this.duration); }
    // 切换到新集：清掉旧集的记忆恢复点
    this.savedResumeMs = 0;
    this.savedResumeEpIndex = -1;
    this.restartFromZero = false;
    this.mpvFallbackTried = false;
    this.clearAbLoopSilent();
    this.setProgressDisplay(0);
    this.historySaver.reset();
    this.resetSkipFlags();
    this.epIndex = index;
    this.epName = series[index].name;
    this.epUrl = series[index].url;
    this.loadPlayUrl(-1, auto ? 1 : 0, true);
    this.showEpisodes = false;
  }

  private closeEpisodesPanel(): void {
    // 一次只能打开一个弹框：关闭所有悬浮弹框（
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => {
      this.closeOtherPopups('');
    });
  }

  prevEpisode() {
    this.closeEpisodesPanel();
    if (this.epIndex > 0) this.playEpisode(this.epIndex - 1);
    this.showControlsAutoHide();
  }

  nextEpisode(auto: boolean = false) {
    this.closeEpisodesPanel();
    const series = this.getCurrentSeries();
    if (this.epIndex < series.length - 1) this.playEpisode(this.epIndex + 1, auto);
    this.showControlsAutoHide();
  }

  onFlagClick(index: number) {
    this.currentFlagIndex = index;
    this.seriesDS.setData(this.getCurrentSeries());
    const info = this.vodInfo;
    if (info) {
      const flag = info.seriesFlags[index];
      if (flag) {
        this.flag = flag.name;
        this.playEpisode(0);
      }
    }
  }

  togglePlay() {
    this.closeEpisodesPanel();
    if (this.isPlaying) {
      if (this.avPlayer) { this.avPlayer.pause(); }
      this.isPlaying = false;
      this.setPiPAutoStart(false);
      this.danmakuPlaying = false;
      this.castHelper.setPlaying(false);
    } else {
      if (this.avPlayer) { this.avPlayer.play(); }
      this.isPlaying = true;
      this.setPiPAutoStart(true);
      this.danmakuPlaying = true;
      this.castHelper.setPlaying(true);
    }
    this.showControlsAutoHide();
  }

  toggleSpeedMenu() {
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => {
      const willOpen = !this.showSpeedMenu;
      this.closeOtherPopups('speed');
      this.showSpeedMenu = willOpen;
    });
    this.showControlsAutoHide();
  }

  toggleSkipSettings(): void {
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => {
      const willOpen = !this.showSkipSettings;
      this.closeOtherPopups('skip');
      this.showSkipSettings = willOpen;
    });
    this.showControlsAutoHide();
  }

  toggleVideoSkip(): void {
    this.videoSkipEnabled = !this.videoSkipEnabled;
    this.saveVideoSkipConfig().catch((): void => {});
  }

  onSpeedSelect(speed: number) {
    this.playbackSpeed = speed;
    this.setPlayerSpeed(speed);
    this.showSpeedMenu = false;
    this.showControlsAutoHide();
  }

  onScaleModeClick() {
    this.closeEpisodesPanel();
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.showSpeedMenu = false; });
    this.scaleModeIndex = (this.scaleModeIndex + 1) % SCALE_MODES.length;
    this.showControlsAutoHide();
  }

  private subtitleTitle(): string {
    if (this.vodInfo !== null && this.vodInfo.name.length > 0) return this.vodInfo.name;
    return this.name;
  }

  /** 是否为磁力引擎打开的本地 HTTP Range 流（127.0.0.1:<port>/s/...） */
  private isMagnetStreamUrl(): boolean {
    return /^http:\/\/127\.0\.0\.1:\d+\/s\//i.test(this.playUrl.trim());
  }

  /** 本地磁力 Range 流中无音轨且带多条内嵌字幕的 MKV，系统 AVPlayer 多轨同步易出现
   *  CheckConfig 61442 / Request buffer failed 61447 停顿；这类片源默认不选内嵌字幕。
   */
  private isMagnetMultiSubtitleRisk(audioCount: number, subtitleCount: number): boolean {
    return this.isMagnetStreamUrl() && audioCount === 0 && subtitleCount >= 2;
  }

  /**
   * 读取影片内嵌音轨/字幕，并同步当前选中态。
   * getSelectedTracks 在部分系统版本可能不可用，失败时再用 getCurrentTrack 兜底。
   */
  private async refreshTracks(): Promise<void> {
    const player: media.AVPlayer | null = this.avPlayer;
    if (!player) return;
    const seq: number = ++this.trackRefreshSeq;
    try {
      const descriptions: media.MediaDescription[] = await player.getTrackDescription();
      let selected: number[] = [];
      try {
        selected = await player.getSelectedTracks();
      } catch (_e) {}
      if (selected.length === 0) {
        try {
          const audioSel: number = await player.getCurrentTrack(media.MediaType.MEDIA_TYPE_AUD);
          if (audioSel >= 0) selected.push(audioSel);
        } catch (_e) {}
        try {
          const subSel: number = await player.getCurrentTrack(media.MediaType.MEDIA_TYPE_SUBTITLE);
          if (subSel >= 0) selected.push(subSel);
        } catch (_e) {}
      }
      const audioList: PlayerTrackOption[] = [];
      const subtitleList: PlayerTrackOption[] = [];
      // 用户显式选择的轨道优先，避免播放器异步查询结果滞后导致回显成默认值
      const chosenAudioId: string = this.selectedAudioTrackId;
      const chosenSubtitleId: string = this.selectedSubtitleTrackId;
      for (const track of descriptions) {
        const type: number = Number(track[media.MediaDescriptionKey.MD_KEY_TRACK_TYPE]);
        if (type !== media.MediaType.MEDIA_TYPE_AUD && type !== media.MediaType.MEDIA_TYPE_SUBTITLE) continue;
        const index: number = Number(track[media.MediaDescriptionKey.MD_KEY_TRACK_INDEX]);
        if (!Number.isFinite(index) || index < 0) continue;
        const lang: string = String(track[media.MediaDescriptionKey.MD_KEY_LANGUAGE] ?? '');
        const name: string = String(track[media.MediaDescriptionKey.MD_KEY_TRACK_NAME] ?? '');
        const codec: string = String(track[media.MediaDescriptionKey.MD_KEY_CODEC_MIME] ?? '');
        const isAudio: boolean = type === media.MediaType.MEDIA_TYPE_AUD;
        const label: string = buildTrackLabel(name, lang, codec, String(index), isAudio);
        const chosenId: string = isAudio ? chosenAudioId : chosenSubtitleId;
        const isSelected: boolean = chosenId.length > 0
          ? chosenId === String(index)
          : selected.indexOf(index) >= 0;
        const option: PlayerTrackOption = {
          id: String(index),
          type: isAudio ? 'audio' : 'subtitle',
          label: label,
          lang: lang,
          selected: isSelected,
          external: false
        };
        if (type === media.MediaType.MEDIA_TYPE_AUD) {
          audioList.push(option);
        } else {
          subtitleList.push(option);
        }
      }
      if (seq !== this.trackRefreshSeq) return;
      // 本地磁力流 + 无音轨 + 多内嵌字幕：自动取消全部内嵌字幕轨，降低 AVPlayer 多轨同步停顿概率。
      // 仅首次触发一次，用户仍可在字幕菜单手动开启或改用 mpv 内核。
      if (!this.magnetSubtitleSkipApplied && this.isMagnetMultiSubtitleRisk(audioList.length, subtitleList.length)) {
        this.magnetSubtitleSkipApplied = true;
        this.subtitleUserDisabled = true;
        this.selectedSubtitleTrackId = 'off';
        for (const track of subtitleList) {
          try { await player.deselectTrack(Number(track.id)); } catch (_e) {}
        }
        for (const option of subtitleList) { option.selected = false; }
        hilog.info(0x0001, 'PlayerPage', 'magnet multi-subtitle guard: embedded subtitles deselected audio=%{public}d subtitle=%{public}d',
          audioList.length, subtitleList.length);
        promptAction.showToast({ message: '多内嵌字幕磁力片源已默认关闭字幕，可在设置中切换 mpv 内核' });
      }
      this.audioTracks = audioList;
      this.embeddedSubtitleTracks = subtitleList;
      const selectedAudio: PlayerTrackOption | undefined = audioList.find((t: PlayerTrackOption): boolean => t.selected);
      this.audioLabel = selectedAudio === undefined ? '音轨' : '音轨';
      hilog.info(0x0001, 'PlayerPage', 'tracks refreshed audio=%{public}d subtitle=%{public}d selected=%{public}s',
        audioList.length, subtitleList.length, selected.join(','));
    } catch (e) {
      hilog.warn(0x0001, 'PlayerPage', 'refreshTracks failed %{public}s', String(e));
    }
  }

  private async selectAudioTrack(item: PlayerTrackOption): Promise<void> {
    const player: media.AVPlayer | null = this.avPlayer;
    if (!player) return;
    try {
      await player.selectTrack(Number(item.id));
      this.selectedAudioTrackId = item.id;
      this.audioLabel = '音轨';
      promptAction.showToast({ message: '音轨：' + item.label });
      await this.refreshTracks();
    } catch (e) {
      hilog.error(0x0001, 'PlayerPage', 'select audio track failed %{public}s', String(e));
      promptAction.showToast({ message: '音轨切换失败' });
    }
  }

  private async selectEmbeddedSubtitleTrack(item: PlayerTrackOption): Promise<void> {
    const player: media.AVPlayer | null = this.avPlayer;
    if (!player) return;
    try {
      await player.selectTrack(Number(item.id));
      this.subtitleUserDisabled = false;
      this.selectedSubtitleTrackId = item.id;
      promptAction.showToast({ message: '字幕：' + item.label });
      await this.refreshTracks();
    } catch (e) {
      hilog.error(0x0001, 'PlayerPage', 'select embedded subtitle failed %{public}s', String(e));
      promptAction.showToast({ message: '字幕切换失败' });
    }
  }

  private selectSubtitleTrack(): void {
    const player = this.avPlayer;
    if (!player) return;
    this.scheduleTimer((): void => {
      try {
        player.getTrackDescription((err: BusinessError, tracks: media.MediaDescription[]): void => {
          if (err) {
            hilog.error(0x0001, 'PlayerPage', 'getTrackDescription failed %{public}s', err.message);
            return;
          }
          const subIndexes: number[] = [];
          for (const track of tracks) {
            const type: number = Number(track[media.MediaDescriptionKey.MD_KEY_TRACK_TYPE]);
            if (type !== media.MediaType.MEDIA_TYPE_SUBTITLE) continue;
            const index: number = Number(track[media.MediaDescriptionKey.MD_KEY_TRACK_INDEX]);
            if (Number.isFinite(index) && index >= 0) subIndexes.push(index);
          }
          if (this.isMagnetStreamUrl()) {
            // 外挂字幕由 addSubtitleFromFd/addSubtitleFromUrl 追加在轨道列表末尾。
            // 磁力流中只选中最新挂载的字幕，取消其余内嵌字幕，避免多条字幕轨同时启用。
            const target: number = subIndexes[subIndexes.length - 1];
            if (!Number.isFinite(target)) return;
            for (const index of subIndexes) {
              try {
                if (index === target) {
                  player.selectTrack(index);
                  hilog.info(0x0001, 'PlayerPage', 'magnet subtitle track selected index=%{public}d', index);
                } else {
                  player.deselectTrack(index);
                }
              } catch (e) {
                hilog.error(0x0001, 'PlayerPage', 'selectTrack failed %{public}s', String(e));
              }
            }
            return;
          }
          for (const index of subIndexes) {
            try {
              player.selectTrack(index);
              hilog.info(0x0001, 'PlayerPage', 'subtitle track selected index=%{public}d', index);
            } catch (e) {
              hilog.error(0x0001, 'PlayerPage', 'selectTrack failed %{public}s', String(e));
            }
          }
        });
      } catch (e) {
        hilog.error(0x0001, 'PlayerPage', 'selectSubtitleTrack failed %{public}s', String(e));
      }
    }, 300);
  }

  private attachSubtitleByFd(): void {
    if (this.subtitlePath.length === 0 || !this.avPlayer) return;
    try {
      if (this.subtitleFd >= 0) { fs.closeSync(this.subtitleFd); this.subtitleFd = -1; }
      const f = fs.openSync(this.subtitlePath, fs.OpenMode.READ_ONLY);
      this.subtitleFd = f.fd;
      hilog.info(0x0001, 'PlayerPage', 'subtitle fd opened=%{public}d', this.subtitleFd);
      this.avPlayer.addSubtitleFromFd(this.subtitleFd);
      hilog.info(0x0001, 'PlayerPage', 'subtitle attached by fd');
      this.selectSubtitleTrack();
    } catch (e) {
      hilog.error(0x0001, 'PlayerPage', 'open subtitle fd failed: %{public}s', String(e));
    }
  }

  private makeSubtitleSession(filesDir: string): SubtitleSession {
    return new SubtitleSession(this.subtitleService, filesDir, this.subtitleTitle(), this.epName);
  }

  private autoLoadLocalSubtitle(): void {
    if (this.subtitleUserDisabled || this.subtitlePath.length > 0) return;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const path: string = this.makeSubtitleSession(ctx.filesDir).findLocal();
      if (path.length > 0) {
        this.subtitlePath = path;
        this.subtitleLabel = '字幕';
        this.attachSavedSubtitle();
        hilog.info(0x0001, 'PlayerPage', 'auto subtitle loaded %{public}s', path);
      }
    } catch (e) {
      hilog.error(0x0001, 'PlayerPage', 'auto subtitle failed');
    }
  }

  private attachSavedSubtitle(): void {
    if (this.subtitlePath.length === 0 || !this.avPlayer) return;
    hilog.info(0x0001, 'PlayerPage', 'attach subtitle path=%{public}s exists=%{public}d state=%{public}s',
      this.subtitlePath, fs.accessSync(this.subtitlePath) ? 1 : 0, this.avPlayer.state);
    try {
      this.avPlayer.addSubtitleFromUrl('file://' + this.subtitlePath);
      hilog.info(0x0001, 'PlayerPage', 'subtitle attached by url');
      this.selectSubtitleTrack();
    } catch (e) {
      hilog.error(0x0001, 'PlayerPage', 'addSubtitleByUrl throw: %{public}s; try fd', String(e));
      this.attachSubtitleByFd();
    }
  }

  private async applySubtitlePath(path: string): Promise<void> {
    this.subtitlePath = path;
    this.subtitleLabel = '字幕';
    this.attachSavedSubtitle();
  }

  private async searchOnlineSubtitle(): Promise<void> {
    if (this.subtitleBusy) return;
    this.subtitleBusy = true;
    this.subtitleCandidates = [];
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const list: SubtitleCandidate[] = await this.makeSubtitleSession(ctx.filesDir).searchOnline();
      this.subtitleCandidates = list;
      promptAction.showToast({ message: list.length > 0 ? ('找到 ' + list.length + ' 个字幕') : '未找到匹配字幕' });
    } catch (e) {
      promptAction.showToast({ message: '在线搜索失败：' + String((e as Error).message || e) });
    } finally {
      this.subtitleBusy = false;
    }
  }

  private async pickLocalSubtitle(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const path: string = await this.makeSubtitleSession(ctx.filesDir).pickLocal(ctx);
      if (path.length === 0) return;
      this.subtitleUserDisabled = false;
      await this.applySubtitlePath(path);
      this.showSubtitleMenu = false;
      promptAction.showToast({ message: '本地字幕已加载' });
    } catch (e) {
      promptAction.showToast({ message: '本地字幕加载失败' });
    }
  }

  private async downloadSubtitle(item: SubtitleCandidate): Promise<void> {
    if (this.subtitleBusy) return;
    this.subtitleBusy = true;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const path: string = await this.makeSubtitleSession(ctx.filesDir).downloadAndRemember(item);
      this.subtitleUserDisabled = false;
      await this.applySubtitlePath(path);
      this.showSubtitleMenu = false;
      promptAction.showToast({ message: '字幕已加载：' + item.language });
    } catch (e) {
      promptAction.showToast({ message: '字幕下载失败：' + String((e as Error).message || e) });
    } finally {
      this.subtitleBusy = false;
    }
  }

  private async closeSubtitle(keepMenu: boolean = false): Promise<void> {
    if (this.subtitleFd >= 0) { try { fs.closeSync(this.subtitleFd); } catch (_e) {} this.subtitleFd = -1; }
    this.subtitlePath = '';
    this.subtitleLabel = '字幕';
    this.subtitleCandidates = [];
    this.subtitleUserDisabled = true;
    this.selectedSubtitleTrackId = 'off';
    if (!keepMenu) this.showSubtitleMenu = false;
    const player: media.AVPlayer | null = this.avPlayer;
    if (player !== null) {
      for (const track of this.embeddedSubtitleTracks) {
        try { await player.deselectTrack(Number(track.id)); } catch (_e) {}
      }
    }
    promptAction.showToast({ message: '字幕已关闭' });
  }

  /** 字幕统一开关：关闭所有字幕，开启时恢复首条内嵌字幕或允许添加外挂字幕 */
  private async setSubtitleEnabled(isOn: boolean): Promise<void> {
    if (!isOn) {
      await this.closeSubtitle(true);
      return;
    }
    this.subtitleUserDisabled = false;
    if (this.embeddedSubtitleTracks.length > 0) {
      await this.selectEmbeddedSubtitleTrack(this.embeddedSubtitleTracks[0]);
    } else {
      await this.refreshTracks();
      promptAction.showToast({ message: '字幕已开启，可添加外挂字幕' });
    }
  }

  // 一次只能打开一个弹框：关闭所有悬浮弹框（
  hasAnyPopup(): boolean {
    return this.showEpisodes || this.showSpeedMenu || this.showResumeDialog || this.showSkipSettings
      || this.showSubtitleMenu || this.showAudioMenu || this.showAudioGainMenu
      || this.showInfoPanel || this.showAbLoopMenu || this.showLoopMenu;
  }

  closeOtherPopups(keep: string = ''): boolean {
    let closedAny = false;
    if (keep !== 'episodes' && this.showEpisodes) { this.showEpisodes = false; closedAny = true; }
    if (keep !== 'speed' && this.showSpeedMenu) { this.showSpeedMenu = false; closedAny = true; }
    if (keep !== 'resume' && this.showResumeDialog) { this.showResumeDialog = false; closedAny = true; }
    if (keep !== 'skip' && this.showSkipSettings) { this.showSkipSettings = false; closedAny = true; }
    if (keep !== 'subtitle' && this.showSubtitleMenu) { this.showSubtitleMenu = false; closedAny = true; }
    if (keep !== 'audio' && this.showAudioMenu) { this.showAudioMenu = false; closedAny = true; }
    if (keep !== 'audioGain' && this.showAudioGainMenu) { this.showAudioGainMenu = false; closedAny = true; }
    if (keep !== 'info' && this.showInfoPanel) { this.showInfoPanel = false; this.stopInfoAutoRefresh(); closedAny = true; }
    if (keep !== 'abloop' && this.showAbLoopMenu) { this.showAbLoopMenu = false; closedAny = true; }
    if (keep !== 'loop' && this.showLoopMenu) { this.showLoopMenu = false; closedAny = true; }
    return closedAny;
  }

  /** 读取 AVPlayer 的响度/循环偏好 */
  private loadPlaybackModePrefs(): void {
    this.loopMode = PreferencesUtil.getSync('av_loop_mode', '不循环');
    if (['不循环', '单集循环', '列表循环'].indexOf(this.loopMode) < 0) { this.loopMode = '不循环'; }
    this.shuffleEnabled = PreferencesUtil.getBoolSync('av_shuffle', false);
    const cnt: number = Number(PreferencesUtil.getSync('av_ab_loop_count', '0'));
    this.abLoopCount = Number.isFinite(cnt) && cnt >= 0 ? Math.floor(cnt) : 0;
    const db: number = Number(PreferencesUtil.getSync('av_loudness_db', '0'));
    this.loudnessDb = Number.isFinite(db) ? Math.max(-90, Math.min(24, db)) : 0;
  }

  /** AVPlayer 无音频滤镜链，用系统响度增益提供简化音效 */
  private applyLoudness(): void {
    const p: media.AVPlayer | null = this.avPlayer;
    if (p === null) { return; }
    p.setLoudnessGain(this.loudnessDb).catch((e: Object): void => {
      hilog.warn(0x0001, 'PlayerPage', 'setLoudnessGain failed: %{public}s', String(e));
    });
  }

  private avGainPresetDb(preset: string): number {
    if (preset === '轻柔') { return -6; }
    if (preset === '增强') { return 3; }
    if (preset === '响亮') { return 6; }
    return 0;
  }

  private changeLoudness(db: number): void {
    this.loudnessDb = Math.max(-90, Math.min(24, Math.round(db * 2) / 2));
    PreferencesUtil.put('av_loudness_db', String(this.loudnessDb)).catch((): void => {});
    this.applyLoudness();
  }

  private openAudioGainMenu(): void {
    const willOpen: boolean = !this.showAudioGainMenu;
    this.closeOtherPopups('audioGain');
    this.showAudioGainMenu = willOpen;
    this.showControlsAutoHide();
  }

  private openInfoPanel(): void {
    const willOpen: boolean = !this.showInfoPanel;
    this.closeOtherPopups('info');
    this.showInfoPanel = willOpen;
    if (willOpen) {
      this.startInfoAutoRefresh();
    } else {
      this.stopInfoAutoRefresh();
    }
    this.showControlsAutoHide();
  }

  /** 播放信息面板打开期间每秒自动刷新，关闭/销毁时终止 */
  private startInfoAutoRefresh(): void {
    const seq: number = ++this.infoRefreshSeq;
    const tick = (): void => {
      if (this.disposed || !this.showInfoPanel || seq !== this.infoRefreshSeq) { return; }
      this.refreshPlaybackInfo();
      this.scheduleTimer(tick, 1000);
    };
    this.refreshPlaybackInfo();
    this.scheduleTimer(tick, 1000);
  }

  private stopInfoAutoRefresh(): void {
    this.infoRefreshSeq++;
  }

  /** 汇总 AVPlayer 播放信息：轨道编码/码率、网络缓冲、首帧与卡顿统计 */
  private async refreshPlaybackInfo(): Promise<void> {
    const p: media.AVPlayer | null = this.avPlayer;
    if (p === null) { return; }
    const lines: string[] = [];
    lines.push(`时长：${this.formatTime(this.duration)} · 倍速：x${this.playbackSpeed.toFixed(2)}`);
    try {
      const tracks: media.MediaDescription[] = await p.getTrackDescription();
      for (let i: number = 0; i < tracks.length; i++) {
        const t: media.MediaDescription = tracks[i];
        const type: string = String(t[media.MediaDescriptionKey.MD_KEY_TRACK_TYPE] ?? '');
        const codec: string = String(t[media.MediaDescriptionKey.MD_KEY_CODEC_MIME] ?? '');
        const bitrate: number = Number(t[media.MediaDescriptionKey.MD_KEY_BITRATE] ?? 0);
        const w: number = Number(t[media.MediaDescriptionKey.MD_KEY_WIDTH] ?? 0);
        const h: number = Number(t[media.MediaDescriptionKey.MD_KEY_HEIGHT] ?? 0);
        const fps: number = Number(t[media.MediaDescriptionKey.MD_KEY_FRAME_RATE] ?? 0) / 100;
        const ch: number = Number(t[media.MediaDescriptionKey.MD_KEY_AUD_CHANNEL_COUNT] ?? 0);
        const sr: number = Number(t[media.MediaDescriptionKey.MD_KEY_AUD_SAMPLE_RATE] ?? 0);
        if (w > 0 && h > 0) {
          lines.push(`视频：${codec} · ${w}×${h}${fps > 0 ? ' · ' + fps.toFixed(2) + 'fps' : ''}${bitrate > 0 ? ' · ' + (bitrate / 1000).toFixed(0) + 'kbps' : ''}`);
        } else if (type.indexOf('aud') >= 0 || ch > 0 || sr > 0) {
          const audioParts: string[] = [];
          if (codec.length > 0) { audioParts.push(codec); }
          if (sr > 0) { audioParts.push((sr / 1000).toFixed(1) + 'kHz'); }
          if (ch > 0) { audioParts.push(ch + '声道'); }
          if (bitrate > 0) { audioParts.push((bitrate / 1000).toFixed(0) + 'kbps'); }
          if (audioParts.length > 0) { lines.push('音频：' + audioParts.join(' · ')); }
        }
      }
    } catch (_e) {}
    try {
      const info: media.PlaybackInfo = await p.getPlaybackInfo();
      const rate: number = Number(info[media.PlaybackInfoKey.DOWNLOAD_RATE] ?? 0);
      const buf: number = Number(info[media.PlaybackInfoKey.BUFFER_DURATION] ?? 0);
      if (rate > 0) { lines.push(`下载速率：${(rate / 1000).toFixed(0)} kbps`); }
      if (buf > 0) { lines.push(`可播缓冲：${buf.toFixed(1)} 秒`); }
    } catch (_e) {}
    try {
      const metrics: media.PlaybackMetrics = await p.getPlaybackStatisticMetrics();
      const first: number = Number(metrics[media.PlaybackMetricsKey.FIRST_FRAME_DECAPSULATION_DURATION] ?? 0);
      const stall: number = Number(metrics[media.PlaybackMetricsKey.STALLING_COUNT] ?? 0);
      const stallMs: number = Number(metrics[media.PlaybackMetricsKey.TOTAL_STALLING_TIME] ?? 0);
      const lip: number = Number(metrics[media.PlaybackMetricsKey.LIP_ASYNC_COUNT] ?? 0);
      if (first > 0) { lines.push(`首帧解封装：${first.toFixed(0)} ms`); }
      lines.push(`卡顿：${stall} 次 · ${(stallMs / 1000).toFixed(1)} 秒`);
      lines.push(`音画不同步：${lip} 次`);
    } catch (_e) {}
    if (this.disposed || !this.showInfoPanel) { return; }
    this.playbackInfoText = lines.join('\n');
  }

  private openAbLoopMenu(): void {
    const willOpen: boolean = !this.showAbLoopMenu;
    this.closeOtherPopups('abloop');
    this.showAbLoopMenu = willOpen;
    this.showControlsAutoHide();
  }

  /** AVPlayer setPlaybackRange 限定播放区间，播完区间后在 completed 里回跳 A 点 */
  private setAbLoopPoint(which: 'A' | 'B'): void {
    const p: media.AVPlayer | null = this.avPlayer;
    if (p === null) { promptAction.showToast({ message: '播放器尚未就绪' }); return; }
    const t: number = this.progress.currentMs;
    if (which === 'A') {
      this.abLoopA = t;
      this.abLoopB = -1;
      this.abLoopPlayed = 0;
      promptAction.showToast({ message: '已设置 A 点 ' + this.formatTime(t) });
      return;
    }
    if (this.abLoopA < 0) { promptAction.showToast({ message: '请先设置 A 点' }); return; }
    if (t <= this.abLoopA + 500) { promptAction.showToast({ message: 'B 点需晚于 A 点' }); return; }
    this.abLoopB = t;
    this.abLoopPlayed = 0;
    const wasPlaying: boolean = this.isPlaying;
    const applyRange = (): Promise<void> => p.setPlaybackRange(this.abLoopA, this.abLoopB);
    const afterRange = (): void => {
      try {
        p.seek(this.abLoopA);
        if (wasPlaying) { p.play().catch((): void => {}); }
      } catch (_e) {}
    };
    const onError = (e: Object): void => {
      hilog.warn(0x0001, 'PlayerPage', 'setPlaybackRange failed: %{public}s', String(e));
      promptAction.showToast({ message: '当前片源不支持 A-B 循环' });
      this.abLoopB = -1;
      if (wasPlaying) { try { p.play(); } catch (_e) {} }
    };
    if (wasPlaying) {
      p.pause().then(applyRange).then(afterRange).catch(onError);
    } else {
      applyRange().then(afterRange).catch(onError);
    }
    promptAction.showToast({ message: 'A-B 循环已开启' });
  }

  private clearAbLoopSilent(preservePosition: boolean = false): void {
    const pos: number = this.progress.currentMs;
    this.abLoopA = -1;
    this.abLoopB = -1;
    this.abLoopPlayed = 0;
    const p: media.AVPlayer | null = this.avPlayer;
    // 切集后 startPlayback 会 reset() 自动清除区间；仅手动清除时需要撤销系统区间
    if (p === null || !preservePosition) { return; }
    const wasPlaying: boolean = this.isPlaying;
    const clearRange = (): Promise<void> => p.setPlaybackRange(0, -1);
    const afterClear = (): void => {
      try {
        if (pos > 0 && this.hasActuallyPlayed) { p.seek(pos); }
        if (wasPlaying) { p.play().catch((): void => {}); }
      } catch (_e) {}
    };
    if (wasPlaying) {
      p.pause().then(clearRange).then(afterClear).catch((e: Object): void => {
        hilog.warn(0x0001, 'PlayerPage', 'clear playback range failed: %{public}s', String(e));
        try { p.play(); } catch (_e) {}
      });
    } else {
      clearRange().then(afterClear).catch((e: Object): void => {
        hilog.warn(0x0001, 'PlayerPage', 'clear playback range failed: %{public}s', String(e));
      });
    }
  }

  private clearAbLoop(): void {
    this.clearAbLoopSilent(true);
    promptAction.showToast({ message: '已清除 A-B 循环' });
  }

  private setAbLoopCount(count: number): void {
    this.abLoopCount = count;
    this.abLoopPlayed = 0;
    PreferencesUtil.put('av_ab_loop_count', String(count)).catch((): void => {});
  }

  private openLoopMenu(): void {
    const willOpen: boolean = !this.showLoopMenu;
    this.closeOtherPopups('loop');
    this.showLoopMenu = willOpen;
    this.showControlsAutoHide();
  }

  private setLoopMode(mode: string): void {
    this.loopMode = mode;
    PreferencesUtil.put('av_loop_mode', mode).catch((): void => {});
    promptAction.showToast({ message: '循环模式：' + mode });
  }

  private setShuffleEnabled(enabled: boolean): void {
    this.shuffleEnabled = enabled;
    PreferencesUtil.putBool('av_shuffle', enabled).catch((): void => {});
  }

  /** 播完事件统一调度：A-B 循环 > 单集循环 > 随机/列表循环，返回 true 表示已消费 */
  private handleAvLoopCompletion(): boolean {
    if (!this.hasActuallyPlayed) { return false; }
    const p: media.AVPlayer | null = this.avPlayer;
    if (p === null) { return false; }
    hilog.info(0x0001, 'PlayerPage',
      'av completion: abA=%{public}d abB=%{public}d played=%{public}d abCount=%{public}d loopMode=%{public}s shuffle=%{public}d',
      this.abLoopA, this.abLoopB, this.abLoopPlayed, this.abLoopCount, this.loopMode, this.shuffleEnabled ? 1 : 0);
    if (this.abLoopA >= 0 && this.abLoopB > this.abLoopA) {
      this.abLoopPlayed++;
      if (this.abLoopCount === 0 || this.abLoopPlayed < this.abLoopCount) {
        // completed 状态允许调用 setPlaybackRange，重新下发区间避免内核在到达终点后自动解除
        p.setPlaybackRange(this.abLoopA, this.abLoopB).then((): void => {
          try { p.seek(this.abLoopA); p.play(); this.isPlaying = true; } catch (_e) {}
        }).catch((): void => {
          try { p.seek(this.abLoopA); p.play(); this.isPlaying = true; } catch (_e) {}
        });
        return true;
      }
      this.clearAbLoopSilent();
    }
    if (this.loopMode === '单集循环') {
      try { p.seek(0); p.play(); this.isPlaying = true; } catch (_e) {}
      return true;
    }
    const series = this.getCurrentSeries();
    if (series.length <= 1) { return false; }
    if (this.shuffleEnabled) {
      let target: number = this.epIndex;
      for (let i: number = 0; i < 8 && (target < 0 || target === this.epIndex); i++) {
        target = Math.floor(Math.random() * series.length);
      }
      if (target === this.epIndex) { target = (this.epIndex + 1) % series.length; }
      this.playEpisode(target);
      return true;
    }
    if (this.loopMode === '列表循环' && this.epIndex >= series.length - 1) {
      this.playEpisode(0);
      return true;
    }
    return false;
  }

  private openAudioMenu(): void {
    const willOpen: boolean = !this.showAudioMenu;
    this.closeOtherPopups('audio');
    this.showAudioMenu = willOpen;
    if (willOpen) {
      this.refreshTracks();
      this.scheduleTimer((): void => { this.refreshTracks(); }, 400);
    }
    this.showControlsAutoHide();
  }

  private openSubtitleMenu(): void {
    const willOpen: boolean = !this.showSubtitleMenu;
    this.closeOtherPopups('subtitle');
    this.showSubtitleMenu = willOpen;
    if (willOpen) {
      this.refreshTracks();
      this.scheduleTimer((): void => { this.refreshTracks(); }, 400);
    }
    this.showControlsAutoHide();
  }

  toggleEpisodes() {
    this.getUIContext()?.animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
      const willOpen = !this.showEpisodes;
      this.closeOtherPopups('episodes');
      this.showEpisodes = willOpen;
    });
    this.showControlsAutoHide();
  }

  onSliderChange(value: number, mode: SliderChangeMode) {
    if (mode === SliderChangeMode.Begin) {
      this.isSeeking = true;
      this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups(''); });
    } else if (mode === SliderChangeMode.Moving) {
      this.progress.currentMs = value;
      this.progress.sliderMs = value;
      PlaybackClock.setPosition(value / 1000);
    } else if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
      if (this.avPlayer) {
        try { this.avPlayer.seek(value); if (this.isPlaying) { this.beginSeekBuffering(value); } } catch (_e) {}
      }
      this.progress.currentMs = value;
      this.progress.sliderMs = value;
      PlaybackClock.setPosition(value / 1000);
      this.isSeeking = false;
      this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups(''); });
      this.showControlsAutoHide();
    }
  }

  formatTime(ms: number): string {
    if (ms <= 0) return '00:00';
    const totalSec: number = Math.floor(ms / 1000);
    const h: number = Math.floor(totalSec / 3600);
    const m: number = Math.floor((totalSec % 3600) / 60);
    const s: number = totalSec % 60;
    const mStr: string = m < 10 ? '0' + m.toString() : m.toString();
    const sStr: string = s < 10 ? '0' + s.toString() : s.toString();
    if (h > 0) {
      const hStr: string = h < 10 ? '0' + h.toString() : h.toString();
      return hStr + ':' + mStr + ':' + sStr;
    }
    return mStr + ':' + sStr;
  }

  getScaleModeText(): string {
    return SCALE_MODES[this.scaleModeIndex];
  }

  // 根据视频真实分辨率、容器尺寸与所选模式，计算视频渲染层的宽高(vp)
  // 平铺：保持比例不变，等比裁剪铺满播放窗口
  private getVideoLayerSize(): SizeResult {
    const cw: number = this.containerW;
    const ch: number = this.containerH;
    if (cw <= 0 || ch <= 0) {
      return { w: '100%', h: '100%' };
    }
    const mode: string = SCALE_MODES[this.scaleModeIndex];
    // 拉伸：填充整个播放区域（可能变形�?
    if (mode === '拉伸') {
      return { w: cw, h: ch };
    }
    // 默认/平铺 均依据视频真实比�?
    if (this.videoWidth <= 0 || this.videoHeight <= 0) {
      return { w: '100%', h: '100%' };
    }
    const ratio: number = this.videoWidth / this.videoHeight;
    const containerRatio: number = cw / ch;
    let w: number;
    let h: number;
    if (mode === '平铺') {
      // 平铺：保持比例不变，等比裁剪铺满播放窗口
      if (ratio > containerRatio) {
        h = ch;
        w = ch * ratio;
      } else {
        w = cw;
        h = cw / ratio;
      }
    } else {
      // 默认：保持原始宽高比，等比适配并留黑边
      if (ratio > containerRatio) {
        w = cw;
        h = cw / ratio;
      } else {
        h = ch;
        w = ch * ratio;
      }
    }
    return { w: w, h: h };
  }

  getSpeedText(): string {
    return 'x' + this.playbackSpeed.toFixed(1);
  }

  showControlsAutoHide() {
    this.showControls = true;
    this.startHideTimer();
  }

  /** 锁屏态：显示解锁按钮并在 AUTO_HIDE_MS 后自动隐藏 */
  private showLockButtonAutoHide(): void {
    this.lockButtonVisible = true;
    this.clearLockButtonTimer();
    this.lockHideTimerId = setTimeout((): void => {
      this.lockHideTimerId = -1;
      if (this.screenLocked) { this.lockButtonVisible = false; }
    }, AUTO_HIDE_MS);
  }

  private clearLockButtonTimer(): void {
    if (this.lockHideTimerId !== -1) {
      clearTimeout(this.lockHideTimerId);
      this.lockHideTimerId = -1;
    }
  }

  startHideTimer() {
    if (this.hideTimerId !== -1) {
      clearTimeout(this.hideTimerId);
    }
    this.hideTimerId = setTimeout((): void => {
      // 弹出菜单打开时，延后隐藏
      if (this.showEpisodes || this.showSpeedMenu || this.showResumeDialog || this.showSkipSettings
        || this.showSubtitleMenu || this.showAudioMenu || this.showAudioGainMenu
        || this.showInfoPanel || this.showAbLoopMenu || this.showLoopMenu || this.castPickerOpen) {
        this.startHideTimer();
        return;
      }
      this.showControls = false;
      this.showSpeedMenu = false;
      this.hideTimerId = -1;
    }, AUTO_HIDE_MS);
  }

  onPlayerClick() {
    if (this.screenLocked) {
      // 锁屏时点屏幕只重新显示解锁按钮（自动隐藏后恢复），不唤起其他播控
      this.showLockButtonAutoHide();
      return;
    }
    // 双击后 300ms 内忽略单击（双击第二下也会触发 TapGesture count=1）
    if (Date.now() - this.lastDoubleTapTime < 300) {
      return;
    }
    // 滑动手势进行中或刚结束 300ms 内忽略单击（Parallel 模式下 TapGesture 在手指抬起时仍会触发）
    if (this.panAxis !== '' || Date.now() - this.lastPanEndTime < 300) {
      return;
    }
    if (this.pendingClickTimerId !== -1) {
      clearTimeout(this.pendingClickTimerId);
    }
    this.pendingClickTimerId = setTimeout((): void => {
      this.pendingClickTimerId = -1;
      this.handleSingleTap();
    }, 250);
  }

  private handleSingleTap(): void {
    if (this.hasAnyPopup()) {
      this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => {
        this.closeOtherPopups('');
      });
      this.showControlsAutoHide();
      return;
    }
    if (this.showControls) {
      this.showControls = false;
      if (this.hideTimerId !== -1) {
        clearTimeout(this.hideTimerId);
        this.hideTimerId = -1;
      }
    } else {
      this.showControlsAutoHide();
      this.updateSysTime();
    }
  }

  // 双击：播�?暂停
  private onPlayerDoubleClick(): void {
    if (this.screenLocked) { return; }
    if (this.pendingClickTimerId !== -1) {
      clearTimeout(this.pendingClickTimerId);
      this.pendingClickTimerId = -1;
    }
    this.lastDoubleTapTime = Date.now();
    this.togglePlayPause();
    this.showGestureFeedback('', this.isPlaying ? '播放' : '暂停');
  }

  // 长按临时 2 倍速，松开恢复
  private onLongPressStart(): void {
    if (this.screenLocked) { return; }
    if (this.panAxis !== '') { return; }
    if (!this.avPlayer) return;
    if (this.avPlayer.state !== 'playing') return;
    this.longPressActive = true;
    this.speedBeforeLongPress = this.playbackSpeed;
    this.setPlayerSpeed(2.0);
    this.showGestureFeedback('', '2.0X 倍速');
  }

  private onLongPressEnd(): void {
    if (this.screenLocked) { return; }
    if (!this.longPressActive) return;
    this.longPressActive = false;
    this.setPlayerSpeed(this.speedBeforeLongPress);
    this.showGestureFeedback('', 'x' + this.speedBeforeLongPress.toFixed(1));
  }

  private togglePlayPause(): void {
    if (!this.avPlayer) return;
    const state: string = this.avPlayer.state;
    if (state === 'playing') {
      this.avPlayer.pause();
      this.isPlaying = false;
      this.castHelper.setPlaying(false);
    } else if (state === 'paused' || state === 'prepared' || state === 'completed') {
      this.avPlayer.play();
      this.isPlaying = true;
      this.castHelper.setPlaying(true);
    }
  }

  // 手势开始：记录起点在左半屏(亮度)还是右半�?音量)；同时关闭悬浮弹�?
  private onVerticalPanStart(fingerX: number, fingerY: number): void {
    if (this.screenLocked) { return; }
    if (this.panAxis !== '') return;
    if (this.longPressActive) { this.onLongPressEnd(); }
    // 规避系统手势区域：顶部下拉状态栏、底部上滑返回桌�?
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

  // 手势更新：dy 向上为负，向上滑增大
  private onVerticalPanUpdate(dy: number): void {
    if (this.screenLocked) { return; }
    if (this.panAxis !== 'v') return;
    const range: number = this.containerH > 0 ? this.containerH : 720;
    const delta: number = -dy / range; // 向上为正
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

  // 水平滑动快进/快退：位移比例映射；同时关闭悬浮弹框
  private onHorizPanStart(): void {
    if (this.screenLocked) { return; }
    if (this.panAxis !== '') return;
    if (this.longPressActive) { this.onLongPressEnd(); }
    this.panAxis = 'h';
    if (this.pendingClickTimerId !== -1) { clearTimeout(this.pendingClickTimerId); this.pendingClickTimerId = -1; }
    // 手势开始：关闭所有悬浮弹框（一次只能开一个弹框）
    this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups(''); });
    this.horizSeeking = true;
    this.gestureStartSeekTime = this.progress.currentMs;
    this.gestureSeekTarget = this.progress.currentMs;
    if (this.gestureHudTimer !== -1) {
      clearTimeout(this.gestureHudTimer);
      this.gestureHudTimer = -1;
    }
  }

  private onHorizPanUpdate(dx: number): void {
    if (this.screenLocked) { return; }
    if (this.panAxis !== 'h') return;
    if (this.duration <= 0) return;
    const range: number = this.containerW > 0 ? this.containerW : 1280;
    // 整屏宽度映射整个视频时长，无单次快进/快退上限
    const deltaMs: number = (dx / range) * this.duration;
    let target: number = this.gestureStartSeekTime + deltaMs;
    if (target < 0) target = 0;
    if (target > this.duration) target = this.duration;
    this.gestureSeekTarget = target;
    const diffSec: number = Math.round((target - this.gestureStartSeekTime) / 1000);
    const sign: string = diffSec >= 0 ? '+' : '-';
    const icon: string = diffSec >= 0 ? '⏩' : '⏪';
    this.showGestureHud = true;
    this.gestureHudIcon = icon;
    this.gestureHudText = this.formatTime(target) + ' / ' + this.formatTime(this.duration) + '  (' + sign + Math.abs(diffSec) + 's)';
    this.progress.sliderMs = target;
  }

  private onHorizPanEnd(): void {
    const wasH: boolean = this.panAxis === 'h';
    this.panAxis = '';
    this.lastPanEndTime = Date.now();
    if (!this.horizSeeking) return;
    if (!wasH) return;
    this.horizSeeking = false;
    if (this.avPlayer && this.duration > 0) {
      try { this.avPlayer.seek(this.gestureSeekTarget); if (this.isPlaying) { this.beginSeekBuffering(this.gestureSeekTarget); } } catch (_e) {}
      this.setProgressDisplay(this.gestureSeekTarget);
    }
    this.showGestureFeedback('', this.formatTime(this.gestureSeekTarget));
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


  private async restoreAutoRotation(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const mode = OrientationManager.getSavedMode();
      await OrientationManager.applyWindowMode(ctx, mode);
    } catch (_e) {}
  }

  private async ensurePiP(): Promise<void> {
    if (this.disposed || this.pipInited || this.pipInitializing || this.mpvBridge || !PiPWindow.isPiPEnabled()) return;
    if (isListenVideoEnabled()) return;
    if (AppStorage.get<boolean>('pipSuppressed') === true) return;
    this.pipInitializing = true;
    try {
      const pipEnabled: boolean = await PreferencesUtil.getBool('float_play_enabled', true);
      if (!pipEnabled) return;
      const config: PiPWindow.PiPConfiguration = {
        context: this.getUIContext().getHostContext() as common.UIAbilityContext,
        componentController: this.xComponentController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
        contentWidth: 1920,
        contentHeight: 1080
      };
      const controller: PiPWindow.PiPController = await PiPWindow.create(config);
      this.pipController = controller;
      this.pipInited = true;
      if (this.pipVideoWidth > 0 && this.pipVideoHeight > 0) {
        try { controller.updateContentSize(this.pipVideoWidth, this.pipVideoHeight); } catch (_e) {}
      }
      controller.setAutoStartEnabled(true);
      controller.on('controlEvent', (event: PiPWindow.ControlEventParam): void => {
        if (event.controlType === PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE) {
          this.togglePlayPause();
        }
      });
      controller.on('stateChange', (state: PiPWindow.PiPState, reason: string): void => {
        console.info('[Player] pip state=' + state + ' reason=' + reason);
        if (state === PiPWindow.PiPState.STARTED) {
          this.pipRestoring = false;
          this.pipActive = true;
          AppStorage.setOrCreate<boolean>('pipActiveGlobal', true);
          AppStorage.setOrCreate<string>('pipRestorePage', 'pages/PlayerPage');
          AppStorage.setOrCreate<string>('pipVodId', this.vodId);
          AppStorage.setOrCreate<string>('pipSourceKey', this.sourceKey);
          AppStorage.setOrCreate<string>('pipName', this.name);
          AppStorage.setOrCreate<string>('pipFlag', this.flag);
          AppStorage.setOrCreate<number>('pipEpIndex', this.epIndex);
          AppStorage.setOrCreate<string>('pipEpName', this.epName);
          AppStorage.setOrCreate<string>('pipEpUrl', this.playUrl);
        } else if (state === PiPWindow.PiPState.ABOUT_TO_RESTORE) {
          this.pipRestoring = true;
          AppStorage.setOrCreate<boolean>('floatPipActive', false);
          try {
            PlayerSystemBars.hideStatusAfterRestore(this.getUIContext().getHostContext() as common.UIAbilityContext);
          } catch (_eBars) {}
        } else if (state === PiPWindow.PiPState.STOPPED) {
          this.pipActive = false;
          const restoring: boolean = this.pipRestoring;
          this.pipRestoring = false;
          AppStorage.setOrCreate<boolean>('pipActiveGlobal', false);
          AppStorage.setOrCreate<boolean>('floatPipActive', false);
          if (reason !== 'panelActionDelete' && reason !== 'dragDelete') {
            try {
              PlayerSystemBars.hideStatusAfterRestore(this.getUIContext().getHostContext() as common.UIAbilityContext);
            } catch (_eBars) {}
          }
          const oldController: PiPWindow.PiPController | null = this.pipController;
          this.pipController = null;
          this.pipInited = false;
          if (oldController !== null) {
            try { oldController.setAutoStartEnabled(false); } catch (_e) {}
            try { oldController.off('stateChange'); oldController.off('controlEvent'); } catch (_e) {}
          }
          const userClosed: boolean = reason === 'panelActionDelete' || reason === 'dragDelete';
          console.info('[Player] pip stopped reason=' + reason + ' restoring=' + String(restoring)
            + ' userClosed=' + String(userClosed));
          // 系统还原全屏会以 requestDelete 销毁旧控制器，重建并重新开启 autoStart
          // 才能保证下一次退桌面再次自动进入画中画；用户主动关闭则不重建
          if (this.isPlaying && !this.disposed && !userClosed
            && (restoring || reason !== 'requestDelete')) {
            this.scheduleTimer((): void => { this.ensurePiP(); }, 400);
          }
          if (userClosed) {
            this.isPlaying = false;
            const player: media.AVPlayer | null = this.avPlayer;
            if (player !== null) { try { player.pause(); } catch (_e) {} }
          }
        }
      });
      console.info('[Player] pip controller ready, autoStart=true');
    } catch (e) {
      this.pipInited = false;
      console.error('[Player] pip init failed: ' + String(e));
    } finally {
      this.pipInitializing = false;
    }
  }

  private setPiPAutoStart(enabled: boolean): void {
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c === null) return;
    const allow: boolean = enabled && !isListenVideoEnabled();
    try { c.setAutoStartEnabled(allow); } catch (_e) {}
  }

  private syncPiPControlStatus(): void {
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c === null) return;
    try {
      c.updatePiPControlStatus(PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE,
        this.isPlaying ? PiPWindow.PiPControlStatus.PLAY : PiPWindow.PiPControlStatus.PAUSE);
    } catch (_e) {}
  }

  private disablePiP(): void {
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c === null) return;
    this.setPiPAutoStart(false);
    if (this.pipActive) {
      try { c.stopPiP().catch((_e: Object): void => {}); } catch (_e) {}
    }
    this.pipActive = false;
  }

  /**
   * 返回/退出前的小窗接入：仅当开关打开且正在播放时进入应用内小窗。
   * mpv 内核模式下本页只是跳转中转，实际播放在 MpvPlayerPage，故此处跳过。
   */
  private startPipStopWatcher(): void {
    this.pipStopWatcher.start((): void => {
      if (!this.pipActive) { return; }
      this.disablePiP();
    });
  }

  private maybeEnterFloatPlay(): boolean {
    // 应用内手动拉起 PiP 会夺走 surface 导致不播放/无法返回；只保留退桌面自动 PiP。
    this.floatEnterTriggered = true;
    return false;
  }

  private startPiPKeepPage(): void {
    const c0: PiPWindow.PiPController | null = this.pipController;
    if (c0 === null) {
      this.ensurePiP().then((): void => this.startPiPNow());
      return;
    }
    this.startPiPNow();
  }

  private startPiPNow(): void {
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c === null) return;
    try {
      c.startPiP().catch((_e: Object): void => {});
      if (!this.isPlaying) { this.togglePlayPause(); }
    } catch (_e) {}
  }

  private canRouterBack(): boolean {
    try {
      return Number(router.getLength()) > 1;
    } catch (_e) {
      return true;
    }
  }

  private coverPicUrl(): string {
    if (this.vodInfo !== null && this.vodInfo.pic.length > 0) return this.vodInfo.pic;
    return this.paramPic;
  }

  private coverCacheKey(raw: string): string {
    let h1: number = 0x811c9dc5;
    let h2: number = 0x01000193;
    for (let i: number = 0; i < raw.length; i++) {
      const c: number = raw.charCodeAt(i);
      h1 = ((h1 ^ c) * 0x01000193) >>> 0;
      h2 = ((h2 + c) * 0x85ebca6b) >>> 0;
    }
    return ('00000000' + h1.toString(16)).slice(-8) + ('00000000' + h2.toString(16)).slice(-8);
  }

  private loadCachedCover(raw: string): image.PixelMap | null {
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const path: string = ctx.cacheDir + '/network_image_cache/' + this.coverCacheKey(raw) + '.img';
      if (!fs.accessSync(path)) return null;
      const stat = fs.statSync(path);
      if (stat.size <= 0) return null;
      const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(stat.size);
        fs.readSync(file.fd, buf);
        const src: image.ImageSource = image.createImageSource(buf);
        try { return src.createPixelMapSync(); } finally {
          try { src.release(); } catch (_eSrc) {}
        }
      } finally {
        fs.closeSync(file);
      }
    } catch (_e) {
      return null;
    }
  }

  /** 进入时封面全屏淡出，返回时先淡入封面再退场 */
  private startCoverTransition(): void {
    if (this.transTimer !== -1) { clearTimeout(this.transTimer); this.transTimer = -1; }
    this.transCoverVisible = this.coverPicUrl().length > 0;
    this.transCoverOpacity = 1;
    if (!this.transCoverVisible) return;
    this.transTimer = setTimeout((): void => {
      this.transTimer = -1;
      this.getUIContext()?.animateTo({ duration: 280, curve: Curve.EaseOut }, (): void => {
        this.transCoverOpacity = 0;
      });
      setTimeout((): void => { this.transCoverVisible = false; }, 300);
    }, 120);
  }

  private fadeThenLeave(action: () => void): void {
    if (this.coverPicUrl().length === 0 || this.transCoverVisible) {
      action();
      return;
    }
    this.transCoverVisible = true;
    this.transCoverOpacity = 0;
    this.getUIContext()?.animateTo({ duration: 220, curve: Curve.EaseIn }, (): void => {
      this.transCoverOpacity = 1;
    });
    setTimeout(action, 240);
  }

  private leavePlayerPage(): void {
    if (this.canRouterBack()) {
      router.back();
      return;
    }
    // 栈里只剩播放页时，router.back() 会直接退到桌面；改为回到详情页兜底。
    if (this.vodId.length > 0 && this.sourceKey.length > 0) {
      router.replaceUrl({
        url: 'pages/DetailPage',
        params: { vodId: this.vodId, sourceKey: this.sourceKey, name: this.name }
      }).catch((): void => {});
      return;
    }
    router.replaceUrl({ url: 'pages/HomePage' }).catch((): void => {});
  }

  goBack() {
    if (this.onBackPress()) { return; }
    this.saveHistory();
    this.leavePlayerPage();
  }

  // 返回键：优先收起选集/倍速/续播弹框，否则退出页面（退出前尝试转入小窗）
  onBackPress(): boolean {
    if (this.hasAnyPopup()) {
      this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => {
        this.closeOtherPopups('');
      });
      this.showControlsAutoHide();
      return true;
    }
    if (this.maybeEnterFloatPlay()) { return true; }
    this.saveHistory();
    this.fadeThenLeave((): void => { this.leavePlayerPage(); });
    return true;
  }

  /** Start playback with AVPlayer */
  async startPlayback(): Promise<void> {
    if (this.playUrl.length === 0 || !this.avPlayer) return;
    // AVPlayer 最后一道防线：拒绝把 base64 令牌/超长伪直链交给系统播放器
    if (isUnsafePlaybackUrl(this.playUrl)) {
      this.loading = false;
      this.hasError = true;
      this.errorMsg = '播放地址无效或过长，不是可用的媒体直链；请切换线路或解析接口';
      return;
    }

    this.hasActuallyPlayed = false;
    this.playStarted = false;
    this.prepRetryCount = 0;
    this.audioLabel = '音轨';
    this.audioTracks = [];
    this.embeddedSubtitleTracks = [];
    this.selectedAudioTrackId = '';
    this.selectedSubtitleTrackId = '';
    this.loading = true;

    try {
      const player = this.avPlayer;

      // Reset to idle if not already
      if (player.state !== 'idle') {
        await player.reset();
      }

      // 视频缩放设为 FIT(拉伸铺满 surface，不保持比例)，只能在 prepared/playing/paused/completed 状态下设置
      // 网盘播放前：探测 flag/url，未配置 Cookie 时提示去登录
      // 绝大多数源的 ts 分片无需鉴权 header，直连可让引擎自带下载器正常拉流�?
      const lowerUrl: string = this.playUrl.toLowerCase();
      const isHls: boolean = lowerUrl.includes('.m3u8') || lowerUrl.includes('m3u8');
      // 本地代理地址(proxy:// 转换来的 DASH/mpd)：代理层已带 B站 header，
      // 播放器再传 createMediaSourceWithUrl 的 header 会触发 DASH CONTAINER_ERR
      const isLocalProxy: boolean = lowerUrl.includes('127.0.0.1:9979') || lowerUrl.includes('type=mpd');
      if (this.playHeaders.size > 0 && !isLocalProxy) {
        const headerRecord: Record<string, string> = {};
        this.playHeaders.forEach((v: string, k: string): void => {
          headerRecord[k] = v;
        });
        try {
          const mediaSource: media.MediaSource = media.createMediaSourceWithUrl(this.playUrl, headerRecord);
          await player.setMediaSource(mediaSource);
        } catch (headerErr) {
          console.error('[Player] setMediaSource with headers failed, fallback url: ' + (headerErr as Error).message);
          player.url = this.playUrl;
        }
      } else {
        player.url = this.playUrl;
      }
    } catch (e) {
      console.error('[Player] startPlayback failed: ' + (e as Error).message);
      try {
      // Fallback: try direct URL
        if (this.avPlayer && this.avPlayer.state !== 'idle') {
          await this.avPlayer.reset();
        }
        if (this.avPlayer) {
          this.avPlayer.url = this.playUrl;
        }
      } catch (e2) {
        console.error('[Player] fallback also failed: ' + (e2 as Error).message);
        this.loading = false;
        this.hasError = true;
        this.errorMsg = '加载视频失败';
      }
    }
  }

  private headersToRecord(): Record<string, string> {
    const record: Record<string, string> = {};
    this.playHeaders.forEach((v: string, k: string): void => { record[k] = v; });
    return record;
  }

  private openMpvPage(force: boolean = false): void {
    // 自动回退时已解析出直链；解析阶段失败时仍把原始 epUrl 交给 mpv 再试一次（由 mpv 侧解析）
    const hasDirect: boolean = this.playUrl.length > 0;
    const targetUrl: string = hasDirect ? this.playUrl : this.epUrl;
    if (targetUrl.length === 0 || (this.mpvFallbackTried && !force)) { return; }
    this.mpvFallbackTried = true;
    const series = this.getCurrentSeries();
    const episodes: MpvEpisodeParam[] = series.map((s: VodSeries): MpvEpisodeParam => ({ name: s.name, url: s.url }));
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      openMpvPlayer(this.getUIContext().getRouter(), ctx, {
        bundleName: 'com.wyf.tvbox',
        abilityName: 'MpvPlayerAbility',
        parameters: {
          returnToApp: true,
          url: targetUrl,
          title: this.name + (this.epName.length > 0 ? ' · ' + this.epName : ''),
          headers: this.headersToRecord(),
          resolved: hasDirect,
          resumeMs: this.savedResumeMs,
          episodes: episodes,
          epIndex: this.epIndex,
          sourceKey: this.sourceKey,
          flag: this.flag,
          vodId: this.vodId,
          name: this.name,
          pic: this.vodInfo !== null ? this.vodInfo.pic : '',
          speed: this.playbackSpeed
        }
      }, true).then((ok: boolean): void => {
        if (!ok) { hilog.error(0x0001, 'Player', 'start mpv ability failed after retry'); }
      });
    } catch (e) {
      hilog.error(0x0001, 'Player', 'start mpv ability failed: %{public}s', (e as Error).message);
    }
  }

  private async tryMpvFallback(): Promise<void> {
    // 由 mpv 失败页回退而来时禁止再自动切回 mpv，避免两边反复弹窗
    if (this.forceSystemEngine) { return; }
    const enabled: boolean = await PreferencesUtil.getBool('player_mpv_fallback', false);
    if (enabled) { this.openMpvPage(); }
  }

  private switchPanLine(reason: string): boolean {
    if (this.panItems.length <= 1 || this.panItemIndex < 0 || this.panItemIndex >= this.panItems.length - 1) {
      return false;
    }
    const next: number = this.panItemIndex + 1;
    this.panItemIndex = next - 1;
    this.isRetrying = false;
    this.errorRetryCount = 0;
    this.hasActuallyPlayed = false;
    this.hasError = false;
    this.stopCurrentPlayer();
    promptAction.showToast({ message: reason + '，切换网盘线路 ' + String(next + 1), duration: 2500 });
    this.loadPlayUrl(next).catch((e: Error): void => {
      this.hasError = true;
      this.errorMsg = e.message;
      this.loading = false;
    });
    return true;
  }

  private isNonFatalAvError(msg: string, code: number): boolean {
    if (code === 5400102) { return true; }
    if (code > 0) { return false; }
    return msg.indexOf('Operate Not Permit') >= 0
      || msg.indexOf('operation not allowed') >= 0
      || msg.indexOf('unsupport video scale operation') >= 0
      || msg.indexOf('current state is not') >= 0;
  }

  private isTerminalAvError(msg: string, code: number): boolean {
    if (code === 5400106) { return true; }
    if (code > 0) { return false; }
    return msg.indexOf('unsupport video decoder') >= 0
      || msg.indexOf('DEM_FMT_ERR') >= 0
      || msg.indexOf('Unsupported Format') >= 0
      || msg.indexOf('demuxer or parser failed') >= 0;
  }

  /** 播放失败时按影片名跳转搜索页，寻找其他可用源 */
  private searchCurrentMovie(): void {
    const raw: string = this.name.length > 0 ? this.name : (this.vodInfo ? this.vodInfo.name : '');
    const kw: string = raw.trim();
    if (kw.length === 0) {
      promptAction.showToast({ message: '缺少影片名称，无法搜索' });
      return;
    }
    router.pushUrl({ url: 'pages/SearchPage', params: { keyword: kw } }).catch((): void => {});
  }

  private describeAvError(msg: string, code: number): string {
    if (code === 5400101) { return '系统资源不足，请关闭其他应用后重试'; }
    if (code === 5400103) { return '网络或文件读取失败，请检查网络后重试'; }
    if (code === 5400104) { return '加载超时，请检查网络或切换线路'; }
    if (code === 5400105) { return '播放器服务异常，请重试'; }
    if (code === 5400106) { return '该格式不支持（请切换线路或清晰度）'; }
    if (code === 5400107) { return '音频通道被占用，请重试'; }
    return msg.length > 0 ? msg : '播放失败，请切换线路重试';
  }

  private clearRetryResetTimer(): void {
    if (this.retryResetTimerId !== -1) {
      clearTimeout(this.retryResetTimerId);
      this.retryResetTimerId = -1;
    }
  }

  private startRetryResetTimer(): void {
    this.clearRetryResetTimer();
    this.retryResetTimerId = setTimeout((): void => {
      this.retryResetTimerId = -1;
      if (!this.disposed && this.avPlayer && this.isPlaying) {
        this.errorRetryCount = 0;
        this.lastRetryAt = 0;
      }
    }, 10000);
  }

  handlePlaybackError(errMsg?: string, errCode: number = 0): void {
    const nowTs: number = Date.now();
    if (this.hasError) { this.loading = false; return; }
    if (this.isRetrying) { return; }
    if (nowTs - this.lastRetryAt < 800) { return; }
    this.clearRetryResetTimer();
    const emStr: string = errMsg ? errMsg : '';
    const terminal: boolean = this.isTerminalAvError(emStr, errCode);
    if (terminal) {
      console.error('[Player] terminal error, no retry: ' + emStr);
      appendCrashLog('play', this.sourceKey + ' ' + this.flag + ' ' + emStr);
      if (this.switchPanLine(emStr)) { return; }
      this.hasError = true;
      this.errorMsg = this.describeAvError(emStr, errCode);
      this.errorRetryCount = 0;
      this.isRetrying = false;
      this.tryMpvFallback().catch((): void => {});
      return;
    }
    this.errorRetryCount++;
    this.lastRetryAt = nowTs;
    if (this.errorRetryCount <= this.maxRetryCount) {
      this.isRetrying = true;
      if (this.hasActuallyPlayed && !this.restartFromZero && this.progress.currentMs > 1000) {
        this.pendingSeek = this.progress.currentMs;
      }
      this.hasActuallyPlayed = false;
      this.stopCurrentPlayer();
      this.scheduleTimer((): void => {
        if (this.avPlayer) {
          this.avPlayer.reset().then(() => { this.isRetrying = false; this.startPlayback(); }).catch(() => { this.isRetrying = false; this.startPlayback(); });
        } else {
          this.isRetrying = false;
        }
      }, 800);
    } else {
      if (this.switchPanLine('当前网盘线路失败')) { return; }
      if (this.autoSwitchSource('当前线路播放失败')) {
        return;
      }
      this.hasError = true;
      this.errorMsg = this.describeAvError(emStr, errCode) + '（已重试' + this.maxRetryCount + '次）';
      this.errorRetryCount = 0;
      this.isRetrying = false;
      this.tryMpvFallback().catch((): void => {});
    }
  }

  private isNarrowScreen(): boolean {
    return this.containerW > 0 && this.containerW < 600;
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
        Stack({ alignContent: Alignment.Center }) {
          if (!this.engineResolved || this.mpvBridge) {
            Column({ space: 12 }) {
              if (this.hasError) {
                Text('播放地址解析失败')
                  .fontSize(16)
                  .fontColor($r('app.color.media_text'))
                Text(this.errorMsg)
                  .fontSize(12)
                  .fontColor($r('app.color.media_text_secondary'))
                  .maxLines(3)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              } else {
                LoadingProgress()
                  .color(Palette.accent())
                  .width(38)
                  .height(38)
                Text('正在切换到 mpv…')
                  .fontSize(14)
                  .fontColor($r('app.color.media_text_secondary'))
              }
            }
            .width('100%')
            .height('100%')
            .backgroundColor($r('app.color.media_background'))
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          } else {
          Stack({ alignContent: Alignment.Center }) {
            if (this.playUrl.length > 0) {
              XComponent({
                id: 'player_surface',
                type: XComponentType.SURFACE,
                controller: this.xComponentController
              })
                .onLoad(() => {
                  try {
                    this.surfaceId = this.xComponentController.getXComponentSurfaceId();
                    if (this.avPlayer && this.surfaceId.length > 0) {
                      const state: string = this.avPlayer.state;
                      // prepare 统一交给 stateChange �?initialized 分支处理，避免双�?prepare 卡死�?
                      // onLoad 仅负责补�?surfaceId，并在已就绪状�?返回页面恢复)时续播�?
                      if (state === 'initialized') {
                        this.avPlayer.surfaceId = this.surfaceId;
                        this.tryPrepare();
                      } else if (state === 'prepared' || state === 'playing' || state === 'paused' || state === 'completed') {
                        this.avPlayer.surfaceId = this.surfaceId;
                        this.avPlayer.play().then(() => {
                        }).catch((err: Error) => {
                          console.error('[Player] AVPlayer play failed from onLoad');
                        });
                      }
                    }
                  } catch (e) {
                    console.error('[Player] getXComponentSurfaceId failed');
                  }
                })
                .width(this.getVideoLayerSize().w)
                .height(this.getVideoLayerSize().h)
            }
            if (this.danmakuEnabled && this.danmakuItems.length > 0) {
              DanmakuView({
                items: this.danmakuItems,
                mediaPosition: 0,
                usePlayerClock: true,
                playing: this.danmakuPlaying,
                visible: true,
                dmOpacity: this.danmakuOpacity,
                dmFontSize: this.danmakuFontSize,
                dmSpeed: this.danmakuSpeed,
                dmArea: this.danmakuArea,
                dmRandomColor: this.danmakuRandomColor,
                playbackSpeed: this.playbackSpeed
              })
                .width('100%')
                .height('100%')
            }
          }
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.media_background'))
          .clip(true)
          .onAreaChange((_o: Area, n: Area): void => {
            this.containerW = n.width as number;
            this.containerH = n.height as number;
          })
          .gesture(
            GestureGroup(GestureMode.Parallel,
              TapGesture({ count: 2 })
                .onAction((_e: GestureEvent): void => { this.onPlayerDoubleClick(); }),
              TapGesture({ count: 1 })
                .onAction((_e: GestureEvent): void => { this.onPlayerClick(); }),
              LongPressGesture({ repeat: false, duration: 400 })
                .onAction((_e: GestureEvent): void => { this.onLongPressStart(); })
                .onActionEnd((_e: GestureEvent): void => { this.onLongPressEnd(); })
                .onActionCancel((): void => { this.onLongPressEnd(); }),
              PanGesture({ direction: PanDirection.Vertical, distance: 8 })
                .onActionStart((e: GestureEvent): void => { this.onVerticalPanStart(e.fingerList[0]?.localX ?? 0, e.fingerList[0]?.localY ?? -1); })
                .onActionUpdate((e: GestureEvent): void => { this.onVerticalPanUpdate(e.offsetY); })
                .onActionEnd((_e: GestureEvent): void => { if (this.panAxis === 'v') { this.panAxis = ''; this.lastPanEndTime = Date.now(); } })
                .onActionCancel((): void => { if (this.panAxis === 'v') { this.panAxis = ''; this.lastPanEndTime = Date.now(); } }),
              PanGesture({ direction: PanDirection.Horizontal, distance: 12 })
                .onActionStart((_e: GestureEvent): void => { this.onHorizPanStart(); })
                .onActionUpdate((e: GestureEvent): void => { this.onHorizPanUpdate(e.offsetX); })
                .onActionEnd((_e: GestureEvent): void => { this.onHorizPanEnd(); })
                .onActionCancel((): void => { this.onHorizPanEnd(); })
            )
          )



          if (this.loading && !this.hasError && this.vodInfo !== null && this.vodInfo.pic.length > 0) {
            Image(this.vodInfo.pic)
              .width('100%')
              .height('100%')
              .objectFit(ImageFit.Cover)
              .opacity(0.45)
              .hitTestBehavior(HitTestMode.Transparent)
          }

          if ((this.loading || this.bufferingHint) && !this.hasError) {
            Column({ space: 10 }) {
              LoadingProgress()
                .width(50)
                .height(50)
                .color($r('app.color.media_text'))
              if (this.bufferingHint) {
                Text('缓存中…')
                  .fontSize(14)
                  .fontColor($r('app.color.media_text'))
                  .fontWeight(FontWeight.Medium)
              }
            }
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .hitTestBehavior(HitTestMode.None)
          }

          // 手势反馈 HUD（亮�?音量/播放暂停�?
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

          if (this.hasError) {
            PlayerErrorState({
              title: '播放失败',
              message: this.errorMsg,
              primaryText: '重试',
              secondaryText: '用 mpv 播放',
              tertiaryText: '搜索同名影片',
              onPrimary: (): void => { this.loadPlayUrl().catch((): void => {}); },
              // 手动点击必须绕过自动回退去重标记，否则已尝试过 mpv 时按钮会失效
              onSecondary: (): void => this.openMpvPage(true),
              onTertiary: (): void => this.searchCurrentMovie()
            })
          }

          Column() {
              // 顶部栏：与 mpv 内核共用 PlayerTopBar，信息综合并按宽窄屏避让
              PlayerTopBar({
                title: this.name,
                subtitle: this.epName,
                videoWidth: this.videoWidth,
                videoHeight: this.videoHeight,
                engineTag: 'AVPlayer',
                wide: !this.isNarrowScreen(),
                showNetSpeed: this.showNetSpeed,
                netSpeed: this.netSpeed,
                sysTime: this.sysTime,
                danmakuOn: this.danmakuEnabled,
                orientationMode: this.orientationMode,
                isDark: this.isDark,
                leftInset: this.leftSafe,
                rightInset: this.rightSafe,
                topInset: this.topSafe,
                onBack: (): void => { this.goBack(); },
                onToggleDanmaku: (): void => { this.toggleDanmaku(); },
                onToggleOrientation: (): void => { this.toggleOrientation(); },
                onCastAppear: (): void => {
                  this.getUIContext()?.animateTo({ duration: 200, curve: Curve.EaseOut }, () => { this.closeOtherPopups(''); });
                  this.castPickerOpen = true;
                  this.showControls = true;
                  if (this.hideTimerId !== -1) { clearTimeout(this.hideTimerId); this.hideTimerId = -1; }
                },
                onCastDisappear: (): void => {
                  this.castPickerOpen = false;
                  this.showControlsAutoHide();
                },
                onCastTouch: (): void => { if (this.showControls) { this.showControlsAutoHide(); } }
              })

              Blank()

              // 底部控制�?
              Column() {
                // 杩涘害鏉¤�?
                PlayerProgressControl({
                  progress: this.progress,
                  durationMs: this.duration,
                  onSliderChange: (value: number, mode: SliderChangeMode): void => this.onSliderChange(value, mode)
                })
                  .enabled(!this.hasAnyPopup())

                // 按钮行：播放/上一集/下一集已移到屏幕中央悬浮按钮，这里只保留次要控制并水平居中
                Row() {
                  Scroll() {
                    Row() {
                        Text('重播')
                        .fontSize(14)
                        .fontColor($r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({
                          pressed: { opacity: 0.6 },
                          disabled: { opacity: 0.4 }
                        })
                        .onClick(() => {
                          if (this.restartFromZero) { this.resumeSavedPosition(); } else { this.restartCurrentEpisode(); }
                        })

                      Text('选集')
                        .fontSize(14)
                        .fontColor(this.showEpisodes ? Palette.accent() : $r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: this.showEpisodes ? Palette.accent() : $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({
                          pressed: { opacity: 0.6 },
                          disabled: { opacity: 0.4 }
                        })
                        .onClick(() => this.toggleEpisodes())

                      Text(this.getSpeedText())
                        .fontSize(14)
                        .fontColor(this.showSpeedMenu ? Palette.accent() : $r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: this.showSpeedMenu ? Palette.accent() : $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({
                          pressed: { opacity: 0.6 },
                          disabled: { opacity: 0.4 }
                        })
                        .onClick(() => this.toggleSpeedMenu())

                      // 竖屏也保留「音效」「信息」入口，与横屏能力一致
                      Text('音效')
                        .fontSize(14)
                        .fontColor($r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({ pressed: { opacity: 0.6 } })
                        .onClick(() => this.openAudioGainMenu())

                      Text('信息')
                        .fontSize(14)
                        .fontColor($r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({ pressed: { opacity: 0.6 } })
                        .onClick(() => this.openInfoPanel())

                      if (isWide(this.bp)) {
                      Text(this.getScaleModeText())
                        .fontSize(14)
                        .fontColor($r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({
                          pressed: { opacity: 0.6 },
                          disabled: { opacity: 0.4 }
                        })
                        .onClick(() => this.onScaleModeClick())

                      Text('音轨')
                        .fontSize(14)
                        .fontColor(this.showAudioMenu ? Palette.accent() : $r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: this.showAudioMenu ? Palette.accent() : $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                        .onClick(() => this.openAudioMenu())

                      Text('字幕')
                        .fontSize(14)
                        .fontColor(this.showSubtitleMenu || this.subtitlePath.length > 0 ? Palette.accent() : $r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: this.showSubtitleMenu || this.subtitlePath.length > 0 ? Palette.accent() : $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                        .onClick(() => this.openSubtitleMenu())

                      Text('片头/片尾')
                        .fontSize(14)
                        .fontColor(this.showSkipSettings || this.videoSkipEnabled ? Palette.accent() : $r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: this.showSkipSettings || this.videoSkipEnabled ? Palette.accent() : $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({
                          pressed: { opacity: 0.6 },
                          disabled: { opacity: 0.4 }
                        })
                        .onClick(() => this.toggleSkipSettings())

                      Text(this.abLoopB > 0 ? 'A-B·循环中' : (this.abLoopA > 0 ? 'A-B·待设B' : 'A-B'))
                        .fontSize(14)
                        .fontColor(this.abLoopA > 0 ? Palette.accent() : $r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: this.abLoopA > 0 ? Palette.accent() : $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({ pressed: { opacity: 0.6 } })
                        .onClick(() => this.openAbLoopMenu())

                      Text((this.loopMode !== '不循环' || this.shuffleEnabled)
                        ? ('循环·' + (this.shuffleEnabled ? '随机' : this.loopMode))
                        : '循环')
                        .fontSize(14)
                        .fontColor((this.loopMode !== '不循环' || this.shuffleEnabled) ? Palette.accent() : $r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: (this.loopMode !== '不循环' || this.shuffleEnabled) ? Palette.accent() : $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({ pressed: { opacity: 0.6 } })
                        .onClick(() => this.openLoopMenu())
                      }
                    }
                  }
                  .scrollable(ScrollDirection.Horizontal)
                  .scrollBar(BarState.Off)
                  .align(Alignment.Center)
                  .layoutWeight(1)
                  // 宽屏横向功能胶囊较多，右侧渐隐提示可继续滑动
                  if (isWide(this.bp)) {
                    Row()
                      .width(28)
                      .height(48)
                      .linearGradient({
                        angle: 90,
                        colors: [[$r('app.color.transparent'), 0], [$r('app.color.media_scrim'), 1]]
                      })
                      .hitTestBehavior(HitTestMode.None)
                  }
                }
                .width('100%')
                .justifyContent(FlexAlign.Center)
                .alignItems(VerticalAlign.Center)
                .margin({ bottom: this.isLand ? 0 : 4 })

              }
              .width('100%')
              .padding({ left: 16 + this.leftSafe, right: 16 + this.rightSafe, top: 16,
                bottom: this.isLand ? this.bottomSafe : 4 + this.bottomSafe })
              .linearGradient({
                direction: GradientDirection.Top,
                colors: [[$r('app.color.media_scrim'), 0.0], [$r('app.color.media_overlay'), 0.55], [$r('app.color.transparent'), 1.0]]
              })

              // 鍊嶉€熻彍鍗?
              // (鍊嶉€熻彍鍗曞凡绉诲埌鍙充笂鎮诞寮规锛屾涓嶅啀娓叉�?
            }
            .width('100%')
            .height('100%')
            .alignItems(HorizontalAlign.Start)
            .hitTestBehavior(this.showControls ? HitTestMode.Transparent : HitTestMode.None)
            .onTouch((e: TouchEvent): void => { if (e.type === TouchType.Down) { this.showControlsAutoHide(); } })
            .visibility(this.showControls ? Visibility.Visible : Visibility.None)

          // 屏幕中央悬浮播控：播放/暂停、上一集、下一集（仅图标，跟随控制栏显隐，锁屏时隐藏）
          if (this.showControls && !this.screenLocked && !this.hasAnyPopup() && !this.mpvBridge && this.engineResolved) {
            Row({ space: 24 }) {
              Button() {
                SymbolGlyph($r('sys.symbol.backward_end_fill'))
                  .fontSize(24)
                  .fontColor([$r('app.color.media_text')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(52)
              .height(52)
              .padding(0)
              .borderRadius(999)
              .backgroundColor($r('app.color.media_overlay'))
              .accessibilityDescription('上一集')
              .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
              .onClick(() => this.prevEpisode())

              Button() {
                SymbolGlyph(this.isPlaying ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'))
                  .fontSize(30)
                  .fontColor([$r('app.color.media_text')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(64)
              .height(64)
              .padding(0)
              .borderRadius(32)
              .backgroundColor($r('app.color.media_overlay_strong'))
              .accessibilityDescription(this.isPlaying ? '暂停' : '播放')
              .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
              .onClick(() => this.togglePlayPause())

              Button() {
                SymbolGlyph($r('sys.symbol.forward_end_fill'))
                  .fontSize(24)
                  .fontColor([$r('app.color.media_text')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(52)
              .height(52)
              .padding(0)
              .borderRadius(999)
              .backgroundColor($r('app.color.media_overlay'))
              .accessibilityDescription('下一集')
              .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
              .onClick(() => this.nextEpisode())
            }
            .zIndex(20)
          }

          // 锁屏按钮：垂直居中、贴屏幕最右侧（未锁屏随播控一并显隐；锁屏时 5 秒自动隐藏，再点屏幕重新显示）
          if (!this.mpvBridge && this.engineResolved && ((!this.screenLocked && this.showControls) || (this.screenLocked && this.lockButtonVisible))) {
            Stack() {
              Button() {
                SymbolGlyph(this.screenLocked ? $r('sys.symbol.lock') : $r('sys.symbol.lock_open'))
                  .fontSize(20)
                  .fontColor([$r('app.color.media_text')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(48)
              .height(48)
              .padding(0)
              .borderRadius(24)
              .responseRegion({ x: 0, y: 0, width: '100%', height: '100%' })
              .backgroundColor($r('app.color.media_overlay'))
              .accessibilityDescription(this.screenLocked ? '解锁屏幕' : '锁定屏幕')
              .accessibilityRole(AccessibilityRoleType.BUTTON)
              .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
              .onClick(() => this.toggleScreenLock())
            }
            .width('100%')
            .height('100%')
            .padding({ right: 12 + this.rightSafe })
            .alignContent(Alignment.End)
            .hitTestBehavior(HitTestMode.Transparent)
            .zIndex(30)
          }

          // 选集悬浮弹框：从底部控制栏正上方弹出，无遮罩，保留播放器 UI（适配深/浅色）
          if (this.useSidePanel() && this.showEpisodes) {
            Row() {
              Row()
                .layoutWeight(1)
                .height('100%')
                .onClick(() => { this.showEpisodes = false; })
              EpisodeSidePanel({
                title: this.vodInfo ? this.vodInfo.name : this.epName,
                subtitle: this.episodeSubtitle(),
                names: this.episodeNames(),
                selectedIndex: this.epIndex,
                onSelect: (index: number): void => {
                  this.showEpisodes = false;
                  this.playEpisode(index);
                },
                onClose: (): void => { this.showEpisodes = false; }
              })
            }
            .width('100%')
            .height('100%')
            .justifyContent(FlexAlign.End)
            .hitTestBehavior(this.showEpisodes ? HitTestMode.Default : HitTestMode.None)
            .transition(TransitionEffect.translate({ x: 480 }).animation({ duration: 220, curve: Curve.EaseInOut }))
            .zIndex(60)
          }

            BottomSheet({
              show: this.showEpisodes && !this.useSidePanel(),
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: '选集',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showEpisodes = false; }
            }) {
              Column() {
                    if (this.vodInfo && this.vodInfo.seriesFlags.length > 1) {
                      Scroll() {
                        Row({ space: 6 }) {
                          ForEach(this.vodInfo.seriesFlags, (flag: VodSeriesFlag, index: number) => {
                            Text(flag.name)
                              .fontSize(12)
                              .fontColor(index === this.currentFlagIndex ? Palette.accent() : $r('app.color.media_text'))
                              .backgroundColor(index === this.currentFlagIndex
                                ? ($r('app.color.media_overlay'))
                                : (this.isDark ? $r('app.color.media_border') : $r('app.color.interactive_select')))
                              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                              .borderRadius(16)
                              .stateStyles({
                                pressed: { opacity: 0.6 },
                                disabled: { opacity: 0.4 }
                              })
                              .onClick(() => this.onFlagClick(index))
                          }, (flag: VodSeriesFlag, index: number): string => flag.name + index)
                        }
                        .padding({ left: 12, right: 12 })
                      }
                      .scrollable(ScrollDirection.Horizontal)
                      .scrollBar(BarState.Off)
                      .width('100%')
                      .height(32)
                      .margin({ top: 4, bottom: 6 })
                    }

                    if (this.getCurrentSeries().length > 0) {
                      Scroll() {
                        GridRow({
                          columns: { xs: 2, sm: 3, md: this.vbp === VB_MD ? 3 : 4, lg: this.vbp === VB_SM ? 6 : 5, xl: 6 },
                          breakpoints: { value: ['320vp', '600vp', '840vp', '1440vp'], reference: BreakpointsReference.WindowSize },
                          gutter: { x: 6, y: 6 }
                        }) {
                          LazyForEach(this.seriesDS, (series: VodSeries, index: number) => {
                            GridCol({ span: 1 }) {
                              Text(series.name)
                                .fontSize(12)
                                .fontColor(index === this.epIndex
                                  ? Palette.accent()
                                  : (this.watchedEps.has(this.watchedKey(this.flag, index))
                                      ? $r('app.color.media_text_secondary')
                                      : $r('app.color.media_text')))
                                .backgroundColor(index === this.epIndex
                                  ? ($r('app.color.media_overlay'))
                                  : ($r('app.color.media_overlay')))
                                .borderRadius(4)
                                .padding({ top: 6, bottom: 6, left: 4, right: 4 })
                                .width('100%')
                                .textAlign(TextAlign.Center)
                                .maxLines(1)
                                .textOverflow({ overflow: TextOverflow.Ellipsis })
                            }
                            .stateStyles({
                              pressed: { opacity: 0.6 },
                              disabled: { opacity: 0.4 }
                            })
                            .onClick(() => this.playEpisode(index))
                          }, (series: VodSeries, index: number): string => series.name + index)
                        }
                        .width('100%')
                      }
                      .scrollBar(BarState.Off)
                      .constraintSize({ maxHeight: 260 })
                      .edgeEffect(EdgeEffect.Spring)
                      .width('100%')
                      .padding({ left: 8, right: 8, bottom: 8 })
                    }
              }
              .width('100%')
            }
          // 鍊嶉€熸偓娴姘綔锛氬彸涓婃偓娴紝鏃犻伄缃╋紝淇濈暀鎾斁鍣?UI
            BottomSheet({
              show: this.showSpeedMenu,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: '播放速度',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showSpeedMenu = false; }
            }) {
              Column({ space: 8 }) {
                ForEach(SPEED_OPTIONS, (speed: number, index: number) => {
                  Text('x' + speed.toFixed(1))
                    .fontSize(16)
                    .fontColor(speed === this.playbackSpeed ? Palette.accent() : $r('app.color.media_text'))
                    .width('100%')
                    .height(44)
                    .textAlign(TextAlign.Center)
                    .borderRadius(16)
                    .backgroundColor($r('app.color.media_overlay'))
                    .border({ width: 1, color: speed === this.playbackSpeed ? Palette.accent() : $r('app.color.media_border') })
                    .maxLines(1)
                    .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                    .onClick(() => this.onSpeedSelect(speed))
                }, (speed: number, index: number): string => 'speed' + index + speed.toFixed(1))
              }
              .width('100%')
            }
            BottomSheet({
              show: this.showAudioMenu,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: '音轨',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showAudioMenu = false; }
            }) {
              Column({ space: 8 }) {
                if (this.audioTracks.length > 0) {
                  ForEach(this.audioTracks, (item: PlayerTrackOption): void => {
                    Text(item.label + (item.lang.length > 0 ? ' · ' + item.lang : ''))
                      .fontSize(16)
                      .fontColor(item.selected ? Palette.accent() : $r('app.color.media_text'))
                      .width('100%')
                      .height(44)
                      .textAlign(TextAlign.Center)
                      .borderRadius(16)
                      .backgroundColor($r('app.color.media_overlay'))
                      .border({ width: 1, color: item.selected ? Palette.accent() : $r('app.color.media_border') })
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                      .onClick(() => this.selectAudioTrack(item))
                  }, (item: PlayerTrackOption): string => 'audio-' + item.id + '-' + (item.selected ? '1' : '0'))
                } else {
                  Text('未检测到影片内嵌音轨').fontSize(12).fontColor($r('app.color.media_text_secondary'))
                }
              }
              .width('100%')
            }
            BottomSheet({
              show: this.showSubtitleMenu,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: '字幕',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showSubtitleMenu = false; }
            }) {
              Column({ space: 8 }) {
                Text(this.subtitleUserDisabled ? '字幕：已关闭' : '字幕：开启')
                  .fontSize(16)
                  .fontColor(this.subtitleUserDisabled ? $r('app.color.media_text') : Palette.accent())
                  .width('100%')
                  .height(44)
                  .textAlign(TextAlign.Center)
                  .borderRadius(16)
                  .backgroundColor($r('app.color.media_overlay'))
                  .border({ width: 1, color: this.subtitleUserDisabled ? $r('app.color.media_border') : Palette.accent() })
                  .maxLines(1)
                  .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                  .onClick(() => { void this.setSubtitleEnabled(this.subtitleUserDisabled); })

                if (this.embeddedSubtitleTracks.length > 0) {
                  ForEach(this.embeddedSubtitleTracks, (item: PlayerTrackOption): void => {
                    Text(item.label + (item.lang.length > 0 ? ' · ' + item.lang : ''))
                      .fontSize(16)
                      .fontColor(item.selected ? Palette.accent() : $r('app.color.media_text'))
                      .width('100%')
                      .height(44)
                      .textAlign(TextAlign.Center)
                      .borderRadius(16)
                      .backgroundColor($r('app.color.media_overlay'))
                      .border({ width: 1, color: item.selected ? Palette.accent() : $r('app.color.media_border') })
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                      .onClick(() => this.selectEmbeddedSubtitleTrack(item))
                  }, (item: PlayerTrackOption): string => 'sub-' + item.id + '-' + (item.selected ? '1' : '0'))
                  if (this.isMagnetStreamUrl() && this.audioTracks.length === 0 && this.embeddedSubtitleTracks.length >= 2) {
                    Text('无音轨多内嵌字幕磁力片源默认关闭字幕，内封字幕建议切换 mpv 内核')
                      .fontSize(11).fontColor($r('app.color.media_text_secondary'))
                  }
                } else {
                  Column({ space: 2 }) {
                    Text('系统播放器未识别到影片内嵌字幕').fontSize(12).fontColor($r('app.color.media_text_secondary'))
                    Text('PGS/ASS 等内封字幕请在设置中切换 mpv 内核播放').fontSize(11).fontColor($r('app.color.media_text_secondary'))
                  }
                }

                Text('在线自动匹配')
                  .fontSize(16)
                  .fontColor($r('app.color.media_text'))
                  .width('100%')
                  .height(44)
                  .textAlign(TextAlign.Center)
                  .borderRadius(16)
                  .backgroundColor($r('app.color.media_overlay'))
                  .border({ width: 1, color: $r('app.color.media_border') })
                  .maxLines(1)
                  .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                  .onClick(() => this.searchOnlineSubtitle())
                Text('本地文件')
                  .fontSize(16)
                  .fontColor($r('app.color.media_text'))
                  .width('100%')
                  .height(44)
                  .textAlign(TextAlign.Center)
                  .borderRadius(16)
                  .backgroundColor($r('app.color.media_overlay'))
                  .border({ width: 1, color: $r('app.color.media_border') })
                  .maxLines(1)
                  .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                  .onClick(() => this.pickLocalSubtitle())
                if (this.subtitleBusy) {
                  LoadingProgress().width(28).height(28)
                }
                if (this.subtitleCandidates.length > 0) {
                  ForEach(this.subtitleCandidates, (item: SubtitleCandidate): void => {
                    Text(item.label)
                      .fontSize(14)
                      .fontColor($r('app.color.media_text'))
                      .width('100%')
                      .height(44)
                      .textAlign(TextAlign.Center)
                      .borderRadius(16)
                      .backgroundColor($r('app.color.media_overlay'))
                      .border({ width: 1, color: $r('app.color.media_border') })
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .stateStyles({ pressed: { opacity: 0.6 } })
                      .onClick(() => this.downloadSubtitle(item))
                  }, (item: SubtitleCandidate): string => 'sub' + item.id)
                }
                Text('在线源：TheSubtitleDB（无需登录）')
                  .fontSize(12).fontColor($r('app.color.media_text_secondary'))
              }
              .width('100%')
            }
            BottomSheet({
              show: this.showSkipSettings,
              sidePanel: this.useSidePanel(),
              panelWidth: this.skipDockWidth(),
              title: '片头/片尾',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showSkipSettings = false; }
            }) {
              Column() {
                    Text(this.videoSkipEnabled ? '跳过：已开启（点击关闭）' : '跳过：已关闭（点击开启）')
                      .fontSize(14)
                      .fontColor(this.videoSkipEnabled ? Palette.accent() : $r('app.color.media_text_secondary'))
                      .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                      .borderRadius(16)
                      .backgroundColor($r('app.color.media_overlay'))
                      .onClick(() => this.toggleVideoSkip())

                    Text('片头时间（分 / 秒）').fontSize(14).fontColor($r('app.color.media_text_secondary')).margin({ top: 12, bottom: 6 })
                    Text('预设').fontSize(12).fontColor($r('app.color.media_text_secondary')).margin({ bottom: 4 })
                    Row({ space: 6 }) {
                      ForEach([0, 10, 30, 60, 90, 120], (sec: number): void => {
                        Text(sec === 0 ? '关闭' : sec + '秒')
                          .fontSize(12)
                          .fontColor(sec === this.videoSkipIntroSec ? Palette.accent() : $r('app.color.media_text'))
                          .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                          .borderRadius(16)
                          .backgroundColor($r('app.color.media_overlay'))
                          .border({ width: 1, color: sec === this.videoSkipIntroSec ? Palette.accent() : $r('app.color.media_text_tertiary') })
                          .onClick(() => this.setVideoIntroSec(sec))
                      }, (sec: number): string => 'intro' + sec)
                    }
                    .width('100%')
                    .justifyContent(this.isLand ? FlexAlign.Center : FlexAlign.Start)
                    Row({ space: 6 }) {
                      Text('−').fontSize(16).fontColor($r('app.color.media_text')).width(26).height(28)
                      .responseRegion({ x: 0, y: -8, width: '100%', height: 48 })
                        .textAlign(TextAlign.Center).borderRadius(8).backgroundColor($r('app.color.media_overlay'))
                        .onClick(() => this.adjustIntroMin(-1))
                    TextInput({ text: String(this.videoSkipIntroMin) })
                        .fontSize(12)
                        .fontColor($r('app.color.media_text'))
                        .placeholderColor($r('app.color.media_text_tertiary'))
                        .caretColor($r('app.color.media_text'))
                        .backgroundColor($r('app.color.media_overlay'))
                        .borderRadius(8)
                        .width(46)
                        .height(34)
                        .textAlign(TextAlign.Center)
                        .onChange((v: string): void => {
                          const n: number = Number.parseInt(v, 10);
                          if (!isFinite(n)) { return; }
                          this.videoSkipIntroMin = Math.max(0, Math.min(99, n));
                          this.commitIntroTime();
                        })
                      Text('+').fontSize(16).fontColor($r('app.color.media_text')).width(26).height(28)
                      .responseRegion({ x: 0, y: -8, width: '100%', height: 48 })
                        .textAlign(TextAlign.Center).borderRadius(8).backgroundColor($r('app.color.media_overlay'))
                        .onClick(() => this.adjustIntroMin(1))
                      Text('分').fontSize(12).fontColor($r('app.color.media_text_secondary'))
                      Text('−').fontSize(16).fontColor($r('app.color.media_text')).width(26).height(28)
                      .responseRegion({ x: 0, y: -8, width: '100%', height: 48 })
                        .textAlign(TextAlign.Center).borderRadius(8).backgroundColor($r('app.color.media_overlay'))
                        .onClick(() => this.adjustIntroSec(-1))
                    TextInput({ text: String(this.videoSkipIntroSecPart) })
                        .fontSize(12)
                        .fontColor($r('app.color.media_text'))
                        .placeholderColor($r('app.color.media_text_tertiary'))
                        .caretColor($r('app.color.media_text'))
                        .backgroundColor($r('app.color.media_overlay'))
                        .borderRadius(8)
                        .width(46)
                        .height(34)
                        .textAlign(TextAlign.Center)
                        .onChange((v: string): void => {
                          const n: number = Number.parseInt(v, 10);
                          if (!isFinite(n)) { return; }
                          this.videoSkipIntroSecPart = Math.max(0, Math.min(59, n));
                          this.commitIntroTime();
                        })
                      Text('+').fontSize(16).fontColor($r('app.color.media_text')).width(26).height(28)
                      .responseRegion({ x: 0, y: -8, width: '100%', height: 48 })
                        .textAlign(TextAlign.Center).borderRadius(8).backgroundColor($r('app.color.media_overlay'))
                        .onClick(() => this.adjustIntroSec(1))
                      Text('秒').fontSize(12).fontColor($r('app.color.media_text_secondary'))
                    }
                    .width('100%')
                    .justifyContent(this.isLand ? FlexAlign.Center : FlexAlign.Start)
                    .margin({ top: 8 })

                    Text('片尾时间（分 / 秒）').fontSize(14).fontColor($r('app.color.media_text_secondary')).margin({ top: 12, bottom: 6 })
                    Text('预设').fontSize(12).fontColor($r('app.color.media_text_secondary')).margin({ bottom: 4 })
                    Row({ space: 6 }) {
                      ForEach([0, 10, 30, 60, 90, 120], (sec: number): void => {
                        Text(sec === 0 ? '关闭' : sec + '秒')
                          .fontSize(12)
                          .fontColor(sec === this.videoSkipOutroSec ? Palette.accent() : $r('app.color.media_text'))
                          .padding({ left: 8, right: 8, top: 5, bottom: 5 })
                          .borderRadius(16)
                          .backgroundColor($r('app.color.media_overlay'))
                          .border({ width: 1, color: sec === this.videoSkipOutroSec ? Palette.accent() : $r('app.color.media_text_tertiary') })
                          .onClick(() => this.setVideoOutroSec(sec))
                      }, (sec: number): string => 'outro' + sec)
                    }
                    .width('100%')
                    .justifyContent(this.isLand ? FlexAlign.Center : FlexAlign.Start)
                    Row({ space: 6 }) {
                      Text('−').fontSize(16).fontColor($r('app.color.media_text')).width(26).height(28)
                      .responseRegion({ x: 0, y: -8, width: '100%', height: 48 })
                        .textAlign(TextAlign.Center).borderRadius(8).backgroundColor($r('app.color.media_overlay'))
                        .onClick(() => this.adjustOutroMin(-1))
                    TextInput({ text: String(this.videoSkipOutroMin) })
                        .fontSize(12)
                        .fontColor($r('app.color.media_text'))
                        .placeholderColor($r('app.color.media_text_tertiary'))
                        .caretColor($r('app.color.media_text'))
                        .backgroundColor($r('app.color.media_overlay'))
                        .borderRadius(8)
                        .width(46)
                        .height(34)
                        .textAlign(TextAlign.Center)
                        .onChange((v: string): void => {
                          const n: number = Number.parseInt(v, 10);
                          if (!isFinite(n)) { return; }
                          this.videoSkipOutroMin = Math.max(0, Math.min(99, n));
                          this.commitOutroTime();
                        })
                      Text('+').fontSize(16).fontColor($r('app.color.media_text')).width(26).height(28)
                      .responseRegion({ x: 0, y: -8, width: '100%', height: 48 })
                        .textAlign(TextAlign.Center).borderRadius(8).backgroundColor($r('app.color.media_overlay'))
                        .onClick(() => this.adjustOutroMin(1))
                      Text('分').fontSize(12).fontColor($r('app.color.media_text_secondary'))
                      Text('−').fontSize(16).fontColor($r('app.color.media_text')).width(26).height(28)
                      .responseRegion({ x: 0, y: -8, width: '100%', height: 48 })
                        .textAlign(TextAlign.Center).borderRadius(8).backgroundColor($r('app.color.media_overlay'))
                        .onClick(() => this.adjustOutroSec(-1))
                    TextInput({ text: String(this.videoSkipOutroSecPart) })
                        .fontSize(12)
                        .fontColor($r('app.color.media_text'))
                        .placeholderColor($r('app.color.media_text_tertiary'))
                        .caretColor($r('app.color.media_text'))
                        .backgroundColor($r('app.color.media_overlay'))
                        .borderRadius(8)
                        .width(46)
                        .height(34)
                        .textAlign(TextAlign.Center)
                        .onChange((v: string): void => {
                          const n: number = Number.parseInt(v, 10);
                          if (!isFinite(n)) { return; }
                          this.videoSkipOutroSecPart = Math.max(0, Math.min(59, n));
                          this.commitOutroTime();
                        })
                      Text('+').fontSize(16).fontColor($r('app.color.media_text')).width(26).height(28)
                      .responseRegion({ x: 0, y: -8, width: '100%', height: 48 })
                        .textAlign(TextAlign.Center).borderRadius(8).backgroundColor($r('app.color.media_overlay'))
                        .onClick(() => this.adjustOutroSec(1))
                      Text('秒').fontSize(12).fontColor($r('app.color.media_text_secondary'))
                    }
                    .width('100%')
                    .justifyContent(this.isLand ? FlexAlign.Center : FlexAlign.Start)
                    .margin({ top: 8 })

                    Text('本剧所有集共用此设置，已落盘')
                      .fontSize(12)
                      .fontColor($r('app.color.media_text_secondary'))
                      .margin({ top: 14 })
              }
              .width('100%')
            }
            BottomSheet({
              show: this.showResumeDialog,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: '继续观看',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showResumeDialog = false; }
            }) {
              Column() {
                    Text('是否从上次播放位置继续？')
                      .fontSize(14)
                      .fontColor($r('app.color.media_text_secondary'))
                      .margin({ bottom: 20 })
                    Row() {
                      Button('从头开始')
                        .fontSize(14)
                        .fontColor($r('app.color.media_text'))
                        .backgroundColor($r('app.color.media_border'))
                        .borderRadius(8)
                        .layoutWeight(1)
                        .stateStyles({
                          pressed: { opacity: 0.6 },
                          disabled: { opacity: 0.4 }
                        })
                        .onClick(() => this.dismissResume())
                      Button('继续播放')
                        .fontSize(14)
                        .fontColor($r('app.color.media_text'))
                        .backgroundColor(Palette.accentFill())
                        .borderRadius(8)
                        .layoutWeight(1)
                        .margin({ left: 12 })
                        .stateStyles({
                          pressed: { opacity: 0.6 },
                          disabled: { opacity: 0.4 }
                        })
                        .onClick(() => this.resumeFromPosition())
                    }
                    .width('100%')
              }
              .width('100%')
            }
            BottomSheet({
              show: this.showAudioGainMenu,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: '音效（响度增益）',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showAudioGainMenu = false; }
            }) {
              Column({ space: 10 }) {
                Scroll() {
                  Row({ space: 6 }) {
                    ForEach(AV_GAIN_PRESETS, (preset: string): void => {
                      Text(preset)
                        .fontSize(13)
                        .fontColor(Math.abs(this.loudnessDb - this.avGainPresetDb(preset)) < 0.1
                          ? Palette.accent() : $r('app.color.media_text'))
                        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({
                          width: 1,
                          color: Math.abs(this.loudnessDb - this.avGainPresetDb(preset)) < 0.1
                            ? Palette.accent() : $r('app.color.media_border')
                        })
                        .stateStyles({ pressed: { opacity: 0.6 } })
                        .onClick(() => this.changeLoudness(this.avGainPresetDb(preset)))
                    }, (preset: string): string => 'av-gain-preset-' + preset)
                  }
                }
                .scrollable(ScrollDirection.Horizontal)
                .scrollBar(BarState.Off)
                .width('100%')

                Row() {
                  Text('响度增益').fontSize(14).fontColor($r('app.color.media_text'))
                  Text((this.loudnessDb >= 0 ? '+' : '') + this.loudnessDb.toFixed(1) + ' dB')
                    .fontSize(14).fontColor(Palette.accent())
                }
                .width('100%').justifyContent(FlexAlign.SpaceBetween)

                Slider({
                  value: this.loudnessDb,
                  min: -24,
                  max: 12,
                  step: 0.5,
                  style: SliderStyle.OutSet
                })
                  .width('100%')
                  .selectedColor(Palette.accentFill())
                  .trackColor($r('app.color.media_border'))
                  .onChange((value: number, mode: SliderChangeMode): void => {
                    if (mode === SliderChangeMode.Moving || mode === SliderChangeMode.End) {
                      this.changeLoudness(value);
                    }
                  })

                Row({ space: 8 }) {
                  Text('−1 dB').fontSize(12).fontColor($r('app.color.media_text'))
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 }).borderRadius(999)
                    .backgroundColor($r('app.color.media_overlay'))
                    .onClick(() => this.changeLoudness(this.loudnessDb - 1))
                  Text('+1 dB').fontSize(12).fontColor($r('app.color.media_text'))
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 }).borderRadius(999)
                    .backgroundColor($r('app.color.media_overlay'))
                    .onClick(() => this.changeLoudness(this.loudnessDb + 1))
                  Text('重置 0 dB').fontSize(12).fontColor($r('app.color.media_text'))
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 }).borderRadius(999)
                    .backgroundColor($r('app.color.media_overlay'))
                    .onClick(() => this.changeLoudness(0))
                }
                .width('100%')

                Text('系统 AVPlayer 仅支持响度增益；均衡器/夜听等独立音效请切换 mpv 内核')
                  .fontSize(12)
                  .fontColor($r('app.color.media_text_secondary'))
                  .width('100%')
              }
              .width('100%')
            }
            BottomSheet({
              show: this.showInfoPanel,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: '播放信息',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showInfoPanel = false; this.stopInfoAutoRefresh(); }
            }) {
              Column({ space: 10 }) {
                Text(this.playbackInfoText.length > 0 ? this.playbackInfoText : '正在读取播放信息…')
                  .fontSize(13)
                  .fontColor($r('app.color.media_text'))
                  .lineHeight(22)
                  .width('100%')
                Text('刷新')
                  .fontSize(14)
                  .fontColor(Palette.accent())
                  .width('100%')
                  .height(44)
                  .textAlign(TextAlign.Center)
                  .borderRadius(16)
                  .backgroundColor($r('app.color.media_overlay'))
                  .stateStyles({ pressed: { opacity: 0.6 } })
                  .onClick(() => this.refreshPlaybackInfo())
              }
              .width('100%')
            }
            BottomSheet({
              show: this.showAbLoopMenu,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: 'A-B 循环',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showAbLoopMenu = false; }
            }) {
              Column({ space: 10 }) {
                Text(`当前 ${this.formatTime(this.progress.currentMs)} · A ${this.abLoopA >= 0 ? this.formatTime(this.abLoopA) : '未设'} · B ${this.abLoopB >= 0 ? this.formatTime(this.abLoopB) : '未设'}`)
                  .fontSize(13)
                  .fontColor($r('app.color.media_text_secondary'))
                  .width('100%')
                Row({ space: 8 }) {
                  Text('设为 A 点')
                    .fontSize(15)
                    .fontColor($r('app.color.media_text'))
                    .height(44)
                    .layoutWeight(1)
                    .textAlign(TextAlign.Center)
                    .borderRadius(16)
                    .backgroundColor($r('app.color.media_overlay'))
                    .border({ width: 1, color: $r('app.color.media_border') })
                    .stateStyles({ pressed: { opacity: 0.6 } })
                    .onClick(() => this.setAbLoopPoint('A'))
                  Text('设为 B 点')
                    .fontSize(15)
                    .fontColor($r('app.color.media_text'))
                    .height(44)
                    .layoutWeight(1)
                    .textAlign(TextAlign.Center)
                    .borderRadius(16)
                    .backgroundColor($r('app.color.media_overlay'))
                    .border({ width: 1, color: $r('app.color.media_border') })
                    .stateStyles({ pressed: { opacity: 0.6 } })
                    .onClick(() => this.setAbLoopPoint('B'))
                }
                .width('100%')
                Text('清除 A-B 循环')
                  .fontSize(14)
                  .fontColor($r('app.color.media_text'))
                  .width('100%')
                  .height(44)
                  .textAlign(TextAlign.Center)
                  .borderRadius(16)
                  .backgroundColor($r('app.color.media_overlay'))
                  .border({ width: 1, color: $r('app.color.media_border') })
                  .stateStyles({ pressed: { opacity: 0.6 } })
                  .onClick(() => this.clearAbLoop())
                Text('循环次数（0 = 无限）')
                  .fontSize(13)
                  .fontColor($r('app.color.media_text_secondary'))
                  .width('100%')
                Row({ space: 8 }) {
                  ForEach(AV_AB_LOOP_COUNTS, (cnt: number): void => {
                    Text(cnt === 0 ? '无限' : String(cnt) + ' 次')
                      .fontSize(14)
                      .fontColor(cnt === this.abLoopCount ? Palette.accent() : $r('app.color.media_text'))
                      .height(40)
                      .layoutWeight(1)
                      .textAlign(TextAlign.Center)
                      .borderRadius(14)
                      .backgroundColor($r('app.color.media_overlay'))
                      .border({ width: 1, color: cnt === this.abLoopCount ? Palette.accent() : $r('app.color.media_border') })
                      .stateStyles({ pressed: { opacity: 0.6 } })
                      .onClick(() => this.setAbLoopCount(cnt))
                  }, (cnt: number): string => 'av-abcount-' + cnt)
                }
                .width('100%')
                Text('切换剧集后自动清除 A-B 点位')
                  .fontSize(12)
                  .fontColor($r('app.color.media_text_muted'))
                  .width('100%')
              }
              .width('100%')
            }
            BottomSheet({
              show: this.showLoopMenu,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: '循环与随机',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showLoopMenu = false; }
            }) {
              Column({ space: 8 }) {
                ForEach(AV_LOOP_MODES, (mode: string): void => {
                  Text(mode)
                    .fontSize(16)
                    .fontColor(mode === this.loopMode ? Palette.accent() : $r('app.color.media_text'))
                    .width('100%')
                    .height(44)
                    .textAlign(TextAlign.Center)
                    .borderRadius(16)
                    .backgroundColor($r('app.color.media_overlay'))
                    .border({ width: 1, color: mode === this.loopMode ? Palette.accent() : $r('app.color.media_border') })
                    .stateStyles({ pressed: { opacity: 0.6 } })
                    .onClick(() => this.setLoopMode(mode))
                }, (mode: string): string => 'av-loop-' + mode)
                Row({ space: 8 }) {
                  Text('随机播放：关')
                    .fontSize(15)
                    .fontColor(!this.shuffleEnabled ? Palette.accent() : $r('app.color.media_text'))
                    .height(44)
                    .layoutWeight(1)
                    .textAlign(TextAlign.Center)
                    .borderRadius(16)
                    .backgroundColor($r('app.color.media_overlay'))
                    .border({ width: 1, color: !this.shuffleEnabled ? Palette.accent() : $r('app.color.media_border') })
                    .stateStyles({ pressed: { opacity: 0.6 } })
                    .onClick(() => this.setShuffleEnabled(false))
                  Text('随机播放：开')
                    .fontSize(15)
                    .fontColor(this.shuffleEnabled ? Palette.accent() : $r('app.color.media_text'))
                    .height(44)
                    .layoutWeight(1)
                    .textAlign(TextAlign.Center)
                    .borderRadius(16)
                    .backgroundColor($r('app.color.media_overlay'))
                    .border({ width: 1, color: this.shuffleEnabled ? Palette.accent() : $r('app.color.media_border') })
                    .stateStyles({ pressed: { opacity: 0.6 } })
                    .onClick(() => this.setShuffleEnabled(true))
                }
                .width('100%')
              }
              .width('100%')
            }
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.media_background'))
      }

      // 封面转场层：进入淡出 / 返回淡入，独立于播放器画面
      if (this.transCoverVisible && this.coverPicUrl().length > 0) {
        if (this.transCoverPixel !== null) {
          Image(this.transCoverPixel)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Cover)
            .opacity(this.transCoverOpacity)
            .hitTestBehavior(HitTestMode.None)
            .zIndex(1000)
        } else {
          Image(this.coverPicUrl())
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Cover)
            .opacity(this.transCoverOpacity)
            .syncLoad(true)
            .hitTestBehavior(HitTestMode.None)
            .zIndex(1000)
        }
      }
    }
    .width('100%')
    .height('100%')
  }
}
















