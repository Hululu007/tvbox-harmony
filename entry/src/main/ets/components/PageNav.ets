/**
 * 统一页面外壳（全自绘顶栏 + 滚动自动隐藏）：
 * 所有页面顶栏统一为自绘沉浸形态（与首页 TopBar 一致），不再使用 Navigation 系统标题栏。
 * 顶栏叠在内容之上，向下滚动自动隐藏、向上或回顶自动显示（与首页一致）。
 * - 普通页：顶部自绘「返回 + 标题 + 右侧操作」一行，56vp 高，surface 底 + 细分割线。
 * - 沉浸页（hideTitleBar: true）：整条顶栏隐藏，由页面自身画顶栏（首页/直播/播放等）。
 *
 * 普通页用法：PageNav({ ..., autoHideTopBar: true, scrollY: this.scrollY })
 *   Scroll() { ... }.onDidScroll((_x: number, y: number): void => { this.scrollY = y; })
 * 不传 autoHideTopBar 时顶栏常驻（兼容未接滚动的页面）。
 */
import { router } from '@kit.ArkUI';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor } from '../utils/MaterialSpec';
import { Motion } from '../utils/DesignSystem';

@Component
export struct PageNav {
  @StorageProp('materialRevision') materialRevision: number = 0;
  @Prop title: string = '';
  @Prop subtitle: string = '';
  @Prop showBack: boolean = true;
  @Prop hideTitleBar: boolean = false;
  @Prop topInset: number = 0;
  @Prop isDark: boolean = true;
  onBack: () => void = (): void => { router.back(); };
  @Prop actionText: string = '';
  onAction: () => void = (): void => {};
  /** 是否随滚动自动隐藏顶栏（首页同款），默认关闭 */
  @Prop autoHideTopBar: boolean = false;
  /** 当前滚动位置，由页面 Scroll.onDidScroll 写入 */
  @Prop @Watch('onScrollYChange') scrollY: number = 0;
  @BuilderParam content: () => void;

  @State private topBarHidden: boolean = false;
  private lastY: number = 0;
  private scrollAccum: number = 0;
  private hiddenAtY: number = 0;

  private onScrollYChange(): void {
    if (!this.autoHideTopBar) { return; }
    const y: number = this.scrollY;
    const goingDown: boolean = y > this.lastY;
    // 回顶显示
    if (y <= 4) {
      if (this.topBarHidden) { this.topBarHidden = false; }
      this.lastY = y;
      return;
    }
    // 向下滚过 8vp 隐藏，并记住隐藏时的位置
    if (goingDown && y >= 8 && !this.topBarHidden) {
      this.topBarHidden = true;
      this.hiddenAtY = y;
    } else if (this.topBarHidden && y < this.hiddenAtY - 10) {
      // 只有明显上滑（比隐藏点低 10vp 以上）才恢复，避免回弹误触发
      this.topBarHidden = false;
    }
    this.lastY = y;
  }

  @Builder
  topBar() {
    Column() {
    Row() {
      if (this.showBack) {
        Row() {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(24)
            .fontColor([Palette.textPrimary(this.isDark)])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(44)
        .height(44)
        .justifyContent(FlexAlign.Center)
        .accessibilityDescription('返回上一页')
        .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
        .onClick(() => { this.onBack(); })
      }

      Column() {
        Text(this.title)
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.subtitle.length > 0) {
          Text(this.subtitle)
            .fontSize(12)
            .fontColor(Palette.textSecondary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: this.showBack ? 0 : 12 })

      if (this.actionText.length > 0) {
        Text(this.actionText)
          .fontSize(14)
          .fontColor(Palette.accent())
          .padding({ left: 8, right: 16 })
          .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
          .onClick(() => { this.onAction(); })
      }
    }
    .width('100%')
    .height(56)
    .padding({ left: 4, right: 4 })
    .alignItems(VerticalAlign.Center)
    .border({ width: { bottom: 0.5 }, color: Palette.glassBorder(this.isDark) })
    }
    .width('100%')
    .padding({ top: this.topInset })
    .position({ x: 0, y: 0 })
    .opacity(this.topBarHidden ? 0 : 1)
    .translate({ y: this.topBarHidden ? -(this.topInset + 56) : 0 })
    .animation({ duration: Motion.DUR_BASE, curve: Motion.spring() })
    .hitTestBehavior(this.topBarHidden ? HitTestMode.None : HitTestMode.Default)
    .backgroundColor(tintFor(GlassScene.APP_TOP_BAR, this.materialRevision))
    // 沉浸光感（指南）：顶栏 ULTRA_THIN 渐变模糊——渐变直接作用于顶栏自身背景
    .linearGradient({ angle: 180, colors: [[Color.Transparent, 0.5], [$r('app.color.glass_top_fade'), 1]] })
    .backgroundBlurStyle(blurStyleFor(GlassScene.APP_TOP_BAR, this.materialRevision), blurOptions(this.isDark))
    .systemMaterial(materialFor(GlassScene.APP_TOP_BAR, this.materialRevision))
  }

  build() {
    Navigation() {
      Stack({ alignContent: Alignment.Top }) {
        // 内容区：顶部预留顶栏高度，滚动时内容从顶栏下方穿过
        Column() {
          this.content()
        }
        .width('100%')
        .height('100%')

        // 顶栏叠在内容之上，随滚动自动隐藏（首页同款）
        if (!this.hideTitleBar) {
          this.topBar()
        }
      }
      .width('100%')
      .height('100%')
    }
    .hideTitleBar(true)
    .mode(NavigationMode.Stack)
    .hideBackButton(true)
    .width('100%')
    .height('100%')
    .backgroundColor(Palette.surface(this.isDark))
  }
}
