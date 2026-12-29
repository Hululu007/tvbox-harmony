import { bundleManager } from '@kit.AbilityKit';
import { UIContext } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PreferencesUtil } from './PreferencesUtil';
import { FIRST_LICENSE_NOTICE, releaseNotesFor } from './ReleaseNotes';
import { openNoticeDialog } from './NoticeDialog';

/**
 * 冷启动提示：首次版权声明 + 当前版本更新说明。
 * 放在 Ability 层调用，避免应用恢复到非首页时 HomePage.aboutToAppear 不触发导致提示丢失。
 * 使用 v2 确认键：旧版写入的 license_notice_seen / last_seen_version 不再作为依据，
 * 保证升级到带本逻辑的版本后能真正弹出一次。
 */
let launchNoticeShowing: boolean = false;

export async function showLaunchNotices(uiContext: UIContext): Promise<void> {
  // Ability 与 HomePage 会同时触发；并发打开两个自定义弹窗在部分机型上会闪退
  if (launchNoticeShowing) return;
  launchNoticeShowing = true;
  try {
    await showLaunchNoticesInner(uiContext);
  } finally {
    launchNoticeShowing = false;
  }
}

/** 供其他启动弹窗（如在线源更新提示）串行避让 */
export function isLaunchNoticeBusy(): boolean {
  return launchNoticeShowing;
}

async function showLaunchNoticesInner(uiContext: UIContext): Promise<void> {
  let version: string = '';
  try {
    const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    version = info.versionName;
  } catch (_e) {
    return;
  }
  if (version.length === 0) return;

  const licenseAck: boolean = await PreferencesUtil.getBool('license_ack_v2', false);
  const versionAck: boolean = await PreferencesUtil.getBool('version_ack_v2_' + version, false);
  hilog.info(0x0001, 'LaunchNotice',
    'check version=%{public}s licenseAck=%{public}s versionAck=%{public}s',
    version, String(licenseAck), String(versionAck));

  const showLicense: boolean = !licenseAck;
  const showVersion: boolean = !versionAck;
  if (!showLicense && !showVersion) return;

  // 先落确认标记，避免 Ability 与 HomePage 两个入口重复弹窗
  if (showLicense) await PreferencesUtil.putBool('license_ack_v2', true);
  if (showVersion) await PreferencesUtil.putBool('version_ack_v2_' + version, true);

  if (showLicense) {
    showNoticeDialog(uiContext, '版权声明', FIRST_LICENSE_NOTICE, (): void => {
      if (showVersion) showNoticeDialog(uiContext, '版本更新', releaseNotesFor(version));
    });
    return;
  }
  showNoticeDialog(uiContext, '版本更新', releaseNotesFor(version));
}

function showNoticeDialog(uiContext: UIContext, title: string, message: string,
  onDone?: () => void, raw: boolean = false): void {
  openNoticeDialog(uiContext, title, message, onDone, raw);
}

/** 手动入口：关于页重新查看版权声明 / 版本更新（raw=true 保留版本分段原文） */
export function showTextDialog(uiContext: UIContext, title: string, message: string, raw: boolean = false): void {
  showNoticeDialog(uiContext, title, message, undefined, raw);
}
