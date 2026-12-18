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

export interface DownloadItem {
  url: string;
  name: string;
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
  return name;
}

/**
 * 优先把一批视频地址交给已安装的 OneDM（单条走 uri + extra_filename，
 * 多条走 url_list + url_list_filename + auto_start）；
 * 拉不起时兜底逐条走系统下载服务（通知栏进度）。
 */
export async function dispatchDownloads(ctx: common.UIAbilityContext, items: DownloadItem[],
  headers: Record<string, string>): Promise<string> {
  if (items.length === 0) { return '系统下载'; }
  const urls: string[] = [];
  const fileNames: string[] = [];
  for (let i: number = 0; i < items.length; i++) {
    urls.push(items[i].url);
    fileNames.push(sanitizeName(items[i].name) + extensionOf(items[i].url));
  }
  const headersJson: string = JSON.stringify(headers);
  for (let i: number = 0; i < DOWNLOAD_APPS.length; i++) {
    const target: DownloadAppTarget = DOWNLOAD_APPS[i];
    try {
      const params: Record<string, Object> = {};
      params['auto_start'] = 'true';
      if (headersJson.length > 2) { params['headers_json'] = headersJson; }
      if (items.length === 1) {
        params['extra_filename'] = fileNames[0];
      } else {
        params['url_list'] = urls;
        params['url_list_filename'] = fileNames;
      }
      const want: Want = {
        bundleName: target.bundleName,
        abilityName: target.abilityName,
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: urls[0],
        parameters: params
      };
      await ctx.startAbility(want);
      hilog.info(DOMAIN, TAG, 'dispatched %{public}d item(s) to %{public}s',
        items.length, target.bundleName);
      return target.label;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'launch %{public}s failed: %{public}s', target.bundleName, String(e));
    }
  }
  for (let i: number = 0; i < items.length; i++) {
    await startSystemDownload(ctx, items[i].url, headers, items[i].name);
  }
  promptAction.showToast({ message: '已交给系统下载' });
  hilog.info(DOMAIN, TAG, 'fallback to system download service, count=%{public}d', items.length);
  return '系统下载';
}
