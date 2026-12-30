/**
 * 在线源加载前更新检测与用户选择
 *
 * 启动/手动检查时先联网比对已保存订阅与本地 config_json：
 * - 有更新 → 弹窗让用户选择「直接加载」（沿用本地配置）或「更新后加载」（拉取最新配置并应用）；
 *   选择更新后全程显示「正在拉取/加载」与「更新结果（成功地址数、源数量、失败原因）」；
 * - 无更新/检测失败 → 静默沿用本地配置（手动检查给 toast）。
 */
import { UIContext, promptAction, ComponentContent } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { getApiConfig, ConfigUpdateCheck } from '../api/ApiConfig';
import { isLaunchNoticeBusy } from './LaunchNotice';
import { openNoticeDialog } from './NoticeDialog';
import { PreferencesUtil } from './PreferencesUtil';

const TAG: string = 'OnlineSourceUpdate';

/** 本进程内已提示/已处理的远端指纹，避免同一次更新反复弹窗 */
let handledSignature: string = '';

export function resetOnlineSourceUpdatePrompt(): void {
  handledSignature = '';
}

class OnlineUpdateLoadingParams {
  title: string = '';
  detail: string = '';
  controller: promptAction.DialogController;

  constructor(title: string, detail: string, controller: promptAction.DialogController) {
    this.title = title;
    this.detail = detail;
    this.controller = controller;
  }
}

/** 在线源拉取/解析期间的加载弹窗，阻止用户误以为点击后无响应 */
@Builder
function OnlineUpdateLoadingContent(params: OnlineUpdateLoadingParams): void {
  Column({ space: 14 }) {
    Text(params.title)
      .fontSize(18)
      .fontWeight(FontWeight.Bold)
      .fontColor($r('app.color.font_primary'))
      .width('100%')
      .textAlign(TextAlign.Start)

    Row({ space: 12 }) {
      LoadingProgress()
        .width(28)
        .height(28)
        .color($r('app.color.brand'))
      Text(params.detail)
        .fontSize(14)
        .fontColor($r('app.color.font_secondary'))
        .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }
  .width('100%')
  .padding(22)
  .backgroundColor($r('app.color.comp_background_card'))
  .borderRadius(20)
  .alignItems(HorizontalAlign.Start)
}

function openUpdateLoading(ui: UIContext, detail: string): promptAction.DialogController {
  const controller: promptAction.DialogController = new promptAction.DialogController();
  try {
    const params: OnlineUpdateLoadingParams = new OnlineUpdateLoadingParams('正在更新在线源', detail, controller);
    const content: ComponentContent<OnlineUpdateLoadingParams> =
      new ComponentContent<OnlineUpdateLoadingParams>(ui, wrapBuilder(OnlineUpdateLoadingContent), params);
    const options: promptAction.BaseDialogOptions = { autoCancel: false };
    ui.getPromptAction().openCustomDialogWithController(content, controller, options)
      .catch((_e: Error): void => {});
  } catch (e) {
    hilog.warn(0x0001, TAG, 'open loading dialog failed: %{public}s', String(e));
  }
  return controller;
}

function closeUpdateLoading(controller: promptAction.DialogController): void {
  try {
    controller.close();
  } catch (_e) {
    // 弹窗未成功打开时 close 可能抛错，忽略
  }
}

function countConfigSites(json: string): number {
  if (json.length === 0) return 0;
  try {
    const obj: Record<string, Object> = JSON.parse(json) as Record<string, Object>;
    const sites: Object[] = Array.isArray(obj['sites']) ? (obj['sites'] as Object[]) : [];
    return sites.length;
  } catch (_e) {
    return 0;
  }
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
    message: '检测到订阅配置有更新（' + result.urls.length + ' 个地址，远端约 '
      + countConfigSites(result.remoteJson) + ' 个源）。\n'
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

  const beforeSites: number = countConfigSites(PreferencesUtil.getSync('config_json', ''));
  const remoteSites: number = countConfigSites(result.remoteJson);
  const loading = openUpdateLoading(ui, '正在拉取 ' + result.urls.length + ' 个订阅地址并解析配置，请稍候…');
  let ok: boolean = false;
  let errText: string = '';
  try {
    ok = await getApiConfig().loadConfigs(result.urls, false, result.forcedKind);
    if (!ok) errText = '订阅地址拉取或解析失败，已保留本地配置';
  } catch (e) {
    hilog.warn(0x0001, TAG, 'apply update failed: %{public}s', String(e));
    errText = String(e);
  }

  // 先关闭加载弹窗，再展示结果弹窗，避免叠窗（部分机型会闪退）
  closeUpdateLoading(loading);
  await new Promise<void>((resolve: () => void): void => {
    setTimeout(resolve, 250);
  });

  const failedUrls: string[] = getApiConfig().getLastFailedConfigUrls();
  const okUrls: number = Math.max(0, result.urls.length - failedUrls.length);
  const summary: string = '订阅地址：共 ' + result.urls.length + ' 个，成功 ' + okUrls
    + ' 个，失败 ' + Math.min(failedUrls.length, result.urls.length) + ' 个';

  if (!ok) {
    const body: string = '更新失败，已保留本地配置。\n'
      + summary + '\n'
      + '原因：' + (errText.length > 0 ? errText : '未知错误');
    openNoticeDialog(ui, '在线源更新未完成', body);
    return false;
  }

  const afterSites: number = countConfigSites(PreferencesUtil.getSync('config_json', ''));
  AppStorage.setOrCreate<number>('onlineConfigUpdatedSeq',
    (AppStorage.get<number>('onlineConfigUpdatedSeq') ?? 0) + 1);
  hilog.info(0x0001, TAG, 'user chose update then load, config applied sites=%{public}d', afterSites);
  const body: string = '新配置已拉取并加载生效。\n'
    + summary + '\n'
    + '影视源数量：' + beforeSites + ' → ' + afterSites + ' 个（远端 ' + remoteSites + ' 个）';
  openNoticeDialog(ui, '在线源更新成功', body);
  return true;
}
