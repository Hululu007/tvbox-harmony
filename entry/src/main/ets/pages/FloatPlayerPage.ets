/**
 * FloatPlayerPage - 小窗播放页面
 * 由 FloatPlayerService 创建的应用子窗口加载，参数从 AppStorage 读取。
 * 使用系统 AVPlayer + XComponent 独立播放，保证宿主播放页退出后仍可继续播放。
 */
import { media } from '@kit.MediaKit';
import { FloatPlayerService, FloatPlayParams, FLOAT_PARAMS_STORAGE_KEY } from '../utils/FloatPlayerService';

@Entry
@Component
struct FloatPlayerPage {
  @State title: string = '小窗播放';
  @State isPlaying: boolean = false;
  @State hasError: boolean = false;
  private params: FloatPlayParams | null = null;
  private avPlayer: media.AVPlayer | null = null;
  private xComponentController: XComponentController = new XComponentController();
  private surfaceId: string = '';
  private headers: Map<string, string> = new Map<string, string>();
  private sourceLoaded: boolean = false;

  aboutToAppear(): void {
    const p: FloatPlayParams | undefined = AppStorage.get<FloatPlayParams>(FLOAT_PARAMS_STORAGE_KEY);
    if (p !== undefined && p !== null) {
      this.params = p;
      this.title = p.title.length > 0 ? p.title : '小窗播放';
      const rec: Record<string, string> = p.headers !== undefined ? p.headers : {};
      Object.keys(rec).forEach((k: string): void => { this.headers.set(k, rec[k]); });
    }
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

  /** 设置播放源：有自定义 header 时走 MediaSource */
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
    Column() {
      Stack({ alignContent: Alignment.Top }) {
        XComponent({
          id: 'float_player_surface',
          type: XComponentType.SURFACE,
          controller: this.xComponentController
        })
          .onLoad((): void => { this.onSurfaceLoad(); })
          .width('100%')
          .height('100%')

        if (this.hasError) {
          Text('小窗播放失败')
            .fontSize(12)
            .fontColor('#FFFFB4B4')
        }

        Row() {
          Text(this.title)
            .fontSize(13)
            .fontColor('#FFFFFFFF')
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Button(this.isPlaying ? '暂停' : '播放')
            .fontSize(12)
            .height(28)
            .padding({ left: 10, right: 10 })
            .backgroundColor('#33FFFFFF')
            .onClick((): void => { this.togglePlay(); })
          Button('×')
            .fontSize(16)
            .width(28)
            .height(28)
            .padding(0)
            .margin({ left: 6 })
            .backgroundColor('#33FFFFFF')
            .onClick((): void => { this.closeFloat(); })
        }
        .width('100%')
        .padding({ left: 8, right: 8, top: 6, bottom: 6 })
        .backgroundColor('#99000000')
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#FF000000')
  }
}
