/**
 * MpvPlayerPage - mpv-arkts 可选播放内核（可与系统 AVPlayer 互切）
 * 控件布局对齐 AVPlayer：播放/暂停、从头/恢复、选集、上一集/下一集、倍速、比例、进度。
 */
import { router, promptAction, PiPWindow, display, window } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { AVCastPicker } from '@kit.AVSessionKit';
import { AVCastPickerState } from '@ohos.multimedia.avCastPickerParam';
import { audio } from '@kit.AudioKit';
import { statistics } from '@kit.NetworkKit';
import { common, bundleManager } from '@kit.AbilityKit';
import { Media, Player, PlayerSurface, AudioTrack, SubtitleTrack, Track, Tracks } from '@mpv-ohos/mpv-arkts';
import { MpvPlayerHolder } from '../utils/MpvPlayerHolder';
import { MpvPlayerEventHub, MpvEventSink, MpvVideoParams } from '../utils/MpvEventHub';
import { OrientationManager } from '../utils/OrientationManager';
import { Palette } from '../utils/ThemeManager';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { showPlayerGestureHintOnce } from '../utils/PlayerGestureHint';
import { VideoSkipConfig, loadVideoSkipConfig as loadSkipCfg, saveVideoSkipConfig as saveSkipCfg } from '../utils/VideoSkipConfig';
import { FloatPlayerService, FloatPlayParams, FloatEpisode } from '../utils/FloatPlayerService';
import { SourceViewModel } from '../viewmodel/SourceViewModel';
import { HistoryRepository } from '../data/Database';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { image } from '@kit.ImageKit';
import { SubtitleService, SubtitleCandidate } from '../utils/SubtitleService';
import { DanmakuService, DanmakuItem, DEFAULT_DANMAKU_API } from '../utils/DanmakuService';
import { DanmakuView } from '../components/DanmakuView';
import { VerticalBreakpoint, Breakpoint, BP_SM, getBreakpoint, isLandscape, isWide } from '../utils/ScreenAdapter';
import { EpisodeSidePanel } from '../components/EpisodeSidePanel';
import { OrientationToggle } from '../components/OrientationToggle';
import { DanmakuToggle } from '../components/DanmakuToggle';
import { PlayerTopBar } from '../components/PlayerTopBar';
import { PlayerErrorState } from '../components/PlayerErrorState';
import { ArrayDataSource } from '../components/ListDataSource';
import { ResponsiveWindowObserver } from '../utils/ResponsiveWindowObserver';
import { SafeAreaBinding } from '../utils/SafeAreaHelper';
import { ColorHex } from '../utils/ColorHex';
import { PlayerSystemBars } from '../utils/PlayerSystemBars';
import { PlaybackTimerBag } from '../utils/PlaybackTimerBag';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import fs from '@ohos.file.fs';
import { PageNav } from '../components/PageNav';
import { BottomSheet } from '../components/BottomSheet';
import { PlayerTrackOption, buildTrackLabel } from '../model/PlayerTrack';
import { describeMpvError, isTransientMpvError } from '../utils/PlayerErrorUtil';
import { readMpvEpisodesFile, MpvEpisodeLite } from '../utils/MpvLaunchPayload';
import { MpvProgressControl, PlaybackProgressV2 } from '../components/PlayerProgressV2';
import { PlaybackClock } from '../utils/PlaybackClock';
import { loadDanmakuPrefs, DanmakuPrefs } from '../utils/PlayerPreferenceLoader';
import { PiPStopWatcher } from '../utils/PiPStopWatcher';
import { PlayerHistorySaver } from '../utils/PlayerHistorySaver';
import { decideSkipSeek, SkipSeekDecision } from '../utils/VideoSkipDecision';
import { SubtitleSession } from '../utils/SubtitleSession';
import { CastSessionHelper } from '../utils/CastSessionHelper';
import { MpvAudioEffect, MPV_EQ_FREQS, MPV_PRESETS } from '../utils/MpvAudioEffect';
import { resolvePlaybackUrl } from '../utils/PlaybackUrlResolver';
import { MagnetTaskManager } from '../service/MagnetTaskManager';
import { getPanBoostProxy, isBoostablePanUrl } from '../util/PanBoostProxy';
import { AudioMediaSessionBridge, AudioMediaSessionHooks, AudioMediaPlaybackState } from '../playback/AudioMediaSessionBridge';
import { AudioSessionHolder } from '../playback/AudioSession';
import { isListenVideoEnabled } from '../utils/ListenVideoMode';

interface MpvXComponentContext {
  getXComponentSurfaceId(): string;
}

interface MpvEpisode {
  name: string;
  url: string;
}

/** 与 NetworkImage 相同的磁盘缓存文件名哈希 */
function coverCacheKey(raw: string): string {
  let h1: number = 0x811c9dc5;
  let h2: number = 0x01000193;
  for (let i: number = 0; i < raw.length; i++) {
    const c: number = raw.charCodeAt(i);
    h1 = ((h1 ^ c) * 0x01000193) >>> 0;
    h2 = ((h2 + c) * 0x85ebca6b) >>> 0;
  }
  return ('00000000' + h1.toString(16)).slice(-8) + ('00000000' + h2.toString(16)).slice(-8);
}

interface MpvPlayerParams {
  url: string;
  title?: string;
  headers?: Record<string, string>;
  resumeMs?: number;
  episodes?: MpvEpisode[];
  epIndex?: number;
  sourceKey?: string;
  flag?: string;
  vodId?: string;
  name?: string;
  pic?: string;
  resolved?: boolean;
  returnToApp?: boolean;
  /** 超大 episodes 落盘路径（Want parcel 容量保护） */
  episodesFile?: string;
  /** 默认播放速度，由系统播放器拉起 mpv 时透传 */
  speed?: number;
}

/** mpv 失败页点击「用系统内核播放」时回传主进程 PlayerPage 的参数 */
interface SystemPlayerFallbackParams {
  forceSystemEngine: boolean;
  vodId: string;
  sourceKey: string;
  name: string;
  flag: string;
  epIndex: number;
  epName: string;
  epUrl: string;
  pic: string;
  resumeMs: number;
  directUrl: string;
  directTitle: string;
  directHeaders: Record<string, string>;
  speed: number;
}

/** 锁屏状态下解锁按钮的自动隐藏时长（与系统播放器控制栏 AUTO_HIDE_MS 一致） */
const LOCK_BUTTON_AUTO_HIDE_MS: number = 5000;

@Entry
@ComponentV2
struct MpvPlayerPage {
  @Local title: string = 'mpv 播放';
  @Local isDark: boolean = false;
  @Local url: string = '';
  @Local playing: boolean = true;
  @Local progress: PlaybackProgressV2 = new PlaybackProgressV2();
  @Local danmakuItems: DanmakuItem[] = [];
  private danmakuLoading: boolean = false;

  @Local danmakuPlaying: boolean = true;
  @Local danmakuEnabled: boolean = false;
  @Local danmakuOpacity: number = 1;
  @Local danmakuFontSize: number = 25;
  @Local danmakuSpeed: number = 1;
  @Local danmakuArea: number = 0.75;
  @Local danmakuRandomColor: boolean = false;
  private displayListener: (id: number) => void = (_id: number): void => { this.isLand = isLandscape(); };
  @Local duration: number = 0;
  @Local speed: number = 1.0;
  @Local error: string = '';
  @Local hasStarted: boolean = false;
  @Local coverPixel: image.PixelMap | null = null;
  @Local transCoverOpacity: number = 1;
  @Local transCoverVisible: boolean = false;
  private transTimer: number = -1;
  @Local inputUrl: string = '';
  @Local showControls: boolean = true;
  @Local topInset: number = 0;
  @Local bottomInset: number = 0;
  @Local leftInset: number = 0;
  @Local rightInset: number = 0;
  private safeArea: SafeAreaBinding = new SafeAreaBinding();
  @Local screenLocked: boolean = false;
  /** 锁屏状态下锁屏按钮是否可见：锁屏后自动隐藏，再点屏幕重新显示解锁按钮 */
  @Local lockButtonVisible: boolean = true;
  private lockHideTimerId: number = -1;
  /** 长按临时 2x 倍速（与系统播放器一致，松开恢复） */
  private longPressActive: boolean = false;
  private speedBeforeLongPress: number = 1.0;
  private lastLongPressEndTime: number = 0;
  @Local bp: Breakpoint = BP_SM;
  /** 投屏（AVCastPicker + AVSession，样式与 AVPlayer 一致） */
  @Local castPickerOpen: boolean = false;
  private castHelper: CastSessionHelper = new CastSessionHelper();
  // 左右半屏滑动：左侧调亮度，右侧调系统媒体音量（与 AVPlayer 一致）
  @Local screenBrightness: number = 0.5;
  @Local sysVolume: number = 0;
  @Local sysMaxVolume: number = 15;
  @Local showGestureHud: boolean = false;
  @Local gestureHudText: string = '';
  private gestureIsLeft: boolean = false;
  private panAxis: string = '';
  private lastPanEndTime: number = 0;
  private gestureStartBrightness: number = 0.5;
  private gestureStartVolume: number = 0;
  private gestureHudTimer: number = -1;
  /** 左右滑动快进快退：与 AVPlayer 一致，整屏宽度映射整个视频时长 */
  private horizSeeking: boolean = false;
  private gestureStartSeekSec: number = 0;
  private gestureSeekTargetSec: number = 0;
  private brightWin: window.Window | null = null;
  private brightTouched: boolean = false;
  private lastBrightVal: number = -1;
  private lastBrightAt: number = 0;
  private brightPendingTimer: number = -1;
  private brightPendingVal: number = -1;
  private volumeCb: ((e: audio.VolumeEvent) => void) | null = null;
  private responsiveObserver = new ResponsiveWindowObserver((bp: Breakpoint, isLand: boolean, _vbp: VerticalBreakpoint): void => {
    this.bp = bp;
    this.isLand = isLand;
  });

