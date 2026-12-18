import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window, KeyboardAvoidMode } from '@kit.ArkUI';
import { setPreferencesContext } from '../utils/PreferencesUtil';
import { ColorHex } from '../utils/ColorHex';

/**
 * mpv 独立进程 Ability：避免与 EntryAbility 中的 JVM/QuickJS native 库混用，
 * 导致 mpv_create() 返回空。
 */
export default class MpvPlayerAbility extends UIAbility {
  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    setPreferencesContext(this.context);
    AppStorage.setOrCreate('mpvPlayerParams', want.parameters ?? {});
  }

  onNewWant(want: Want): void {
    // Ability 复用时不会重新 onCreate/loadContent：更新参数并通知页面重新加载
    AppStorage.setOrCreate('mpvPlayerParams', want.parameters ?? {});
    try {
      this.context.eventHub.emit('mpv-new-params');
    } catch (_e) {}
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/MpvPlayerPage', (err: Error): void => {
      if (err) { return; }
      const win: window.Window = windowStage.getMainWindowSync();
      try { win.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE); } catch (_e) {}
      try {
        win.setWindowLayoutFullScreen(true).catch((): void => {});
        const barProps: window.SystemBarProperties = {
          statusBarColor: ColorHex.transparent,
          navigationBarColor: ColorHex.transparent,
          statusBarContentColor: ColorHex.white,
          navigationBarContentColor: ColorHex.white
        };
        win.setWindowSystemBarProperties(barProps).catch((): void => {});
      } catch (_e) {}
    });
  }

  onDestroy(): void {}
}
