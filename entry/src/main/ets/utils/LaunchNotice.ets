import { bundleManager } from '@kit.AbilityKit';
import { UIContext } from '@kit.ArkUI';
import { PreferencesUtil } from './PreferencesUtil';
import { FIRST_LICENSE_NOTICE, releaseNotesFor } from './ReleaseNotes';

/**
 * 冷启动提示：首次版权声明 + 版本更新说明。
 * 放在 Ability 层调用，避免应用恢复到非首页时 HomePage.aboutToAppear 不触发导致提示丢失。
 * 两个偏好键在弹窗前写入，保证多入口调用时只弹一次。
 */
export async function showLaunchNotices(uiContext: UIContext): Promise<void> {
  let version: string = '';
  try {
    const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    version = info.versionName;
  } catch (_e) {
    return;
  }
  if (version.length === 0) return;

  const licenseSeen: boolean = await PreferencesUtil.getBool('license_notice_seen', false);
  const lastVersion: string = await PreferencesUtil.get('last_seen_version', '');

  if (!licenseSeen) {
    await PreferencesUtil.putBool('license_notice_seen', true);
    await PreferencesUtil.put('last_seen_version', version);
    showTextDialog(uiContext, '版权声明', FIRST_LICENSE_NOTICE);
    return;
  }
  if (lastVersion !== version) {
    await PreferencesUtil.put('last_seen_version', version);
    showTextDialog(uiContext, '版本更新', releaseNotesFor(version));
  }
}

/** 供设置页「关于」手动查看，复用同一套弹窗样式 */
export function showTextDialog(uiContext: UIContext, title: string, message: string): void {
  try {
    uiContext.getPromptAction().showDialog({
      title: title,
      message: message,
      buttons: [{ text: '知道了', color: $r('app.color.brand') }]
    }).catch((_e: Error): void => {});
  } catch (_e) {
    // 弹窗失败不打断当前流程
  }
}
