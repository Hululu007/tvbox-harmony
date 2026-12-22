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
import { GlassScene, blurStyleFor, blurOptions, tintFor, glowOpacityFor } from '../utils/MaterialSpec';
import { TabBarItem } from './TabBarItem';
import { Motion } from '../utils/DesignSystem';
import { hilog } from '@kit.PerformanceAnalysisKit';

@Component
export struct FloatingTabBar {
  @StorageProp('materialRevision') materialRevision: number = 0;
  @Prop active: string = 'home'; // home | live | history | favorite | settings
  @Prop isLand: boolean = false;
  @Prop isDark: boolean = true;
  @Prop rightInset: number = 0;
  @Prop bottomInset: number = 0;
  @Prop show: boolean = true;

  /** 胶囊底色：深色接近不透明压住模糊后的浅灰，浅色保留玻璃感（对齐 legado navBackgroundAlpha） */
  private barBackground(rev: number): ResourceColor {
    return tintFor(GlassScene.BOTTOM_TAB_BAR, rev);
  }

  /** 1vp 细描边：用 onSurface 的低透明色，浅色下也能立起轮廓 */
  private barBorder(): ResourceColor {
    return $r('app.color.glass_border');
  }

  private tabHighlight(isActive: boolean): ResourceColor {
    if (!isActive) { return Color.Transparent; }
    return $r('app.color.interactive_select');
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
      // 返回栈中已存在的 HomePage：优先 back，不重建、不触发 aboutToAppear，避免列表重新加载。
      // 注意：router.back({url}) 在栈中找不到目标页时是「静默失败」——不抛异常也不跳转，
      // 故先用 getStateByUrl 预检；不在栈中（如设置页作为入口页）时直接 replaceUrl 兜底。
      const r = this.getUIContext().getRouter();
      const homeStates: Array<router.RouterState> = r.getStateByUrl('pages/HomePage');
      if (homeStates.length > 0) {
        try {
          r.back({ url: 'pages/HomePage' });
          // 兜底：个别返回栈状态下 back({url}) 仍可能静默失败，延迟用 name（页面文件名）复核
          setTimeout((): void => {
            try {
              const cur: string = String(r.getState().name ?? '');
              if (cur.length > 0 && cur !== 'HomePage') {
                hilog.info(0x0001, 'FloatingTabBar', 'home back no-op, fallback replaceUrl from %{public}s', cur);
                r.replaceUrl({ url: 'pages/HomePage' }).catch((): void => {});
              }
            } catch (_e) {}
          }, 250);
          return;
        } catch (_e) {}
      }
      hilog.info(0x0001, 'FloatingTabBar', 'home not in stack, fallback replaceUrl from %{public}s',
        String(r.getState().name ?? ''));
      r.replaceUrl({ url: 'pages/HomePage' }).catch((): void => {});
      return;
    }
    router.pushUrl({ url: url }).catch((): void => {});
  }

  build() {
    if (this.isLand) {
      Column() {
        Column() {
          TabBarItem({ label: '主页', icon: $r('sys.symbol.house'), active: this.active === 'home', itemWidth: 56, isDark: this.isDark, onTap: (): void => { this.go('home'); } })
          TabBarItem({ label: '直播', icon: $r('sys.symbol.video'), active: this.active === 'live', itemWidth: 56, isDark: this.isDark, onTap: (): void => { this.go('live'); } })
          TabBarItem({ label: '历史', icon: $r('sys.symbol.clock'), active: this.active === 'history', itemWidth: 56, isDark: this.isDark, onTap: (): void => { this.go('history'); } })
          TabBarItem({ label: '收藏', icon: $r('sys.symbol.star'), active: this.active === 'favorite', itemWidth: 56, isDark: this.isDark, onTap: (): void => { this.go('favorite'); } })
          TabBarItem({ label: '设置', icon: $r('sys.symbol.gearshape'), active: this.active === 'settings', itemWidth: 56, isDark: this.isDark, onTap: (): void => { this.go('settings'); } })
        }
        .width(56)
        .height(280)
        .borderRadius(999)
        .clip(true)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor(this.barBackground(this.materialRevision))
        .backgroundBlurStyle(blurStyleFor(GlassScene.BOTTOM_TAB_BAR, this.materialRevision), blurOptions(this.isDark))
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
            .opacity(glowOpacityFor(GlassScene.BOTTOM_TAB_BAR, this.materialRevision))
            .hitTestBehavior(HitTestMode.None)
          Row()
            .width('100%').height(1)
            .position({ x: 0, y: 0 })
            .linearGradient({ angle: 90, colors: [[Color.Transparent, 0], [$r('app.color.glow_seam'), 0.5], [Color.Transparent, 1]] })
            .hitTestBehavior(HitTestMode.None)
          TabBarItem({ label: '主页', icon: $r('sys.symbol.house'), active: this.active === 'home', itemWidth: 64, isDark: this.isDark, onTap: (): void => { this.go('home'); } })
          TabBarItem({ label: '直播', icon: $r('sys.symbol.video'), active: this.active === 'live', itemWidth: 64, isDark: this.isDark, onTap: (): void => { this.go('live'); } })
          TabBarItem({ label: '历史', icon: $r('sys.symbol.clock'), active: this.active === 'history', itemWidth: 64, isDark: this.isDark, onTap: (): void => { this.go('history'); } })
          TabBarItem({ label: '收藏', icon: $r('sys.symbol.star'), active: this.active === 'favorite', itemWidth: 64, isDark: this.isDark, onTap: (): void => { this.go('favorite'); } })
          TabBarItem({ label: '设置', icon: $r('sys.symbol.gearshape'), active: this.active === 'settings', itemWidth: 64, isDark: this.isDark, onTap: (): void => { this.go('settings'); } })
        }
        .width(320)
        .height(56)
        .borderRadius(999)
        .clip(true)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .backgroundColor(this.barBackground(this.materialRevision))
        .backgroundBlurStyle(blurStyleFor(GlassScene.BOTTOM_TAB_BAR, this.materialRevision), blurOptions(this.isDark))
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
