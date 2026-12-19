/**
 * 统一页面外壳（全自绘顶栏）：
 * 所有页面顶栏统一为自绘沉浸形态（与首页 TopBar 一致），不再使用 Navigation 系统标题栏，
 * 消除系统标题栏与自绘顶栏混用导致的切页跳变。
 * - 普通页：顶部自绘「返回 + 标题 + 右侧操作」一行，56vp 高，surface 底 + 细分割线。
 * - 沉浸页（hideTitleBar: true）：整条顶栏隐藏，由页面自身画顶栏（首页/直播/播放等）。
 */
import { router } from '@kit.ArkUI';
import { Palette } from '../utils/ThemeManager';

@Component
export struct PageNav {
  @Prop title: string = '';
  @Prop subtitle: string = '';
  @Prop showBack: boolean = true;
  @Prop hideTitleBar: boolean = false;
  @Prop topInset: number = 0;
  @Prop isDark: boolean = true;
  onBack: () => void = (): void => { router.back(); };
  @Prop actionText: string = '';
  onAction: () => void = (): void => {};
  @BuilderParam content: () => void;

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
    .backgroundColor(Palette.surface(this.isDark))
    .border({ width: { bottom: 1 }, color: Palette.border(this.isDark) })
    }
    .width('100%')
    .padding({ top: this.topInset })
    .backgroundColor(Palette.surface(this.isDark))
  }

  build() {
    Navigation() {
      Column() {
        if (!this.hideTitleBar) {
          this.topBar()
        }
        Column() {
          this.content()
        }
        .width('100%')
        .layoutWeight(1)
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
