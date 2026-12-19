import { Palette } from '../utils/ThemeManager';
import { GlassScene, materialFor } from '../utils/MaterialSpec';

@Observed
export class PlayerProgressState {
  currentMs: number = 0;
  sliderMs: number = 0;
}

@Component
export struct PlayerProgressControl {
  @ObjectLink progress: PlayerProgressState;
  @Prop durationMs: number = 0;
  onSliderChange: (value: number, mode: SliderChangeMode) => void =
    (value: number, mode: SliderChangeMode): void => {};

  private formatTime(ms: number): string {
    if (ms <= 0) { return '00:00'; }
    const totalSec: number = Math.floor(ms / 1000);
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
      Text(this.formatTime(this.progress.currentMs))
        .fontSize(14)
        .fontColor($r('app.color.media_text'))
        .width(60)
        .textAlign(TextAlign.End)

      Slider({
        value: this.progress.sliderMs,
        min: 0,
        max: this.durationMs > 0 ? this.durationMs : 1,
        step: 1,
        style: SliderStyle.OutSet
      })
        .systemMaterial(materialFor(GlassScene.FLOATING_PILL))
        .layoutWeight(1)
        .blockColor($r('app.color.media_text'))
        .trackColor($r('app.color.media_track'))
        .selectedColor(Palette.accent())
        .onChange((value: number, mode: SliderChangeMode): void => this.onSliderChange(value, mode))

      Text(this.formatTime(this.durationMs))
        .fontSize(14)
        .fontColor($r('app.color.media_text_secondary'))
        .width(60)
        .textAlign(TextAlign.Start)
    }
    .width('100%')
  }
}
