/**
 * FloatPlayerPage - 小窗播放页面
 * 窗口操作直接 findWindow：子窗口页面与宿主 Ability 不在同一个 JS 实例，不能用单例服务里的 floatWindow。
 * 顶部条用 PanGesture 累计偏移 + 起始窗口位置绝对定位，跟手拖动。
 */
import { media } from '@kit.MediaKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  FloatPlayerService,
  FloatPlayParams,
  FloatEpisode,
  FLOAT_SIZE_PRESETS,
  FLOAT_PARAMS_STORAGE_KEY
} from '../utils/FloatPlayerService';

const FLOAT_WINDOW_NAME: string = 'tvboxFloatPlayer';

@Entry
@Component
struct FloatPlayerPage {
  @State title: string = '小窗播放';
  @State isPlaying: boolean = false;
  @State hasError: boolean = false;
  @State showControls: boolean = false;
  @State sizeLabel: string = '2x';
  @State sizeIndex: number = 1;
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
  private avPlayer: media.AVPlayer | null = null;
  private xComponentController: XComponentController = new XComponentController();
  private surfaceId: string = '';
  private headers: Map<string, string> = new Map<string, string>();
  private sourceLoaded: boolean = false;
  private epIndex: number = 0;

  aboutToAppear(): void {
    this.resolveWindow();
    const p: FloatPlayParams | undefined = AppStorage.get<FloatPlayParams>(FLOAT_PARAMS_STORAGE_KEY);
    if (p !== undefined && p !== null) {
      this.params = p;
      this.epIndex = p.epIndex !== undefined ? p.epIndex as number : 0;
      this.title = p.title.length > 0 ? p.title : '小窗播放';
      const rec: Record<string, string> = p.headers !== undefined ? p.headers : {};
      Object.keys(rec).forEach((k: string): void => { this.headers.set(k, rec[k]); });
    }
    this.showControls = true;
    this.initPlayer();
  }

  aboutToDisappear(): void {
    if (this.rootDragTimer !== 0) {
      clearTimeout(this.rootDragTimer);
      this.rootDragTimer = 0;
    }
    this.releasePlayer();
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
        } else if (state === 'paused' || state === 'completed') {
          this.isPlaying = false;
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

  build() {
    Stack({ alignContent: Alignment.Top }) {
      XComponent({
        id: 'float_player_surface',
        type: XComponentType.SURFACE,
        controller: this.xComponentController
      })
        .onLoad((): void => { this.onSurfaceLoad(); })
        .width('100%')
        .height('100%')
        .onClick((): void => { this.toggleControls(); })

      if (this.hasError && !this.isPlaying) {
        Text('小窗播放失败')
          .fontSize(12)
          .fontColor('#FFFFB4B4')
          .onClick((): void => { this.toggleControls(); })
      }

      if (this.showControls) {
        Column() {
          Row() {
            Text(this.title)
              .fontSize(13)
              .fontColor('#FFFFFFFF')
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('⋮⋮').fontSize(14).fontColor('#FFFFFFFF').padding({ left: 6, right: 6 })
          }
          .width('100%')
          .padding({ left: 8, right: 8, top: 6, bottom: 6 })
          .backgroundColor('#99000000')
          .onTouch((event: TouchEvent): void => { this.onDragTouch(event); })

          Row() {
            Button('上一集').fontSize(11).height(26).padding({ left: 8, right: 8 })
              .backgroundColor('#44FFFFFF').onClick((): void => { this.switchEpisode(-1); })
            Button(this.isPlaying ? '暂停' : '播放').fontSize(11).height(26).padding({ left: 10, right: 10 })
              .backgroundColor('#44FFFFFF').margin({ left: 6 }).onClick((): void => { this.togglePlay(); })
            Button('下一集').fontSize(11).height(26).padding({ left: 8, right: 8 })
              .backgroundColor('#44FFFFFF').margin({ left: 6 }).onClick((): void => { this.switchEpisode(1); })
            Button(this.sizeLabel).fontSize(11).height(26).padding({ left: 8, right: 8 })
              .backgroundColor('#44FFFFFF').margin({ left: 6 })
              .onClick((): void => { this.cycleSize().catch((): void => {}); })
            Button('×').fontSize(16).width(26).height(26).padding(0)
              .backgroundColor('#44FF5252').margin({ left: 6 }).onClick((): void => { this.closeFloat(); })
          }
          .width('100%')
          .padding({ left: 8, right: 8, top: 4, bottom: 6 })
          .backgroundColor('#77000000')
        }
        .width('100%')
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#FF000000')
    .onTouch((event: TouchEvent): void => { this.onRootTouch(event); })
  }
}
