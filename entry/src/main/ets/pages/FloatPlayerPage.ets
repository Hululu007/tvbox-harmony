/**
 * FloatPlayerPage - 小窗播放页面
 * 窗口操作直接 findWindow：子窗口页面与宿主 Ability 不在同一个 JS 实例，不能用单例服务里的 floatWindow。
 * 顶部条用 PanGesture 累计偏移 + 起始窗口位置绝对定位，跟手拖动。
 */
import { media } from '@kit.MediaKit';
import { window, display, PiPWindow } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  FloatPlayerService,
  FloatPlayParams,
  FloatEpisode,
  FLOAT_SIZE_PRESETS,
  FLOAT_PARAMS_STORAGE_KEY
} from '../utils/FloatPlayerService';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { PageNav } from '../components/PageNav';
import { PlayerSystemBars } from '../utils/PlayerSystemBars';

interface FullPlayerParams {
  vodId: string;
  sourceKey: string;
  name: string;
  flag: string;
  epIndex: number;
  epName: string;
  epUrl: string;
}

const FLOAT_WINDOW_NAME: string = 'tvboxFloatPlayer';
const SPEED_OPTIONS: number[] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 3.0];

@Entry
@Component
struct FloatPlayerPage {
  @State title: string = '小窗播放';
  @State isPlaying: boolean = false;
  @State hasError: boolean = false;
  @State showControls: boolean = false;
  @State sizeLabel: string = '2x';
  @State sizeIndex: number = 1;
  @State speed: number = 1.0;
  private params: FloatPlayParams | null = null;
  private floatWindow: window.Window | null = null;
  private dragStartX: number = 0;
  private dragStartY: number = 0;
  private grabOffsetX: number = 0;
  private grabOffsetY: number = 0;
  private rootDragArmed: boolean = false;
  private rootDragTimer: number = 0;
  private rootDownX: number = 0;
  private rootDownY: number = 0;
  private rectListenerRegistered: boolean = false;
  private avPlayer: media.AVPlayer | null = null;
  private xComponentController: XComponentController = new XComponentController();
  private surfaceId: string = '';
  private headers: Map<string, string> = new Map<string, string>();
  private sourceLoaded: boolean = false;
  private epIndex: number = 0;
  private pipController: PiPWindow.PiPController | null = null;
  private pipInited: boolean = false;
  private pipWatchTimer: number = -1;
  private pipLastActive: boolean = false;
  private pipHidden: boolean = false;
  private savedX: number = 40;
  private savedY: number = 120;
  private foregroundStoppingPiP: boolean = false;
  private pipState: number = 0;
  private pipActive: boolean = false;
  private returnedToFullScreen: boolean = false;

  aboutToAppear(): void {
    this.resolveWindow();
    this.startPipWatcher();
    const p: FloatPlayParams | undefined = AppStorage.get<FloatPlayParams>(FLOAT_PARAMS_STORAGE_KEY);
    if (p !== undefined && p !== null) {
      this.params = p;
      this.epIndex = p.epIndex !== undefined ? p.epIndex as number : 0;
      this.title = p.title.length > 0 ? p.title : '小窗播放';
      const rec: Record<string, string> = p.headers !== undefined ? p.headers : {};
      Object.keys(rec).forEach((k: string): void => { this.headers.set(k, rec[k]); });
    }
    const savedSpeed: number = Number(PreferencesUtil.getSync('default_speed', '1'));
    if (savedSpeed > 0) {
      this.speed = savedSpeed;
    }
    this.showControls = true;
    this.initPlayer();
  }

  aboutToDisappear(): void {
    if (this.rootDragTimer !== 0) {
      clearTimeout(this.rootDragTimer);
      this.rootDragTimer = 0;
    }
    if (this.pipWatchTimer >= 0) {
      clearInterval(this.pipWatchTimer);
      this.pipWatchTimer = -1;
    }
    this.releasePlayer();
  }

