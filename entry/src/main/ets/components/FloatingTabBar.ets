/**
 * 悬浮胶囊底部导航（共享组件）。
 * 历史 / 收藏 / 设置页叠加此组件，保持底部导航常驻（不随滚动隐藏）。
 * 竖屏底部横排胶囊，横屏右侧竖排胶囊。
 *
 * 触压手感与光感对齐 legado-harmony/ui/BottomNav.ets：
 *  - 光感：自绘胶囊不在 systemMaterial 生效范围（会被静默忽略），改用
 *    backgroundColor 深浅区分的半透明实色 + backgroundBlurStyle + 1vp 描边 + 阴影。
 *  - 触压：clickEffect(LIGHT, 0.9) + stateStyles pressed 透明 + 选中态 12% 高亮（官方 select 色）+ 150ms 标准曲线。
 */
import { router } from '@kit.ArkUI';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions } from '../utils/MaterialSpec';
import { Motion } from '../utils/DesignSystem';

@Component
export struct FloatingTabBar {
  @Prop active: string = 'home'; // home | live | history | favorite | settings
  @Prop isLand: boolean = false;
  @Prop isDark: boolean = true;
  @Prop rightInset: number = 0;
  @Prop bottomInset: number = 0;
  @Prop show: boolean = true;

  /** 底部导航项按压态：用于弹性回弹（scale 0.84 -> 1） */
  @State private pressedTab: string = '';

  /** 胶囊底色：深色接近不透明压住模糊后的浅灰，浅色保留玻璃感（对齐 legado navBackgroundAlpha） */
  private barBackground(): ResourceColor {
    return $r('app.color.glass_floating');
  }

  /** 1vp 细描边：用 onSurface 的低透明色，浅色下也能立起轮廓 */
  private barBorder(): ResourceColor {
    return $r('app.color.glass_border');
  }

  private tabHighlight(isActive: boolean): ResourceColor {
    if (!isActive) { return Color.Transparent; }
    return $r('app.color.interactive_select');
  }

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
    .borderRadius(14)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(this.tabHighlight(active))
    .accessibilityDescription(label)
    // 触压：按下轻微透明 + 缩放，松手弹性回弹
    .stateStyles({ pressed: { opacity: 0.85 }, disabled: { opacity: 0.4 } })
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
    .scale({ x: this.pressedTab === label ? 0.84 : 1.0, y: this.pressedTab === label ? 0.84 : 1.0 })
    .shadow({ radius: active ? 14 : 0, color: $r('app.color.glass_sheen'), offsetX: 0, offsetY: 0 })
    .animation({ duration: 260, curve: Motion.springSoft() })
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down || event.type === TouchType.Move) {
        if (this.pressedTab !== label) { this.pressedTab = label; }
      } else if (this.pressedTab === label) {
        this.pressedTab = '';
      }
    })
    .onClick(() => {
      if (this.pressedTab === label) { this.pressedTab = ''; }
      action();
    })
  }

  private go(tab: string): void {
    if (tab === this.active) return;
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
        .backgroundColor(this.barBackground())
        .backgroundBlurStyle(blurStyleFor(GlassScene.BOTTOM_TAB_BAR), blurOptions(this.isDark))
        .border({ width: 1, color: this.barBorder() })
        .shadow({ radius: 28, color: $r('app.color.glass_shadow'), offsetX: 0, offsetY: 10 })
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
      // 沉浸光感（指南）：宽屏底部胶囊右侧渐变蒙层
      .linearGradient({ angle: 90, colors: [[Color.Transparent, 0.86], [$r('app.color.glass_bottom_mask'), 1]] })
      .hitTestBehavior(this.show ? HitTestMode.Transparent : HitTestMode.None)
    } else {
      Column() {
        Row() {
          // 沉浸光感：胶囊内部斜向冷色辉光 + 顶部细高光接缝
          Row()
            .width('100%').height('100%')
            .position({ x: 0, y: 0 })
            .linearGradient({ angle: 135, colors: [[$r('app.color.glass_sheen'), 0], [Color.Transparent, 0.6]] })
            .hitTestBehavior(HitTestMode.None)
          Row()
            .width('100%').height(1)
            .position({ x: 0, y: 0 })
            .linearGradient({ angle: 90, colors: [[Color.Transparent, 0], [$r('app.color.glow_seam'), 0.5], [Color.Transparent, 1]] })
            .hitTestBehavior(HitTestMode.None)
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
        .backgroundColor(this.barBackground())
        .backgroundBlurStyle(blurStyleFor(GlassScene.BOTTOM_TAB_BAR), blurOptions(this.isDark))
        .border({ width: 1, color: this.barBorder() })
        .shadow({ radius: 28, color: $r('app.color.glass_shadow'), offsetX: 0, offsetY: 10 })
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
      // 沉浸光感（指南）：底部 THIN + 渐变颜色蒙层，向下延展内容空间
      .linearGradient({ angle: 180, colors: [[Color.Transparent, 0.82], [$r('app.color.glass_bottom_mask'), 1]] })
      .hitTestBehavior(this.show ? HitTestMode.Transparent : HitTestMode.None)
    }
  }
}