  @Local isLand: boolean = false;
  @Local orientationMode: 'system' | 'landscape' | 'portrait' = 'system';
  @Local showSpeedMenu: boolean = false;
  @Local buffering: boolean = false;
  @Local showBufferOverlay: boolean = false;
  private bufferingSince: number = -1;
  private bufferOverlayTimerId: number = -1;
  private openStartedAt: number = 0;
  private attachStartedAt: number = 0;
  private firstFrameLogged: boolean = false;
  private lastSeekAt: number = 0;
  @Local seekBuffering: boolean = false;
  @Local netSpeed: string = '0KB/s';
  @Local showNetSpeed: boolean = true;
  @Local sysTime: string = '';
  @Local videoWidth: number = 0;
  @Local videoHeight: number = 0;
  @Local episodes: MpvEpisode[] = [];
  private episodeDS: ArrayDataSource<MpvEpisode> = new ArrayDataSource<MpvEpisode>((): MpvEpisode => ({ name: '', url: '' }));
  @Local epIndex: number = 0;
  @Local showEpisodes: boolean = false;
  @Local showSkipSettings: boolean = false;
  @Local showSubtitleMenu: boolean = false;
  @Local showAudioMenu: boolean = false;
  @Local showAudioEffectMenu: boolean = false;
  @Local showDelayMenu: boolean = false;
  @Local showInfoPanel: boolean = false;
  @Local audioEffectPreset: string = '原声';
  @Local eqGains: number[] = [0, 0, 0, 0, 0];
  @Local audioDelaySec: number = 0;
  @Local subDelaySec: number = 0;
  @Local subStylePreset: number = 0;
  @Local playbackInfoText: string = '';
  @Local showAbLoopMenu: boolean = false;
  @Local showLoopMenu: boolean = false;
  @Local abLoopA: number = -1;
  @Local abLoopB: number = -1;
  @Local abLoopCount: number = 0;
  @Local loopMode: string = '不循环';
  @Local shuffleEnabled: boolean = false;
  @Local screenshotPaths: string[] = [];
  @Local screenshotPreviewPixel: image.PixelMap | null = null;
  private screenshotPreviewIndex: number = 0;
  private infoRefreshSeq: number = 0;
  @Local subtitleLabel: string = '字幕';
  @Local subtitleBusy: boolean = false;
  @Local subtitleCandidates: SubtitleCandidate[] = [];
  private subtitlePath: string = '';
  /** 用户通过统一开关关闭了所有字幕；同时阻止自动加载本地字幕 */
  @Local subtitleUserDisabled: boolean = false;
  private subtitleService: SubtitleService = new SubtitleService();
  @Local audioLabel: string = '音轨';
  @Local audioTracks: PlayerTrackOption[] = [];
  @Local embeddedSubtitleTracks: PlayerTrackOption[] = [];
  private mpvAudioTracks: AudioTrack[] = [];
  private mpvSubtitleTracks: SubtitleTrack[] = [];
  /** 用户显式选择的音轨/字幕 id：优先于播放器异步 state.track，保证再次打开菜单回显当前选中项。'' = 尚未显式选择；'off' = 显式关闭字幕 */
  private selectedAudioTrackId: string = '';
  private selectedSubtitleTrackId: string = '';
  @Local videoSkipEnabled: boolean = false;
  @Local videoSkipIntroSec: number = 0;
  @Local videoSkipOutroSec: number = 0;
  @Local videoSkipIntroMin: number = 0;
  @Local videoSkipIntroSecPart: number = 0;
  @Local videoSkipOutroMin: number = 0;
  @Local videoSkipOutroSecPart: number = 0;
  private skipSaveSeq: number = 0;
  @Local hasResume: boolean = false;
  @Local scaleMode: number = 0;
  private player: Player = MpvPlayerHolder.ensure();
  private headers: Map<string, string> = new Map<string, string>();
  private sourceKey: string = '';
  private flag: string = '';
  private baseTitle: string = 'mpv 播放';
  private vodId: string = '';
  private videoName: string = '';
  @Local pic: string = '';
  private historyTimer: number = -1;
  private lastHistorySave: number = 0;
  private historySaver: PlayerHistorySaver = new PlayerHistorySaver();
  private prefetchedNextKey: string = '';
  private isSeeking: boolean = false;
  private resumePlayAfterSeek: boolean = false;
  private autoRetryKey: string = '';
  private probeRetryKey: string = '';
  private lastHwdecLogKey: string = '';
  private currentPositionSec: number = 0;
  private currentDurationSec: number = 0;
  private lastEofHandledAt: number = 0;
  private resumeSec: number = 0;
  private resumeApplied: boolean = false;
  private listenersBound: boolean = false;
  private paramsCb: (() => void) | null = null;
  /** 小窗进入只触发一次，避免 UI 返回键与硬件返回键重复调用 */
  private floatEnterTriggered: boolean = false;
  private pipXcController: XComponentController = new XComponentController();
  private pipController: PiPWindow.PiPController | null = null;
  private pipInited: boolean = false;
  private pipActive: boolean = false;
  private pipStopRequestedByApp: boolean = false;
  private pipRestoring: boolean = false;
  private pipCropDetected: boolean = false;
  @Local pipVideoWidth: number = 0;
  @Local pipVideoHeight: number = 0;
  @Local videoDisplayAspect: number = 0;
  @Local containerW: number = 0;
  @Local containerH: number = 0;
  private pipStopWatcher: PiPStopWatcher = new PiPStopWatcher();
  private listenBgActive: boolean = false;
  private listenPrevVid: string = 'auto';
  private listenLastSyncAt: number = 0;
  private listenCoverUrl: string = '';
  private listenQueueKey: string = '';
  private mpvAppBgCb: (() => void) | null = null;
  private mpvAppFgCb: (() => void) | null = null;
  private readonly speedOptions: number[] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];
  private defaultSpeed: number = 1.0;
  private skipIntroOutro: boolean = false;
  private skipIntroSec: number = 0;
  private skipOutroSec: number = 0;
  private skipIntroDone: boolean = false;
  private skipOutroDone: boolean = false;
  private skipConfigSeq: number = 0;
  private lastSkipSeekAt: number = 0;
  private readonly scaleNames: string[] = ['默认', '拉伸', '平铺'];
  private disposed: boolean = false;
  private returnToApp: boolean = false;
  /** 手机端在 EntryAbility 路由栈内打开：返回时直接 router.back，不再跨 Ability 多跳一次界面 */
  private inAppRouter: boolean = false;
  private actualPlaying: boolean = false;
  private pendingError: string = '';
  private errorTimerId: number = -1;
  private eventSink: MpvEventSink | null = null;
  private playRequestSeq: number = 0;
  private lastParams: MpvPlayerParams | undefined = undefined;
  private retrying: boolean = false;
  private timerBag: PlaybackTimerBag = new PlaybackTimerBag();
  private lastUiTickAt: number = 0;
  private stablePlaySince: number = 0;
  private seekDebounceTimerId: number = -1;
  private seekBufferingTimerId: number = -1;
  private appUid: number = -1;
  private netTimerId: number = -1;
  private lastRxBytes: number = -1;
  private lastSurfaceW: number = -1;
  private lastSurfaceH: number = -1;
  private surfaceTimerId: number = -1;
  private winPromise: Promise<window.Window> | null = null;
  private lastNetReadAt: number = 0;
  private netReadInFlight: boolean = false;
  private seekBufferingShownAt: number = 0;
  private seekBufferTargetSec: number = -1;
  private tracksRefreshPending: boolean = false;
  private lastTracksSignature: string = '';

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

  aboutToAppear(): void {
    this.disposed = false;
    PlaybackClock.reset();
    const darkVal: boolean | undefined = AppStorage.get<boolean>('isDarkMode');
    this.isDark = darkVal === undefined ? false : darkVal;
    this.timerBag.reset();
    this.loadAudioEffectPrefs();
    this.subStylePreset = MpvPlayerHolder.subStylePreset();
    this.loadPlaybackModePrefs();
    showPlayerGestureHintOnce();
    this.forceBlackSystemBars().catch((): void => {});
    try { this.responsiveObserver.attach(this.getUIContext().getHostContext() as common.UIAbilityContext); } catch (_eResp) {}
    this.safeArea.init(this.getUIContext().getHostContext() as common.UIAbilityContext, {
      setTop: (v: number): void => { if (v > 0) this.topInset = v; },
      setBottom: (v: number): void => { this.bottomInset = v; },
      setLeft: (v: number): void => { this.leftInset = v; },
      setRight: (v: number): void => { this.rightInset = v; }
    });
    this.startPipStopWatcher();
    loadDanmakuPrefs().then((p: DanmakuPrefs): void => { this.applyDanmakuPrefs(p); }).catch((): void => {});
    const mode: 'system' | 'landscape' | 'portrait' = OrientationManager.getSavedMode();
    this.isLand = isLandscape();
    try { display.on('change', this.displayListener); } catch (_e) {}
    this.orientationMode = mode;
    this.applyOrientation(mode).catch((): void => {});
    this.defaultSpeed = Number(PreferencesUtil.getSync('default_play_speed', '1')) || 1;
    this.showNetSpeed = PreferencesUtil.getBoolSync('show_net_speed', true);
    if (this.showNetSpeed) { this.startNetSpeedTimer(); }
    this.setupEventSink();

    if (this.historyTimer === -1) {
      this.historyTimer = setInterval((): void => { this.saveHistory(); }, 10000);
    }

    let params = router.getParams() as MpvPlayerParams | undefined;
    if (params !== undefined) {
      this.inAppRouter = true;
    } else {
      params = AppStorage.get<MpvPlayerParams>('mpvPlayerParams');
    }
    this.applyParams(params).catch((e: Error): void => { this.showError(e.message); });

    // Ability 复用时不会重新 aboutToAppear，监听新播放参数
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      this.paramsCb = (): void => { this.applyParams(AppStorage.get<MpvPlayerParams>('mpvPlayerParams')).catch((): void => {}); };
      ctx.eventHub.on('mpv-new-params', this.paramsCb);
      this.mpvAppBgCb = (): void => { this.enterListenVideoBackground(); };
      this.mpvAppFgCb = (): void => { this.exitListenVideoBackground(); };
      ctx.eventHub.on('mpv-app-background', this.mpvAppBgCb);
      ctx.eventHub.on('mpv-app-foreground', this.mpvAppFgCb);
    } catch (_e) {}
  }

  private getMpvWindow(): Promise<window.Window> {
    if (this.winPromise === null) {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.winPromise = window.getLastWindow(ctx).catch((e: Object): Promise<window.Window> => {
        this.winPromise = null;
        throw e instanceof Error ? e : new Error(String(e));
      });
    }
    return this.winPromise;
  }

  /** 播放中保持屏幕常亮，暂停/错误/退出时释放（与 AVPlayer 页行为一致） */
  private applyKeepScreenOn(enable: boolean): void {
    this.getMpvWindow().then((win: window.Window): void => {
      // 退出页面时即使 disposed 也要下发 false，避免屏幕常亮残留
      if (this.disposed && enable) { return; }
      win.setWindowKeepScreenOn(enable).catch((e: Object): void => {
        hilog.warn(0x0001, 'MpvPlayerPage', 'setWindowKeepScreenOn(%{public}b) failed: %{public}s', enable, String(e));
      });
    }).catch((e: Object): void => {
      hilog.warn(0x0001, 'MpvPlayerPage', 'getLastWindow failed: %{public}s', String(e));
    });
  }

  private clearErrorTimer(): void {
    if (this.errorTimerId !== -1) {
      clearTimeout(this.errorTimerId);
      this.errorTimerId = -1;
    }
  }

  /** 统一进入错误态：同时归零播放标志，避免控制栏/弹幕仍按播放中渲染 */
  private showError(message: string): void {
    this.error = message;
    this.playing = false;
    this.actualPlaying = false;
    this.danmakuPlaying = false;
    this.applyKeepScreenOn(false);
  }

  /** 工具型规则（磁力搜索等）返回复制载荷：不交给 mpv，弹窗提供一键复制 */
  private showCopyPayloadDialog(payload: string): void {
    const message: string = '该源返回的是磁力链接或分享口令，无法直接播放；请复制到下载工具打开。';
    this.showError(message);
    this.buffering = false;
    this.showBufferOverlay = false;
    promptAction.showDialog({
      title: '无法直接播放',
      message: message,
      buttons: [
        { text: '取消', color: $r('app.color.font_secondary') },
        { text: '复制链接', color: $r('app.color.font_on_brand') }
      ]
    }).then((r): void => {
      if (r.index === 1) {
        try {
          const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, payload);
          pasteboard.getSystemPasteboard().setDataSync(data);
          promptAction.showToast({ message: '磁力链接已复制' });
        } catch (_e) {
          promptAction.showToast({ message: '复制失败' });
        }
      }
    }).catch((): void => {});
  }

  private setupEventSink(): void {
    const sink: MpvEventSink = new MpvEventSink();
    sink.onPlaying = (value: boolean): void => {
      if (this.disposed) { return; }
      this.playing = value;
      this.actualPlaying = value;
      this.danmakuPlaying = value;
      this.setMpvPiPAutoStart(value);
      this.applyKeepScreenOn(value);
      this.castHelper.setPlaying(value).catch((): void => {});
      if (this.listenBgActive) {
        if (value) { this.pushListenVideoMetadata(); }
        this.syncListenVideoState(true);
      }
      if (value) {
        this.stablePlaySince = Date.now();
        this.error = '';
        this.pendingError = '';
        this.clearErrorTimer();
        if (!this.pipCropDetected) {
          this.pipCropDetected = true;
          const pipEligible: boolean = PiPWindow.isPiPEnabled() && PreferencesUtil.getBoolSync('float_play_enabled', true);
          if (pipEligible) {
            this.scheduleTimer((): void => { this.captureAndDetectCrop(); }, 800);
          }
        }
      } else {
        this.stablePlaySince = 0;
        this.saveHistory(true);
      }
    };
    sink.onEof = (value: boolean): void => {
      if (this.disposed) { return; }
      if (value) { this.handleMpvEof(); }
    };
    sink.onPosition = (value: number): void => {
      if (this.disposed) { return; }
      // 首帧真正开始播放（播放位置推进）后才撤掉封面；打开文件即上报 playing=true 时会误撤
      if (value > 0.05) {
        this.hasStarted = true;
        if (!this.firstFrameLogged && this.openStartedAt > 0) {
          this.firstFrameLogged = true;
          const openMs: number = Date.now() - this.openStartedAt;
          const attachMs: number = this.attachStartedAt > 0 ? Date.now() - this.attachStartedAt : -1;
          hilog.info(0x0001, 'MpvPlayerPage', 'mpv startup: first frame after open=%{public}dms attach=%{public}dms',
            openMs, attachMs);
        }
      }
      // seek 后 1.5s 内 mpv 的 position 可能还停在旧值，避免把本地滑块弹回起点
      const nowMs: number = Date.now();
      if (nowMs - this.lastSeekAt < 1500 && this.seekBufferTargetSec >= 0) {
        if (Math.abs(value - this.seekBufferTargetSec) > 1.5) { return; }
        this.lastSeekAt = 0;
      }
      this.currentPositionSec = value;
      // 至少显示 600ms，避免 seek 过快时提示一闪而过根本看不见
      if (this.seekBuffering && !this.isSeeking && this.seekBufferTargetSec >= 0
        && Math.abs(value - this.seekBufferTargetSec) <= 1.5
        && Date.now() - this.seekBufferingShownAt >= 600) {
        this.clearSeekBuffering();
      }
      if (this.autoRetryKey.length > 0 && this.stablePlaySince > 0 && Date.now() - this.stablePlaySince >= 10000) {
        this.autoRetryKey = '';
        this.probeRetryKey = '';
        this.stablePlaySince = Date.now();
      }
      if (this.isSeeking) { return; }
      PlaybackClock.setPosition(value);
      this.applySkipIntroOutro(value);
      this.maybePrefetchNextEpisode(value);
      const now: number = Date.now();
      if (now - this.lastUiTickAt >= 250) {
        this.lastUiTickAt = now;
        this.progress.currentSec = value;
        this.progress.sliderSec = value;
      }
      if (this.listenBgActive) {
        this.syncListenVideoState(false);
      }
    };
    sink.onDuration = (value: number): void => {
      if (this.disposed) { return; }
      this.duration = value;
      this.currentDurationSec = value;
      this.applySkipIntroOutro(this.currentPositionSec);
      if (this.listenBgActive) {
        this.pushListenVideoMetadata();
        this.syncListenVideoState(true);
      }
      if (!this.resumeApplied && this.hasResume && this.resumeSec > 0 && value > 0) {
        this.resumeApplied = true;
        try { this.seekAbsolute(this.resumeSec); } catch (_e) {}
      }
    };
    sink.onBuffering = (value: boolean): void => {
      if (this.disposed) { return; }
      this.buffering = value;
      this.refreshBufferOverlay();
    };
    sink.onSpeed = (value: number): void => {
      if (this.disposed) { return; }
      this.speed = value;
    };
    sink.onError = (value: string): void => {
      if (this.disposed) { return; }
      const lowerErr: string = value.toLowerCase();
      // PiP 裁剪截图失败与播放无关，不记录也不覆盖真实播放错误
      if (lowerErr.indexOf('taking screenshot failed') >= 0) { return; }
      hilog.warn(0x0001, 'MpvPlayerPage', 'mpv stream error: %{public}s actualPlaying=%{public}s', value, String(this.actualPlaying));
      // mpv 打开失败常连续上报：先是具体原因（DNS/拒绝连接），再是一条笼统的 Failed to open，
      // 保留具体原因，避免失败页只剩英文 URL
      const genericOpenFail: boolean = lowerErr.indexOf('failed to open ') >= 0 && this.pendingError.length > 0;
      if (!genericOpenFail) { this.pendingError = value; }
      this.clearErrorTimer();
      this.clearSeekBuffering();
      // mpv 在打开文件时就会上报 playing=true，不能用 actualPlaying 判断"真的在播"；
      // 只有已真正出画面（位置推进过）且仍在播时才把错误视为可恢复的瞬时抖动。
      const reallyPlaying: boolean = this.actualPlaying && this.hasStarted;
      const delay: number = reallyPlaying ? 1800 : 1200;
      this.errorTimerId = this.scheduleTimer((): void => {
        this.errorTimerId = -1;
        if (this.disposed || this.pendingError.length === 0) { return; }
        if (this.actualPlaying && this.hasStarted) { return; }
        const retryKey: string = this.url + '|' + String(this.epIndex);
        if (isTransientMpvError(this.pendingError) && this.autoRetryKey !== retryKey) {
          this.autoRetryKey = retryKey;
          hilog.warn(0x0001, 'MpvPlayerPage', 'transient error, auto retry once: %{public}s', this.pendingError);
          this.retryMpvPlayback().catch((): void => {});
          return;
        }
        // 硬解相关错误自动落软解并重试一次，避免用户直接看到失败页
        const lowerPending: string = this.pendingError.toLowerCase();
        const hwdecFail: boolean = lowerPending.indexOf('hwdec') >= 0
          || lowerPending.indexOf('ohcodec') >= 0
          || lowerPending.indexOf('hardware decoding') >= 0
          || lowerPending.indexOf('hardware frames') >= 0
          || lowerPending.indexOf('mediacodec') >= 0
          || lowerPending.indexOf('vaapi') >= 0;
        if (hwdecFail && MpvPlayerHolder.hwdecEnabled() && this.autoRetryKey !== 'hwdec|' + retryKey) {
          this.autoRetryKey = 'hwdec|' + retryKey;
          MpvPlayerHolder.setHwdec(false);
          PreferencesUtil.putBool('mpv_hwdec', false).catch((): void => {});
          hilog.warn(0x0001, 'MpvPlayerPage', 'hwdec error, fall back to software decode: %{public}s', this.pendingError);
          promptAction.showToast({ message: '硬解异常，已切换软解重试' });
          this.retryMpvPlayback().catch((): void => {});
          return;
        }
        // 探测窗口不足导致未识别出 codec（codec 为空）：放宽 lavf 探测窗口后定向重试一次，
        // 仅在失败路径触发，正常视频仍使用 2MiB/1s 快速探测
        const probeFail: boolean = lowerPending.indexOf("failed to initialize a decoder for codec ''") >= 0
          || lowerPending.indexOf('could not find codec parameters') >= 0
          || lowerPending.indexOf('unknown codec') >= 0;
        if (probeFail && this.probeRetryKey !== retryKey) {
          this.probeRetryKey = retryKey;
          MpvPlayerHolder.armDeepProbeForNextOpen();
          hilog.warn(0x0001, 'MpvPlayerPage', 'codec probe failed, retry with deep lavf probe: %{public}s',
            this.pendingError);
          promptAction.showToast({ message: '视频探测失败，已放宽探测重试' });
          this.retryMpvPlayback().catch((): void => {});
          return;
        }
        this.showError(describeMpvError(this.pendingError));
        this.castHelper.setPlaying(false).catch((): void => {});
      }, delay);
    };
    sink.onVideoParams = (vp: MpvVideoParams): void => {
      if (this.disposed || vp.w <= 0 || vp.h <= 0) { return; }
      this.pipVideoWidth = vp.w;
      this.pipVideoHeight = vp.h;
      let asp: number = vp.aspect !== undefined ? vp.aspect : 0;
      if (asp <= 0) {
        try {
          const pa: number = this.player.native.getProperty('video-params/aspect');
          if (pa > 0) { asp = pa; }
        } catch (_e) {}
      }
      if (asp > 0) { this.videoDisplayAspect = asp; }
      const decodeLogKey: string = this.url + '|' + String(this.epIndex);
      if (this.lastHwdecLogKey !== decodeLogKey && vp.dw > 0) {
        this.lastHwdecLogKey = decodeLogKey;
        hilog.info(0x0001, 'MpvPlayerPage',
          'mpv decode profile: hwdec=%{public}s current=%{public}s format=%{public}s vcodec=%{public}s',
          MpvPlayerHolder.hwdecMode(), this.mpvPropString('hwdec-current'),
          this.mpvPropString('file-format'), this.mpvPropString('video-codec'));
      }
      hilog.info(0x0001, 'MpvPlayerPage', 'videoParams w=%{public}d h=%{public}d dw=%{public}d dh=%{public}d aspect=%{public}s', vp.w, vp.h, vp.dw, vp.dh, `${asp}`);
      const c: PiPWindow.PiPController | null = this.pipController;
      if (c !== null) {
        try { c.updateContentSize(vp.w, vp.h); } catch (_e) {}
      }
    };
    sink.onTracks = (_value: Tracks): void => {
      if (this.disposed) { return; }
      this.scheduleTracksRefresh();
    };
    sink.onTrack = (_value: Track): void => {
      if (this.disposed) { return; }
      this.scheduleTracksRefresh();
    };
    this.eventSink = sink;
    MpvPlayerEventHub.bind(this.player);
    MpvPlayerEventHub.setSink(sink);
  }

  /** 同步读取 NetworkImage 写下的封面磁盘缓存并解码，保证播放器首帧就能出封面 */
  private async loadCachedCover(raw: string): Promise<image.PixelMap | null> {
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const path: string = ctx.cacheDir + '/network_image_cache/' + coverCacheKey(raw) + '.img';
      if (!fs.accessSync(path)) return null;
      const stat = fs.statSync(path);
      if (stat.size <= 0) return null;
      const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const buf: ArrayBuffer = new ArrayBuffer(stat.size);
        fs.readSync(file.fd, buf);
        const src: image.ImageSource = image.createImageSource(buf);
        try {
          return await src.createPixelMap();
        } finally {
          try { src.release(); } catch (_eSrc) {}
        }
      } finally {
        fs.closeSync(file);
      }
    } catch (_e) {
      return null;
    }
  }

  /** 解析播放地址加硬超时：卡住的解析不能让页面永久停在黑屏/无反馈状态 */
  private async withParseTimeout<T>(task: Promise<T>): Promise<T> {
    let timerId: number = -1;
    try {
      return await Promise.race<T>([
        task,
        new Promise<T>((_resolve, reject): void => {
          timerId = setTimeout((): void => { reject(new Error('解析播放地址超时')); }, 25000);
        })
      ]);
    } finally {
      if (timerId >= 0) { clearTimeout(timerId); }
    }
  }

  /** 延迟释放旧封面 PixelMap，避免切集/换源时 native 图像内存累积，同时等 ArkUI 解绑旧 Image */
  private releaseCoverPixel(pm: image.PixelMap | null): void {
    if (pm === null) { return; }
    setTimeout((): void => {
      try { pm.release(); } catch (_e) {}
    }, 200);
  }

  private async applyParams(params: MpvPlayerParams | undefined): Promise<void> {
    if (params !== undefined) {
      this.lastParams = params;
      const seq: number = ++this.playRequestSeq;
      const p: MpvPlayerParams = params;
      this.returnToApp = p.returnToApp === true;
      this.url = p.url;
      const fullTitle: string = p.title !== undefined ? p.title : 'mpv 播放';
      const titleParts: string[] = fullTitle.split(' · ');
      this.baseTitle = titleParts.length > 1 ? titleParts[0] : fullTitle;
      this.title = fullTitle;
      this.resumeSec = p.resumeMs !== undefined ? p.resumeMs / 1000 : 0;
      this.hasResume = this.resumeSec > 0;
      this.resumeApplied = false;
      const fileEpisodes: MpvEpisodeLite[] | null = p.episodesFile !== undefined && p.episodesFile.length > 0
        ? readMpvEpisodesFile(p.episodesFile) : null;
      this.episodes = fileEpisodes !== null
        ? fileEpisodes.map((e: MpvEpisodeLite): MpvEpisode => ({ name: e.name, url: e.url }))
        : (p.episodes !== undefined ? p.episodes : []);
      this.episodeDS.setData(this.episodes);
      this.epIndex = p.epIndex !== undefined ? p.epIndex : 0;
      this.sourceKey = p.sourceKey !== undefined ? p.sourceKey : '';
      this.flag = p.flag !== undefined ? p.flag : '';
      this.vodId = p.vodId !== undefined ? p.vodId : '';
      this.videoName = p.name !== undefined ? p.name : this.baseTitle;
      this.pic = p.pic !== undefined ? p.pic : '';
      this.releaseCoverPixel(this.coverPixel);
      this.coverPixel = null;
      const coverRaw: string = this.pic;
      if (coverRaw.length > 0) {
        // 异步解码封面，避免同步读盘 + PixelMap 解码阻塞首帧
        this.loadCachedCover(coverRaw).then((pm: image.PixelMap | null): void => {
          if (!this.disposed && this.pic === coverRaw) { this.coverPixel = pm; }
          else { this.releaseCoverPixel(pm); }
        }).catch((): void => {});
      }
      this.startCoverTransition();
      this.headers = new Map<string, string>();
      if (p.headers !== undefined) {
        const record: Record<string, string> = p.headers;
        Object.keys(record).forEach((key: string): void => { this.headers.set(key, record[key]); });
      }
      this.error = '';
      this.actualPlaying = false;
      this.hasStarted = false;
      this.pendingError = '';
      this.clearErrorTimer();
      this.autoRetryKey = '';
      this.probeRetryKey = '';
      this.stablePlaySince = 0;
      this.clearSeekDebounce();
      this.clearSeekBuffering();
      this.isSeeking = false;
      this.resumePlayAfterSeek = false;
      this.progress.currentSec = 0;
      this.progress.sliderSec = 0;
      this.currentPositionSec = 0;
      this.currentDurationSec = 0;
      this.resetSkipFlags();
      this.duration = 0;
      this.showEpisodes = false;
      const fallbackSpeed: number = Number(PreferencesUtil.getSync('default_play_speed', '1')) || 1;
      this.defaultSpeed = fallbackSpeed;
      const initialSpeed: number = p.speed !== undefined ? p.speed : fallbackSpeed;
      this.speed = initialSpeed;
      try { this.player.setSpeed(initialSpeed); } catch (_e) {}
      this.playing = true;
      let playUrl: string = this.url;
      let playHeaders: Map<string, string> = this.headers;
      /** 工具型规则（如磁力搜索）返回的复制载荷，mpv 无法播放，需转交剪贴板 */
      let copyPayload: boolean = false;
      const parseStartAt: number = Date.now();
      hilog.info(0x0001, 'MpvPlayerPage', 'mpv parse gate: resolved=%{public}s sourceKey=%{public}s flag=%{public}s urlLen=%{public}d head=%{public}s tail=%{public}s',
        String(p.resolved), this.sourceKey, this.flag, this.url.length,
        this.url.substring(0, Math.min(100, this.url.length)).replace('\n', ' '),
        this.url.substring(Math.max(0, this.url.length - 60)).replace('\n', ' '));
      if (p.resolved !== true && this.sourceKey.length > 0 && this.flag.length > 0 && this.url.length > 0) {
        // mpv 独立进程：在此登记票根失效刷新上下文（仅标量），供解析失败时重拉详情
        if (this.vodId.length > 0) {
          const epName: string = (this.epIndex >= 0 && this.epIndex < this.episodes.length)
            ? this.episodes[this.epIndex].name : '';
          SourceViewModel.setTicketRefreshContext(
            this.sourceKey, this.vodId, this.flag, this.epIndex, epName);
        }
        this.buffering = true;
        this.showBufferOverlay = true;
        try {
          const info = await this.withParseTimeout(
            SourceViewModel.getPlayContentWithPrefetch(this.sourceKey, this.flag, this.url));
          if (seq !== this.playRequestSeq || this.disposed) { return; }
          if (info !== null && info.url.length > 0) {
            hilog.info(0x0001, 'MpvPlayerPage', 'mpv parse result: urlLen=%{public}d head=%{public}s',
              info.url.length, info.url.substring(0, Math.min(120, info.url.length)).replace('\n', ' '));
            playUrl = info.url;
            playHeaders = new Map<string, string>();
            info.header.forEach((v: string, k: string): void => { playHeaders.set(k, v); });
            copyPayload = info.copy === true || /^(magnet:|thunder:|ed2k:)/i.test(playUrl.trim());
          } else {
            hilog.warn(0x0001, 'MpvPlayerPage', 'mpv parse result empty: infoNull=%{public}s', String(info === null));
          }
        } catch (e) {
          if (seq !== this.playRequestSeq || this.disposed) { return; }
          this.showError('解析播放地址失败：' + (e as Error).message);
          return;
        } finally {
          this.buffering = false;
          this.showBufferOverlay = false;
        }
      }
      if (seq !== this.playRequestSeq || this.disposed) { return; }
      // 磁力链/电驴链或规则显式标记的复制内容：AVPlayer/mpv 均无法直接打开，
      // 明确告知用户并提供一键复制，避免只报「本地文件不存在」或 CONTAINER_ERR。
      if (copyPayload || /^(magnet:|thunder:|ed2k:)/i.test(playUrl.trim())) {
        this.showCopyPayloadDialog(playUrl.trim());
        return;
      }
      // 最终防线：解析后仍为海阔伪规则 ID 时不要交给 mpv 当文件名打开
      if (playUrl.startsWith('@lazyRule=') || playUrl.startsWith('@rule=') ||
          playUrl.startsWith('hiker://') || playUrl.startsWith('.js:') || playUrl.startsWith('js:')) {
        this.showError('播放地址未解析成功，请重试或切换线路');
        return;
      }
      hilog.info(0x0001, 'MpvPlayerPage', 'mpv startup: parse=%{public}dms', Date.now() - parseStartAt);
      this.url = playUrl;
      this.headers = playHeaders;
      this.pipCropDetected = false;
      this.videoDisplayAspect = 0;
      this.loadVideoSkipConfig().catch((): void => {});
      this.loadDanmaku().catch((): void => {});
      if (this.url.length > 0) {
        this.openMedia(this.url, this.headers);
      }
    }
  }

  /** 页面级二次兜底：部分机型 loadContent / 画中画还原后系统栏会重新显示或重置成白底 */
  private async forceBlackSystemBars(): Promise<void> {
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      PlayerSystemBars.hideStatus(ctx);
    } catch (_e) {}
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
      const prefResults: (string | boolean)[] = await Promise.all([
        PreferencesUtil.get('danmaku_local_path', ''),
        PreferencesUtil.getBool('danmaku_auto', false),
        PreferencesUtil.get('danmaku_api_url', DEFAULT_DANMAKU_API)
      ]);
      const local: string = prefResults[0] as string;
      const auto: boolean = prefResults[1] as boolean;
      const apiRaw: string = prefResults[2] as string;
      if (local.length > 0) {
        const localItems: DanmakuItem[] = DanmakuService.loadLocal(local);
        if (localItems.length > 0) {
          this.danmakuItems = localItems;
          return;
        }
      }
      if (!auto) { return; }
      let api: string = apiRaw;
      if (api.trim().length === 0) { api = DEFAULT_DANMAKU_API; }
      const title: string = DanmakuService.cleanTitle(this.videoName.length > 0 ? this.videoName : this.baseTitle);
      if (title.length === 0) { return; }
      const episode: string =
        this.episodes.length > this.epIndex && this.episodes[this.epIndex].name.length > 0
          ? this.episodes[this.epIndex].name
          : ('第' + (this.epIndex + 1) + '集');
      const candidates = await DanmakuService.searchCandidates(api, title, episode);
      if (candidates.length > 0) {
        const items: DanmakuItem[] = await DanmakuService.load(candidates[0].url);
        if (!this.disposed) {
          this.danmakuItems = items;
          hilog.info(0x0001, 'MpvPlayerPage', 'danmaku loaded %{public}d for %{public}s', items.length, title);
        }
      } else {
        hilog.warn(0x0001, 'MpvPlayerPage', 'danmaku no candidate for %{public}s %{public}s', title, episode);
      }
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'danmaku load failed: %{public}s', String(e));
    } finally {
      this.danmakuLoading = false;
    }
  }

  private async retryMpvPlayback(fromUser: boolean = false): Promise<void> {
    if (this.retrying || this.disposed) { return; }
    this.retrying = true;
    if (fromUser) {
      this.autoRetryKey = '';
      this.stablePlaySince = 0;
    }
    this.error = '';
    this.pendingError = '';
    this.clearErrorTimer();
    let ownedSeq: number = -1;
    try {
      const seq: number = ++this.playRequestSeq;
      ownedSeq = seq;
      let originalUrl: string = this.url;
      if (this.episodes.length > 0 && this.epIndex >= 0 && this.epIndex < this.episodes.length) {
        originalUrl = this.episodes[this.epIndex].url;
      } else if (this.lastParams !== undefined) {
        originalUrl = this.lastParams.url;
      }
      let targetUrl: string = originalUrl;
      let targetHeaders: Map<string, string> = this.headers;
      if (this.sourceKey.length > 0 && this.flag.length > 0 && originalUrl.length > 0) {
        try {
          const info = await this.withParseTimeout(
            SourceViewModel.getPlayContentWithPrefetch(this.sourceKey, this.flag, originalUrl));
          if (seq !== this.playRequestSeq || this.disposed) { return; }
          if (info !== null && info.url.length > 0) {
            targetUrl = info.url;
            targetHeaders = new Map<string, string>();
            info.header.forEach((v: string, k: string): void => { targetHeaders.set(k, v); });
          }
        } catch (e) {
          if (seq !== this.playRequestSeq || this.disposed) { return; }
          this.showError('解析播放地址失败：' + (e as Error).message);
          return;
        }
      }
      if (seq !== this.playRequestSeq || this.disposed) { return; }
      this.url = targetUrl;
      this.headers = targetHeaders;
      this.openMedia(this.url, this.headers);
    } catch (e) {
      this.showError('重试失败：' + (e as Error).message);
    } finally {
      // 仅当本次重试仍是最新请求时才释放锁，避免过期重试提前放行新的并发重试
      if (ownedSeq === this.playRequestSeq || this.disposed) { this.retrying = false; }
    }
  }

  private async openMedia(url: string, headers: Map<string, string>): Promise<void> {
    let inputUrl: string = url;
    let inputHeaders: Map<string, string> = headers;
    // 磁力链不能进入 mpv openMedia：统一走内置磁力引擎解析元数据并打开本地 Range 流后直接起播；
    // 解析失败/取消且无元数据时任务会自动从下载列表移除
    if (/^magnet:\?/i.test(inputUrl.trim())) {
      promptAction.showToast({ message: '正在解析磁力元数据…' });
      const prepared = await MagnetTaskManager.getInstance().prepareForPlayback(
        inputUrl.trim(),
        undefined,
        (): boolean => this.disposed
      );
      if (this.disposed) return;
      if (!prepared.ok) {
        const reason: string = prepared.reason === '已取消解析'
          ? '已取消磁力解析'
          : (prepared.reason === '未检测到种子元数据'
            ? '无法解析种子元数据，任务已自动移除'
            : ('磁力解析失败：' + prepared.reason));
        this.showError(reason);
        return;
      }
      inputUrl = prepared.streamUrl;
      inputHeaders = new Map<string, string>();
    }
    // 统一入口防护：直传 URL（resolved=true、手输 URL、历史续播等）也可能携带
    // base64 网盘令牌或超长伪直链，必须在 mpv open 前换成真实 HTTP(S) 直链，
    // 否则 mpv 会当本地文件名打开并报 Filename too long。
    const seq: number = this.playRequestSeq;
    if (inputUrl.startsWith('@lazyRule=') || inputUrl.startsWith('@rule=') ||
        inputUrl.startsWith('hiker://') || inputUrl.startsWith('.js:') || inputUrl.startsWith('js:')) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'openMedia blocked unresolved hiker rule urlLen=%{public}d', inputUrl.length);
      this.showError('播放地址未解析成功，请重试或切换线路');
      return;
    }
    let safeUrl: string = inputUrl;
    let safeHeaders: Map<string, string> = inputHeaders;
    let mediaUrl: string = inputUrl;
    try {
      const resolved = await resolvePlaybackUrl(inputUrl, inputHeaders);
      safeUrl = resolved.url;
      safeHeaders = resolved.headers;
      mediaUrl = safeUrl;
      // 网盘 CDN 单连接限速约 1MB/s，4K 原画易周期性卡缓存；为可 Range 的网盘直链
      // 启用 :mpv 进程内独立 4 路并发预取代理（端口 9981，不触碰主进程 9979）。
      // 关闭设置项 pan_boost_enabled 或代理启动失败时自动回退直连。
      // 仅 mediaUrl 使用本地代理，this.url 保留真实直链供投屏/回退/诊断使用。
      if (isBoostablePanUrl(safeUrl) && PreferencesUtil.getBoolSync('pan_boost_enabled', true)) {
        const boost = getPanBoostProxy();
        if (await boost.start()) {
          mediaUrl = boost.register(safeUrl, safeHeaders);
          hilog.info(0x0001, 'MpvPlayerPage', 'pan boost enabled: %{public}s', mediaUrl);
        }
      }
      this.url = safeUrl;
      this.headers = safeHeaders;
    } catch (e) {
      if (this.disposed) { return; }
      this.showError((e as Error).message);
      this.castHelper.setPlaying(false).catch((): void => {});
      return;
    }
    if (seq !== this.playRequestSeq || this.disposed) { return; }
    this.clearSeekDebounce();
    this.clearSeekBuffering();
    this.clearBufferOverlayTimer();
    this.showBufferOverlay = false;
    this.bufferingSince = -1;
    this.openStartedAt = Date.now();
    this.attachStartedAt = 0;
    this.firstFrameLogged = false;
    this.lastSeekAt = 0;
    this.lastTracksSignature = '';
    this.isSeeking = false;
    this.resumePlayAfterSeek = false;
    try { this.player.stop(); } catch (_e) {}
    this.historySaver.reset();
    this.error = '';
    this.actualPlaying = false;
    this.hasStarted = false;
    this.pendingError = '';
    this.clearErrorTimer();
    this.progress.currentSec = 0;
    this.progress.sliderSec = 0;
    this.duration = 0;
    this.currentPositionSec = 0;
    this.currentDurationSec = 0;
    this.playing = true;
    this.audioLabel = '音轨';
    this.audioTracks = [];
    this.embeddedSubtitleTracks = [];
    this.mpvAudioTracks = [];
    this.mpvSubtitleTracks = [];
    this.selectedAudioTrackId = '';
    this.selectedSubtitleTrackId = '';
    this.updateCastMetadata();
    try {
      MpvPlayerHolder.setHttpHeaders(safeHeaders);
      const deepProbe: boolean = MpvPlayerHolder.consumeDeepProbe();
      if (deepProbe) {
        hilog.info(0x0001, 'MpvPlayerPage', 'open with deep lavf probe');
      }
      this.player.open(new Media(mediaUrl));
      if (this.listenBgActive) {
        try { this.player.native.command(['set', 'vid', 'no']); } catch (_eVid) {}
      }
      this.resetDelays();
      this.applyAudioEffect();
      this.resetAbLoopSilent();
      this.applyLoopSettings();
    } catch (e) {
      this.showError('打开播放地址失败：' + describeMpvError(String(e)));
      this.castHelper.setPlaying(false).catch((): void => {});
      return;
    }
    this.ensureMpvPiP();
    this.scheduleTimer((): void => { this.autoLoadLocalSubtitle(); }, 300);
  }

  /** 临近当前集结尾时预取下一集播放地址，缩短切集等待 */
  private maybePrefetchNextEpisode(valueSec: number): void {
    if (this.currentDurationSec <= 0 || valueSec < this.currentDurationSec - 30) { return; }
    const nextIdx: number = this.epIndex + 1;
    if (nextIdx >= this.episodes.length || nextIdx < 0) { return; }
    const key: string = this.flag + '|' + String(nextIdx);
    if (this.prefetchedNextKey === key) { return; }
    const url: string = this.episodes[nextIdx].url;
    if (this.sourceKey.length === 0 || this.flag.length === 0 || url.length === 0) { return; }
    this.prefetchedNextKey = key;
    SourceViewModel.prefetchPlayContent(this.sourceKey, this.flag, url);
  }

  private episodesJsonCache: string = '';
  private episodesJsonKey: string = '';

  private saveHistory(force: boolean = false): void {
    if (this.vodId.length === 0 || this.sourceKey.length === 0) { return; }
    const ep: MpvEpisode | undefined = this.episodes[this.epIndex];
    const epKey: string = this.episodes.length + '|' +
      (this.episodes.length > 0 ? this.episodes[0].url : '') + '|' +
      (this.episodes.length > 0 ? this.episodes[this.episodes.length - 1].url : '');
    if (epKey !== this.episodesJsonKey) {
      this.episodesJsonKey = epKey;
      this.episodesJsonCache = JSON.stringify(this.episodes);
    }
    this.historySaver.save({
      vodId: this.vodId,
      sourceKey: this.sourceKey,
      name: this.videoName,
      pic: this.pic,
      epName: ep !== undefined ? ep.name : this.title,
      epIndex: this.epIndex,
      flag: this.flag,
      updateTime: Date.now(),
      duration: Math.round(this.currentDurationSec * 1000),
      position: Math.round(this.currentPositionSec * 1000),
      epUrl: ep !== undefined ? ep.url : this.url,
      episodes: this.episodesJsonCache,
      playerEngine: 'mpv 内核'
    }, force);
  }

  private captureAndDetectCrop(): void {
    if (this.disposed || !this.actualPlaying || !this.hasStarted) { return; }
    // 超过 1080p 的截图 RGBA buffer 可达 30MB+，同步逐行扫描易造成卡顿与内存峰值，直接跳过裁剪探测
    if (this.pipVideoWidth > 1920 || this.pipVideoHeight > 1080) { return; }
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const path: string = `${ctx.filesDir}/pip_frame.png`;
      this.player.native.command(['screenshot-to-file', path, 'video']);
      this.scheduleTimer((): void => { this.detectCropFromFile(path); }, 500);
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'capture crop failed: %{public}s', String(e));
    }
  }

  private cleanupCropFile(path: string, pm: image.PixelMap | null, src: image.ImageSource | null): void {
    try { if (pm !== null) { pm.release(); } } catch (_ePm) {}
    try { if (src !== null) { src.release(); } } catch (_eSrc) {}
    try { fs.unlinkSync(path); } catch (_eFile) {}
  }

  private detectCropFromFile(path: string): void {
    let src: image.ImageSource | null = null;
    let pmRef: image.PixelMap | null = null;
    try {
      src = image.createImageSource(path);
      if (src === undefined || src === null) {
        this.cleanupCropFile(path, null, null);
        return;
      }
      src.createPixelMap({ desiredPixelFormat: image.PixelMapFormat.RGBA_8888 })
        .then((pm: image.PixelMap): void => {
          pmRef = pm;
          const info: image.ImageInfo = pm.getImageInfoSync();
          const w: number = info.size.width;
          const h: number = info.size.height;
          if (w <= 0 || h <= 0 || w * h > 1920 * 1080) {
            this.cleanupCropFile(path, pm, src);
            return;
          }
          const buf: ArrayBuffer = new ArrayBuffer(w * h * 4);
          pm.readPixelsToBuffer(buf).then((): void => {
            if (this.disposed) { this.cleanupCropFile(path, pmRef, src); return; }
            const px: Uint8Array = new Uint8Array(buf);
            const darkRow = (y: number): boolean => {
              let n: number = 0;
              let dark: number = 0;
              for (let x: number = 0; x < w; x += 16) {
                const i: number = (y * w + x) * 4;
                const mx: number = Math.max(px[i], px[i + 1], px[i + 2]);
                if (mx < 24) dark++;
                n++;
              }
              return n > 0 && dark * 100 / n > 95;
            };
            const darkCol = (x: number): boolean => {
              let n: number = 0;
              let dark: number = 0;
              for (let y: number = 0; y < h; y += 16) {
                const i: number = (y * w + x) * 4;
                const mx: number = Math.max(px[i], px[i + 1], px[i + 2]);
                if (mx < 24) dark++;
                n++;
              }
              return n > 0 && dark * 100 / n > 95;
            };
            let top: number = 0;
            while (top < h / 3 && darkRow(top)) top++;
            let bottom: number = h - 1;
            while (bottom > h * 2 / 3 && darkRow(bottom)) bottom--;
            let left: number = 0;
            while (left < w / 3 && darkCol(left)) left++;
            let right: number = w - 1;
            while (right > w * 2 / 3 && darkCol(right)) right--;
            const cw: number = right - left + 1;
            const ch: number = bottom - top + 1;
            hilog.info(0x0001, 'MpvPlayerPage', 'crop by screenshot %{public}d x %{public}d at %{public}d,%{public}d', cw, ch, left, top);
            const expected: number = this.pipVideoWidth / this.pipVideoHeight;
            const actual: number = cw / ch;
            const ratioOk: boolean = expected > 0 && actual > 0 && actual > expected * 0.75 && actual < expected * 1.33;
            const coverageOk: boolean = cw > w * 0.5 && ch > h * 0.5;
            if (ratioOk && coverageOk && cw <= w && ch <= h && (h - ch > h * 0.05 || w - cw > w * 0.05)) {
              this.pipVideoWidth = cw;
              this.pipVideoHeight = ch;
              const c: PiPWindow.PiPController | null = this.pipController;
              if (c !== null) { try { c.updateContentSize(cw, ch); } catch (_e) {} }
            }
            this.cleanupCropFile(path, pmRef, src);
          }).catch((): void => {
            this.cleanupCropFile(path, pmRef, src);
          });
        }).catch((): void => {
          this.cleanupCropFile(path, null, src);
        });
    } catch (e) {
      this.cleanupCropFile(path, pmRef, src);
      hilog.error(0x0001, 'MpvPlayerPage', 'detect crop failed: %{public}s', String(e));
    }
  }

  private listenVideoTitle(): string {
    return this.subtitleTitle();
  }

  private listenVideoEpisode(): string {
    const ep: string = this.subtitleEpName();
    return ep.length > 0 ? ep : '正在播放';
  }

  private pushListenVideoMetadata(): void {
    if (!this.listenBgActive) { return; }
    const bridge: AudioMediaSessionBridge = AudioMediaSessionBridge.shared();
    if (!bridge.isActive()) { return; }
    const title: string = this.listenVideoTitle();
    const ep: string = this.listenVideoEpisode();
    const durMs: number = this.duration > 0 ? Math.round(this.duration * 1000) : 0;
    const assetId: string = (this.vodId.length > 0 ? this.vodId : this.url) + '|' + String(this.epIndex);
    bridge.setMetadata(assetId, title, ep, this.coverPixel, durMs).catch((): void => {});
    if (this.episodes.length > 0) {
      const names: string[] = [];
      for (let i: number = 0; i < this.episodes.length; i++) {
        names.push(this.episodes[i].name);
      }
      const qkey: string = title + '|' + String(this.episodes.length) + '|' + (names.length > 0 ? names[0] : '');
      if (this.listenQueueKey !== qkey) {
        this.listenQueueKey = qkey;
        bridge.setQueue(title, names).catch((): void => {});
      }
    }
    const coverUrl: string = this.pic;
    if (coverUrl.length > 0 && this.listenCoverUrl !== coverUrl) {
      this.listenCoverUrl = coverUrl;
      bridge.loadCover(coverUrl).then((pm: image.PixelMap | null): void => {
        if (pm !== null && this.listenBgActive) {
          bridge.setMetadata(assetId, title, this.listenVideoEpisode(), pm,
            this.duration > 0 ? Math.round(this.duration * 1000) : 0).catch((): void => {});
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
    const state: AudioMediaPlaybackState = this.playing
      ? AudioMediaPlaybackState.PLAYING : AudioMediaPlaybackState.PAUSED;
    bridge.setState(state, Math.max(0, Math.round(this.currentPositionSec * 1000)), this.speed,
      this.epIndex).catch((): void => {});
  }

  private restoreListenVideoTrack(): void {
    const vid: string = this.listenPrevVid.length > 0 ? this.listenPrevVid : 'auto';
    try { this.player.native.command(['set', 'vid', vid]); } catch (_eVid) {}
  }

  private seekListenVideo(deltaSec: number): void {
    if (!this.listenBgActive) { return; }
    const dur: number = this.currentDurationSec > 0 ? this.currentDurationSec : this.duration;
    if (dur <= 0) { return; }
    const target: number = Math.max(0, Math.min(dur, this.currentPositionSec + deltaSec));
    this.currentPositionSec = target;
    this.progress.currentSec = target;
    this.progress.sliderSec = target;
    this.seekAbsolute(target);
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
      try {
        this.player.play();
        this.playing = true;
      } catch (_e) {}
      this.syncListenVideoState(true);
    };
    hooks.onPause = (): void => {
      if (!this.listenBgActive) { return; }
      try {
        this.player.pause();
        this.playing = false;
      } catch (_e) {}
      this.syncListenVideoState(true);
    };
    hooks.onStop = (): void => {
      this.listenBgActive = false;
      AppStorage.setOrCreate<boolean>('listenVideoBgActive', false);
      try {
        this.player.pause();
        this.playing = false;
      } catch (_e) {}
      AudioMediaSessionBridge.shared().destroy(AudioMediaSessionBridge.TAG_VIDEO_LISTEN).catch((): void => {});
    };
    hooks.onNext = (): void => {
      if (!this.listenBgActive) { return; }
      if (this.epIndex < this.episodes.length - 1) {
        this.openEpisode(this.epIndex + 1, true).catch((): void => {});
      }
    };
    hooks.onPrevious = (): void => {
      if (!this.listenBgActive) { return; }
      if (this.epIndex > 0) {
        this.openEpisode(this.epIndex - 1, true).catch((): void => {});
      }
    };
    hooks.onFastForward = (seconds: number): void => {
      this.seekListenVideo(seconds);
    };
    hooks.onRewind = (seconds: number): void => {
      this.seekListenVideo(-seconds);
    };
    const bridge: AudioMediaSessionBridge = AudioMediaSessionBridge.shared();
    const ok: boolean = await bridge.start(ctx, hooks, AudioMediaSessionBridge.TAG_VIDEO_LISTEN);
    if (!ok) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'listen video AVSession start failed: %{public}s', bridge.lastError());
      this.listenBgActive = false;
      this.restoreListenVideoTrack();
      try { this.player.pause(); this.playing = false; } catch (_e) {}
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
    if (this.listenBgActive || this.disposed) { return; }
    if (!isListenVideoEnabled()) { return; }
    if (!this.playing || this.url.length === 0 || this.error.length > 0) { return; }
    this.listenBgActive = true;
    AppStorage.setOrCreate<boolean>('listenVideoBgActive', true);
    this.listenLastSyncAt = 0;
    this.listenCoverUrl = '';
    this.saveHistory(true);
    this.setMpvPiPAutoStart(false);
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c !== null) {
      try {
        c.setAutoStartEnabled(false);
        if (this.pipActive) { c.stopPiP().catch((): void => {}); }
      } catch (_ePip) {}
    }
    try {
      const v: string = this.player.native.getPropertyString('vid');
      this.listenPrevVid = v.length > 0 && v !== 'no' ? v : 'auto';
    } catch (_eVid) {
      this.listenPrevVid = 'auto';
    }
    try { this.player.native.command(['set', 'vid', 'no']); } catch (_eVid2) {}
    hilog.info(0x0001, 'MpvPlayerPage', 'listen video background: enter, pos=%{public}s',
      String(this.currentPositionSec));
    this.startListenVideoSession().catch((e: Object): void => {
      hilog.warn(0x0001, 'MpvPlayerPage', 'listen video start error: %{public}s', String(e));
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
    this.restoreListenVideoTrack();
    hilog.info(0x0001, 'MpvPlayerPage', 'listen video background: exit, playing=%{public}s',
      String(this.playing));
  }

  onPageShow(): void {
    const restoringListen: boolean = this.listenBgActive;
    if (restoringListen) { this.exitListenVideoBackground(); }
    // 画中画返回全屏后系统可能重开状态栏：延时复刷隐藏，覆盖还原时序
    try {
      PlayerSystemBars.hideStatusAfterRestore(getContext(this) as common.UIAbilityContext);
    } catch (_eBars) {}
    this.reloadDanmakuStyle();
    this.initSystemVolume();
    if (!restoringListen) {
      this.castHelper.ensure(this.getUIContext().getHostContext() as common.UIAbilityContext)
        .then((): void => { this.updateCastMetadata(); })
        .catch((): void => {});
    }
  }

  /** 监听系统媒体音量，保证手势起点取到当前真实音量 */
  private initSystemVolume(): void {
    try {
      // onPageShow 每次回前台都会调用，先注销旧监听，避免回调累积与读到过期音量
      if (this.volumeCb !== null) {
        try { audio.getAudioManager().getVolumeManager().off('volumeChange', this.volumeCb); } catch (_e) {}
        this.volumeCb = null;
      }
      const am: audio.AudioManager = audio.getAudioManager();
      const vgm: audio.AudioVolumeGroupManager = am.getVolumeManager().getVolumeGroupManagerSync(audio.DEFAULT_VOLUME_GROUP_ID);
      this.sysMaxVolume = vgm.getMaxVolumeSync(audio.AudioVolumeType.MEDIA);
      this.sysVolume = vgm.getVolumeSync(audio.AudioVolumeType.MEDIA);
      const cb: (e: audio.VolumeEvent) => void = (e: audio.VolumeEvent): void => {
        if (e.volumeType === audio.AudioVolumeType.MEDIA) { this.sysVolume = e.volume; }
      };
      this.volumeCb = cb;
      am.getVolumeManager().on('volumeChange', cb);
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'initSystemVolume failed: %{public}s', String(e));
    }
  }

  private setSystemVolume(level: number): void {
    if (this.sysMaxVolume <= 0) return;
    const clamped: number = level < 0 ? 0 : (level > this.sysMaxVolume ? this.sysMaxVolume : level);
    try {
      audio.getAudioManager().setVolume(audio.AudioVolumeType.MEDIA, clamped).catch((e: Object): void => {
        hilog.warn(0x0001, 'MpvPlayerPage', 'setSystemVolume failed: %{public}s', JSON.stringify(e) ?? '');
      });
      this.sysVolume = clamped;
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'setSystemVolume failed: %{public}s', String(e));
    }
  }

  private onMpvPanStart(fingerX: number, fingerY: number): void {
    if (this.screenLocked || this.panAxis !== '') return;
    if (fingerY >= 0 && (fingerY < 48 || (this.containerH > 0 && fingerY > this.containerH - 48))) return;
    if (this.longPressActive) { this.onLongPressEnd(); }
    // 拖拽前收起浮层，避免误触
    this.closeAllToolSheets();
    this.panAxis = 'v';
    this.gestureIsLeft = this.containerW > 0 ? (fingerX < this.containerW / 2) : true;
    this.gestureStartBrightness = this.screenBrightness;
    this.gestureStartVolume = this.sysVolume;
  }

  /** dy 向上为负，向上滑增大 */
  private onMpvPanUpdate(dy: number): void {
    if (this.screenLocked || this.panAxis !== 'v') return;
    const range: number = this.containerH > 0 ? this.containerH : 720;
    const delta: number = -dy / range;
    if (this.gestureIsLeft) {
      let b: number = this.gestureStartBrightness + delta;
      b = b < 0 ? 0 : (b > 1 ? 1 : b);
      this.screenBrightness = b;
      this.applyBrightness(b);
      this.showGestureFeedback('亮度 ' + Math.round(b * 100) + '%');
    } else {
      const deltaSteps: number = Math.round(delta * this.sysMaxVolume);
      let lvl: number = this.gestureStartVolume + deltaSteps;
      lvl = lvl < 0 ? 0 : (lvl > this.sysMaxVolume ? this.sysMaxVolume : lvl);
      this.setSystemVolume(lvl);
      const pct: number = this.sysMaxVolume > 0 ? Math.round(lvl / this.sysMaxVolume * 100) : 0;
      this.showGestureFeedback('音量 ' + pct + '%');
    }
  }

  private onMpvPanEnd(): void {
    if (this.panAxis === 'v') {
      if (this.gestureIsLeft) { this.applyBrightness(this.screenBrightness, true); }
      this.panAxis = '';
      this.lastPanEndTime = Date.now();
    }
  }

  /** 水平滑动开始：锁定横轴，记录起播位置并关闭浮层 */
  private onMpvHorizPanStart(): void {
    if (this.screenLocked || this.panAxis !== '' || this.duration <= 0) return;
    if (this.longPressActive) { this.onLongPressEnd(); }
    this.closeAllToolSheets();
    this.panAxis = 'h';
    this.horizSeeking = true;
    this.gestureStartSeekSec = this.currentPositionSec;
    this.gestureSeekTargetSec = this.currentPositionSec;
    if (this.gestureHudTimer !== -1) {
      clearTimeout(this.gestureHudTimer);
      this.gestureHudTimer = -1;
    }
  }

  /** dx 向右为正：整屏宽度映射整个视频时长，右滑前进、左滑后退 */
  private onMpvHorizPanUpdate(dx: number): void {
    if (this.screenLocked || this.panAxis !== 'h' || !this.horizSeeking || this.duration <= 0) return;
    const range: number = this.containerW > 0 ? this.containerW : 1280;
    const deltaSec: number = (dx / range) * this.duration;
    let target: number = this.gestureStartSeekSec + deltaSec;
    if (target < 0) target = 0;
    if (target > this.duration) target = this.duration;
    this.gestureSeekTargetSec = target;
    const diffSec: number = Math.round(target - this.gestureStartSeekSec);
    const sign: string = diffSec >= 0 ? '+' : '-';
    this.showGestureFeedback(this.formatTime(target) + ' / ' + this.formatTime(this.duration)
      + '  (' + sign + Math.abs(diffSec) + 's)');
    this.progress.sliderSec = target;
  }

  private onMpvHorizPanEnd(): void {
    const wasH: boolean = this.panAxis === 'h';
    if (wasH) {
      this.panAxis = '';
      this.lastPanEndTime = Date.now();
    }
    if (!this.horizSeeking || !wasH) return;
    this.horizSeeking = false;
    if (this.duration > 0 && this.url.length > 0) {
      this.commitSeek(this.gestureSeekTargetSec, !this.isPlayerPaused());
    }
    this.showGestureFeedback(this.formatTime(this.gestureSeekTargetSec));
  }

  private applyBrightness(b: number, force: boolean = false): void {
    try {
      const clamped: number = Math.max(0.02, Math.min(1.0, b));
      this.brightTouched = true;
      const now: number = Date.now();
      // 节流下发窗口亮度，避免 60~120Hz 手势帧堆积 IPC 导致跳变/卡顿
      if (!force && this.lastBrightVal >= 0
        && Math.abs(clamped - this.lastBrightVal) < 0.015
        && now - this.lastBrightAt < 28) {
        this.brightPendingVal = clamped;
        if (this.brightPendingTimer === -1) {
          this.brightPendingTimer = setTimeout((): void => {
            this.brightPendingTimer = -1;
            if (this.brightPendingVal >= 0) {
              this.applyBrightness(this.brightPendingVal, true);
              this.brightPendingVal = -1;
            }
          }, 30);
        }
        return;
      }
      if (this.brightPendingTimer !== -1) {
        clearTimeout(this.brightPendingTimer);
        this.brightPendingTimer = -1;
      }
      this.brightPendingVal = -1;
      this.lastBrightVal = clamped;
      this.lastBrightAt = now;
      if (this.brightWin) {
        this.brightWin.setWindowBrightness(clamped).catch((e: Object): void => {});
        return;
      }
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((win: window.Window): void => {
        this.brightWin = win;
        win.setWindowBrightness(clamped).catch((e: Object): void => {});
      }).catch((e: Object): void => {});
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'applyBrightness failed: %{public}s', String(e));
    }
  }

  private showGestureFeedback(text: string): void {
    this.gestureHudText = text;
    this.showGestureHud = true;
    if (this.gestureHudTimer !== -1) { clearTimeout(this.gestureHudTimer); }
    this.gestureHudTimer = setTimeout((): void => {
      this.showGestureHud = false;
      this.gestureHudTimer = -1;
    }, 900);
  }

  /** 与 AVPlayer 一致：把标题/封面/播放地址写入投播会话 */
  private updateCastMetadata(): void {
    if (this.url.length === 0) { return; }
    const title: string = this.videoName.length > 0 ? this.videoName : this.title;
    this.castHelper.updateMetadata(title, this.pic, this.title, this.url).catch((e: Object): void => {
      hilog.warn(0x0001, 'MpvPlayerPage', 'updateCastMetadata failed: %{public}s', String(e));
    });
  }

  aboutToDisappear(): void {
    this.disposed = true;
    if (this.listenBgActive) {
      this.listenBgActive = false;
      AppStorage.setOrCreate<boolean>('listenVideoBgActive', false);
      AudioMediaSessionBridge.shared().destroy(AudioMediaSessionBridge.TAG_VIDEO_LISTEN).catch((): void => {});
    }
    if (this.mpvAppBgCb !== null || this.mpvAppFgCb !== null) {
      try {
        const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
        if (this.mpvAppBgCb !== null) { ctx.eventHub.off('mpv-app-background', this.mpvAppBgCb); }
        if (this.mpvAppFgCb !== null) { ctx.eventHub.off('mpv-app-foreground', this.mpvAppFgCb); }
      } catch (_eEv) {}
      this.mpvAppBgCb = null;
      this.mpvAppFgCb = null;
    }
    this.closeScreenshotPreview();
    this.clearLockButtonTimer();
    if (this.transTimer !== -1) { clearTimeout(this.transTimer); this.transTimer = -1; }
    if (this.surfaceTimerId !== -1) { clearTimeout(this.surfaceTimerId); this.surfaceTimerId = -1; }
    this.clearBufferOverlayTimer();
    if (this.brightPendingTimer !== -1) { clearTimeout(this.brightPendingTimer); this.brightPendingTimer = -1; }
    this.applyKeepScreenOn(false);
    this.winPromise = null;
    if (!this.castHelper.isCasting) { this.castHelper.release(); }
    if (this.brightTouched && this.brightWin) {
      try { this.brightWin.setWindowBrightness(-1).catch((e: Object): void => {}); } catch (_eBr) {}
      this.brightTouched = false;
      this.brightWin = null;
    }
    if (this.gestureHudTimer !== -1) { clearTimeout(this.gestureHudTimer); this.gestureHudTimer = -1; }
    if (this.volumeCb) {
      try { audio.getAudioManager().getVolumeManager().off('volumeChange', this.volumeCb); } catch (_e) {}
      this.volumeCb = null;
    }
    this.stopNetSpeedTimer();
    this.clearSeekDebounce();
    this.clearSeekBuffering();
    this.playRequestSeq++;
    this.timerBag.dispose();
    if (this.eventSink !== null) {
      MpvPlayerEventHub.clearSink(this.eventSink);
      this.eventSink = null;
    }
    this.responsiveObserver.detach();
    this.safeArea.close();
    this.setMpvPiPAutoStart(false);
    // 应用内路由退出 mpv 播放页时恢复系统栏，避免普通页仍隐藏状态栏
    if (this.inAppRouter) {
      try {
        PlayerSystemBars.restore(getContext(this) as common.UIAbilityContext, this.isDark);
      } catch (_eBars) {}
    }
    try {
      OrientationManager.resetToSystem(this.getUIContext().getHostContext() as common.UIAbilityContext).catch((): void => {});
    } catch (_eOrient) {}
    try { display.off('change', this.displayListener); } catch (_e) {}
    this.pipStopWatcher.stop();
    const pip: PiPWindow.PiPController | null = this.pipController;
    if (pip !== null) {
      this.pipStopRequestedByApp = true;
      try { pip.stopPiP().catch((): void => {}); } catch (_e) {}
      try { pip.off('stateChange'); pip.off('controlEvent'); } catch (_e) {}
      this.pipController = null;
      this.pipActive = false;
      this.pipInited = false;
    }
    // 单例播放器不销毁，避免下次进入时 JVM 已加载导致 mpv_create() 失败；但退出页面必须停止播放与 PiP
    this.saveHistory(true);
    try { this.player.stop(); } catch (_e) {}
    if (this.historyTimer !== -1) {
      clearInterval(this.historyTimer);
      this.historyTimer = -1;
    }
    if (this.paramsCb !== null) {
      try {
        const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
        ctx.eventHub.off('mpv-new-params', this.paramsCb);
      } catch (_e) {}
      this.paramsCb = null;
    }
  }

  private closePage(): void {
    if (this.inAppRouter) {
      try { router.back(); } catch (_e) {}
      return;
    }
    const finish = (): void => {
      try {
        (getContext(this) as common.UIAbilityContext).terminateSelf().catch((): void => {});
      } catch (_e) {
        try { router.back(); } catch (_e2) {}
      }
    };
    if (this.returnToApp) {
      // Mpv 运行在独立进程任务栈，直接 terminateSelf 可能回到桌面；
      // 先把主 Ability 拉回前台（保留其中的详情/历史页栈），再结束 mpv 任务。
      try {
        const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
        ctx.startAbility({
          bundleName: 'com.wyf.tvbox',
          abilityName: 'EntryAbility'
        }).then((): void => {
          finish();
        }).catch((): void => {
          finish();
        });
        return;
      } catch (_eStart) {}
    }
    finish();
  }

  /**
   * 失败页一键回退系统内核：:mpv 进程无法直接打开主进程路由，
   * 通过 startAbility 把播放参数交回 EntryAbility，由其在主进程打开 PlayerPage 并强制系统内核。
   */
  private fallbackToSystemPlayer(): void {
    if (this.disposed) { return; }
    const finish = (): void => {
      if (this.inAppRouter) { return; }
      try { (getContext(this) as common.UIAbilityContext).terminateSelf().catch((): void => {}); } catch (_e) {}
    };
    const hasEp: boolean = this.episodes.length > 0 && this.epIndex >= 0 && this.epIndex < this.episodes.length;
    const epUrl: string = hasEp ? this.episodes[this.epIndex].url : '';
    const epName: string = hasEp ? this.episodes[this.epIndex].name : '';
    const canResolve: boolean = this.sourceKey.length > 0 && this.flag.length > 0 && epUrl.length > 0;
    const headersRecord: Record<string, string> = {};
    this.headers.forEach((v: string, k: string): void => { headersRecord[k] = v; });
    const posSec: number = this.currentPositionSec > 0 ? this.currentPositionSec : this.resumeSec;
    const resumeMs: number = posSec > 0 ? Math.round(posSec * 1000) : 0;
    const displayName: string = this.videoName.length > 0 ? this.videoName : this.baseTitle;
    const params: SystemPlayerFallbackParams = {
      forceSystemEngine: true,
      vodId: this.vodId,
      sourceKey: canResolve ? this.sourceKey : '',
      name: displayName,
      flag: canResolve ? this.flag : '',
      epIndex: canResolve ? this.epIndex : 0,
      epName: canResolve ? epName : '',
      epUrl: canResolve ? epUrl : '',
      pic: this.pic,
      resumeMs: resumeMs,
      directUrl: canResolve ? '' : this.url,
      directTitle: canResolve ? '' : displayName,
      directHeaders: headersRecord,
      speed: this.speed
    };
    if (this.inAppRouter) {
      router.replaceUrl({ url: 'pages/PlayerPage', params: params as Object }).catch((): void => {});
      return;
    }
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      ctx.startAbility({
        bundleName: 'com.wyf.tvbox',
        abilityName: 'EntryAbility',
        parameters: { playerParams: params }
      }).then((): void => {
        finish();
      }).catch((): void => {
        finish();
      });
    } catch (_e) {
      finish();
    }
  }

  /** 播放失败时回到主进程搜索页：:mpv 进程没有 JVM/配置运行时，交给 EntryAbility 打开搜索 */
  private searchCurrentMovie(): void {
    const kw: string = (this.videoName.length > 0 ? this.videoName : this.baseTitle).trim();
    if (kw.length === 0) { return; }
    if (this.inAppRouter) {
      router.replaceUrl({ url: 'pages/SearchPage', params: { keyword: kw } }).catch((): void => {});
      return;
    }
    const finish = (): void => {
      try { (getContext(this) as common.UIAbilityContext).terminateSelf().catch((): void => {}); } catch (_e) {}
    };
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      ctx.startAbility({
        bundleName: 'com.wyf.tvbox',
        abilityName: 'EntryAbility',
        parameters: { searchKeyword: kw }
      }).then((): void => {
        finish();
      }).catch((): void => {
        finish();
      });
    } catch (_e) {
      finish();
    }
  }

  /** 返回/退出前的小窗接入：仅当开关打开且正在播放时进入应用内小窗 */
  private maybeEnterFloatPlay(): void {
    // 应用内手动拉起 PiP 会夺走 surface 导致不播放/无法返回；只保留退桌面自动 PiP。
    this.floatEnterTriggered = true;
  }

  private async ensureMpvPiP(): Promise<void> {
    if (this.disposed || this.pipInited || !PiPWindow.isPiPEnabled()) return;
    if (isListenVideoEnabled()) return;
    const enabled: boolean = PreferencesUtil.getBoolSync('float_play_enabled', true);
    if (!enabled) return;
    this.pipInited = true;
    try {
      if (this.pipVideoWidth <= 0 || this.pipVideoHeight <= 0) {
        try {
          const w: number = Math.round(this.player.native.getProperty('video-params/w'));
          const h: number = Math.round(this.player.native.getProperty('video-params/h'));
          if (w > 0 && h > 0) { this.pipVideoWidth = w; this.pipVideoHeight = h; }
        } catch (_e) {}
      }
      hilog.info(0x0001, 'MpvPlayerPage', 'pip content size %{public}d x %{public}d',
        this.pipVideoWidth, this.pipVideoHeight);
      const config: PiPWindow.PiPConfiguration = {
        context: this.getUIContext().getHostContext() as common.UIAbilityContext,
        componentController: this.pipXcController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
        contentWidth: this.pipVideoWidth > 0 ? this.pipVideoWidth : 1920,
        contentHeight: this.pipVideoHeight > 0 ? this.pipVideoHeight : 1080
      };
      const c: PiPWindow.PiPController = await PiPWindow.create(config);
      this.pipController = c;
      c.setAutoStartEnabled(true);
      c.on('controlEvent', (event: PiPWindow.ControlEventParam): void => {
        if (event.controlType === PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE) {
          if (this.playing) { this.player.pause(); this.playing = false; }
          else { this.player.play(); this.playing = true; }
          this.setMpvPiPAutoStart(this.playing);
          this.syncMpvPiPStatus();
        }
      });
      c.on('stateChange', (state: PiPWindow.PiPState, reason: string): void => {
        hilog.info(0x0001, 'MpvPlayerPage', 'pip state=%{public}d reason=%{public}s', state, reason);
        if (state === PiPWindow.PiPState.STOPPED) {
          this.pipActive = false;
          const restoring: boolean = this.pipRestoring;
          this.pipRestoring = false;
          const oldController: PiPWindow.PiPController | null = this.pipController;
          this.pipController = null;
          this.pipInited = false;
          if (oldController !== null) {
            try { oldController.setAutoStartEnabled(false); } catch (_e) {}
            try { oldController.off('stateChange'); oldController.off('controlEvent'); } catch (_e) {}
          }
          AppStorage.setOrCreate<boolean>('pipActiveGlobal', false);
          AppStorage.setOrCreate<boolean>('floatPipActive', false);
          // 用户点击小窗关闭按钮或拖入垃圾桶：长时任务不会随 PiP 自动结束，
          // 必须主动停止播放并结束 :mpv Ability，避免后台残留音频和后台活动页。
          // OpenHarmony 6.1 之前 reason 恒为 "0"，此时用主动停止标记兜底判断。
          const userClosed: boolean = reason === 'panelActionDelete' || reason === 'dragDelete'
            || ((reason === '0' || reason.length === 0) && !this.pipStopRequestedByApp);
          const stopRequestedByApp: boolean = this.pipStopRequestedByApp;
          this.pipStopRequestedByApp = false;
          hilog.info(0x0001, 'MpvPlayerPage',
            'pip stopped reason=%{public}s restoring=%{public}s userClosed=%{public}s',
            reason, String(restoring), String(userClosed));
          if (userClosed) {
            this.playing = false;
            this.actualPlaying = false;
            this.hasStarted = false;
            this.saveHistory(true);
            try { this.player.stop(); } catch (_e) {}
            if (!this.disposed) {
              this.scheduleTimer((): void => { this.closePage(); }, 0);
            }
            return;
          }
          // 系统从画中画还原全屏时会以 requestDelete 销毁旧控制器。
          // 必须重建控制器并重新开启 autoStart，否则下一次退桌面不会自动进入画中画。
          // restoring 优先于 stopRequestedByApp：前台恢复时 watcher 可能已先置位主动停止标记。
          if (this.playing && !this.disposed && !userClosed
            && (restoring || (!stopRequestedByApp && reason !== 'requestDelete'))) {
            this.scheduleTimer((): void => { this.ensureMpvPiP(); }, 400);
          }
          try {
            PlayerSystemBars.hideStatusAfterRestore(getContext(this) as common.UIAbilityContext);
          } catch (_eBars) {}
        } else if (state === PiPWindow.PiPState.ABOUT_TO_RESTORE) {
          this.pipRestoring = true;
          AppStorage.setOrCreate<boolean>('floatPipActive', false);
          try {
            PlayerSystemBars.hideStatusAfterRestore(getContext(this) as common.UIAbilityContext);
          } catch (_eBars) {}
        } else if (state === PiPWindow.PiPState.STARTED) {
          this.pipRestoring = false;
          this.pipActive = true;
          AppStorage.setOrCreate<boolean>('pipActiveGlobal', true);
          AppStorage.setOrCreate<string>('pipRestorePage', 'pages/MpvPlayerPage');
          AppStorage.setOrCreate<string>('pipUrl', this.url);
          AppStorage.setOrCreate<string>('pipTitle', this.title);
          AppStorage.setOrCreate<string>('pipVodId', this.vodId);
          AppStorage.setOrCreate<string>('pipSourceKey', this.sourceKey);
          AppStorage.setOrCreate<string>('pipFlag', this.flag);
          AppStorage.setOrCreate<string>('pipName', this.videoName.length > 0 ? this.videoName : this.title);
          AppStorage.setOrCreate<string>('pipPic', this.pic);
        }
      });
      this.syncMpvPiPStatus();
    } catch (e) {
      this.pipInited = false;
      hilog.error(0x0001, 'MpvPlayerPage', 'pip init failed: %{public}s', String(e));
    }
  }

  private setMpvPiPAutoStart(enabled: boolean): void {
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c === null) return;
    const allow: boolean = enabled && !isListenVideoEnabled();
    try { c.setAutoStartEnabled(allow); } catch (_e) {}
  }

  private syncMpvPiPStatus(): void {
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c === null) return;
    try {
      c.updatePiPControlStatus(PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE,
        this.playing ? PiPWindow.PiPControlStatus.PLAY : PiPWindow.PiPControlStatus.PAUSE);
    } catch (_e) {}
  }

  private startMpvPiP(): void {
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c === null) {
      if (this.disposed || this.pipInited) { return; }
      this.ensureMpvPiP().then((): void => {
        if (this.disposed) { return; }
        const created: PiPWindow.PiPController | null = this.pipController;
        if (created !== null) {
          this.startMpvPiPWith(created);
        } else {
          hilog.warn(0x0001, 'MpvPlayerPage', 'pip unavailable, skip auto start');
        }
      }).catch((): void => {});
      return;
    }
    this.startMpvPiPWith(c);
  }

  private startMpvPiPWith(c: PiPWindow.PiPController): void {
    try { c.startPiP().catch((_e: Object): void => {}); } catch (_e) {}
    this.setMpvPiPAutoStart(true);
    if (!this.playing) { this.player.play(); this.playing = true; }
  }

  private startPipStopWatcher(): void {
    this.pipStopWatcher.start((): void => {
      if (!this.pipActive) { return; }
      const c: PiPWindow.PiPController | null = this.pipController;
      if (c !== null) {
        this.pipStopRequestedByApp = true;
        try { c.stopPiP().catch((_e: Object): void => {}); } catch (_e) {}
      }
    });
  }

  /** 进入时封面全屏淡出，返回时先淡入封面再退场 */
  private startCoverTransition(): void {
    if (this.transTimer !== -1) { clearTimeout(this.transTimer); this.transTimer = -1; }
    this.transCoverVisible = this.pic.length > 0;
    this.transCoverOpacity = 1;
    if (!this.transCoverVisible) return;
    this.transTimer = this.scheduleTimer((): void => {
      this.transTimer = -1;
      if (this.disposed) { return; }
      this.getUIContext()?.animateTo({ duration: 280, curve: Curve.EaseOut }, (): void => {
        this.transCoverOpacity = 0;
      });
      this.scheduleTimer((): void => {
        if (this.disposed) { return; }
        this.transCoverVisible = false;
      }, 300);
    }, 120);
  }

  private fadeThen(action: () => void): void {
    if (this.pic.length === 0 || this.transCoverVisible) {
      action();
      return;
    }
    this.transCoverVisible = true;
    this.transCoverOpacity = 0;
    this.getUIContext()?.animateTo({ duration: 220, curve: Curve.EaseIn }, (): void => {
      this.transCoverOpacity = 1;
    });
    this.scheduleTimer((): void => {
      if (this.disposed) { return; }
      action();
    }, 240);
  }

  /** 退出播放页：PiP 由系统播放器负责，mpv 直接关闭 */
  private exitWithFloat(): void {
    this.fadeThen((): void => {
      this.maybeEnterFloatPlay();
      this.closePage();
    });
  }

  private subtitleTitle(): string {
    if (this.videoName.length > 0) return this.videoName;
    if (this.title.length > 0) return this.title;
    return this.baseTitle;
  }

  private subtitleEpName(): string {
    const ep: MpvEpisode | undefined = this.episodes[this.epIndex];
    return ep === undefined ? '' : ep.name;
  }

  private makeSubtitleSession(filesDir: string): SubtitleSession {
    return new SubtitleSession(this.subtitleService, filesDir, this.subtitleTitle(), this.subtitleEpName());
  }

  /** onTracks/onTrack 会连续触发，合并到 120ms 内一次刷新，减少重复 setState 与日志噪声 */
  private scheduleTracksRefresh(): void {
    if (this.tracksRefreshPending) { return; }
    this.tracksRefreshPending = true;
    this.scheduleTimer((): void => {
      this.tracksRefreshPending = false;
      if (!this.disposed) { this.refreshTracks(); }
    }, 120);
  }

  /** 从 mpv 单例状态读取内嵌音轨/字幕，并同步选中态。 */
  private refreshTracks(): void {
    try {
      // 读取解码视频宽高供顶栏显示 [W X H]，与系统 AVPlayer 顶栏信息对齐
      try {
        const w: number = Math.round(this.player.native.getProperty('video-params/w'));
        const h: number = Math.round(this.player.native.getProperty('video-params/h'));
        if (w > 0 && h > 0 && (w !== this.videoWidth || h !== this.videoHeight)) {
          this.videoWidth = w;
          this.videoHeight = h;
        }
      } catch (_e) {}
      const all: Tracks = this.player.state.tracks;
      // 选中态以 mpv 原生 aid/sid 数值为准：state.track.id 首帧是 'auto'/'no' 字面值，
      // 约 300ms 后才变成数字，直接用它匹配会匹配不到任何轨道 -> 默认全不选中。
      let aidNum: number = -1;
      let sidNum: number = -1;
      try { aidNum = this.player.native.getProperty('aid'); } catch (_e) {}
      try { sidNum = this.player.native.getProperty('sid'); } catch (_e) {}
      let audioSelId: string = aidNum > 0 ? String(aidNum) : '';
      if (audioSelId.length === 0 && this.selectedAudioTrackId.length > 0) {
        audioSelId = this.selectedAudioTrackId;
      }
      let subSelId: string = sidNum > 0 ? String(sidNum) : '';
      if (subSelId.length === 0 && this.selectedSubtitleTrackId.length > 0 && this.selectedSubtitleTrackId !== 'off') {
        subSelId = this.selectedSubtitleTrackId;
      }
      const audioList: PlayerTrackOption[] = [];
      const subtitleList: PlayerTrackOption[] = [];
      const audioRaw: AudioTrack[] = [];
      const subtitleRaw: SubtitleTrack[] = [];
      try {
        for (const t of all.audio) {
          const id: string = String(t.id ?? '');
          const title: string = String(t.title ?? '');
          const lang: string = String(t.lang ?? '');
          const codec: string = String(t.codec ?? '');
          audioRaw.push(t);
          const label: string = buildTrackLabel(title, lang, codec, id, true);
          audioList.push({
            id: id,
            type: 'audio',
            label: label,
            lang: lang,
            selected: audioSelId.length > 0 && id === audioSelId,
            external: false
          });
        }
      } catch (_e) {}
      try {
        for (const t of all.subs) {
          const id: string = String(t.id ?? '');
          const title: string = String(t.title ?? '');
          const lang: string = String(t.lang ?? '');
          const codec: string = String(t.codec ?? '');
          subtitleRaw.push(t);
          const label: string = buildTrackLabel(title, lang, codec, id, false);
          subtitleList.push({
            id: id,
            type: 'subtitle',
            label: label,
            lang: lang,
            selected: subSelId.length > 0 && id === subSelId,
            external: false
          });
        }
      } catch (_e) {}
      // 轨道集合与选中态无变化时跳过状态赋值与日志，避免重复刷新引起 UI 抖动
      const sig: string = `${audioList.map((t: PlayerTrackOption): string => t.id).join(',')}|`
        + `${subtitleList.map((t: PlayerTrackOption): string => t.id).join(',')}|${audioSelId}|${subSelId}`;
      if (sig === this.lastTracksSignature) { return; }
      this.lastTracksSignature = sig;
      this.mpvAudioTracks = audioRaw;
      this.mpvSubtitleTracks = subtitleRaw;
      this.audioTracks = audioList;
      this.embeddedSubtitleTracks = subtitleList;
      const selectedAudio: PlayerTrackOption | undefined = audioList.find((t: PlayerTrackOption): boolean => t.selected);
      this.audioLabel = selectedAudio === undefined ? '音轨' : '音轨';
      hilog.info(0x0001, 'MpvPlayerPage', 'tracks refreshed audio=%{public}d subtitle=%{public}d audioSel=%{public}s subSel=%{public}s aid=%{public}d sid=%{public}d',
        audioList.length, subtitleList.length, audioSelId, subSelId, aidNum, sidNum);
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'refreshTracks failed %{public}s', String(e));
    }
  }

  private selectMpvAudioTrack(item: PlayerTrackOption): void {
    const idx: number = this.mpvAudioTracks.findIndex((t: AudioTrack): boolean => String(t.id ?? '') === item.id);
    if (idx < 0) { return; }
    try {
      this.player.setAudioTrack(this.mpvAudioTracks[idx]);
      this.selectedAudioTrackId = item.id;
      this.audioLabel = '音轨';
      promptAction.showToast({ message: '音轨：' + item.label });
      this.refreshTracks();
    } catch (e) {
      hilog.error(0x0001, 'MpvPlayerPage', 'setAudioTrack failed %{public}s', String(e));
      promptAction.showToast({ message: '音轨切换失败' });
    }
  }

  private selectMpvSubtitleTrack(item: PlayerTrackOption): void {
    const idx: number = this.mpvSubtitleTracks.findIndex((t: SubtitleTrack): boolean => String(t.id ?? '') === item.id);
    if (idx < 0) { return; }
    try {
      this.player.setSubtitleTrack(this.mpvSubtitleTracks[idx]);
      this.subtitleUserDisabled = false;
      this.selectedSubtitleTrackId = item.id;
      promptAction.showToast({ message: '字幕：' + item.label });
      this.refreshTracks();
    } catch (e) {
      hilog.error(0x0001, 'MpvPlayerPage', 'setSubtitleTrack failed %{public}s', String(e));
      promptAction.showToast({ message: '字幕切换失败' });
    }
  }

  private openAudioMenu(): void {
    const willOpen: boolean = !this.showAudioMenu;
    this.showSubtitleMenu = false;
    this.showAudioMenu = willOpen;
    if (willOpen) {
      this.refreshTracks();
      this.scheduleTimer((): void => { this.refreshTracks(); }, 400);
    }
  }

  private openSubtitleMenu(): void {
    const willOpen: boolean = !this.showSubtitleMenu;
    this.showAudioMenu = false;
    this.showSubtitleMenu = willOpen;
    if (willOpen) {
      this.refreshTracks();
      this.scheduleTimer((): void => { this.refreshTracks(); }, 400);
    }
  }

  /** 读取并应用持久化的 mpv 独立音效预设 */
  private loadAudioEffectPrefs(): void {
    PreferencesUtil.get('mpv_audio_effect_preset', '原声').then((preset: string): void => {
      if (this.disposed) { return; }
      this.audioEffectPreset = MPV_PRESETS.indexOf(preset) >= 0 ? preset : '原声';
      this.eqGains = MpvAudioEffect.presetGains(this.audioEffectPreset);
      PreferencesUtil.get('mpv_audio_eq_gains', '').then((raw: string): void => {
        if (this.disposed || raw.length === 0) {
          this.applyAudioEffect();
          return;
        }
        const parts: string[] = raw.split(',');
        if (parts.length === MPV_EQ_FREQS.length) {
          const gains: number[] = [];
          for (let i: number = 0; i < parts.length; i++) {
            const v: number = Number(parts[i]);
            gains.push(Number.isFinite(v) ? Math.max(-12, Math.min(12, v)) : 0);
          }
          this.eqGains = gains;
        }
        this.applyAudioEffect();
      }).catch((): void => { this.applyAudioEffect(); });
    }).catch((): void => {});
  }

  private applyAudioEffect(): void {
    const ok: boolean = MpvAudioEffect.apply(this.player, this.audioEffectPreset, this.eqGains);
    if (!ok && this.audioEffectPreset !== '原声') {
      promptAction.showToast({ message: '当前内核不支持所选音效' });
    }
  }

  private selectAudioEffectPreset(preset: string): void {
    this.audioEffectPreset = preset;
    this.eqGains = MpvAudioEffect.presetGains(preset);
    PreferencesUtil.put('mpv_audio_effect_preset', preset).catch((): void => {});
    PreferencesUtil.put('mpv_audio_eq_gains', this.eqGains.join(',')).catch((): void => {});
    this.applyAudioEffect();
  }

  private setEqGain(index: number, gain: number): void {
    const clamped: number = Math.max(-12, Math.min(12, Math.round(gain * 2) / 2));
    const next: number[] = this.eqGains.slice();
    next[index] = clamped;
    this.eqGains = next;
    this.audioEffectPreset = '自定义';
    PreferencesUtil.put('mpv_audio_effect_preset', '自定义').catch((): void => {});
    PreferencesUtil.put('mpv_audio_eq_gains', next.join(',')).catch((): void => {});
    this.applyAudioEffect();
  }

  private closeAllToolSheets(): void {
    this.showSpeedMenu = false;
    this.showSubtitleMenu = false;
    this.showAudioMenu = false;
    this.showAudioEffectMenu = false;
    this.showDelayMenu = false;
    this.showInfoPanel = false;
    this.stopInfoAutoRefresh();
    this.showAbLoopMenu = false;
    this.showLoopMenu = false;
    this.showSkipSettings = false;
  }

  private hasAnyPopup(): boolean {
    return this.showEpisodes || this.showSpeedMenu || this.showSubtitleMenu || this.showAudioMenu
      || this.showAudioEffectMenu || this.showDelayMenu || this.showInfoPanel
      || this.showAbLoopMenu || this.showLoopMenu || this.showSkipSettings;
  }

  private openAudioEffectMenu(): void {
    const willOpen: boolean = !this.showAudioEffectMenu;
    this.closeAllToolSheets();
    this.showAudioEffectMenu = willOpen;
  }

  private openDelayMenu(): void {
    const willOpen: boolean = !this.showDelayMenu;
    this.closeAllToolSheets();
    this.showDelayMenu = willOpen;
    if (willOpen) {
      try { this.audioDelaySec = this.player.native.getProperty('audio-delay'); } catch (_e) {}
      try { this.subDelaySec = this.player.native.getProperty('sub-delay'); } catch (_e) {}
    }
  }

  private setMpvDoubleProp(name: string, value: number): void {
    try {
      this.player.native.command(['set', name, value.toFixed(1)]);
    } catch (_e) {
      try { this.player.native.setProperty(name, value); } catch (_e2) {}
    }
  }

  private setAudioDelay(value: number): void {
    this.audioDelaySec = Math.round(Math.max(-5, Math.min(5, value)) * 10) / 10;
    this.setMpvDoubleProp('audio-delay', this.audioDelaySec);
    hilog.info(0x0001, 'MpvPlayerPage', 'audio delay set to %{public}s', this.audioDelaySec.toFixed(1));
  }

  private setSubDelay(value: number): void {
    this.subDelaySec = Math.round(Math.max(-5, Math.min(5, value)) * 10) / 10;
    this.setMpvDoubleProp('sub-delay', this.subDelaySec);
    hilog.info(0x0001, 'MpvPlayerPage', 'subtitle delay set to %{public}s', this.subDelaySec.toFixed(1));
  }

  private resetDelays(): void {
    this.audioDelaySec = 0;
    this.subDelaySec = 0;
    this.setMpvDoubleProp('audio-delay', 0);
    this.setMpvDoubleProp('sub-delay', 0);
  }

  private cycleSubStyle(): void {
    this.subStylePreset = (MpvPlayerHolder.subStylePreset() + 1) % 4;
    MpvPlayerHolder.setSubStylePreset(this.subStylePreset);
    promptAction.showToast({ message: '字幕样式：' + this.subStyleLabel() });
  }

  private subStyleLabel(): string {
    const labels: string[] = ['标准', '大字', '粗描边', '半透明底'];
    return this.subStylePreset >= 0 && this.subStylePreset < labels.length ? labels[this.subStylePreset] : '标准';
  }

  private openInfoPanel(): void {
    const willOpen: boolean = !this.showInfoPanel;
    this.closeAllToolSheets();
    this.showInfoPanel = willOpen;
    if (willOpen) {
      this.startInfoAutoRefresh();
    }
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

  private mpvPropString(name: string): string {
    try {
      const v: string = this.player.native.getPropertyString(name);
      return v === undefined || v === null ? '' : v;
    } catch (_e) {
      return '';
    }
  }

  private refreshPlaybackInfo(): void {
    const lines: string[] = [];
    const fileFmt: string = this.mpvPropString('file-format');
    const vCodec: string = this.mpvPropString('video-codec');
    const aCodec: string = this.mpvPropString('audio-codec');
    const hwdec: string = this.mpvPropString('hwdec-current');
    if (fileFmt.length > 0) { lines.push('容器：' + fileFmt); }
    if (vCodec.length > 0) { lines.push('视频编码：' + vCodec); }
    if (aCodec.length > 0) { lines.push('音频编码：' + aCodec); }
    try {
      const vp = this.player.state.videoParams;
      if (vp !== undefined && vp.w > 0 && vp.h > 0) {
        lines.push(`分辨率：${vp.w} × ${vp.h}${vp.aspect > 0 ? ' · 比例 ' + vp.aspect.toFixed(2) : ''}`);
      }
    } catch (_e) {}
    try {
      const ap = this.player.state.audioParams;
      if (ap !== undefined && ap.sampleRate > 0) {
        lines.push(`音频：${ap.sampleRate} Hz · ${ap.channels} · ${ap.format}`);
      }
    } catch (_e) {}
    try {
      const vb: number = this.player.state.videoBitrate;
      const ab: number = this.player.state.audioBitrate;
      if (vb > 0) { lines.push('视频码率：' + (vb / 1000).toFixed(0) + ' kbps'); }
      if (ab > 0) { lines.push('音频码率：' + (ab / 1000).toFixed(0) + ' kbps'); }
    } catch (_e) {}
    if (hwdec.length > 0) { lines.push('硬件解码：' + hwdec); }
    try {
      const buf: number = this.player.state.buffer;
      const pct: number = this.player.state.bufferingPercentage;
      lines.push(`缓冲：${buf.toFixed(1)} 秒${pct > 0 ? ' · ' + pct.toFixed(0) + '%' : ''}`);
    } catch (_e) {}
    this.playbackInfoText = lines.length > 0 ? lines.join('\n') : '等待媒体信息加载…';
  }

  /** 读取循环/随机与 A-B 循环次数偏好 */
  private loadPlaybackModePrefs(): void {
    this.loopMode = PreferencesUtil.getSync('mpv_loop_mode', '不循环');
    if (['不循环', '单集循环', '列表循环'].indexOf(this.loopMode) < 0) { this.loopMode = '不循环'; }
    this.shuffleEnabled = PreferencesUtil.getBoolSync('mpv_shuffle', false);
    const cnt: number = Number(PreferencesUtil.getSync('mpv_ab_loop_count', '0'));
    this.abLoopCount = Number.isFinite(cnt) && cnt >= 0 ? Math.floor(cnt) : 0;
    this.applyLoopSettings();
  }

  /** 循环/随机统一由页面在 onEof 调度，mpv 原生 loop 关闭以免双重触发 */
  private applyLoopSettings(): void {
    try {
      this.player.native.setProperty('loop-file', 'no');
      this.player.native.setProperty('loop-playlist', 'no');
      this.player.native.setProperty('playlist-shuffle', false);
    } catch (_e) {}
  }

  /** 当前文件播完：按循环/随机策略重播、切下一集或停在结束态 */
  private handleMpvEof(): void {
    if (!this.hasStarted || this.error.length > 0) { return; }
    const now: number = Date.now();
    if (now - this.lastEofHandledAt < 1500) { return; }
    this.lastEofHandledAt = now;
    hilog.info(0x0001, 'MpvPlayerPage', 'eof reached, loopMode=%{public}s shuffle=%{public}s ep=%{public}d/%{public}d',
      this.loopMode, String(this.shuffleEnabled), this.epIndex, this.episodes.length);
    if (this.loopMode === '单集循环') {
      try {
        this.player.seek(0);
        this.player.play();
      } catch (e) {
        hilog.warn(0x0001, 'MpvPlayerPage', 'loop single failed: %{public}s', String(e));
      }
      return;
    }
    if (this.episodes.length <= 1) { return; }
    let target: number = -1;
    if (this.shuffleEnabled) {
      for (let i: number = 0; i < 8 && (target < 0 || target === this.epIndex); i++) {
        target = Math.floor(Math.random() * this.episodes.length);
      }
      if (target === this.epIndex) { target = (this.epIndex + 1) % this.episodes.length; }
    } else {
      const next: number = this.epIndex + 1;
      if (next < this.episodes.length) {
        target = next;
      } else if (this.loopMode === '列表循环') {
        target = 0;
      }
    }
    if (target >= 0 && target < this.episodes.length) {
      this.openEpisode(target, true).catch((): void => {});
    }
  }

  private pad2(n: number): string {
    return (n < 10 ? '0' : '') + String(n);
  }

  /** 截取当前视频帧并写入用户可见相册（沙箱仅作中转，写入成功后删除） */
  private takeScreenshot(withSub: boolean): void {
    if (this.disposed || !this.hasStarted) {
      promptAction.showToast({ message: '请先开始播放' });
      return;
    }
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const dir: string = `${ctx.filesDir}/screenshots`;
      if (!fs.accessSync(dir)) { fs.mkdirSync(dir, true); }
      const now: Date = new Date();
      const stamp: string = `${now.getFullYear()}${this.pad2(now.getMonth() + 1)}${this.pad2(now.getDate())}` +
        `_${this.pad2(now.getHours())}${this.pad2(now.getMinutes())}${this.pad2(now.getSeconds())}`;
      const path: string = `${dir}/mpv_${stamp}.png`;
      // screenshot-to-file 为异步命令：4K 帧编码 PNG 可能耗时 1s 以上，旧实现固定等待 250ms
      // 容易误判「截图失败」。改为与 PiP 裁切探测一致的 command() 并轮询等待文件落盘。
      this.player.native.command(['screenshot-to-file', path, withSub ? 'subtitles' : 'video']);
      const startAt: number = Date.now();
      const poll = (): void => {
        if (this.disposed) { return; }
        let size: number = 0;
        try { size = fs.statSync(path).size; } catch (_e) {}
        if (size > 0) {
          hilog.info(0x0001, 'MpvPlayerPage', 'screenshot captured %{public}s size=%{public}d', path, size);
          this.saveScreenshotToGallery(path, '鸿视截图_' + stamp).then((saved: boolean): void => {
            if (this.disposed) { return; }
            if (saved) {
              // 已写入用户可见相册，清理私有目录临时文件
              try { fs.unlinkSync(path); } catch (_e) {}
              promptAction.showToast({
                message: withSub ? '含字幕截图已保存到相册' : '画面截图已保存到相册'
              });
            } else {
              // 用户取消授权或系统弹窗失败：保留沙箱副本供应用内查看
              this.screenshotPaths.push(path);
              while (this.screenshotPaths.length > 5) {
                const old: string | undefined = this.screenshotPaths.shift();
                try { if (old !== undefined) { fs.unlinkSync(old); } } catch (_e) {}
              }
              promptAction.showToast({ message: '已保存截图（可在播放信息中查看）' });
            }
          });
          return;
        }
        if (Date.now() - startAt < 3500) {
          this.scheduleTimer(poll, 200);
        } else {
          hilog.warn(0x0001, 'MpvPlayerPage', 'screenshot timeout: %{public}s', path);
          promptAction.showToast({ message: '截图失败，请稍后重试' });
        }
      };
      this.scheduleTimer(poll, 200);
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'screenshot failed: %{public}s', String(e));
      promptAction.showToast({ message: '截图失败' });
    }
  }

  /**
   * 通过系统授权弹窗把沙箱截图写入用户可见相册（无需 WRITE_IMAGEVIDEO 受限权限）。
   * @returns true 表示已写入媒体库；false 表示用户取消或弹窗不可用
   */
  private async saveScreenshotToGallery(path: string, title: string): Promise<boolean> {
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
      if (destUris.length === 0) { return false; }
      const srcFile: fileIo.File = await fileIo.open(srcUri, fileIo.OpenMode.READ_ONLY);
      const destFile: fileIo.File = await fileIo.open(destUris[0], fileIo.OpenMode.WRITE_ONLY);
      try {
        await fileIo.copyFile(srcFile.fd, destFile.fd);
      } finally {
        await fileIo.close(srcFile);
        await fileIo.close(destFile);
      }
      hilog.info(0x0001, 'MpvPlayerPage', 'screenshot saved to gallery %{public}s', destUris[0]);
      return true;
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'save screenshot to gallery failed: %{public}s', String(e));
      return false;
    }
  }

  /** 打开最近截图预览（PixelMap 直载，避免沙箱路径在 Image 组件中不可读） */
  private openScreenshotPreview(index: number): void {
    if (index < 0 || index >= this.screenshotPaths.length) {
      promptAction.showToast({ message: '暂无截图' });
      return;
    }
    // 先收起播放信息面板，避免 BottomSheet 覆盖在截图预览之上
    this.showInfoPanel = false;
    this.stopInfoAutoRefresh();
    const path: string = this.screenshotPaths[index];
    image.createImageSource(path).createPixelMap().then((pm: image.PixelMap): void => {
      if (this.disposed) { try { pm.release(); } catch (_e) {} return; }
      const old: image.PixelMap | null = this.screenshotPreviewPixel;
      this.screenshotPreviewIndex = index;
      this.screenshotPreviewPixel = pm;
      if (old !== null) { try { old.release(); } catch (_e) {} }
    }).catch((): void => {
      promptAction.showToast({ message: '无法读取截图' });
    });
  }

  private closeScreenshotPreview(): void {
    const old: image.PixelMap | null = this.screenshotPreviewPixel;
    this.screenshotPreviewPixel = null;
    if (old !== null) { try { old.release(); } catch (_e) {} }
  }

  private openAbLoopMenu(): void {
    const willOpen: boolean = !this.showAbLoopMenu;
    this.closeAllToolSheets();
    this.showAbLoopMenu = willOpen;
  }

  private openLoopMenu(): void {
    const willOpen: boolean = !this.showLoopMenu;
    this.closeAllToolSheets();
    this.showLoopMenu = willOpen;
  }

  private resetAbLoopSilent(): void {
    this.abLoopA = -1;
    this.abLoopB = -1;
    try {
      this.player.native.setProperty('ab-loop-a', 'no');
      this.player.native.setProperty('ab-loop-b', 'no');
    } catch (_e) {}
  }

  private setAbLoopPoint(which: 'A' | 'B'): void {
    const t: number = this.currentPositionSec;
    if (which === 'A') {
      this.abLoopA = t;
      this.abLoopB = -1;
      try {
        this.player.native.setProperty('ab-loop-a', t);
        this.player.native.setProperty('ab-loop-b', 'no');
      } catch (_e) {}
      promptAction.showToast({ message: '已设置 A 点 ' + this.formatTime(t) });
    } else {
      if (this.abLoopA < 0) { promptAction.showToast({ message: '请先设置 A 点' }); return; }
      if (t <= this.abLoopA + 0.5) { promptAction.showToast({ message: 'B 点需晚于 A 点' }); return; }
      this.abLoopB = t;
      try {
        this.player.native.setProperty('ab-loop-b', t);
        this.player.native.setProperty('ab-loop-count', this.abLoopCount);
      } catch (_e) {}
      promptAction.showToast({ message: 'A-B 循环已开启' });
    }
  }

  private clearAbLoop(): void {
    this.resetAbLoopSilent();
    promptAction.showToast({ message: '已清除 A-B 循环' });
  }

  private setAbLoopCount(count: number): void {
    this.abLoopCount = count;
    PreferencesUtil.put('mpv_ab_loop_count', String(count)).catch((): void => {});
    try { this.player.native.setProperty('ab-loop-count', count); } catch (_e) {}
  }

  private setLoopMode(mode: string): void {
    this.loopMode = mode;
    PreferencesUtil.put('mpv_loop_mode', mode).catch((): void => {});
    this.applyLoopSettings();
    promptAction.showToast({ message: '循环模式：' + mode });
  }

  private setShuffleEnabled(enabled: boolean): void {
    this.shuffleEnabled = enabled;
    PreferencesUtil.putBool('mpv_shuffle', enabled).catch((): void => {});
    this.applyLoopSettings();
  }

  private autoLoadLocalSubtitle(): void {
    if (this.subtitleUserDisabled || this.subtitlePath.length > 0) return;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const path: string = this.makeSubtitleSession(ctx.filesDir).findLocal();
      if (path.length > 0) {
        this.subtitlePath = path;
        this.subtitleLabel = '字幕';
        this.attachSavedSubtitle();
        hilog.info(0x0001, 'MpvPlayerPage', 'auto subtitle loaded %{public}s', path);
      }
    } catch (e) {
      hilog.error(0x0001, 'MpvPlayerPage', 'auto subtitle failed');
    }
  }

  private attachSavedSubtitle(): void {
    if (this.subtitlePath.length === 0) return;
    try {
      this.player.native.command(['sub-add', this.subtitlePath, 'select']);
      hilog.info(0x0001, 'MpvPlayerPage', 'subtitle loaded %{public}s', this.subtitlePath);
    } catch (e) {
      hilog.error(0x0001, 'MpvPlayerPage', 'sub-add failed: %{public}s', String(e));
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
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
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
      const ctx = getContext(this) as common.UIAbilityContext;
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

  /** 浏览并播放本地视频：系统文件选择器 → 复制进沙箱 → mpv 打开 */
  private async browseLocalVideo(): Promise<void> {
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const dp = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.fileSuffixFilters = ['.mp4', '.mkv', '.avi', '.mov', '.ts', '.m4v', '.webm', '.flv', '.wmv', '.rmvb', '.mpg', '.mpeg', '.3gp', '.vob', '.m3u8'];
      const uris: string[] = await dp.select(opt);
      if (uris === undefined || uris.length === 0) return;
      const uri: string = uris[0];
      let displayName: string = '本地视频';
      try {
        const m: RegExpMatchArray | null = decodeURIComponent(uri).match(/[^/\\]+(?=\.[^.]+$)/);
        if (m !== null) displayName = m[0];
      } catch (_e) {}
      const extMatch: RegExpMatchArray | null = uri.toLowerCase().match(/\.[a-z0-9]{2,5}$/);
      const ext: string = extMatch === null ? '.mp4' : extMatch[0];
      const dir: string = ctx.filesDir + '/local_play';
      if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
      const dest: string = dir + '/local_' + Date.now() + ext;
      const srcFile: fileIo.File = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      const destFile: fileIo.File = await fileIo.open(dest, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
      try {
        await fileIo.copyFile(srcFile.fd, destFile.fd);
      } finally {
        await fileIo.close(srcFile);
        await fileIo.close(destFile);
      }
      // 仅保留最近 3 个本地临时视频，避免反复浏览占满应用沙箱
      try {
        const names: string[] = fs.listFileSync(dir)
          .filter((n: string): boolean => n.startsWith('local_')).sort();
        while (names.length > 3) {
          const old: string = names.shift() as string;
          fs.unlinkSync(dir + '/' + old);
        }
      } catch (_e) {}
      // 本地文件作为独立片源播放：清空剧集/线路/源标记，避免自动切集和进度记忆串扰
      this.playRequestSeq++;
      this.sourceKey = '';
      this.flag = '';
      this.vodId = '';
      this.episodes = [];
      this.epIndex = 0;
      this.videoName = displayName;
      this.baseTitle = displayName;
      // mpv native 直接读沙箱绝对路径（与本地字幕 sub-add 一致）；file:// URI 会映射到不可访问的外置路径
      this.openMedia(dest, new Map<string, string>());
      hilog.info(0x0001, 'MpvPlayerPage', 'browse local video opened ext=%{public}s', ext);
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerPage', 'browse local video failed: %{public}s', String((e as Error).message || e));
      promptAction.showToast({ message: '本地视频打开失败，请检查文件格式与访问权限' });
    }
  }

  private async downloadSubtitle(item: SubtitleCandidate): Promise<void> {
    if (this.subtitleBusy) return;
    this.subtitleBusy = true;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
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

  private closeSubtitle(keepMenu: boolean = false): void {
    try { this.player.disableSubtitleTrack(); } catch (_e) {}
    try { this.player.native.command(['sub-remove']); } catch (_e) {}
    this.subtitlePath = '';
    this.subtitleLabel = '字幕';
    this.subtitleCandidates = [];
    this.subtitleUserDisabled = true;
    this.selectedSubtitleTrackId = 'off';
    if (!keepMenu) this.showSubtitleMenu = false;
    this.refreshTracks();
    promptAction.showToast({ message: '字幕已关闭' });
  }

  /** 字幕统一开关：关闭所有字幕，开启时恢复首条内嵌字幕或允许添加外挂字幕 */
  private setSubtitleEnabled(isOn: boolean): void {
    if (!isOn) {
      this.closeSubtitle(true);
      return;
    }
    this.subtitleUserDisabled = false;
    if (this.embeddedSubtitleTracks.length > 0) {
      this.selectMpvSubtitleTrack(this.embeddedSubtitleTracks[0]);
    } else {
      this.refreshTracks();
      promptAction.showToast({ message: '字幕已开启，可添加外挂字幕' });
    }
  }

  onBackPress(): boolean {
    if (this.showSkipSettings) {
      this.showSkipSettings = false;
      return true;
    }
    if (this.showSubtitleMenu || this.showAudioMenu) {
      this.showSubtitleMenu = false;
      this.showAudioMenu = false;
      return true;
    }
    if (this.showEpisodes) {
      this.showEpisodes = false;
      return true;
    }
    this.exitWithFloat();
    return true;
  }

  private async loadVideoSkipConfig(): Promise<void> {
    const seq: number = ++this.skipConfigSeq;
    const cfg: VideoSkipConfig = await loadSkipCfg(this.sourceKey, this.vodId, this.url, this.baseTitle);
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
    this.skipIntroSec = cfg.introSec;
    this.skipOutroSec = cfg.outroSec;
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
    const ok: boolean = await saveSkipCfg(this.sourceKey, this.vodId, this.url, this.baseTitle, cfg);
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
    this.skipIntroSec = sec > 0 ? sec : 0;
    if (this.videoSkipEnabled) { this.resetSkipFlags(); }
    this.saveVideoSkipConfig().catch((): void => {});
  }

  private setVideoOutroSec(sec: number): void {
    this.videoSkipOutroSec = sec;
    this.videoSkipOutroMin = Math.floor(sec / 60);
    this.videoSkipOutroSecPart = sec % 60;
    this.skipOutroSec = sec > 0 ? sec : 0;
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
    this.skipIntroSec = total > 0 ? total : 0;
    if (this.videoSkipEnabled) { this.resetSkipFlags(); }
    this.persistVideoSkipConfig(false).catch((): void => {});
  }

  private commitOutroTime(): void {
    const total: number = this.videoSkipOutroMin * 60 + this.videoSkipOutroSecPart;
    this.videoSkipOutroSec = total;
    this.skipOutroSec = total > 0 ? total : 0;
    if (this.videoSkipEnabled) { this.resetSkipFlags(); }
    this.persistVideoSkipConfig(false).catch((): void => {});
  }

  toggleVideoSkip(): void {
    this.videoSkipEnabled = !this.videoSkipEnabled;
    this.saveVideoSkipConfig().catch((): void => {});
  }

  private resetSkipFlags(): void {
    this.skipConfigSeq++;
    this.skipIntroDone = false;
    this.skipOutroDone = false;
    this.lastSkipSeekAt = 0;
  }

  private applySkipIntroOutro(seconds: number): void {
    if (!this.skipIntroOutro || this.currentDurationSec <= 0) { return; }
    const decision: SkipSeekDecision = decideSkipSeek(
      seconds, this.currentDurationSec, this.skipIntroOutro,
      this.skipIntroSec, this.skipOutroSec,
      this.skipIntroDone, this.skipOutroDone, this.lastSkipSeekAt, Date.now());
    if (decision.markIntroDone) { this.skipIntroDone = true; }
    if (decision.targetSec < 0) { return; }
    try {
      this.seekAbsolute(decision.targetSec);
      if (decision.kind === 'intro') { this.skipIntroDone = true; }
      if (decision.kind === 'outro') { this.skipOutroDone = true; }
      this.lastSkipSeekAt = Date.now();
    } catch (_e) {}
  }

  private formatTime(seconds: number): string {
    if (!Number.isFinite(seconds) || seconds < 0) { return '00:00'; }
    const total: number = Math.floor(seconds);
    const m: number = Math.floor(total / 60);
    const s: number = total % 60;
    return (m < 10 ? '0' : '') + m + ':' + (s < 10 ? '0' : '') + s;
  }

  private async applyOrientation(mode: 'system' | 'landscape' | 'portrait'): Promise<void> {
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      // 播放器方向切换只作用于当前窗口，不改写「设置-通用」的全局方向偏好
      await OrientationManager.applyWindowMode(ctx, mode);
    } catch (_e) {}
  }

  private toggleOrientation(): void {
    const modes: ('system' | 'portrait' | 'landscape')[] = ['portrait', 'landscape', 'system'];
    const next: 'system' | 'portrait' | 'landscape' = modes[(modes.indexOf(this.orientationMode) + 1) % modes.length];
    this.orientationMode = next;
    this.isLand = next === 'landscape';
    this.applyOrientation(next).catch((): void => {});
  }

  private toggleScreenLock(): void {
    this.screenLocked = !this.screenLocked;
    if (this.screenLocked) {
      this.showControls = false;
      this.showEpisodes = false;
      // 锁屏后锁屏按钮短暂展示后自动隐藏；再次点击屏幕重新显示解锁按钮
      this.showLockButtonAutoHide();
    } else {
      this.clearLockButtonTimer();
      this.lockButtonVisible = true;
      this.showControls = true;
    }
  }

  /** 锁屏态：显示解锁按钮并在 LOCK_BUTTON_AUTO_HIDE_MS 后自动隐藏 */
  private showLockButtonAutoHide(): void {
    this.lockButtonVisible = true;
    this.clearLockButtonTimer();
    this.lockHideTimerId = setTimeout((): void => {
      this.lockHideTimerId = -1;
      if (this.screenLocked) { this.lockButtonVisible = false; }
    }, LOCK_BUTTON_AUTO_HIDE_MS);
  }

  private clearLockButtonTimer(): void {
    if (this.lockHideTimerId !== -1) {
      clearTimeout(this.lockHideTimerId);
      this.lockHideTimerId = -1;
    }
  }

  private isPlayerPaused(): boolean {
    try {
      return this.player.native.getPropertyBool('pause');
    } catch (_e) {
      return !this.playing;
    }
  }

  /** mpv 的 seek 命令默认是相对定位，必须显式带 absolute，否则会跳到“当前位置 + 目标秒数”导致越界停播 */
  private seekAbsolute(seconds: number): void {
    if (!Number.isFinite(seconds)) { return; }
    let target: number = Math.max(0, seconds);
    if (this.currentDurationSec > 0) {
      target = Math.min(target, Math.max(0, this.currentDurationSec - 0.05));
    }
    try {
      this.player.native.command(['seek', String(target), 'absolute']);
      return;
    } catch (_e) {
      // 兜底走封装 API
    }
    try { this.player.seek(target); } catch (_e) {}
  }

  private resolveAppUid(): void {
    if (this.appUid >= 0) return;
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      this.appUid = info.appInfo.uid;
    } catch (_e) {}
  }

  private async readRxBytes(): Promise<number> {
    if (this.appUid >= 0) {
      try {
        return await statistics.getUidRxBytes(this.appUid);
      } catch (_e) {}
    }
    return await statistics.getAllRxBytes();
  }

  private updateSysTime(): void {
    const now: Date = new Date();
    const h: number = now.getHours();
    const m: number = now.getMinutes();
    const hStr: string = h < 10 ? '0' + h.toString() : h.toString();
    const mStr: string = m < 10 ? '0' + m.toString() : m.toString();
    this.sysTime = hStr + ':' + mStr;
  }

  private startNetSpeedTimer(): void {
    this.stopNetSpeedTimer();
    this.lastRxBytes = -1;
    this.lastNetReadAt = 0;
    this.netReadInFlight = false;
    this.resolveAppUid();
    this.updateSysTime();
    this.netTimerId = setInterval((): void => {
      if (this.disposed || this.netReadInFlight) { return; }
      this.netReadInFlight = true;
      this.updateSysTime();
      const now: number = Date.now();
      this.readRxBytes().then((total: number): void => {
        const elapsed: number = this.lastNetReadAt > 0 ? Math.max(0.2, (now - this.lastNetReadAt) / 1000) : 1;
        this.lastNetReadAt = now;
        if (this.lastRxBytes >= 0 && total >= this.lastRxBytes) {
          this.netSpeed = this.formatSpeed((total - this.lastRxBytes) / elapsed);
        }
        this.lastRxBytes = total;
        this.netReadInFlight = false;
      }).catch((): void => { this.netReadInFlight = false; });
    }, 1000);
  }

  private stopNetSpeedTimer(): void {
    if (this.netTimerId !== -1) {
      clearInterval(this.netTimerId);
      this.netTimerId = -1;
    }
  }

  private formatSpeed(bytesPerSec: number): string {
    if (bytesPerSec >= 1024 * 1024) {
      return (bytesPerSec / (1024 * 1024)).toFixed(1) + 'MB/s';
    } else if (bytesPerSec >= 1024) {
      return (bytesPerSec / 1024).toFixed(0) + 'KB/s';
    }
    return Math.round(bytesPerSec) + 'B/s';
  }

  private clearBufferOverlayTimer(): void {
    if (this.bufferOverlayTimerId !== -1) {
      clearTimeout(this.bufferOverlayTimerId);
      this.bufferOverlayTimerId = -1;
    }
  }

  /** 缓冲遮罩去抖：已出画面后 5s warmup 与 seek 后短暂 paused-for-cache 不弹全屏「缓存中」；
   *  首帧之前的起播阶段不受 warmup 抑制，保证点击播放后加载图标始终可见。 */
  private refreshBufferOverlay(): void {
    const now: number = Date.now();
    if (!this.buffering) {
      this.bufferingSince = -1;
      this.showBufferOverlay = false;
      this.clearBufferOverlayTimer();
      return;
    }
    // 起播 5 秒内 mpv 需要完成容器探测并攒 cache-pause-wait（4K 原画更久），
    // 此时闪遮罩会让人误以为「每次都重新缓存」；仅限已出画面后的二次缓冲。
    if (this.hasStarted && this.openStartedAt > 0 && now - this.openStartedAt < 5000) {
      this.bufferingSince = -1;
      this.showBufferOverlay = false;
      this.clearBufferOverlayTimer();
      return;
    }
    if (this.bufferingSince < 0) { this.bufferingSince = now; }
    const afterSeek: boolean = now - this.lastSeekAt < 1500;
    const threshold: number = afterSeek ? 1200 : 800;
    const elapsed: number = now - this.bufferingSince;
    if (elapsed >= threshold) {
      this.showBufferOverlay = true;
      this.clearBufferOverlayTimer();
      return;
    }
    if (this.bufferOverlayTimerId === -1) {
      this.bufferOverlayTimerId = setTimeout((): void => {
        this.bufferOverlayTimerId = -1;
        if (!this.disposed && this.buffering) { this.refreshBufferOverlay(); }
      }, threshold - elapsed + 20);
    }
  }

  private clearSeekBuffering(): void {
    this.seekBuffering = false;
    this.seekBufferTargetSec = -1;
    this.seekBufferingShownAt = 0;
    if (this.seekBufferingTimerId !== -1) {
      clearTimeout(this.seekBufferingTimerId);
      this.seekBufferingTimerId = -1;
    }
  }

  private beginSeekBuffering(targetSec: number): void {
    if (!this.seekBuffering) { this.seekBufferingShownAt = Date.now(); }
    this.seekBuffering = true;
    this.seekBufferTargetSec = targetSec;
    if (this.seekBufferingTimerId !== -1) { return; }
    this.seekBufferingTimerId = setTimeout((): void => {
      this.seekBufferingTimerId = -1;
      this.clearSeekBuffering();
    }, 15000);
  }

  private updateSeekBufferingTarget(targetSec: number): void {
    this.seekBufferTargetSec = targetSec;
  }

  private clearSeekDebounce(): void {
    if (this.seekDebounceTimerId !== -1) {
      clearTimeout(this.seekDebounceTimerId);
      this.seekDebounceTimerId = -1;
    }
  }

  private commitSeek(value: number, shouldResume: boolean): void {
    if (this.disposed) { return; }
    hilog.info(0x0001, 'MpvPlayerPage', 'commitSeek value=%{public}s resume=%{public}s', String(value), String(shouldResume));
    this.lastSeekAt = Date.now();
    this.isSeeking = false;
    this.progress.currentSec = value;
    this.progress.sliderSec = value;
    PlaybackClock.setPosition(value);
    if (this.url.length > 0) {
      this.seekAbsolute(value);
    }
    if (this.seekBuffering) {
      this.updateSeekBufferingTarget(value);
    } else {
      this.beginSeekBuffering(value);
    }
    if (shouldResume) {
      try { this.player.play(); } catch (_e) {}
      this.playing = true;
      // seek 是异步命令，延迟再确认一次暂停状态，确保松手后一定继续播放
      this.scheduleTimer((): void => {
        if (this.disposed) { return; }
        try {
          if (this.isPlayerPaused()) {
            this.player.play();
            this.playing = true;
          }
        } catch (_e) {}
      }, 220);
    }
    this.resumePlayAfterSeek = false;
  }

  private handleSeek(value: number, mode: SliderChangeMode): void {
    if (mode === SliderChangeMode.Begin) {
      this.clearSeekDebounce();
      this.lastSeekAt = Date.now();
      this.beginSeekBuffering(this.currentPositionSec);
      this.isSeeking = true;
      this.resumePlayAfterSeek = !this.isPlayerPaused();
      this.progress.sliderSec = value;
      return;
    }
    if (mode === SliderChangeMode.Moving) {
      this.updateSeekBufferingTarget(value);
      this.progress.currentSec = value;
      this.progress.sliderSec = value;
      PlaybackClock.setPosition(value);
      // 不依赖 End 一定回调：拖动停顿 220ms 后自动提交一次定位，End 到达则立即提交并取消兜底
      this.clearSeekDebounce();
      this.seekDebounceTimerId = setTimeout((): void => {
        this.seekDebounceTimerId = -1;
        if (this.disposed) { return; }
        const resume: boolean = this.isSeeking ? this.resumePlayAfterSeek : !this.isPlayerPaused();
        this.commitSeek(value, resume);
      }, 220);
      return;
    }
    // End / Click：立即提交最后一次拖动值
    this.clearSeekDebounce();
    const shouldResume: boolean = this.isSeeking ? this.resumePlayAfterSeek : !this.isPlayerPaused();
    this.commitSeek(value, shouldResume);
  }

  private togglePlay(): void {
    if (this.error.length > 0) { return; }
    try {
      if (this.playing) { this.player.pause(); } else { this.player.play(); }
    } catch (e) {
      this.showError((e as Error).message);
    }
  }

  private toggleResume(): void {
    if (this.resumeSec <= 0) {
      this.seekAbsolute(0);
      return;
    }
    if (this.hasResume) {
      this.seekAbsolute(0);
      this.hasResume = false;
    } else {
      this.seekAbsolute(this.resumeSec);
      this.hasResume = true;
    }
  }

  private openInputUrl(): void {
    const target: string = this.inputUrl.trim();
    if (target.length === 0) { return; }
    this.playRequestSeq++;
    this.url = target;
    // 手输 URL 与上一个源无关，必须清空 Referer/Cookie 等请求头，避免泄漏鉴权信息或被目标站拒绝
    this.headers = new Map<string, string>();
    this.error = '';
    this.hasResume = false;
    this.openMedia(this.url, this.headers);
  }

  /** 切集；auto=true 表示播完自动切集/媒体会话切集，解析瞬时失败时自动重解析一次 */
  private async openEpisode(index: number, auto: boolean = false): Promise<void> {
    if (index < 0 || index >= this.episodes.length) { return; }
    const seq: number = ++this.playRequestSeq;
    const ep: MpvEpisode = this.episodes[index];
    let playUrl: string = ep.url;
    let headers: Map<string, string> = this.headers;
    // 自动切集无人值守：单次解析遇到票根过期/上游抖动/预取被占用时直接停错误页，
    // 而手动点「重试」会重新解析所以往往能成功。自动切集给一次新鲜解析重试。
    const attempts: number = auto ? 2 : 1;
    let parseErr: string = '';
    if (this.sourceKey.length > 0 && this.flag.length > 0) {
      for (let attempt: number = 0; attempt < attempts; attempt++) {
        try {
          const task = attempt === 0
            ? SourceViewModel.getPlayContentWithPrefetch(this.sourceKey, this.flag, ep.url)
            : SourceViewModel.getPlayContent(this.sourceKey, this.flag, ep.url);
          const playInfo = await this.withParseTimeout(task);
          if (seq !== this.playRequestSeq || this.disposed) { return; }
          if (playInfo !== null && playInfo.url.length > 0) {
            playUrl = playInfo.url;
            headers = new Map<string, string>();
            playInfo.header.forEach((v: string, k: string): void => { headers.set(k, v); });
            parseErr = '';
            break;
          }
          parseErr = '解析播放地址为空';
        } catch (e) {
          if (seq !== this.playRequestSeq || this.disposed) { return; }
          parseErr = (e as Error).message;
        }
        if (attempt + 1 < attempts) {
          hilog.warn(0x0001, 'MpvPlayerPage', 'auto next parse failed, retry: ep=%{public}d attempt=%{public}d err=%{public}s',
            index, attempt + 1, parseErr);
          await new Promise<void>((resolve: () => void): void => { setTimeout((): void => { resolve(); }, 300); });
          if (seq !== this.playRequestSeq || this.disposed) { return; }
        }
      }
      if (parseErr.length > 0) {
        // 解析失败：切到目标集并关闭选集面板，重试时仍重试用户选中的这一集
        this.epIndex = index;
        this.title = this.baseTitle + ' · ' + ep.name;
        this.url = ep.url;
        this.showError('解析播放地址失败：' + parseErr);
        this.pendingError = '';
        this.clearErrorTimer();
        this.hasResume = false;
        this.resumeSec = 0;
        this.showEpisodes = false;
        this.autoRetryKey = '';
        this.probeRetryKey = '';
        this.stablePlaySince = 0;
        this.isSeeking = false;
        this.resumePlayAfterSeek = false;
        this.playing = false;
        this.actualPlaying = false;
        this.progress.currentSec = 0;
        this.progress.sliderSec = 0;
        this.currentPositionSec = 0;
        this.duration = 0;
        this.currentDurationSec = 0;
        try { this.player.stop(); } catch (_eStop) {}
        return;
      }
    }
    if (seq !== this.playRequestSeq || this.disposed) { return; }
    this.epIndex = index;
    this.title = this.baseTitle + ' · ' + ep.name;
    this.url = playUrl;
    this.headers = headers;
    this.error = '';
    this.pendingError = '';
    this.clearErrorTimer();
    this.hasResume = false;
    this.resumeSec = 0;
    this.showEpisodes = false;
    this.autoRetryKey = '';
    this.probeRetryKey = '';
    this.stablePlaySince = 0;
    this.pipCropDetected = false;
    this.videoDisplayAspect = 0;
    this.openMedia(this.url, this.headers);
  }

  private cycleSpeed(): void {
    const idx: number = this.speedOptions.findIndex((v: number): boolean => Math.abs(v - this.speed) < 0.01);
    const next: number = this.speedOptions[(idx + 1) % this.speedOptions.length];
    this.speed = next;
    try { this.player.setSpeed(next); } catch (_e) {}
  }

  private setSpeed(value: number): void {
    this.speed = value;
    this.showSpeedMenu = false;
    try { this.player.setSpeed(value); } catch (_e) {}
  }

  /** 长按临时 2x 倍速：按下记录当前速度并切到 2x，松开/取消恢复 */
  private onLongPressStart(): void {
    if (this.screenLocked) { return; }
    if (this.panAxis !== '') { return; }
    if (this.error.length > 0 || !this.playing) { return; }
    this.longPressActive = true;
    this.speedBeforeLongPress = this.speed > 0 ? this.speed : 1.0;
    this.speed = 2.0;
    try { this.player.setSpeed(2.0); } catch (_e) {}
    hilog.info(0x0001, 'MpvPlayerPage', 'long press 2x start, prev=%{public}s', this.speedBeforeLongPress.toFixed(1));
    this.showGestureFeedback('2.0X 倍速');
  }

  private onLongPressEnd(): void {
    if (!this.longPressActive) { return; }
    this.longPressActive = false;
    this.lastLongPressEndTime = Date.now();
    const restore: number = this.speedBeforeLongPress > 0 ? this.speedBeforeLongPress : 1.0;
    this.speed = restore;
    try { this.player.setSpeed(restore); } catch (_e) {}
    hilog.info(0x0001, 'MpvPlayerPage', 'long press 2x end, restore=%{public}s', restore.toFixed(1));
    this.showGestureFeedback('x' + restore.toFixed(1));
  }

  private cycleScale(): void {
    this.scaleMode = (this.scaleMode + 1) % this.scaleNames.length;
    try {
      // 画面尺寸由 XComponent 布局决定（videoBoxW/H），这里同步 mpv 属性避免内部再次按 surface 比例缩放
      if (this.scaleMode === 0) {
        this.player.native.setProperty('keepaspect-window', true);
        this.player.native.setProperty('video-zoom', 0);
      } else if (this.scaleMode === 1) {
        this.player.native.setProperty('keepaspect-window', false);
        this.player.native.setProperty('video-zoom', 0);
      } else {
        this.player.native.setProperty('keepaspect-window', true);
        this.player.native.setProperty('video-zoom', 0);
      }
    } catch (_e) {}
    hilog.info(0x0001, 'MpvPlayerPage', 'scale mode=%{public}s box=%{public}dx%{public}d',
      this.scaleNames[this.scaleMode], this.videoBoxW(), this.videoBoxH());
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
    return this.episodes.map((ep: MpvEpisode): string => ep.name);
  }

  episodesSubtitle(): string {
    return '共' + this.episodes.length + '集';
  }

  private landscapeLayout(): boolean {
    if (this.containerW > 0 && this.containerH > 0) {
      return this.containerW > this.containerH;
    }
    return this.isLand;
  }

  private videoAspect(): number {
    if (this.videoDisplayAspect > 0) {
      return this.videoDisplayAspect;
    }
    if (this.pipVideoWidth > 0 && this.pipVideoHeight > 0) {
      return this.pipVideoWidth / this.pipVideoHeight;
    }
    return 16 / 9;
  }

  /**
   * 画面层尺寸，与 AVPlayer 的「默认/拉伸/平铺」完全对齐：
   * 直接改 XComponent 宽高并同步 ohos-surface-size，mpv 才会真正重排画面；
   * 之前只改 keepaspect-window/video-zoom 而 surface 始终按视频比例Letterbox，导致拉伸/平铺无效。
   */
  private videoBoxW(): number {
    const cw: number = this.containerW;
    const ch: number = this.containerH;
    if (cw <= 0 || ch <= 0) { return 0; }
    if (this.scaleMode === 1) { return cw; }
    const ar: number = this.videoAspect();
    const cr: number = cw / ch;
    if (this.scaleMode === 2) {
      return ar > cr ? ch * ar : cw;
    }
    return ar > cr ? cw : ch * ar;
  }

  private videoBoxH(): number {
    const cw: number = this.containerW;
    const ch: number = this.containerH;
    if (cw <= 0 || ch <= 0) { return 0; }
    if (this.scaleMode === 1) { return ch; }
    const ar: number = this.videoAspect();
    const cr: number = cw / ch;
    if (this.scaleMode === 2) {
      return ar > cr ? ch : cw / ar;
    }
    return ar > cr ? cw / ar : ch;
  }

  @Builder
  ControlChip(text: string, active: boolean, action: () => void) {
    Button(text)
      .fontSize(14)
      .fontColor(active ? $r('app.color.media_focus') : $r('app.color.media_text'))
      .height(34)
      .padding({ left: 11, right: 11 })
      .backgroundColor($r('app.color.media_border'))
      .borderRadius(999)
      .border({ width: 1, color: active ? $r('app.color.media_focus') : $r('app.color.media_border_light') })
      .margin({ left: 7 })
      .onClick(action)
  }

  /** 顶栏主标题只取片名，分集名放到副标题行，与系统 AVPlayer 顶栏结构一致 */
  private topBarTitle(): string {
    return this.baseTitle.length > 0 ? this.baseTitle : this.title;
  }

  /** 顶栏副标题：提取 this.title 中追加的 " · 分集名"，避免与主标题重复 */
  private topBarSubtitle(): string {
    const prefix: string = this.baseTitle + ' · ';
    if (this.baseTitle.length > 0 && this.title.startsWith(prefix)) {
      return this.title.substring(prefix.length);
    }
    return '';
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
      PageNav({ hideTitleBar: true, showBack: false }) {
        Stack({ alignContent: Alignment.Center }) {
          if (this.url.length > 0 && this.error.length === 0) {
            XComponent({
              id: 'mpv_pip_surface',
              type: XComponentType.SURFACE,
              controller: this.pipXcController
            })
              .onLoad((): void => {
                this.attachStartedAt = Date.now();
                try {
                  this.player.native.attachSurface(this.pipXcController.getXComponentSurfaceId());
                } catch (_e) {}
              })
              .width(this.videoBoxW() > 0 ? this.videoBoxW() : '100%')
              .height(this.videoBoxH() > 0 ? this.videoBoxH() : '100%')
              .onAreaChange((_o: Area, n: Area): void => {
                const wPx: number = Math.round(vp2px(n.width as number));
                const hPx: number = Math.round(vp2px(n.height as number));
                if (wPx > 0 && hPx > 0 && (wPx !== this.lastSurfaceW || hPx !== this.lastSurfaceH)) {
                  this.lastSurfaceW = wPx;
                  this.lastSurfaceH = hPx;
                  if (this.surfaceTimerId !== -1) { clearTimeout(this.surfaceTimerId); }
                  this.surfaceTimerId = setTimeout((): void => {
                    this.surfaceTimerId = -1;
                    if (this.disposed) { return; }
                    try {
                      this.player.native.setProperty('ohos-surface-size', `${wPx}x${hPx}`);
                      hilog.info(0x0001, 'MpvPlayerPage', 'xcomponent area %{public}dx%{public}d px', wPx, hPx);
                    } catch (_e) {}
                  }, 100);
                }
              })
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
                playbackSpeed: this.speed
              })
                .width('100%')
                .height('100%')
            }
          } else if (this.url.length > 0) {
            PlayerErrorState({
              title: 'mpv 播放失败',
              message: this.error,
              primaryText: '重试',
              secondaryText: '用系统内核播放',
              tertiaryText: '搜索同名影片',
              onPrimary: (): void => { this.retryMpvPlayback(true).catch((): void => {}); },
              onSecondary: (): void => this.fallbackToSystemPlayer(),
              onTertiary: (): void => this.searchCurrentMovie()
            })
          } else {
            Column({ space: 12 }) {
              Text('mpv 播放器')
                .fontSize(18)
                .fontColor($r('app.color.media_text'))
              TextInput({ placeholder: '输入视频地址（http/https/file）', text: this.inputUrl })
                .width('88%')
                .height(44)
                .backgroundColor($r('app.color.media_border'))
                .fontColor($r('app.color.media_text'))
                .placeholderColor($r('app.color.media_text_secondary'))
                .onChange((value: string): void => { this.inputUrl = value; })
              Text('播放')
                .fontSize(16)
                .fontColor($r('app.color.media_text'))
                .padding({ left: 28, right: 28, top: 10, bottom: 10 })
                .borderRadius(8)
                .backgroundColor(Palette.accentFill())
                .onClick(() => this.openInputUrl())
              Text('浏览本地文件')
                .fontSize(14)
                .fontColor($r('app.color.media_text'))
                .padding({ left: 20, right: 20, top: 10, bottom: 10 })
                .borderRadius(8)
                .backgroundColor($r('app.color.media_overlay'))
                .border({ width: 1, color: $r('app.color.media_text_tertiary') })
                .onClick(() => this.browseLocalVideo())
            }
            .width('100%')
            .height('100%')
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          }

          // 拉起至起播前（mpv 首帧未出）显示封面，避免黑屏；与 AVPlayer 播放器一致
          if (!this.hasStarted && this.url.length > 0 && this.error.length === 0 && (this.coverPixel !== null || this.pic.length > 0)) {
            if (this.coverPixel !== null) {
              Image(this.coverPixel)
                .width('100%')
                .height('100%')
                .objectFit(ImageFit.Cover)
                .opacity(0.45)
                .hitTestBehavior(HitTestMode.None)
            } else {
              Image(this.pic)
                .width('100%')
                .height('100%')
                .objectFit(ImageFit.Cover)
                .opacity(0.45)
                .syncLoad(true)
                .hitTestBehavior(HitTestMode.None)
            }
          }

          // 起播首帧之前（含解析与 open 阶段）持续显示加载图标，避免 5s warmup 抑制导致短暂无反馈
          if ((this.showBufferOverlay || this.seekBuffering || (this.playing && !this.hasStarted))
            && this.url.length > 0 && this.error.length === 0) {
            Column({ space: 10 }) {
              LoadingProgress()
                .width(44)
                .height(44)
                .color($r('app.color.media_text'))
              Text('缓存中…')
                .fontSize(14)
                .fontColor($r('app.color.media_text'))
                .fontWeight(FontWeight.Medium)
            }
            .padding({ left: 28, right: 28, top: 20, bottom: 20 })
            .borderRadius(16)
            .backgroundColor($r('app.color.media_gradient_start'))
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .hitTestBehavior(HitTestMode.None)
            .zIndex(5)
          }

          if (this.showControls && !this.screenLocked && !this.showSpeedMenu && !this.showSubtitleMenu && !this.showAudioMenu && !this.showAudioEffectMenu && !this.showDelayMenu && !this.showInfoPanel && !this.showAbLoopMenu && !this.showLoopMenu && !this.showSkipSettings && !(this.useSidePanel() && this.showEpisodes) && this.url.length > 0 && this.error.length === 0) {
            Column() {
              // 顶部栏：与系统 AVPlayer 共用 PlayerTopBar，信息综合并按宽窄屏避让
              PlayerTopBar({
                title: this.topBarTitle(),
                subtitle: this.topBarSubtitle(),
                videoWidth: this.videoWidth,
                videoHeight: this.videoHeight,
                engineTag: 'mpv',
                wide: isWide(this.bp),
                showNetSpeed: this.showNetSpeed,
                netSpeed: this.netSpeed,
                sysTime: this.sysTime,
                danmakuOn: this.danmakuEnabled,
                orientationMode: this.orientationMode,
                isDark: this.isDark,
                leftInset: this.leftInset,
                rightInset: this.rightInset,
                topInset: this.topInset,
                onBack: (): void => { this.exitWithFloat(); },
                onToggleDanmaku: (): void => { this.toggleDanmaku(); },
                onToggleOrientation: (): void => { this.toggleOrientation(); },
                onCastAppear: (): void => {
                  this.castPickerOpen = true;
                  this.showControls = true;
                },
                onCastDisappear: (): void => { this.castPickerOpen = false; }
              })

              Blank()

              Column() {
                MpvProgressControl({
                  progress: this.progress,
                  durationSec: this.duration,
                  onSeek: (value: number, mode: SliderChangeMode): void => {
                    this.handleSeek(value, mode);
                  }
                })
                  .enabled(!this.hasAnyPopup())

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
                        .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                        .onClick(() => this.toggleResume())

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
                        .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                        .onClick(() => { this.showEpisodes = !this.showEpisodes; })

                      Text('x' + this.speed.toFixed(1))
                        .fontSize(14)
                        .fontColor($r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                        .onClick(() => { this.showSpeedMenu = true; })

                      // 竖屏也保留「音效」「信息」入口，避免窄屏下只能在横屏使用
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
                        .onClick(() => this.openAudioEffectMenu())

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
                      Text(this.scaleNames[this.scaleMode])
                        .fontSize(14)
                        .fontColor($r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                        .onClick(() => this.cycleScale())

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
                        .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                        .onClick(() => { this.showSkipSettings = !this.showSkipSettings; })

                      Text((this.audioDelaySec !== 0 || this.subDelaySec !== 0) ? '延迟·已调' : '延迟')
                        .fontSize(14)
                        .fontColor(this.audioDelaySec !== 0 || this.subDelaySec !== 0 ? Palette.accent() : $r('app.color.media_text'))
                        .height(44)
                        .padding({ left: 12, right: 12 })
                        .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: this.audioDelaySec !== 0 || this.subDelaySec !== 0 ? Palette.accent() : $r('app.color.media_text_tertiary') })
                        .margin({ left: 8 })
                        .stateStyles({ pressed: { opacity: 0.6 } })
                        .onClick(() => this.openDelayMenu())

                      Text('截图')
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
                        .onClick(() => this.takeScreenshot(false))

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
                .margin({ bottom: this.isLand ? 0 : 6 })

              }
              .width('100%')
              .padding({ left: 16 + this.leftInset, right: 16 + this.rightInset, top: 16,
                bottom: this.isLand ? 4 + this.bottomInset : 18 + this.bottomInset })
              // 沉浸光感：底栏渐变蒙层（底部压暗 -> 向上渐隐透明），全宽铺满延展内容空间
              .linearGradient({
                direction: GradientDirection.Top,
                colors: [[$r('app.color.media_scrim'), 0.0], [$r('app.color.media_overlay'), 0.55], [$r('app.color.transparent'), 1.0]]
              })
            }
            .width('100%')
            .height('100%')
            .justifyContent(FlexAlign.SpaceBetween)
          }

          // 屏幕中央悬浮播控：播放/暂停、上一集、下一集（仅图标，跟随控制栏显隐，锁屏时隐藏）
          if (this.showControls && !this.screenLocked && !this.showEpisodes && !this.showSpeedMenu && !this.showSubtitleMenu && !this.showAudioMenu && !this.showAudioEffectMenu && !this.showDelayMenu && !this.showInfoPanel && !this.showAbLoopMenu && !this.showLoopMenu && !this.showSkipSettings && this.url.length > 0 && this.error.length === 0) {
            Row({ space: 24 }) {
              Button() {
                SymbolGlyph($r('sys.symbol.backward_end_fill'))
                  .fontSize(24)
                  .fontColor([$r('app.color.media_text')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(52).height(52).padding(0).borderRadius(999)
              .backgroundColor($r('app.color.media_overlay'))
              .accessibilityDescription('上一集')
              .accessibilityRole(AccessibilityRoleType.BUTTON)
              .onClick(() => this.openEpisode(this.epIndex - 1))

              Button() {
                SymbolGlyph(this.playing ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'))
                  .fontSize(30)
                  .fontColor([$r('app.color.media_text')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(64).height(64).padding(0).borderRadius(32)
              .backgroundColor($r('app.color.media_gradient_start'))
              .accessibilityDescription(this.playing ? '暂停' : '播放')
              .accessibilityRole(AccessibilityRoleType.BUTTON)
              .onClick(() => this.togglePlay())

              Button() {
                SymbolGlyph($r('sys.symbol.forward_end_fill'))
                  .fontSize(24)
                  .fontColor([$r('app.color.media_text')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(52).height(52).padding(0).borderRadius(999)
              .backgroundColor($r('app.color.media_overlay'))
              .accessibilityDescription('下一集')
              .accessibilityRole(AccessibilityRoleType.BUTTON)
              .onClick(() => this.openEpisode(this.epIndex + 1))
            }
            .zIndex(20)
          }

          // 锁屏按钮：垂直居中、贴屏幕最右侧（未锁屏随播控一并显隐；锁屏时 5 秒自动隐藏，再点屏幕重新显示）
          if ((!this.screenLocked && this.showControls) || (this.screenLocked && this.lockButtonVisible)) {
            Stack() {
              Button() {
                SymbolGlyph(this.screenLocked ? $r('sys.symbol.lock') : $r('sys.symbol.lock_open'))
                  .fontSize(20)
                  .fontColor([$r('app.color.media_text')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .width(48).height(48).padding(0).borderRadius(24)
              .responseRegion({ x: 0, y: 0, width: '100%', height: '100%' })
              .backgroundColor($r('app.color.media_overlay'))
              .accessibilityDescription(this.screenLocked ? '解锁屏幕' : '锁定屏幕')
              .accessibilityRole(AccessibilityRoleType.BUTTON)
              .onClick(() => this.toggleScreenLock())
            }
            .width('100%')
            .height('100%')
            .padding({ right: this.landscapeLayout() ? this.rightInset + 24 : 12 })
            .alignContent(Alignment.End)
            .hitTestBehavior(HitTestMode.Transparent)
            .zIndex(30)
          }

            BottomSheet({
              show: this.showEpisodes && !this.useSidePanel() && this.episodes.length > 0,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: '选集',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showEpisodes = false; }
            }) {
              Column() {
                Grid() {
                  LazyForEach(this.episodeDS, (ep: MpvEpisode, index: number): void => {
                    GridItem() {
                      Text(ep.name)
                        .fontSize(12)
                        .fontColor(index === this.epIndex ? Palette.accent() : $r('app.color.media_text'))
                        .backgroundColor($r('app.color.media_overlay'))
                        .borderRadius(4)
                        .border({ width: 1, color: index === this.epIndex ? Palette.accent() : $r('app.color.media_overlay') })
                        .padding({ top: 6, bottom: 6, left: 4, right: 4 })
                        .width('100%')
                        .textAlign(TextAlign.Center)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .stateStyles({ pressed: { opacity: 0.6 } })
                        .onClick(() => {
                          this.showEpisodes = false;
                          this.openEpisode(index);
                        })
                    }
                  }, (ep: MpvEpisode, index: number): string => 'ep' + ep.name + index)
                }
                .columnsTemplate('1fr 1fr 1fr 1fr')
                .columnsGap(6)
                .rowsGap(6)
                .width('100%')
                .constraintSize({ maxHeight: 320 })
                .scrollBar(BarState.Off)
              }
              .width('100%')
            }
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
                ForEach(this.speedOptions, (speed: number): void => {
                  Text('x' + speed.toFixed(1))
                    .fontSize(16)
                    .fontColor(Math.abs(speed - this.speed) < 0.01 ? Palette.accent() : $r('app.color.media_text'))
                    .width('100%')
                    .height(44)
                    .textAlign(TextAlign.Center)
                    .borderRadius(16)
                    .backgroundColor($r('app.color.media_overlay'))
                    .border({ width: 1, color: Math.abs(speed - this.speed) < 0.01 ? Palette.accent() : $r('app.color.media_border') })
                    .maxLines(1)
                    .stateStyles({ pressed: { opacity: 0.6 } })
                    .onClick(() => this.setSpeed(speed))
                }, (speed: number): string => 'mpv-speed' + speed)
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
                      .stateStyles({ pressed: { opacity: 0.6 } })
                      .onClick(() => this.selectMpvAudioTrack(item))
                  }, (item: PlayerTrackOption): string => 'mpvaudio-' + item.id + '-' + (item.selected ? '1' : '0'))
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
                  .stateStyles({ pressed: { opacity: 0.6 } })
                  .onClick(() => this.setSubtitleEnabled(this.subtitleUserDisabled))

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
                      .stateStyles({ pressed: { opacity: 0.6 } })
                      .onClick(() => this.selectMpvSubtitleTrack(item))
                  }, (item: PlayerTrackOption): string => 'mpvsub-' + item.id + '-' + (item.selected ? '1' : '0'))
                } else {
                  Text('未检测到影片内嵌字幕').fontSize(12).fontColor($r('app.color.media_text_secondary'))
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
                  .stateStyles({ pressed: { opacity: 0.6 } })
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
                  .stateStyles({ pressed: { opacity: 0.6 } })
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
                  }, (item: SubtitleCandidate): string => 'mpvsub' + item.id)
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
                      }, (sec: number): string => 'mpv-intro' + sec)
                    }
                    .width('100%')
                    .justifyContent(this.landscapeLayout() ? FlexAlign.Center : FlexAlign.Start)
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
                    .justifyContent(this.landscapeLayout() ? FlexAlign.Center : FlexAlign.Start)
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
                      }, (sec: number): string => 'mpv-outro' + sec)
                    }
                    .width('100%')
                    .justifyContent(this.landscapeLayout() ? FlexAlign.Center : FlexAlign.Start)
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
                    .justifyContent(this.landscapeLayout() ? FlexAlign.Center : FlexAlign.Start)
                    .margin({ top: 8 })

                    Text('本剧所有集共用此设置，已落盘')
                      .fontSize(12)
                      .fontColor($r('app.color.media_text_secondary'))
                      .margin({ top: 14 })
              }
              .width('100%')
            }
            BottomSheet({
              show: this.showAudioEffectMenu,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: 'mpv 独立音效',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showAudioEffectMenu = false; }
            }) {
              Column({ space: 8 }) {
                Scroll() {
                  Row({ space: 6 }) {
                    ForEach(MPV_PRESETS, (preset: string): void => {
                      Text(preset)
                        .fontSize(13)
                        .fontColor(preset === this.audioEffectPreset ? Palette.accent() : $r('app.color.media_text'))
                        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                        .borderRadius(999)
                        .backgroundColor($r('app.color.media_overlay'))
                        .border({ width: 1, color: preset === this.audioEffectPreset ? Palette.accent() : $r('app.color.media_border') })
                        .onClick(() => this.selectAudioEffectPreset(preset))
                    }, (preset: string): string => 'mpv-eq-preset-' + preset)
                  }
                }
                .scrollable(ScrollDirection.Horizontal)
                .scrollBar(BarState.Off)
                .width('100%')
                .margin({ top: 4, bottom: 8 })

                ForEach(MPV_EQ_FREQS, (freq: number, idx: number): void => {
                  Row({ space: 10 }) {
                    Text(freq >= 1000 ? (freq / 1000).toFixed(0) + 'k' : String(freq))
                      .fontSize(12)
                      .fontColor($r('app.color.media_text_secondary'))
                      .width(36)
                    Slider({
                      value: this.eqGains[idx],
                      min: -12,
                      max: 12,
                      step: 0.5,
                      style: SliderStyle.OutSet
                    })
                      .layoutWeight(1)
                      .selectedColor(Palette.accentFill())
                      .trackColor($r('app.color.media_border'))
                      .onChange((value: number, mode: SliderChangeMode): void => {
                        if (mode === SliderChangeMode.Moving || mode === SliderChangeMode.End) {
                          this.setEqGain(idx, value);
                        }
                      })
                    Text((this.eqGains[idx] >= 0 ? '+' : '') + this.eqGains[idx].toFixed(1) + 'dB')
                      .fontSize(12)
                      .fontColor($r('app.color.media_text'))
                      .width(52)
                      .textAlign(TextAlign.End)
                  }
                  .width('100%')
                  .height(34)
                }, (freq: number): string => 'mpv-eq-band-' + freq)

                Text('由 mpv 原生音频滤镜实时处理；系统音效仅对系统内核生效')
                  .fontSize(12)
                  .fontColor($r('app.color.media_text_secondary'))
                  .margin({ top: 8 })
              }
              .width('100%')
            }
            BottomSheet({
              show: this.showDelayMenu,
              sidePanel: this.useSidePanel(),
              panelWidth: this.rightDockWidth(),
              title: '音画 / 字幕延迟',
              sheetHeight: 0,
              mediaStyle: true,
              onClose: () => { this.showDelayMenu = false; }
            }) {
              Column({ space: 10 }) {
                Row() {
                  Text('音频延迟').fontSize(14).fontColor($r('app.color.media_text'))
                  Text((this.audioDelaySec >= 0 ? '+' : '') + this.audioDelaySec.toFixed(1) + 's')
                    .fontSize(14).fontColor(Palette.accent())
                }
                .width('100%').justifyContent(FlexAlign.SpaceBetween)
                Slider({ value: this.audioDelaySec, min: -5, max: 5, step: 0.1, style: SliderStyle.OutSet })
                  .width('100%').selectedColor(Palette.accentFill()).trackColor($r('app.color.media_border'))
                  .onChange((value: number, mode: SliderChangeMode): void => {
                    if (mode === SliderChangeMode.Moving || mode === SliderChangeMode.End) { this.setAudioDelay(value); }
                  })
                Row({ space: 8 }) {
                  Text('−0.1s').fontSize(12).fontColor($r('app.color.media_text'))
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 }).borderRadius(999)
                    .backgroundColor($r('app.color.media_overlay'))
                    .onClick(() => this.setAudioDelay(this.audioDelaySec - 0.1))
                  Text('+0.1s').fontSize(12).fontColor($r('app.color.media_text'))
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 }).borderRadius(999)
                    .backgroundColor($r('app.color.media_overlay'))
                    .onClick(() => this.setAudioDelay(this.audioDelaySec + 0.1))
                }
                .width('100%')

                Row() {
                  Text('字幕延迟').fontSize(14).fontColor($r('app.color.media_text'))
                  Text((this.subDelaySec >= 0 ? '+' : '') + this.subDelaySec.toFixed(1) + 's')
                    .fontSize(14).fontColor(Palette.accent())
                }
                .width('100%').justifyContent(FlexAlign.SpaceBetween)
                Slider({ value: this.subDelaySec, min: -5, max: 5, step: 0.1, style: SliderStyle.OutSet })
                  .width('100%').selectedColor(Palette.accentFill()).trackColor($r('app.color.media_border'))
                  .onChange((value: number, mode: SliderChangeMode): void => {
                    if (mode === SliderChangeMode.Moving || mode === SliderChangeMode.End) { this.setSubDelay(value); }
                  })
                Row({ space: 8 }) {
                  Text('−0.1s').fontSize(12).fontColor($r('app.color.media_text'))
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 }).borderRadius(999)
                    .backgroundColor($r('app.color.media_overlay'))
                    .onClick(() => this.setSubDelay(this.subDelaySec - 0.1))
                  Text('+0.1s').fontSize(12).fontColor($r('app.color.media_text'))
                    .padding({ left: 10, right: 10, top: 4, bottom: 4 }).borderRadius(999)
                    .backgroundColor($r('app.color.media_overlay'))
                    .onClick(() => this.setSubDelay(this.subDelaySec + 0.1))
                }
                .width('100%')

                Row() {
                  Text('字幕样式').fontSize(14).fontColor($r('app.color.media_text'))
                  Text(this.subStyleLabel()).fontSize(14).fontColor(Palette.accent())
                }
                .width('100%')
                .justifyContent(FlexAlign.SpaceBetween)
                .padding({ left: 12, right: 12, top: 10, bottom: 10 })
                .borderRadius(12)
                .backgroundColor($r('app.color.media_overlay'))
                .onClick(() => this.cycleSubStyle())

                Text('重置为 0')
                  .fontSize(14)
                  .fontColor($r('app.color.media_text'))
                  .width('100%')
                  .height(44)
                  .textAlign(TextAlign.Center)
                  .borderRadius(16)
                  .backgroundColor($r('app.color.media_overlay'))
                  .border({ width: 1, color: $r('app.color.media_border') })
                  .onClick(() => this.resetDelays())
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
                Text(this.playbackInfoText)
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
                  .onClick(() => this.refreshPlaybackInfo())
                Row({ space: 8 }) {
                  Text('画面截图')
                    .fontSize(14)
                    .fontColor($r('app.color.media_text'))
                    .height(44)
                    .layoutWeight(1)
                    .textAlign(TextAlign.Center)
                    .borderRadius(16)
                    .backgroundColor($r('app.color.media_overlay'))
                    .border({ width: 1, color: $r('app.color.media_border') })
                    .stateStyles({ pressed: { opacity: 0.6 } })
                    .onClick(() => this.takeScreenshot(false))
                  Text('含字幕截图')
                    .fontSize(14)
                    .fontColor($r('app.color.media_text'))
                    .height(44)
                    .layoutWeight(1)
                    .textAlign(TextAlign.Center)
                    .borderRadius(16)
                    .backgroundColor($r('app.color.media_overlay'))
                    .border({ width: 1, color: $r('app.color.media_border') })
                    .stateStyles({ pressed: { opacity: 0.6 } })
                    .onClick(() => this.takeScreenshot(true))
                }
                .width('100%')
                if (this.screenshotPaths.length > 0) {
                  Text('最近截图（' + this.screenshotPaths.length + '）· 点击查看')
                    .fontSize(14)
                    .fontColor(Palette.accent())
                    .width('100%')
                    .height(44)
                    .textAlign(TextAlign.Center)
                    .borderRadius(16)
                    .backgroundColor($r('app.color.media_overlay'))
                    .stateStyles({ pressed: { opacity: 0.6 } })
                    .onClick(() => this.openScreenshotPreview(this.screenshotPaths.length - 1))
                }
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
                Text(`当前 ${this.formatTime(this.currentPositionSec)} · A ${this.abLoopA > 0 ? this.formatTime(this.abLoopA) : '未设'} · B ${this.abLoopB > 0 ? this.formatTime(this.abLoopB) : '未设'}`)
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
                  ForEach([0, 1, 3, 5], (cnt: number): void => {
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
                  }, (cnt: number): string => 'abcount' + cnt)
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
                ForEach(['不循环', '单集循环', '列表循环'], (mode: string): void => {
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
                }, (mode: string): string => 'loop-' + mode)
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
                Text('随机播放在本集结束后生效，不影响手动选集')
                  .fontSize(12)
                  .fontColor($r('app.color.media_text_muted'))
                  .width('100%')
              }
              .width('100%')
            }
          if (this.useSidePanel() && this.showEpisodes && this.episodes.length > 0) {
            Row() {
              Row()
                .layoutWeight(1)
                .height('100%')
                .onClick(() => { this.showEpisodes = false; })
              EpisodeSidePanel({
                title: this.title,
                subtitle: this.episodesSubtitle(),
                names: this.episodeNames(),
                selectedIndex: this.epIndex,
                onSelect: (index: number): void => {
                  this.showEpisodes = false;
                  this.openEpisode(index);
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
          // 手势反馈 HUD（亮度/音量）
          if (this.showGestureHud) {
            Column() {
              Text(this.gestureHudText)
                .fontSize(16)
                .fontColor($r('app.color.media_text'))
            }
            .padding({ left: 22, right: 22, top: 12, bottom: 12 })
            .backgroundColor($r('app.color.media_overlay_strong'))
            .borderRadius(16)
            .zIndex(90)
          }

          // 最近截图全屏预览：与播放控制栏同层并置于最上层，点击图片或「关闭」退出，支持左右切换
          if (this.screenshotPreviewPixel !== null) {
            Column() {
              Image(this.screenshotPreviewPixel as image.PixelMap)
                .objectFit(ImageFit.Contain)
                .width('100%')
                .layoutWeight(1)
                .onClick(() => this.closeScreenshotPreview())
              Row({ space: 12 }) {
                if (this.screenshotPreviewIndex > 0) {
                  Text('上一张')
                    .fontSize(14)
                    .fontColor($r('app.color.media_text'))
                    .height(40)
                    .padding({ left: 16, right: 16 })
                    .borderRadius(20)
                    .backgroundColor($r('app.color.media_overlay'))
                    .onClick(() => this.openScreenshotPreview(this.screenshotPreviewIndex - 1))
                }
                Text((this.screenshotPreviewIndex + 1) + ' / ' + this.screenshotPaths.length)
                  .fontSize(13)
                  .fontColor($r('app.color.media_text_secondary'))
                if (this.screenshotPreviewIndex < this.screenshotPaths.length - 1) {
                  Text('下一张')
                    .fontSize(14)
                    .fontColor($r('app.color.media_text'))
                    .height(40)
                    .padding({ left: 16, right: 16 })
                    .borderRadius(20)
                    .backgroundColor($r('app.color.media_overlay'))
                    .onClick(() => this.openScreenshotPreview(this.screenshotPreviewIndex + 1))
                }
                Text('关闭')
                  .fontSize(14)
                  .fontColor($r('app.color.media_text'))
                  .height(40)
                  .padding({ left: 16, right: 16 })
                  .borderRadius(20)
                  .backgroundColor($r('app.color.media_overlay'))
                  .onClick(() => this.closeScreenshotPreview())
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
              .padding({ left: 16, right: 16, bottom: 24 + this.bottomInset })
            }
            .width('100%')
            .height('100%')
            .backgroundColor($r('app.color.media_background'))
            .zIndex(1200)
          }
        }
        .clip(true)
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.media_background'))
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END])
        .onAreaChange((_o: Area, n: Area): void => {
          const w: number = n.width as number;
          const h: number = n.height as number;
          if (w > 0 && h > 0) {
            this.containerW = w;
            this.containerH = h;
            const land: boolean = w > h;
            if (this.isLand !== land) {
              this.isLand = land;
            }
            hilog.info(0x0001, 'MpvPlayerPage', 'root area %{public}sx%{public}s isLand=%{public}s', `${w}`, `${h}`, `${this.isLand}`);
          }
        })
        .onClick(() => {
          if (this.longPressActive || Date.now() - this.lastLongPressEndTime < 300) { return; }
          // 滑动手势进行中或刚结束 300ms 内忽略单击（Parallel 模式下 Tap 在抬手时仍可能触发）
          if (this.panAxis !== '' || Date.now() - this.lastPanEndTime < 300) { return; }
          if (this.castPickerOpen) { return; }
          if (this.showSpeedMenu || this.showSubtitleMenu || this.showAudioMenu
            || this.showAudioEffectMenu || this.showDelayMenu || this.showInfoPanel
            || this.showAbLoopMenu || this.showLoopMenu
            || this.showSkipSettings) {
            this.closeAllToolSheets();
            return;
          }
          if (this.screenLocked) {
            // 锁屏时点屏幕只重新显示解锁按钮（自动隐藏后恢复），不唤起其他播控
            this.showLockButtonAutoHide();
            return;
          }
          this.showControls = !this.showControls;
        })
        .gesture(
          GestureGroup(GestureMode.Parallel,
            LongPressGesture({ repeat: false, duration: 400 })
              .onAction((_e: GestureEvent): void => { this.onLongPressStart(); })
              .onActionEnd((_e: GestureEvent): void => { this.onLongPressEnd(); })
              .onActionCancel((): void => { this.onLongPressEnd(); }),
            PanGesture({ direction: PanDirection.Vertical, distance: 8 })
              .onActionStart((e: GestureEvent): void => {
                this.onMpvPanStart(e.fingerList[0]?.localX ?? 0, e.fingerList[0]?.localY ?? -1);
              })
              .onActionUpdate((e: GestureEvent): void => { this.onMpvPanUpdate(e.offsetY); })
              .onActionEnd((): void => { this.onMpvPanEnd(); })
              .onActionCancel((): void => { this.onMpvPanEnd(); }),
            PanGesture({ direction: PanDirection.Horizontal, distance: 12 })
              .onActionStart((): void => { this.onMpvHorizPanStart(); })
              .onActionUpdate((e: GestureEvent): void => { this.onMpvHorizPanUpdate(e.offsetX); })
              .onActionEnd((): void => { this.onMpvHorizPanEnd(); })
              .onActionCancel((): void => { this.onMpvHorizPanEnd(); })
          )
        )
      }

      // 封面转场层：进入淡出 / 返回淡入，独立于播放器画面
      if (this.transCoverVisible && this.pic.length > 0) {
        if (this.coverPixel !== null) {
          Image(this.coverPixel)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Cover)
            .opacity(this.transCoverOpacity)
            .hitTestBehavior(HitTestMode.None)
            .zIndex(1000)
        } else {
          Image(this.pic)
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
