/**
 * 底部导航单项（首页 BottomTabBar 与 FloatingTabBar 共用）。
 * 点击弹动：快速按压缩到 0.78 -> springMotion(0.32, 0.42) 弹回 1.0（带过冲）。
 * 点击后延迟约 110ms 再触发跳转，保证按下弹动可见；
 * 页面切换后，新页选中项挂载时再做一次弹入回弹。
 */
import { curves } from '@kit.ArkUI';
import { Palette } from '../utils/ThemeManager';

const TAP_DELAY_MS: number = 110;

@Component
export struct TabBarItem {
  @Prop label: string = '';
  @Prop icon: Resource = $r('sys.symbol.house');
  @Watch('onActiveChanged')
  @Prop active: boolean = false;
  @Prop itemWidth: number = 64;
  @Prop isDark: boolean = true;
  onTap: () => void = (): void => {};

  @State private scaleValue: number = 1.0;
  @State private liftY: number = 0;
  private bounceTimer: number = -1;
  private tapTimer: number = -1;

  aboutToAppear(): void {
    // 新页挂载时选中项做一次弹入回弹（切页后也有反馈）
    if (this.active) {
      this.playPop();
    }
  }

  aboutToDisappear(): void {
    if (this.bounceTimer !== -1) {
      clearTimeout(this.bounceTimer);
      this.bounceTimer = -1;
    }
    if (this.tapTimer !== -1) {
      clearTimeout(this.tapTimer);
      this.tapTimer = -1;
    }
  }

  private onActiveChanged(): void {
    if (this.active) {
      this.playPop();
    }
  }

  /** 选中态弹入：0.84 -> 1.0 spring 回弹 */
  private playPop(): void {
    const ctx = this.getUIContext();
    this.scaleValue = 0.84;
    if (this.bounceTimer !== -1) {
      clearTimeout(this.bounceTimer);
    }
    this.bounceTimer = setTimeout((): void => {
      this.bounceTimer = -1;
      ctx.animateTo({ duration: 520, curve: curves.springMotion(0.32, 0.42) }, () => {
        this.scaleValue = 1.0;
        this.liftY = 0;
      });
    }, 20);
  }

  /** 点击弹动：快速压下 0.78 -> spring 弹回（带过冲），延迟触发跳转 */
  private playBounce(): void {
    const ctx = this.getUIContext();
    if (this.bounceTimer !== -1) {
      clearTimeout(this.bounceTimer);
    }
    if (this.tapTimer !== -1) {
      clearTimeout(this.tapTimer);
    }
    ctx.animateTo({ duration: 70, curve: Curve.EaseOut }, () => {
      this.scaleValue = 0.78;
      this.liftY = 2;
    });
    this.bounceTimer = setTimeout((): void => {
      this.bounceTimer = -1;
      ctx.animateTo({ duration: 560, curve: curves.springMotion(0.32, 0.42) }, () => {
        this.scaleValue = 1.0;
        this.liftY = 0;
      });
    }, 70);
    this.tapTimer = setTimeout((): void => {
      this.tapTimer = -1;
      this.onTap();
    }, TAP_DELAY_MS);
  }

  build() {
    Column({ space: 4 }) {
      SymbolGlyph(this.icon)
        .fontSize(24)
        .fontColor([this.active ? Palette.accent() : Palette.textSecondary(this.isDark)])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      Text(this.label)
        .fontSize(12)
        .fontColor(this.active ? Palette.accent() : Palette.textSecondary(this.isDark))
        .fontWeight(this.active ? FontWeight.Medium : FontWeight.Normal)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width(this.itemWidth)
    .height(56)
    .borderRadius(14)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(this.active ? $r('app.color.interactive_select') : Color.Transparent)
    .accessibilityDescription(this.label)
    .stateStyles({ pressed: { opacity: 0.85 }, disabled: { opacity: 0.4 } })
    .shadow({ radius: this.active ? 14 : 0, color: $r('app.color.glass_sheen'), offsetX: 0, offsetY: 0 })
    .scale({ x: this.scaleValue, y: this.scaleValue })
    .translate({ y: this.liftY })
    .onClick((): void => {
      this.playBounce();
    })
  }
}