  /** 横竖屏切换后窗口可能被留在屏幕外，监听矩形变化并夹回可见区域 */
  private clampWindow(rect: window.Rect): void {
    try {
      const d = display.getDefaultDisplaySync();
      const screenW: number = d.width;
      const screenH: number = d.height;
      if (screenW <= 0 || screenH <= 0) { return; }
      let x: number = rect.left;
      let y: number = rect.top;
      const maxX: number = Math.max(0, screenW - rect.width);
      const maxY: number = Math.max(0, screenH - rect.height);
      x = Math.min(Math.max(0, x), maxX);
      y = Math.min(Math.max(0, y), maxY);
      if (x !== rect.left || y !== rect.top) {
        hilog.info(0x0001, 'FloatPlayerPage',
          'clampWindow %{public}d,%{public}d -> %{public}d,%{public}d (screen %{public}dx%{public}d)',
          rect.left, rect.top, x, y, screenW, screenH);
        this.floatWindow?.moveWindowToAsync(x, y).catch((e: Object): void => {
          this.reportError('clampMove', e);
        });
      }
    } catch (e) {
      this.reportError('clampWindow', e as Object);
    }
  }

  private ensureWindowListeners(win: window.Window): void {
    if (this.rectListenerRegistered) { return; }
    this.rectListenerRegistered = true;
    try {
      win.on('windowRectChange', (opts: window.RectChangeOptions): void => {
        this.clampWindow(opts.rect);
      });
      const rect = win.getWindowProperties().windowRect;
      this.clampWindow(rect);
    } catch (e) {
      this.reportError('registerRectListener', e as Object);
    }
  }

  private resolveWindow(): window.Window | null {
    if (this.floatWindow !== null) { return this.floatWindow; }
    try {
      this.floatWindow = window.findWindow(FLOAT_WINDOW_NAME);
    } catch (_e) {
      this.floatWindow = null;
    }
    hilog.info(0x0001, 'FloatPlayerPage', 'resolveWindow result=%{public}s',
      this.floatWindow !== null ? 'found' : 'null');
    if (this.floatWindow !== null) {
      this.ensureWindowListeners(this.floatWindow);
      try {
        const rect = this.floatWindow.getWindowProperties().windowRect;
        this.dragStartX = rect.left;
        this.dragStartY = rect.top;
        for (let i: number = 0; i < FLOAT_SIZE_PRESETS.length; i++) {
          if (vp2px(FLOAT_SIZE_PRESETS[i].width) === rect.width) {
            this.sizeIndex = i;
            this.sizeLabel = FLOAT_SIZE_PRESETS[i].label;
            break;
          }
        }
      } catch (_e) {}
    }
    return this.floatWindow;
  }

