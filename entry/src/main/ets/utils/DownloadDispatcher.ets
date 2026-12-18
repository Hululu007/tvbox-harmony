import { common, Want } from '@kit.AbilityKit';
import { request } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { promptAction } from '@kit.ArkUI';
import fs from '@ohos.file.fs';

const DOMAIN: number = 0x0001;
const TAG: string = 'DownloadDispatch';

interface DownloadAppTarget {
  bundleName: string;
  abilityName: string;
  label: string;
}

/** 鸿蒙原生下载器候选：直接尝试拉起，不预先查包名（GET_BUNDLE_INFO 对第三方应用无权限） */
const DOWNLOAD_APPS: DownloadAppTarget[] = [
  { bundleName: 'com.example.onedm.lite', abilityName: 'EntryAbility', label: 'OneDM' }
];

function sanitizeName(name: string): string {
  let out: string = '';
  for (let i: number = 0; i < name.length; i++) {
    const ch: string = name.charAt(i);
    if ('\\/:*?"<>|'.indexOf(ch) >= 0 || ch === '\n' || ch === '\r' || ch === '\t') {
      out += '_';
    } else {
      out += ch;
    }
  }
  out = out.trim();
  if (out.length === 0) { out = 'video'; }
  return out.length > 80 ? out.substring(0, 80) : out;
}

function extensionOf(url: string): string {
  const clean: string = url.split('?')[0].split('#')[0].toLowerCase();
  const exts: string[] = ['.mp4', '.mkv', '.avi', '.mov', '.flv', '.webm', '.ts', '.m3u8'];
  for (let i: number = 0; i < exts.length; i++) {
    if (clean.endsWith(exts[i])) { return exts[i]; }
  }
  return clean.includes('.m3u8') ? '.m3u8' : '.mp4';
}

async function startSystemDownload(ctx: common.UIAbilityContext, url: string,
  headers: Record<string, string>, baseName: string): Promise<string> {
  const dir: string = ctx.filesDir + '/downloads';
  try {
    if (!fs.accessSync(dir)) { fs.mkdirSync(dir, true); }
  } catch (_eDir) {
    try { fs.mkdirSync(dir, true); } catch (_eMk) {}
  }
  const name: string = sanitizeName(baseName) + extensionOf(url);
  let dest: string = dir + '/' + name;
  try {
    if (fs.accessSync(dest)) {
      dest = dir + '/' + sanitizeName(baseName) + '_' + Date.now() + extensionOf(url);
    }
  } catch (_eExist) {}
  const config: request.DownloadConfig = {
    url: url,
    header: headers,
    filePath: dest,
    title: name,
    description: '视频下载',
    enableMetered: true,
    enableRoaming: true,
    background: true
  };
  const task: request.DownloadTask = await request.downloadFile(ctx, config);
  task.on('complete', (): void => {
    promptAction.showToast({ message: '下载完成：' + name });
  });
  task.on('fail', (err: number): void => {
    promptAction.showToast({ message: '下载失败（错误码 ' + String(err) + '）' });
  });
  promptAction.showToast({ message: '已开始系统下载' });
  hilog.info(DOMAIN, TAG, 'fallback to system download service');
  return '系统下载';
}

/**
 * 优先把直链交给已安装的鸿蒙原生下载器（OneDM）；
 * 拉不起时兜底走系统下载服务（通知栏进度），不再用浏览器打开（浏览器会直接播放）。
 */
export async function dispatchDownload(ctx: common.UIAbilityContext, url: string,
  headers: Record<string, string>, baseName: string): Promise<string> {
  for (let i: number = 0; i < DOWNLOAD_APPS.length; i++) {
    const target: DownloadAppTarget = DOWNLOAD_APPS[i];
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
      hilog.warn(DOMAIN, TAG, 'launch %{public}s failed: %{public}s', target.bundleName, String(e));
    }
  }
  return await startSystemDownload(ctx, url, headers, baseName);
}
