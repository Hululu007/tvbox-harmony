/**
 * 悬浮胶囊底部导航（共享组件）。
 * 历史 / 收藏 / 设置页叠加此组件，保持底部导航常驻（不随滚动隐藏）。
 * 竖屏底部横排胶囊，横屏右侧竖排胶囊。
 */
import { router } from '@kit.ArkUI';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor } from '../utils/MaterialSpec';
import { Motion } from '../utils/DesignSystem';

@Component
export struct FloatingTabBar {
  @Prop active: string = 'home'; // home | live | history | favorite | settings
  @Prop isLand: boolean = false;
  @Prop isDark: boolean = true;
  @Prop rightInset: number = 0;
  @Prop bottomInset: number = 0;
  @Prop show: boolean = true;

  @Builder
  TabItem(label: string, icon: Resource, active: boolean, itemWidth: number, action: () => void) {
    Column({ space: 4 }) {
      SymbolGlyph(icon)
        .fontSize(24)
        .fontColor([active ? Palette.accent() : Palette.textSecondary(this.isDark)])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      Text(label)
        .fontSize(12)
        .fontColor(active ? Palette.accent() : Palette.textSecondary(this.isDark))
        .fontWeight(active ? FontWeight.Medium : FontWeight.Normal)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width(itemWidth)
    .height(56)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .accessibilityDescription(label)
    .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
    .animation({ duration: 200, curve: Curve.FastOutSlowIn })
    .onClick(() => action())
  }

  private go(tab: string): void {
    if (tab === this.active) return;
    // 从历史/收藏/设置切到主页时用 clear，避免栈无限增长
    let url: string = '';
    if (tab === 'home') { url = 'pages/HomePage'; }
    else if (tab === 'live') { url = 'pages/LivePlayPage'; }
    else if (tab === 'history') { url = 'pages/HistoryPage'; }
    else if (tab === 'favorite') { url = 'pages/FavoritePage'; }
    else if (tab === 'settings') { url = 'pages/SettingsPage'; }
    if (url.length === 0) return;
    if (tab === 'home') {
      // 返回栈中已存在的 HomePage：不重建、不触发 aboutToAppear，避免列表重新加载
      try {
        this.getUIContext().getRouter().back({ url: 'pages/HomePage' });
      } catch (_e) {
        router.pushUrl({ url: url }).catch((): void => {});
      }
      return;
    }
    router.pushUrl({ url: url }).catch((): void => {});
  }

  build() {
    if (this.isLand) {
      Column() {
        Column() {
          this.TabItem('主页', $r('sys.symbol.house'), this.active === 'home', 56, (): void => { this.go('home'); })
          this.TabItem('直播', $r('sys.symbol.video'), this.active === 'live', 56, (): void => { this.go('live'); })
          this.TabItem('历史', $r('sys.symbol.clock'), this.active === 'history', 56, (): void => { this.go('history'); })
          this.TabItem('收藏', $r('sys.symbol.star'), this.active === 'favorite', 56, (): void => { this.go('favorite'); })
          this.TabItem('设置', $r('sys.symbol.gearshape'), this.active === 'settings', 56, (): void => { this.go('settings'); })
        }
        .width(56)
        .height(280)
        .borderRadius(999)
        .clip(true)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor(tintFor(GlassScene.BOTTOM_TAB_BAR))
        .backgroundBlurStyle(blurStyleFor(GlassScene.BOTTOM_TAB_BAR), blurOptions(this.isDark))
        .systemMaterial(materialFor(GlassScene.BOTTOM_TAB_BAR))
        .border({ width: 1, color: $r('app.color.glass_border_bright') })
        .shadow({ radius: 24, color: $r('app.color.glass_border'), offsetX: 0, offsetY: 8 })
        .opacity(this.show ? 1 : 0)
        .translate({ x: this.show ? 0 : 120 })
        .animation({ duration: Motion.DUR_BASE, curve: Motion.spring() })
        .hitTestBehavior(this.show ? HitTestMode.Transparent : HitTestMode.None)
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.End)
      .padding({ right: 16 + this.rightInset })
      .hitTestBehavior(this.show ? HitTestMode.Transparent : HitTestMode.None)
    } else {
      Column() {
        Row() {
          this.TabItem('主页', $r('sys.symbol.house'), this.active === 'home', 64, (): void => { this.go('home'); })
          this.TabItem('直播', $r('sys.symbol.video'), this.active === 'live', 64, (): void => { this.go('live'); })
          this.TabItem('历史', $r('sys.symbol.clock'), this.active === 'history', 64, (): void => { this.go('history'); })
          this.TabItem('收藏', $r('sys.symbol.star'), this.active === 'favorite', 64, (): void => { this.go('favorite'); })
          this.TabItem('设置', $r('sys.symbol.gearshape'), this.active === 'settings', 64, (): void => { this.go('settings'); })
        }
        .width(320)
        .height(56)
        .borderRadius(999)
        .clip(true)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .backgroundColor(tintFor(GlassScene.BOTTOM_TAB_BAR))
        .backgroundBlurStyle(blurStyleFor(GlassScene.BOTTOM_TAB_BAR), blurOptions(this.isDark))
        .systemMaterial(materialFor(GlassScene.BOTTOM_TAB_BAR))
        .border({ width: 1, color: $r('app.color.glass_border_bright') })
        .shadow({ radius: 24, color: $r('app.color.glass_border'), offsetX: 0, offsetY: 8 })
        .opacity(this.show ? 1 : 0)
        .translate({ y: this.show ? 0 : 120 })
        .animation({ duration: Motion.DUR_BASE, curve: Motion.spring() })
        .hitTestBehavior(this.show ? HitTestMode.Transparent : HitTestMode.None)
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.End)
      .alignItems(HorizontalAlign.Center)
      .padding({ bottom: 10 + Math.min(this.bottomInset, 8) })
      .hitTestBehavior(this.show ? HitTestMode.Transparent : HitTestMode.None)
    }
  }
}
