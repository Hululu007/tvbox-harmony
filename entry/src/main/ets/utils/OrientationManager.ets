/**
 * 方向管理 - 跟随系统/横屏/竖屏
 * 用 window.setPreferredOrientation 控制，并持久化。
 */
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import hilog from '@ohos.hilog';
import { PreferencesUtil } from './PreferencesUtil';

const DOMAIN: number = 0x0001;
const TAG: string = 'OrientationManager';

export type OrientMode = 'system' | 'landscape' | 'portrait';
export const ORIENT_KEY: string = 'app_orient_mode';

export class OrientationManager {
  static getSavedMode(): OrientMode {
    const v: string = PreferencesUtil.getSync(ORIENT_KEY, 'system');
    if (v === 'landscape' || v === 'portrait') { return v; }
    return 'system';
  }

  static modeLabel(mode: OrientMode): string {
    if (mode === 'landscape') { return '横屏'; }
    if (mode === 'portrait') { return '竖屏'; }
    return '跟随系统';
  }

  static modeToOrientation(mode: OrientMode): window.Orientation {
    // AUTO_ROTATION_PORTRAIT / AUTO_ROTATION_LANDSCAPE 不受控制中心旋转开关约束，
    // 且允许传感器在 0/180（或 90/270）间选择，避免开关关闭时「横屏回不去竖屏」。
    if (mode === 'landscape') { return window.Orientation.AUTO_ROTATION_LANDSCAPE; }
    if (mode === 'portrait') { return window.Orientation.AUTO_ROTATION_PORTRAIT; }
    return window.Orientation.AUTO_ROTATION_RESTRICTED;
  }

  /** 对窗口应用目标方向；若已是同值则先复位再设置，避免系统忽略同值调用导致切换无效 */
  static async setWindowOrientation(win: window.Window, orientation: window.Orientation): Promise<void> {
    try {
      if (win.getPreferredOrientation() === orientation) {
        await win.setPreferredOrientation(window.Orientation.UNSPECIFIED);
      }
    } catch (_e) {
      // getPreferredOrientation 在部分版本/窗口状态下不可用，直接 set 即可
    }
    await win.setPreferredOrientation(orientation);
  }

  /** 按方向枚举应用窗口方向，不改写持久化偏好（用于直播全屏/折叠等临时切换） */
  static async applyOrientation(ctx: common.UIAbilityContext, orientation: window.Orientation): Promise<void> {
    try {
      const win = await window.getLastWindow(ctx);
      await OrientationManager.setWindowOrientation(win, orientation);
      hilog.info(DOMAIN, TAG, 'applyOrientation orientation=%{public}d', orientation);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'applyOrientation failed orientation=%{public}d err=%{public}s', orientation, String(e));
    }
  }

  static async applyMode(ctx: common.UIAbilityContext, mode: OrientMode): Promise<void> {
    // 先落盘再应用窗口，避免页面跳转时读到旧偏好把方向改回去
    await OrientationManager.saveMode(mode);
    try {
      const win = await window.getLastWindow(ctx);
      await OrientationManager.setWindowOrientation(win, OrientationManager.modeToOrientation(mode));
      hilog.info(DOMAIN, TAG, 'applyMode mode=%{public}s orientation=%{public}d',
        mode, OrientationManager.modeToOrientation(mode));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'applyMode failed mode=%{public}s err=%{public}s', mode, String(e));
    }
  }

  /** 仅持久化方向偏好，不改变当前窗口方向 */
  static async saveMode(mode: OrientMode): Promise<void> {
    await PreferencesUtil.put(ORIENT_KEY, mode);
  }

  /** 离开播放页后恢复用户保存的方向偏好（跟随系统时即恢复跟随系统） */
  static async resetToSystem(ctx: common.UIAbilityContext): Promise<void> {
    await OrientationManager.applySavedMode(ctx);
  }

  /** 非播放页面进入时按「设置-通用」保存的方向恢复窗口；已一致则不重复设置以免闪烁 */
  static async applySavedMode(ctx: common.UIAbilityContext): Promise<void> {
    try {
      const saved: OrientMode = OrientationManager.getSavedMode();
      const target: window.Orientation = OrientationManager.modeToOrientation(saved);
      const win = await window.getLastWindow(ctx);
      if (win.getPreferredOrientation() === target) return;
      await OrientationManager.setWindowOrientation(win, target);
      hilog.info(DOMAIN, TAG, 'applySavedMode mode=%{public}s orientation=%{public}d', saved, target);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'applySavedMode failed err=%{public}s', String(e));
    }
  }

  /** 仅应用方向到窗口，不改写持久化偏好（用于启动/页面恢复） */
  static async applyWindowMode(ctx: common.UIAbilityContext, mode: OrientMode): Promise<void> {
    try {
      const win = await window.getLastWindow(ctx);
      await OrientationManager.setWindowOrientation(win, OrientationManager.modeToOrientation(mode));
      hilog.info(DOMAIN, TAG, 'applyWindowMode mode=%{public}s orientation=%{public}d',
        mode, OrientationManager.modeToOrientation(mode));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'applyWindowMode failed mode=%{public}s err=%{public}s', mode, String(e));
    }
  }
}
