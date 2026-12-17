/**
 * FloatPlayerPage - 小窗播放页面
 * 点击画面弹出播放/暂停与上下集；顶部条拖动，右下角缩放。
 */
import { media } from '@kit.MediaKit';
import { FloatPlayerService, FloatPlayParams, FloatEpisode, FLOAT_PARAMS_STORAGE_KEY } from '../utils/FloatPlayerService';

@Entry
@Component
struct FloatPlayerPage {
  @State title: string = '小窗播放';
  @State isPlaying: boolean = false;
  @State hasError: boolean = false;
  @State showControls: boolean = false;
  private params: FloatPlayParams | null = null;
  private avPlayer: media.AVPlayer | null = null;
  private xComponentController: XComponentController = new XComponentController();
  private surfaceId: string = '';
  private headers: Map<string, string> = new Map<string, string>();
  private sourceLoaded: boolean = false;
  private epIndex: number = 0;
  private lastX: number = 0;
  private lastY: number = 0;

  aboutToAppear(): void {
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
    this.releasePlayer();
  }

  private async initPlayer(): Promise<void> {
    try {
      const player: media.AVPlayer = await media.createAVPlayer();
      this.avPlayer = player;
      player.on('stateChange', (state: string): void => {
        if (state === 'initialized') {
          if (this.surfaceId.length > 0) {
            player.surfaceId = this.surfaceId;
          }
          player.prepare().catch((): void => { this.hasError = true; });
        } else if (state === 'prepared') {
          const resumeMs: number = this.params !== null && this.params!.resumeMs !== undefined
            ? this.params!.resumeMs as number : 0;
          if (resumeMs > 0) {
            try { player.seek(resumeMs); } catch (_e) {}
          }
          player.play().then((): void => { this.isPlaying = true; }).catch((): void => { this.hasError = true; });
        } else if (state === 'playing') {
          this.isPlaying = true;
        } else if (state === 'paused' || state === 'completed') {
          this.isPlaying = false;
        } else if (state === 'error') {
          this.hasError = true;
        }
      });
      player.on('error', (_e: Object): void => { this.hasError = true; });
      this.loadSource();
    } catch (_e) {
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
        player.setMediaSource(src).catch((): void => { this.hasError = true; });
      } else {
        player.url = p.url;
      }
    } catch (_e) {
      this.hasError = true;
    }
  }

  private onSurfaceLoad(): void {
    try {
      this.surfaceId = this.xComponentController.getXComponentSurfaceId();
    } catch (_e) {}
    const player: media.AVPlayer | null = this.avPlayer;
    if (player !== null && player.state === 'initialized' && this.surfaceId.length > 0) {
      try { player.surfaceId = this.surfaceId; } catch (_e) {}
    }
    this.loadSource();
  }

  private togglePlay(): void {
    const player: media.AVPlayer | null = this.avPlayer;
    if (player === null) { return; }
    if (this.isPlaying) {
      player.pause().catch((): void => {});
    } else {
      player.play().then((): void => { this.isPlaying = true; }).catch((): void => {});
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
    const player: media.AVPlayer | null = this.avPlayer;
    if (player !== null) {
      try { player.reset(); } catch (_e) {}
    }
    this.loadSource();
  }

  private toggleControls(): void {
    this.showControls = !this.showControls;
  }

  private onDragTouch(event: TouchEvent): void {
    if (event.touches.length === 0) { return; }
    const t = event.touches[0];
    if (event.type === TouchType.Down) {
      this.lastX = t.x;
      this.lastY = t.y;
    } else if (event.type === TouchType.Move) {
      FloatPlayerService.moveBy(t.x - this.lastX, t.y - this.lastY).catch((): void => {});
      this.lastX = t.x;
      this.lastY = t.y;
    }
  }

  private onResizeTouch(event: TouchEvent): void {
    if (event.touches.length === 0) { return; }
    const t = event.touches[0];
    if (event.type === TouchType.Down) {
      this.lastX = t.x;
      this.lastY = t.y;
    } else if (event.type === TouchType.Move) {
      FloatPlayerService.resizeBy(t.x - this.lastX, t.y - this.lastY).catch((): void => {});
      this.lastX = t.x;
      this.lastY = t.y;
    }
  }

  private closeFloat(): void {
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

      if (this.hasError) {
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
              .onClick((): void => {})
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
            Button('×').fontSize(16).width(26).height(26).padding(0)
              .backgroundColor('#44FF5252').margin({ left: 6 }).onClick((): void => { this.closeFloat(); })
          }
          .width('100%')
          .padding({ left: 8, right: 8, top: 4, bottom: 6 })
          .backgroundColor('#77000000')
          .onClick((): void => {})
        }
        .width('100%')
      }

      Row() {
        Blank().layoutWeight(1)
        Column()
          .width(22)
          .height(22)
          .backgroundColor('#66FFFFFF')
          .onClick((): void => {})
          .onTouch((event: TouchEvent): void => { this.onResizeTouch(event); })
      }
      .width('100%')
      .height('100%')
      .alignItems(VerticalAlign.Bottom)
      .hitTestBehavior(HitTestMode.Transparent)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#FF000000')
  }
}
