/**
 * 系统 Navigation 页面外壳：
 * 顶栏改用 Navigation 的 title + systemMaterial，内容区走 Navigation 根容器。
 * 全屏/自定义顶栏页面传 hideTitleBar: true。
 */
import { router } from '@kit.ArkUI';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, materialFor } from '../utils/MaterialSpec';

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
  titleBuilder() {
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
          .fontWeight(FontWeight.Bold)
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
          .fontColor(Palette.textPrimary(this.isDark))
          .padding({ left: 8, right: 16 })
          .onClick(() => { this.onAction(); })
      }
    }
    .width('100%')
    .height('100%')
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Navigation() {
      Column() {
        this.content()
      }
      .width('100%')
      .height('100%')
    }
    .title(this.titleBuilder, { systemMaterial: materialFor(GlassScene.APP_TOP_BAR) })
    .titleMode(NavigationTitleMode.Mini)
    .mode(NavigationMode.Stack)
    .hideBackButton(true)
    .hideTitleBar(this.hideTitleBar)
    .width('100%')
    .height('100%')
    .padding({ top: this.topInset })
    .backgroundColor(Palette.surface(this.isDark))
  }
}
