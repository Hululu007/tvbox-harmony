/**
 * 在线源加载前更新检测与用户选择
 *
 * 启动/手动检查时先联网比对已保存订阅与本地 config_json：
 * - 有更新 → 弹窗让用户选择「直接加载」（沿用本地配置）或「更新后加载」（拉取最新配置并应用）；
 * - 无更新/检测失败 → 静默沿用本地配置（手动检查给 toast）。
 */
import { UIContext } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { getApiConfig, ConfigUpdateCheck } from '../api/ApiConfig';
import { isLaunchNoticeBusy } from './LaunchNotice';

const TAG: string = 'OnlineSourceUpdate';

/** 本进程内已提示/已处理的远端指纹，避免同一次更新反复弹窗 */
let handledSignature: string = '';

export function resetOnlineSourceUpdatePrompt(): void {
  handledSignature = '';
}

/**
 * 检测在线源是否有更新，并按用户选择决定加载方式。
 * @returns true 表示用户选择「更新后加载」且已成功应用新配置
 */
export async function checkOnlineSourceUpdate(ui: UIContext, manual: boolean = false): Promise<boolean> {
  const prompt = ui.getPromptAction();
  let result: ConfigUpdateCheck;
  try {
    result = await getApiConfig().checkConfigUpdate();
  } catch (e) {
    hilog.warn(0x0001, TAG, 'check failed: %{public}s', String(e));
    if (manual) prompt.showToast({ message: '检查在线源更新失败，请稍后重试' });
    return false;
  }
  if (result.reason === 'skipped') {
    if (manual) prompt.showToast({ message: '当前不是在线订阅配置，无需检查更新' });
    return false;
  }
  if (result.reason === 'failed') {
    if (manual) prompt.showToast({ message: '联网检测失败，已沿用本地配置' });
    return false;
  }
  if (!result.hasUpdate) {
    if (manual) prompt.showToast({ message: '在线源已是最新版本' });
    return false;
  }

  const signature: string = result.urls.join('\n') + '|' + result.digest;
  if (!manual && handledSignature === signature) return false;

  // 等待启动版权/版本说明弹窗结束，避免同一时刻弹出两个对话框
  for (let i: number = 0; i < 40; i++) {
    if (!isLaunchNoticeBusy()) break;
    await new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, 250);
    });
  }

  const choice = await prompt.showDialog({
    title: '在线源有更新',
    message: '检测到订阅配置有更新（' + result.urls.length + ' 个地址）。\n'
      + '「直接加载」沿用当前本地配置，「更新后加载」将联网拉取最新配置。',
    alignment: DialogAlignment.Center,
    buttons: [
      { text: '直接加载', color: $r('app.color.font_secondary') },
      { text: '更新后加载', color: $r('app.color.brand') }
    ]
  }).catch((): undefined => undefined);
  handledSignature = signature;
  if (choice?.index !== 1) {
    hilog.info(0x0001, TAG, 'user chose direct load, keep local config');
    return false;
  }

  try {
    const ok: boolean = await getApiConfig().loadConfigs(result.urls, false, result.forcedKind);
    if (!ok) {
      prompt.showToast({ message: '在线源更新失败，已保留本地配置' });
      return false;
    }
    AppStorage.setOrCreate<number>('onlineConfigUpdatedSeq',
      (AppStorage.get<number>('onlineConfigUpdatedSeq') ?? 0) + 1);
    hilog.info(0x0001, TAG, 'user chose update then load, config applied');
    if (manual) prompt.showToast({ message: '已更新在线源配置' });
    return true;
  } catch (e) {
    hilog.warn(0x0001, TAG, 'apply update failed: %{public}s', String(e));
    prompt.showToast({ message: '在线源更新失败，已保留本地配置' });
    return false;
  }
}
