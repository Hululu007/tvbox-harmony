import { common, Want, bundleManager } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'DownloadDispatch';

interface DownloadAppTarget {
  bundleName: string;
  abilityName: string;
  label: string;
}

/** 鸿蒙原生下载器候选：安装了就显式拉起 */
const DOWNLOAD_APPS: DownloadAppTarget[] = [
  { bundleName: 'com.example.onedm.lite', abilityName: 'EntryAbility', label: 'OneDM' },
  { bundleName: 'com.example.onedm', abilityName: 'EntryAbility', label: 'OneDM' }
];

async function isInstalled(bundleName: string): Promise<boolean> {
  try {
    const info = await bundleManager.getBundleInfo(bundleName, 0);
    return info.name.length > 0;
  } catch (_e) {
    return false;
  }
}

/**
 * 有下载软件（OneDM/IDM 类）则把链接交给它下载；
 * 没有则拉起系统浏览器按下载方式处理。
 * 返回实际承接方名称，便于 Toast 提示。
 */
export async function dispatchDownload(ctx: common.UIAbilityContext, url: string): Promise<string> {
  for (let i: number = 0; i < DOWNLOAD_APPS.length; i++) {
    const target: DownloadAppTarget = DOWNLOAD_APPS[i];
    const installed: boolean = await isInstalled(target.bundleName);
    if (!installed) { continue; }
    try {
      const want: Want = {
        bundleName: target.bundleName,
        abilityName: target.abilityName,
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: url
      };
      await ctx.startAbility(want);
      hilog.info(DOMAIN, TAG, 'dispatched to download app %{public}s', target.bundleName);
      return target.label;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'launch download app %{public}s failed: %{public}s',
        target.bundleName, String(e));
    }
  }
  const browserWant: Want = {
    action: 'ohos.want.action.viewData',
    entities: ['entity.system.browsable'],
    uri: url,
    type: 'application/octet-stream'
  };
  await ctx.startAbility(browserWant);
  hilog.info(DOMAIN, TAG, 'no download app, dispatched to browser');
  return '浏览器';
}
