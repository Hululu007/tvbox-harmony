/**
 * 播放器沉浸式系统栏统一控制。
 *
 * 画中画进入/退出时，系统可能把主窗口的 SystemBar 恢复成默认（含 status），
 * 仅靠 aboutToAppear / initNormalPlayer 隐藏一次会在「返回全屏」后失效。
 * 这里统一收敛隐藏、PiP 还原延时复刷、退出播放页恢复，避免各播放页各自为政。
 */
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ColorHex } from './ColorHex';

const DOMAIN: number = 0x0001;
const TAG: string = 'PlayerSystemBars';

export class PlayerSystemBars {
  /** PiP 还原延时复刷定时器，恢复系统栏或下一次还原时先清理，避免叠加 */
  private static pendingTimers: number[] = [];

  private static clearPending(): void {
    for (let i: number = 0; i < PlayerSystemBars.pendingTimers.length; i++) {
      clearTimeout(PlayerSystemBars.pendingTimers[i]);
    }
    PlayerSystemBars.pendingTimers = [];
  }

  /** 隐藏顶部状态栏（保留导航条），黑底白字 + 全屏布局 */
  static hideStatus(ctx: common.UIAbilityContext): void {
    PlayerSystemBars.applyHideStatus(ctx).catch((e: Object): void => {
      hilog.warn(DOMAIN, TAG, 'hideStatus failed: %{public}s', String(e));
    });
  }

  private static async applyHideStatus(ctx: common.UIAbilityContext): Promise<void> {
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      await win.setWindowLayoutFullScreen(true);
      await win.setWindowSystemBarEnable(['navigation']);
      const barProps: window.SystemBarProperties = {
        statusBarColor: ColorHex.black,
        navigationBarColor: ColorHex.black,
        statusBarContentColor: ColorHex.white,
        navigationBarContentColor: ColorHex.white
      };
      await win.setWindowSystemBarProperties(barProps);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'applyHideStatus failed: %{public}s', String(e));
    }
  }

  /**
   * 画中画返回全屏 / 页面回前台时调用：立即隐藏并延时复刷两次。
   * PiP 的 ABOUT_TO_RESTORE、STOPPED、onPageShow、WINDOW_SHOWN 时序在不同机型上
   * 先后不一，系统可能在其中任一步之后重置 SystemBar，因此分三次覆盖。
   */
  static hideStatusAfterRestore(ctx: common.UIAbilityContext): void {
    PlayerSystemBars.clearPending();
    PlayerSystemBars.hideStatus(ctx);
    const delays: number[] = [160, 480];
    for (let i: number = 0; i < delays.length; i++) {
      const id: number = setTimeout((): void => {
        PlayerSystemBars.hideStatus(ctx);
      }, delays[i]);
      PlayerSystemBars.pendingTimers.push(id);
    }
  }

  /** 退出播放页：恢复状态栏并按当前主题设置透明栏色，避免影响普通页面 */
  static restore(ctx: common.UIAbilityContext, isDark: boolean): void {
    PlayerSystemBars.clearPending();
    const apply = async (): Promise<void> => {
      try {
        const win: window.Window = await window.getLastWindow(ctx);
        await win.setWindowSystemBarEnable(['status', 'navigation']);
        const props: window.SystemBarProperties = {
          statusBarColor: ColorHex.transparent,
          navigationBarColor: ColorHex.transparent,
          statusBarContentColor: isDark ? ColorHex.white : ColorHex.black,
          navigationBarContentColor: isDark ? ColorHex.white : ColorHex.black
        };
        await win.setWindowSystemBarProperties(props);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'restore failed: %{public}s', String(e));
      }
    };
    apply().catch((): void => {});
  }
}
