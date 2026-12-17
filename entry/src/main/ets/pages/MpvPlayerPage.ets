/**
 * MpvPlayerPage - mpv-arkts 可选播放内核（兜底播放器）
 * 仅处理播放核心能力：播放/暂停、进度、倍速、外挂 Header、错误显示。
 */
import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { Media, MpvLogLevel, Player, PlayerConfig, PlayerSurface } from '@mpv-ohos/mpv-arkts';
import { MpvPlayerHolder } from '../utils/MpvPlayerHolder';

interface MpvPlayerParams {
  url: string;
  title?: string;
  headers?: Record<string, string>;
  resumeMs?: number;
}

@Entry
@ComponentV2
struct MpvPlayerPage {
  @Local title: string = 'mpv 播放';
  @Local url: string = '';
  @Local playing: boolean = true;
  @Local playbackPosition: number = 0;
  @Local duration: number = 0;
  @Local speed: number = 1.0;
  @Local error: string = '';
  @Local inputUrl: string = '';
  @Local showControls: boolean = true;
  @Local buffering: boolean = false;
  private player: Player = MpvPlayerHolder.ensure();
  private pendingResumeSec: number = 0;
  private resumeApplied: boolean = false;
  private readonly speedOptions: number[] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];

  aboutToAppear(): void {
    this.player.stream.playing.listen((value: boolean): void => { this.playing = value; });
    this.player.stream.position.listen((value: number): void => { this.playbackPosition = value; });
    this.player.stream.duration.listen((value: number): void => { this.duration = value; });
    this.player.stream.buffering.listen((value: boolean): void => { this.buffering = value; });
    this.player.stream.speed.listen((value: number): void => { this.speed = value; });
    this.player.stream.error.listen((value: string): void => { this.error = value; });
    this.player.stream.duration.listen((value: number): void => {
      if (!this.resumeApplied && this.pendingResumeSec > 0 && value > 0) {
        this.resumeApplied = true;
        this.player.seek(this.pendingResumeSec);
      }
    });

    let params = router.getParams() as MpvPlayerParams | undefined;
    if (params === undefined) {
      params = AppStorage.get<MpvPlayerParams>('mpvPlayerParams');
    }
    if (params !== undefined) {
      this.url = params.url;
      this.title = params.title !== undefined ? params.title : 'mpv 播放';
      this.pendingResumeSec = params.resumeMs !== undefined ? params.resumeMs / 1000 : 0;
      const p: MpvPlayerParams = params;
      const headers: Map<string, string> = new Map<string, string>();
      if (p.headers !== undefined) {
        const record: Record<string, string> = p.headers;
        Object.keys(record).forEach((key: string): void => {
          headers.set(key, record[key]);
        });
      }
      if (this.url.length > 0) {
        this.player.open(new Media(this.url, { httpHeaders: headers }));
      }
    }
  }

  aboutToDisappear(): void {
    // 单例播放器不销毁，避免下次进入时 JVM 已加载导致 mpv_create() 失败
  }

  private closePage(): void {
    try {
      (getContext(this) as common.UIAbilityContext).terminateSelf();
    } catch (_e) {
      router.back();
    }
  }

  onBackPress(): boolean {
    this.closePage();
    return true;
  }

  private formatTime(seconds: number): string {
    if (!Number.isFinite(seconds) || seconds < 0) { return '00:00'; }
    const total: number = Math.floor(seconds);
    const m: number = Math.floor(total / 60);
    const s: number = total % 60;
    return (m < 10 ? '0' : '') + m + ':' + (s < 10 ? '0' : '') + s;
  }

  private togglePlay(): void {
    if (this.error.length > 0) { return; }
    try {
      if (this.playing) { this.player.pause(); } else { this.player.play(); }
    } catch (e) {
      this.error = (e as Error).message;
    }
  }

  private openInputUrl(): void {
    const target: string = this.inputUrl.trim();
    if (target.length === 0) { return; }
    this.url = target;
    this.error = '';
    this.player.open(new Media(this.url, { httpHeaders: new Map<string, string>() }));
  }

  private cycleSpeed(): void {
    const idx: number = this.speedOptions.findIndex((v: number): boolean => Math.abs(v - this.speed) < 0.01);
    const next: number = this.speedOptions[(idx + 1) % this.speedOptions.length];
    try { this.player.setSpeed(next); } catch (_e) {}
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.url.length > 0 && this.error.length === 0) {
        PlayerSurface({ player: this.player, ignoreSafeArea: true })
          .width('100%')
          .height('100%')
      } else if (this.url.length > 0) {
        Column() {
          Text('mpv 播放失败')
            .fontSize(16)
            .fontColor('#FFFFB4B4')
          Text(this.error)
            .fontSize(13)
            .fontColor('#FFB4B4B4')
            .margin({ top: 8 })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        Column({ space: 12 }) {
          Text('mpv 播放器')
            .fontSize(18)
            .fontColor('#FFFFFFFF')
          TextInput({ placeholder: '输入视频地址（http/https/file）', text: this.inputUrl })
            .width('88%')
            .height(44)
            .backgroundColor('#33FFFFFF')
            .fontColor('#FFFFFFFF')
            .placeholderColor('#FFAAAAAA')
            .onChange((value: string): void => { this.inputUrl = value; })
          Text('播放')
            .fontSize(15)
            .fontColor('#FFFFFFFF')
            .padding({ left: 28, right: 28, top: 10, bottom: 10 })
            .borderRadius(10)
            .backgroundColor('#FF3370FF')
            .onClick(() => this.openInputUrl())
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      }

      if (this.showControls && this.url.length > 0 && this.error.length === 0) {
        Column() {
          Row() {
            Text('‹')
              .fontSize(30)
              .fontColor('#FFFFFFFF')
              .width(44)
              .height(44)
              .textAlign(TextAlign.Center)
              .onClick(() => this.closePage())
            Text(this.title)
              .fontSize(16)
              .fontColor('#FFFFFFFF')
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text('mpv')
              .fontSize(12)
              .fontColor('#FF8AB4F8')
              .padding({ left: 8, right: 8, top: 4, bottom: 4 })
              .borderRadius(10)
              .backgroundColor('#33000000')
          }
          .width('100%')
          .padding({ left: 8, right: 12, top: 10, bottom: 8 })

          Blank()

          Column() {
            if (this.buffering) {
              Text('缓冲中…')
                .fontSize(12)
                .fontColor('#FFB4B4B4')
                .margin({ bottom: 6 })
            }
            Row() {
              Text(this.formatTime(this.playbackPosition))
                .fontSize(12)
                .fontColor('#FFFFFFFF')
              Slider({
                value: this.playbackPosition,
                min: 0,
                max: Math.max(this.duration, 1),
                step: 1,
                style: SliderStyle.OutSet
              })
                .layoutWeight(1)
                .margin({ left: 10, right: 10 })
                .onChange((value: number): void => {
                  this.player.seek(value);
                })
              Text(this.formatTime(this.duration))
                .fontSize(12)
                .fontColor('#FFFFFFFF')
            }
            .width('100%')
            .padding({ left: 16, right: 16 })

            Row() {
              Text(this.playing ? '❚❚' : '▶')
                .fontSize(20)
                .fontColor('#FFFFFFFF')
                .width(56)
                .height(44)
                .textAlign(TextAlign.Center)
                .onClick(() => this.togglePlay())
              Text(this.speed.toFixed(2) + 'x')
                .fontSize(14)
                .fontColor('#FFFFFFFF')
                .width(56)
                .height(44)
                .textAlign(TextAlign.Center)
                .onClick(() => this.cycleSpeed())
              Text('系统内核返回后继续播放')
                .fontSize(12)
                .fontColor('#FFB4B4B4')
                .layoutWeight(1)
                .textAlign(TextAlign.End)
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 4, bottom: 18 })
          }
          .width('100%')
          .backgroundColor('#99000000')
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.SpaceBetween)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#FF000000')
    .onClick(() => { this.showControls = !this.showControls; })
  }
}
