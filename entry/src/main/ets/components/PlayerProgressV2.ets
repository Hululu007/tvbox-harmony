import { Palette } from '../utils/ThemeManager';
import { GlassScene, materialFor } from '../utils/MaterialSpec';

/** mpv 页面进度（秒）的 V2 可观察状态：只驱动进度条子组件刷新。 */
@ObservedV2
export class PlaybackProgressV2 {
  @Trace currentSec: number = 0;
  @Trace sliderSec: number = 0;
}

@ComponentV2
export struct MpvProgressControl {
  @Param progress: PlaybackProgressV2 = new PlaybackProgressV2();
  @Param durationSec: number = 0;
  @Event onSeek: (value: number, mode: SliderChangeMode) => void =
    (_value: number, _mode: SliderChangeMode): void => {};

  private formatTime(seconds: number): string {
    if (seconds <= 0) { return '00:00'; }
    const totalSec: number = Math.floor(seconds);
    const h: number = Math.floor(totalSec / 3600);
    const m: number = Math.floor((totalSec % 3600) / 60);
    const sec: number = totalSec % 60;
    const mm: string = m < 10 ? '0' + m.toString() : m.toString();
    const ss: string = sec < 10 ? '0' + sec.toString() : sec.toString();
    if (h > 0) { return h.toString() + ':' + mm + ':' + ss; }
    return mm + ':' + ss;
  }

  build() {
    Row() {
      Text(this.formatTime(this.progress.currentSec))
        .fontSize(12)
        .fontColor($r('app.color.media_text'))
        .width(52)
        .textAlign(TextAlign.End)
      Slider({
        value: this.progress.sliderSec,
        min: 0,
        max: Math.max(this.durationSec, 1),
        step: 1,
        style: SliderStyle.OutSet
      })
        .layoutWeight(1)
        .margin({ left: 10, right: 10 })
        .blockColor($r('app.color.media_text'))
        .trackColor($r('app.color.media_track'))
        .selectedColor(Palette.accent())
        .onChange((value: number, mode: SliderChangeMode): void => this.onSeek(value, mode))
      Text(this.formatTime(this.durationSec))
        .fontSize(12)
        .fontColor($r('app.color.media_text_secondary'))
        .width(52)
        .textAlign(TextAlign.Start)
    }
    .width('100%')
  }
}
