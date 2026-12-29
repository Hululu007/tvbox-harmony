/**
 * 设置 - 备份还原页（兼容外部跳转入口）
 * 实际内容由 BackupRestorePanel 提供，设置页「备份还原」Tab 直接复用同一面板。
 */
import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { SafeAreaBinding } from '../utils/SafeAreaHelper';
import { BackupRestorePanel } from '../components/BackupRestorePanel';
import { Palette } from '../utils/ThemeManager';
import { PageNav } from '../components/PageNav';

@Entry
@Component
struct BackupRestorePage {
  @StorageProp('isDarkMode') isDark: boolean = true;
  @State topInset: number = 38;
  @State scrollY: number = 0;
  @State private navTouching: boolean = false;
  @State bottomInset: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State leftInset: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightInset: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  private safeArea: SafeAreaBinding = new SafeAreaBinding();

  aboutToAppear(): void {
    this.safeArea.init(this.getUIContext().getHostContext() as common.UIAbilityContext, {
      setTop: (v: number): void => { if (v > 0) this.topInset = v; },
      setBottom: (v: number): void => { this.bottomInset = v; },
      setLeft: (v: number): void => { this.leftInset = v; },
      setRight: (v: number): void => { this.rightInset = v; }
    });
  }
  aboutToDisappear(): void { this.safeArea.close(); }
  // 统一页面转场：淡入淡出替代系统默认滑动，消除大屏切换跳切感
  pageTransition() {
    PageTransitionEnter({ type: RouteType.None, duration: 150, curve: Curve.EaseOut })
      .opacity(0)
    PageTransitionExit({ type: RouteType.None, duration: 120, curve: Curve.EaseIn })
      .opacity(0)
  }

  build() {
    Stack() {
      PageNav({ title: '备份还原', topInset: this.topInset, isDark: this.isDark , autoHideTopBar: true, scrollY: this.scrollY }) {
        Column() {
          Scroll() {
            BackupRestorePanel()
          }
          .layoutWeight(1)
            .onDidScroll((_x: number, y: number): void => { if (this.navTouching) { this.scrollY = y; } })
            .onTouch((event: TouchEvent): void => { this.navTouching = event.type === TouchType.Down || event.type === TouchType.Move; })
        }
        .width('100%').height('100%')
        .padding({ top: this.topInset + 56, bottom: this.bottomInset, left: this.leftInset, right: this.rightInset })
      }
    }
    .width('100%').height('100%')
  }
}