  private syncPiPControlStatus(): void {
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c === null) return;
    try {
      c.updatePiPControlStatus(PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE,
        this.isPlaying ? PiPWindow.PiPControlStatus.PLAY : PiPWindow.PiPControlStatus.PAUSE);
    } catch (_e) {}
  }

  private revealFloatWindow(): void {
    if (AppStorage.get<boolean>('floatReady') === true) return;
    try {
      const win: window.Window = window.findWindow(FLOAT_WINDOW_NAME);
      const tx: number = AppStorage.get<number>('floatTargetX') ?? 40;
      const ty: number = AppStorage.get<number>('floatTargetY') ?? 120;
      win.moveWindowToAsync(tx, ty).catch((_e: Object): void => {});
      AppStorage.setOrCreate<boolean>('floatReady', true);
      hilog.info(0x0001, 'FloatPlayerPage', 'revealed at %{public}d,%{public}d', tx, ty);
    } catch (e) {
      hilog.error(0x0001, 'FloatPlayerPage', 'reveal failed: %{public}s', String(e));
    }
  }

  private reportError(where: string, e: Object): void {
    let text: string = '';
    try {
      const s: string | undefined = JSON.stringify(e);
      text = s !== undefined ? s : '';
    } catch (_e) {}
    hilog.warn(0x0001, 'FloatPlayerPage', '%{public}s error: %{public}s', where, text);
  }

  private async initPlayer(): Promise<void> {
    try {
      const player: media.AVPlayer = await media.createAVPlayer();
      this.avPlayer = player;
      player.on('stateChange', (state: string): void => {
        if (state === 'initialized') {
          if (this.surfaceId.length > 0) {
            try {
              player.surfaceId = this.surfaceId;
              player.prepare().catch((e: Object): void => { this.reportError('prepare', e); });
            } catch (e) {
              this.reportError('setSurface', e as Object);
            }
          }
        } else if (state === 'prepared') {
          this.hasError = false;
          this.setSpeed(this.speed);
          const resumeMs: number = this.params !== null && this.params!.resumeMs !== undefined
            ? this.params!.resumeMs as number : 0;
          if (resumeMs > 0) {
            try { player.seek(resumeMs); } catch (e) { this.reportError('seek', e as Object); }
          }
          player.play().then((): void => {
            this.isPlaying = true;
            this.hasError = false;
          }).catch((e: Object): void => { this.reportError('play', e); });
        } else if (state === 'playing') {
          this.isPlaying = true;
          this.hasError = false;
          this.revealFloatWindow();
          this.syncPiPControlStatus();
        } else if (state === 'paused' || state === 'completed') {
          this.isPlaying = false;
          this.syncPiPControlStatus();
        } else if (state === 'error') {
          this.reportError('state', new Object());
          if (!this.isPlaying) { this.hasError = true; }
        }
      });
      player.on('error', (e: Object): void => {
        this.reportError('avplayer', e);
        if (!this.isPlaying) { this.hasError = true; }
      });
      this.loadSource();
    } catch (e) {
      this.reportError('createAVPlayer', e as Object);
      this.hasError = true;
    }
  }

  private loadSource(): void {
    const player: media.AVPlayer | null = this.avPlayer;
    const p: FloatPlayParams | null = this.params;
    if (player === null || p === null || this.sourceLoaded || p.url.length === 0) { return; }
    this.sourceLoaded = true;
    try {
      if (this.headers.size > 0) {
        const rec: Record<string, string> = {};
        this.headers.forEach((v: string, k: string): void => { rec[k] = v; });
        const src: media.MediaSource = media.createMediaSourceWithUrl(p.url, rec);
        player.setMediaSource(src).catch((e: Object): void => { this.reportError('setMediaSource', e); });
      } else {
        player.url = p.url;
      }
    } catch (e) {
      this.reportError('loadSource', e as Object);
    }
  }

  private onSurfaceLoad(): void {
    try {
      this.surfaceId = this.xComponentController.getXComponentSurfaceId();
    } catch (_e) {}
    const player: media.AVPlayer | null = this.avPlayer;
    if (player !== null && player.state === 'initialized' && this.surfaceId.length > 0) {
      try {
        player.surfaceId = this.surfaceId;
        player.prepare().catch((e: Object): void => { this.reportError('prepareOnSurface', e); });
      } catch (e) {
        this.reportError('setSurfaceOnSurface', e as Object);
      }
    }
    this.loadSource();
    this.ensurePiP();
  }

  private startPipWatcher(): void {
    if (this.pipWatchTimer >= 0) { return; }
    this.pipWatchTimer = setInterval((): void => {
      const active: boolean = AppStorage.get<boolean>('floatPipActive') === true;
      if (active !== this.pipLastActive) {
        this.pipLastActive = active;
        if (!active) { this.stopPiPAndRestore(); }
      }
    }, 500);
  }

  private async ensurePiP(): Promise<void> {
    if (this.pipInited || !PiPWindow.isPiPEnabled()) return;
    this.pipInited = true;
    try {
      const config: PiPWindow.PiPConfiguration = {
        context: getContext(this),
        componentController: this.xComponentController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
        contentWidth: 1920,
        contentHeight: 1080
      };
      const controller: PiPWindow.PiPController = await PiPWindow.create(config);
      this.pipController = controller;
      controller.setAutoStartEnabled(true);
      controller.on('controlEvent', (event: PiPWindow.ControlEventParam): void => {
        hilog.info(0x0001, 'FloatPlayerPage', 'pip control=%{public}d status=%{public}d',
          event.controlType, event.status !== undefined ? event.status : -1);
        if (event.controlType === PiPWindow.PiPControlType.VIDEO_PLAY_PAUSE) {
          this.togglePlay();
        }
      });
      controller.on('stateChange', (state: PiPWindow.PiPState, reason: string): void => {
        hilog.info(0x0001, 'FloatPlayerPage', 'pip state=%{public}d reason=%{public}s', state, reason);
        this.pipState = state;
        if (state === PiPWindow.PiPState.STARTED) {
          this.pipActive = true;
          this.hideWindowForPiP();
        } else if (state === PiPWindow.PiPState.ABOUT_TO_RESTORE) {
          this.returnedToFullScreen = true;
          this.returnToFullScreen();
        } else if (state === PiPWindow.PiPState.STOPPED) {
          this.pipActive = false;
          const restore: boolean = reason === 'panelActionRestore' || this.foregroundStoppingPiP;
          this.foregroundStoppingPiP = false;
          if (this.returnedToFullScreen) {
            // PiP 返回已经打开全屏播放页，不再恢复/关闭小窗
          } else if (restore) {
            this.restoreWindowAfterPiP();
          } else {
            this.closeWindowForPiP();
          }
        }
      });
      hilog.info(0x0001, 'FloatPlayerPage', 'pip controller ready, autoStart=true');
    } catch (e) {
      hilog.error(0x0001, 'FloatPlayerPage', 'pip init failed: %{public}s', String(e));
    }
  }

  private stopPiPAndRestore(): void {
    if (this.pipState === PiPWindow.PiPState.ABOUT_TO_RESTORE ||
      this.pipState === PiPWindow.PiPState.STOPPED) {
      this.restoreWindowAfterPiP();
      return;
    }
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c !== null) {
      this.foregroundStoppingPiP = true;
      c.stopPiP().catch((_e: Object): void => {
        this.foregroundStoppingPiP = false;
        this.restoreWindowAfterPiP();
      });
    }
    this.restoreWindowAfterPiP();
  }

  private returnToFullScreen(): void {
    const p: FloatPlayParams | null = this.params;
    if (p === null) return;
    this.pipLastActive = false;
    const eps: FloatEpisode[] = p.episodes !== undefined ? p.episodes as FloatEpisode[] : [];
    const ep: FloatEpisode | null = eps.length > this.epIndex ? eps[this.epIndex] : null;
    const full: FullPlayerParams = {
      vodId: p.vodId,
      sourceKey: p.sourceKey,
      name: p.title,
      flag: p.flag,
      epIndex: this.epIndex,
      epName: ep !== null ? ep.name : '',
      epUrl: ep !== null ? ep.url : p.url
    };
    try {
      const main: window.Window | undefined = AppStorage.get<window.Window>('mainWindow');
      if (main !== undefined) {
        // 从悬浮小窗/PiP 回到全屏前先收敛主窗口系统栏，避免状态栏残留在全屏播放页顶部
        PlayerSystemBars.hideStatusAfterRestore(main.getUIContext().getHostContext() as common.UIAbilityContext);
        main.getUIContext().getRouter().pushUrl({ url: 'pages/PlayerPage', params: full }).catch((_e: Object): void => {});
      }
    } catch (e) {
      hilog.error(0x0001, 'FloatPlayerPage', 'return full failed: %{public}s', String(e));
    }
    this.closeFloat();
  }

  private closeWindowForPiP(): void {
    try {
      const win: window.Window = window.findWindow(FLOAT_WINDOW_NAME);
      win.destroyWindow().catch((_e: Object): void => {});
    } catch (_e) {}
    this.pipHidden = false;
    hilog.info(0x0001, 'FloatPlayerPage', 'pip closed, sub-window closed too');
  }

  private hideWindowForPiP(): void {
    if (this.pipHidden) return;
    try {
      const win: window.Window = window.findWindow(FLOAT_WINDOW_NAME);
      const rect: window.Rect = win.getWindowProperties().windowRect;
      this.savedX = rect.left;
      this.savedY = rect.top;
      win.moveWindowToAsync(-10000, -10000).catch((_e: Object): void => {});
      this.pipHidden = true;
      hilog.info(0x0001, 'FloatPlayerPage', 'pip started, sub-window moved offscreen');
    } catch (e) {
      hilog.error(0x0001, 'FloatPlayerPage', 'hide for pip failed: %{public}s', String(e));
    }
  }

  private restoreWindowAfterPiP(): void {
    if (!this.pipHidden) return;
    try {
      const win: window.Window = window.findWindow(FLOAT_WINDOW_NAME);
      win.moveWindowToAsync(this.savedX, this.savedY).catch((_e: Object): void => {});
      this.pipHidden = false;
      hilog.info(0x0001, 'FloatPlayerPage', 'pip stopped, sub-window restored');
    } catch (e) {
      hilog.error(0x0001, 'FloatPlayerPage', 'restore after pip failed: %{public}s', String(e));
    }
  }

  private togglePlay(): void {
    const player: media.AVPlayer | null = this.avPlayer;
    if (player === null) { return; }
    if (this.isPlaying) {
      player.pause().catch((e: Object): void => { this.reportError('pause', e); });
    } else {
      player.play().then((): void => {
        this.isPlaying = true;
        this.hasError = false;
      }).catch((e: Object): void => { this.reportError('play', e); });
    }
  }

  private switchEpisode(delta: number): void {
    const p: FloatPlayParams | null = this.params;
    if (p === null || p.episodes === undefined || p.episodes.length === 0) { return; }
    const next: number = this.epIndex + delta;
    if (next < 0 || next >= p.episodes.length) { return; }
    const ep: FloatEpisode = p.episodes[next];
    this.epIndex = next;
    p.epIndex = next;
    p.url = ep.url;
    p.resumeMs = 0;
    this.title = ep.name;
    AppStorage.setOrCreate<FloatPlayParams>(FLOAT_PARAMS_STORAGE_KEY, p);
    this.sourceLoaded = false;
    this.hasError = false;
    const player: media.AVPlayer | null = this.avPlayer;
    if (player !== null) {
      try { player.reset(); } catch (e) { this.reportError('reset', e as Object); }
    }
    this.loadSource();
  }

  private setSpeed(speed: number): void {
    const player: media.AVPlayer | null = this.avPlayer;
    if (player === null) { return; }
    let ps: media.PlaybackSpeed = media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
    if (speed === 0.5) { ps = media.PlaybackSpeed.SPEED_FORWARD_0_50_X; }
    else if (speed === 0.75) { ps = media.PlaybackSpeed.SPEED_FORWARD_0_75_X; }
    else if (speed === 1.0) { ps = media.PlaybackSpeed.SPEED_FORWARD_1_00_X; }
    else if (speed === 1.25) { ps = media.PlaybackSpeed.SPEED_FORWARD_1_25_X; }
    else if (speed === 1.5) { ps = media.PlaybackSpeed.SPEED_FORWARD_1_50_X; }
    else if (speed === 1.75) { ps = media.PlaybackSpeed.SPEED_FORWARD_1_75_X; }
    else if (speed === 2.0) { ps = media.PlaybackSpeed.SPEED_FORWARD_2_00_X; }
    else if (speed === 3.0) { ps = media.PlaybackSpeed.SPEED_FORWARD_3_00_X; }
    try { player.setSpeed(ps); } catch (e) { this.reportError('setSpeed', e as Object); }
  }

  private cycleSpeed(): void {
    const idx: number = SPEED_OPTIONS.findIndex((v: number): boolean => Math.abs(v - this.speed) < 0.01);
    const next: number = SPEED_OPTIONS[(idx + 1) % SPEED_OPTIONS.length];
    this.speed = next;
    this.setSpeed(next);
  }

  private toggleControls(): void {
    this.showControls = !this.showControls;
  }

  /** 长按小窗任意地方拖动：按下 350ms 后进入拖动；移动超过阈值则取消长按 */
  private onRootTouch(event: TouchEvent): void {
    if (event.touches.length === 0) { return; }
    const t = event.touches[0];
    const fingerX: number = Math.round(vp2px(t.displayX));
    const fingerY: number = Math.round(vp2px(t.displayY));
    if (event.type === TouchType.Down) {
      if (this.rootDragTimer !== 0) {
        clearTimeout(this.rootDragTimer);
        this.rootDragTimer = 0;
      }
      this.rootDragArmed = false;
      this.rootDownX = fingerX;
      this.rootDownY = fingerY;
      const win: window.Window | null = this.resolveWindow();
      if (win === null) { return; }
      try {
        const rect = win.getWindowProperties().windowRect;
        this.grabOffsetX = fingerX - rect.left;
        this.grabOffsetY = fingerY - rect.top;
      } catch (e) {
        this.reportError('rootDragDown', e as Object);
        return;
      }
      this.rootDragTimer = setTimeout((): void => {
        this.rootDragTimer = 0;
        this.rootDragArmed = true;
        hilog.info(0x0001, 'FloatPlayerPage', 'root drag armed');
      }, 350);
    } else if (event.type === TouchType.Move) {
      if (!this.rootDragArmed) {
        const dx: number = fingerX - this.rootDownX;
        const dy: number = fingerY - this.rootDownY;
        if (dx * dx + dy * dy > 100) {
          if (this.rootDragTimer !== 0) {
            clearTimeout(this.rootDragTimer);
            this.rootDragTimer = 0;
          }
        }
        return;
      }
      const win: window.Window | null = this.resolveWindow();
      if (win === null) { return; }
      const x: number = Math.max(0, fingerX - this.grabOffsetX);
      const y: number = Math.max(0, fingerY - this.grabOffsetY);
      win.moveWindowToAsync(x, y).catch((e: Object): void => { this.reportError('rootMoveWindow', e); });
    } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      if (this.rootDragTimer !== 0) {
        clearTimeout(this.rootDragTimer);
        this.rootDragTimer = 0;
      }
      this.rootDragArmed = false;
    }
  }

  /** 拖动：用 displayX/displayY 屏幕坐标 + 按下时抓取偏移绝对定位，避免子窗口内相对坐标错乱 */
  private onDragTouch(event: TouchEvent): void {
    if (event.touches.length === 0) { return; }
    const win: window.Window | null = this.resolveWindow();
    if (win === null) {
      hilog.warn(0x0001, 'FloatPlayerPage', 'drag ignored: window not found');
      return;
    }
    const t = event.touches[0];
    const fingerX: number = Math.round(vp2px(t.displayX));
    const fingerY: number = Math.round(vp2px(t.displayY));
    if (event.type === TouchType.Down) {
      try {
        const rect = win.getWindowProperties().windowRect;
        this.grabOffsetX = fingerX - rect.left;
        this.grabOffsetY = fingerY - rect.top;
        hilog.info(0x0001, 'FloatPlayerPage',
          'drag down rect=%{public}d,%{public}d finger=%{public}d,%{public}d',
          rect.left, rect.top, fingerX, fingerY);
      } catch (e) {
        this.reportError('dragDown', e as Object);
      }
    } else if (event.type === TouchType.Move) {
      const x: number = Math.max(0, fingerX - this.grabOffsetX);
      const y: number = Math.max(0, fingerY - this.grabOffsetY);
      win.moveWindowToAsync(x, y).catch((e: Object): void => { this.reportError('moveWindow', e); });
    }
  }

  private async cycleSize(): Promise<void> {
    const win: window.Window | null = this.resolveWindow();
    if (win === null) { return; }
    const next: number = (this.sizeIndex + 1) % FLOAT_SIZE_PRESETS.length;
    const preset = FLOAT_SIZE_PRESETS[next];
    let before: string = 'unknown';
    try {
      const r = win.getWindowProperties().windowRect;
      before = r.width + 'x' + r.height + ' status=' + String(win.getWindowStatus());
    } catch (_e) {}
    hilog.info(0x0001, 'FloatPlayerPage', 'cycleSize -> %{public}s %{public}d x %{public}d before=%{public}s',
      preset.label, preset.width, preset.height, before);
    try {
      await win.resize(vp2px(preset.width), vp2px(preset.height));
      this.sizeIndex = next;
      this.sizeLabel = preset.label;
      let after: string = 'unknown';
      try {
        const r2 = win.getWindowProperties().windowRect;
        after = r2.width + 'x' + r2.height;
      } catch (_e) {}
      hilog.info(0x0001, 'FloatPlayerPage', 'cycleSize done %{public}s after=%{public}s', preset.label, after);
    } catch (e) {
      this.reportError('resize', e as Object);
    }
  }

  private closeFloat(): void {
    AppStorage.setOrCreate<boolean>('pipSuppressed', true);
    AppStorage.setOrCreate<boolean>('floatPipActive', false);
    const c: PiPWindow.PiPController | null = this.pipController;
    if (c !== null) {
      try { c.setAutoStartEnabled(false); } catch (_e) {}
      if (this.pipActive) {
        try { c.stopPiP().catch((_e: Object): void => {}); } catch (_e) {}
      }
    }
    this.pipActive = false;
    try {
      const win: window.Window = window.findWindow(FLOAT_WINDOW_NAME);
      win.destroyWindow().catch((_e: Object): void => {});
    } catch (_e) {}
    this.floatWindow = null;
    FloatPlayerService.exitFloatPlay();
  }

  private releasePlayer(): void {
    const player: media.AVPlayer | null = this.avPlayer;
    this.avPlayer = null;
    if (player !== null) {
      try { player.release(); } catch (_e) {}
    }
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
        Stack({ alignContent: Alignment.Top }) {
          XComponent({
            id: 'float_player_surface',
            type: XComponentType.SURFACE,
            controller: this.xComponentController
          })
            .onLoad((): void => { this.onSurfaceLoad(); })
            .width('100%')
            .height('100%')
            .accessibilityDescription('显示或隐藏小窗播控')
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => { this.toggleControls(); })

          if (this.hasError && !this.isPlaying) {
            Text('小窗播放失败')
              .fontSize(12)
              .fontColor($r('app.color.media_error_text'))
              .accessibilityDescription('显示或隐藏小窗播控')
              .accessibilityRole(AccessibilityRoleType.BUTTON)
              .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => { this.toggleControls(); })
          }

          if (!this.isPlaying && !this.hasError && this.params !== null && this.params!.pic.length > 0) {
            Image(this.params!.pic)
              .width('100%')
              .height('100%')
              .objectFit(ImageFit.Cover)
              .opacity(0.45)
              .hitTestBehavior(HitTestMode.Transparent)
          }

          if (this.showControls) {
            Column() {
              Row() {
                Text(this.title)
                  .fontSize(14)
                  .fontColor($r('app.color.media_text'))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text('⋮⋮').fontSize(14).fontColor($r('app.color.media_text')).padding({ left: 6, right: 6 })
              }
              .width('100%')
              .padding({ left: 8, right: 8, top: 6, bottom: 6 })
              .backgroundColor($r('app.color.media_gradient_start'))
              .onTouch((event: TouchEvent): void => { this.onDragTouch(event); })

              Row() {
                Button('上一集').fontSize(12).height(26).padding({ left: 8, right: 8 })
                .responseRegion({ x: 0, y: -11, width: '100%', height: 48 })
                  .accessibilityDescription('上一集')
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .backgroundColor($r('app.color.media_control_bg')).stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => { this.switchEpisode(-1); })
                Button(this.isPlaying ? '暂停' : '播放').fontSize(12).height(26).padding({ left: 10, right: 10 })
                .responseRegion({ x: 0, y: -11, width: '100%', height: 48 })
                  .accessibilityDescription('播放或暂停')
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .backgroundColor($r('app.color.media_control_bg')).margin({ left: 6 }).stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => { this.togglePlay(); })
                Button('下一集').fontSize(12).height(26).padding({ left: 8, right: 8 })
                .responseRegion({ x: 0, y: -11, width: '100%', height: 48 })
                  .accessibilityDescription('下一集')
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .backgroundColor($r('app.color.media_control_bg')).margin({ left: 6 }).stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => { this.switchEpisode(1); })
                Button('x' + this.speed.toFixed(2).replace(/0+$/, '').replace(/\.$/, '')).fontSize(12).height(26).padding({ left: 8, right: 8 })
                .responseRegion({ x: 0, y: -11, width: '100%', height: 48 })
                  .accessibilityDescription('切换播放倍速')
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .backgroundColor($r('app.color.media_control_bg')).margin({ left: 6 }).stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => { this.cycleSpeed(); })
                Button(this.sizeLabel).fontSize(12).height(26).padding({ left: 8, right: 8 })
                .responseRegion({ x: 0, y: -11, width: '100%', height: 48 })
                  .backgroundColor($r('app.color.media_control_bg')).margin({ left: 6 })
                  .accessibilityDescription('切换小窗尺寸')
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => { this.cycleSize().catch((): void => {}); })
                Button('全屏').fontSize(12).height(26).padding({ left: 8, right: 8 })
                .responseRegion({ x: 0, y: -11, width: '100%', height: 48 })
                  .accessibilityDescription('返回全屏播放')
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .backgroundColor($r('app.color.media_control_bg')).margin({ left: 6 }).stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => { this.returnToFullScreen(); })
                Button('×').fontSize(16).width(26).height(26).padding(0)
                .responseRegion({ x: 0, y: -11, width: '100%', height: 48 })
                  .accessibilityDescription('关闭小窗播放')
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .backgroundColor($r('app.color.danger_control')).margin({ left: 6 }).stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => { this.closeFloat(); })
              }
              .width('100%')
              .padding({ left: 8, right: 8, top: 4, bottom: 6 })
              .backgroundColor($r('app.color.media_scrim_light'))
            }
            .width('100%')
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.media_background'))
        .onTouch((event: TouchEvent): void => { this.onRootTouch(event); })
      }
    }
    .width('100%')
    .height('100%')
  }
}
