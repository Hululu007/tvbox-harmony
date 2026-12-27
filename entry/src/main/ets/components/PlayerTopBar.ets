/**
 * PlayerTopBar - 系统 AVPlayer 与 mpv 内核共用的播放器顶部信息栏
 *
 * 综合两页信息并在窄屏按优先级避让：
 * - 第一行：片名（始终保留，单行省略）
 * - 第二行：分集名 > 分辨率 [W X H] > 内核标识（AVPlayer / mpv）；
 *   窄屏分集名过长时自动让位分辨率，网速仅在副标题空闲时兜底显示
 * - 右侧：宽屏显示网速与系统时间，弹幕/横竖屏/投屏两页同款同距
 */
import { AVCastPicker } from '@kit.AVSessionKit';
import { AVCastPickerState } from '@ohos.multimedia.avCastPickerParam';
import { Palette } from '../utils/ThemeManager';
import { ColorHex } from '../utils/ColorHex';
import { DanmakuToggle } from './DanmakuToggle';
import { OrientationToggle } from './OrientationToggle';

@Component
export struct PlayerTopBar {
  @Prop title: string = '';
  @Prop subtitle: string = '';
  @Prop videoWidth: number = 0;
  @Prop videoHeight: number = 0;
  @Prop engineTag: string = '';
  @Prop wide: boolean = false;
  @Prop showNetSpeed: boolean = false;
  @Prop netSpeed: string = '';
  @Prop sysTime: string = '';
  @Prop danmakuOn: boolean = false;
  @Prop orientationMode: string = 'system';
  @Prop isDark: boolean = false;
  @Prop leftInset: number = 0;
  @Prop rightInset: number = 0;
  @Prop topInset: number = 0;

  onBack: () => void = (): void => {};
  onToggleDanmaku: () => void = (): void => {};
  onToggleOrientation: () => void = (): void => {};
  onCastAppear: () => void = (): void => {};
  onCastDisappear: () => void = (): void => {};
  onCastTouch: () => void = (): void => {};

  /** 窄屏且分集名过长时让位给分辨率与内核标识，避免三行挤压或截断 */
  private showResolution(): boolean {
    if (this.videoWidth <= 0 || this.videoHeight <= 0) return false;
    return this.wide || this.subtitle.length <= 12;
  }

  /** 窄屏网速仅作为副标题空闲时的兜底信息，宽屏统一在右侧显示 */
  private fallbackNetSpeed(): string {
    if (this.wide || !this.showNetSpeed) return '';
    if (this.subtitle.length > 0 || this.showResolution()) return '';
    return this.netSpeed;
  }

  build() {
    Row() {
      Row() {
        SymbolGlyph($r('sys.symbol.chevron_left'))
          .fontSize(24)
          .fontColor([$r('app.color.media_text')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(48)
      .height(48)
      .borderRadius(24)
      .backgroundColor($r('app.color.media_overlay'))
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)
      .responseRegion({ x: 0, y: -2, width: '100%', height: 48 })
      .accessibilityDescription('返回上一页')
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .stateStyles({
        pressed: { opacity: 0.6 },
        disabled: { opacity: 0.4 }
      })
      .onClick(() => { this.onBack(); })

      Column() {
        Text(this.title)
          .fontSize(16)
          .fontColor($r('app.color.media_text'))
          .fontWeight(FontWeight.Medium)
          .width('100%')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        Row({ space: 6 }) {
          if (this.subtitle.length > 0) {
            Text(this.subtitle)
              .fontSize(13)
              .fontColor($r('app.color.media_text_secondary'))
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          if (this.showResolution()) {
            Text('[' + this.videoWidth + ' X ' + this.videoHeight + ']')
              .fontSize(12)
              .fontColor(Palette.accent())
              .flexShrink(0)
              .maxLines(1)
          }
          if (this.fallbackNetSpeed().length > 0) {
            Text(this.fallbackNetSpeed())
              .fontSize(12)
              .fontColor($r('app.color.media_text_secondary'))
              .flexShrink(0)
              .maxLines(1)
          }
          if (this.engineTag.length > 0) {
            Text(this.engineTag)
              .fontSize(11)
              .fontColor(Palette.accent())
              .padding({ left: 6, right: 6, top: 1, bottom: 1 })
              .borderRadius(8)
              .backgroundColor($r('app.color.media_overlay'))
              .flexShrink(0)
              .maxLines(1)
          }
        }
        .width('100%')
        .margin({ top: 2 })
      }
      .layoutWeight(1)
      .margin({ left: 8 })
      .alignItems(HorizontalAlign.Start)

      Row() {
        if (this.wide && this.showNetSpeed) {
          Text(this.netSpeed)
            .fontSize(14)
            .fontColor($r('app.color.media_text_secondary'))
            .margin({ right: 10 })
        }
        if (this.wide && this.sysTime.length > 0) {
          Text(this.sysTime)
            .fontSize(14)
            .fontColor($r('app.color.media_text'))
            .margin({ right: 10 })
        }
        DanmakuToggle({
          isOn: this.danmakuOn,
          marginLeft: true,
          onToggle: (): void => { this.onToggleDanmaku(); }
        })
        OrientationToggle({
          mode: this.orientationMode,
          marginLeft: true,
          onToggle: (): void => { this.onToggleOrientation(); }
        })
        AVCastPicker({
          normalColor: ColorHex.white,
          activeColor: this.isDark ? ColorHex.brandDark : ColorHex.brand,
          sessionType: 'video',
          onStateChange: (state: AVCastPickerState): void => {
            if (state === AVCastPickerState.STATE_APPEARING) {
              this.onCastAppear();
            } else if (state === AVCastPickerState.STATE_DISAPPEARING) {
              this.onCastDisappear();
            }
          }
        })
          .width(24)
          .height(24)
          .responseRegion({ x: -12, y: -12, width: 48, height: 48 })
          .accessibilityDescription('投屏')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .margin({ left: 8 })
          .onTouch((e: TouchEvent): void => { if (e.type === TouchType.Down) { this.onCastTouch(); } })
      }
      .flexShrink(0)
    }
    .width('100%')
    .height(56 + this.topInset)
    .padding({ left: 12 + this.leftInset, right: 12 + this.rightInset, top: this.topInset })
    .alignItems(VerticalAlign.Center)
    .linearGradient({
      direction: GradientDirection.Bottom,
      colors: [[$r('app.color.media_scrim'), 0.0], [$r('app.color.media_overlay'), 0.55], [$r('app.color.transparent'), 1.0]]
    })
  }
}
