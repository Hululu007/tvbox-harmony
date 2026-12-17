import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

/**
 * mpv 独立进程 Ability：避免与 EntryAbility 中的 JVM/QuickJS native 库混用，
 * 导致 mpv_create() 返回空。
 */
export default class MpvPlayerAbility extends UIAbility {
  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    AppStorage.setOrCreate('mpvPlayerParams', want.parameters ?? {});
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/MpvPlayerPage', (err: Error): void => {
      if (err) { return; }
    });
  }

  onDestroy(): void {}
}
