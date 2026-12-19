import { bundleManager, common, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { UIContext } from '@kit.ArkUI';
import { PreferencesUtil } from './PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';

interface UpdateOffer {
  version_code: number;
  version_name: string;
  notes: string;
  uri: string;
  intent: string;
  source_repo: string;
  tag: string;
}

interface UpdateResult {
  app_id: number;
  bundle_name: string;
  current_version_code: number;
  channel: string;
  has_update: boolean;
  update: UpdateOffer | null;
}

interface UpdateError {
  code: string;
  message: string;
}

interface UpdateResponse {
  ok: boolean;
  data: UpdateResult;
  error?: UpdateError;
}

const CHANNEL: string = 'stable';

/** 从偏好读取应用 ID，未上架时默认 0 */
function appId(): number {
  let raw: string = PreferencesUtil.getSync('quietstart_app_id', '774').trim();
  if (raw.length === 0 || raw === '0') raw = '774';
  const id: number = Number(raw);
  return Number.isSafeInteger(id) && id > 0 ? id : 0;
}

async function checkVersion(): Promise<UpdateOffer | null> {
  const id: number = appId();
  const info = await bundleManager.getBundleInfoForSelf(
    bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT
  );
  const bundleName: string = info.name;
  const versionCode: number = info.versionCode;
  const url: string = 'https://quietstart.store/api/v1/apps/' + id + '/update-check' +
    '?bundle_name=' + encodeURIComponent(bundleName) +
    '&version_code=' + versionCode +
    '&channel=' + CHANNEL;

  const request = http.createHttp();
  try {
    const response = await request.request(url, {
      method: http.RequestMethod.GET,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 4000,
      readTimeout: 6000,
      usingCache: false
    });
    if (response.responseCode === 404) throw new Error('APP_NOT_FOUND');
    if (response.responseCode !== 200 || typeof response.result !== 'string') {
      throw new Error('检查更新失败');
    }
    const body = JSON.parse(response.result as string) as UpdateResponse;
    if (body.ok !== true && body.error?.code === 'APP_NOT_FOUND') throw new Error('APP_NOT_FOUND');
    const data: UpdateResult = body.data;
    if (body.ok !== true || !data || data.app_id !== id ||
      data.bundle_name !== bundleName || data.current_version_code !== versionCode ||
      data.channel !== CHANNEL) {
      throw new Error('应用信息不匹配');
    }
    if (data.has_update === false && data.update === null) return null;
    const offer: UpdateOffer | null = data.update;
    const uri: string = 'qingqi-installer://app/' + id + '?preview=0';
    if (!offer || data.has_update !== true || offer.uri !== uri ||
      !Number.isSafeInteger(offer.version_code) || offer.version_code <= versionCode ||
      offer.version_code > 2147483647 || typeof offer.intent !== 'string' ||
      !/^v1:\d+:\d+:[a-f0-9]{32}$/.test(offer.intent) ||
      !offer.intent.startsWith('v1:' + versionCode + ':' + offer.version_code + ':')) {
      throw new Error('更新信息不匹配');
    }
    return offer;
  } finally {
    request.destroy();
  }
}

function releasePage(offer: UpdateOffer): string {
  const repo: string = offer.source_repo || '';
  const tag: string = offer.tag || '';
  if (!/^(gitee\.com\/)?[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repo) ||
    repo.split('/').some((part: string): boolean => part === '.' || part === '..') ||
    !tag || tag === '.' || tag === '..') {
    throw new Error('缺少有效的发布信息');
  }
  const base: string = repo.startsWith('gitee.com/') ? 'https://' + repo : 'https://github.com/' + repo;
  return base + '/releases/tag/' + encodeURIComponent(tag);
}

async function openInstaller(ui: UIContext, offer: UpdateOffer): Promise<void> {
  const want: Want = {
    bundleName: 'com.tonghongxiang.hapstore',
    abilityName: 'EntryAbility',
    action: 'ohos.want.action.viewData',
    uri: offer.uri,
    parameters: { 'quietstart.update': offer.intent }
  };
  const context = ui.getHostContext() as common.UIAbilityContext;
  try {
    await context.startAbility(want);
  } catch (err) {
    const code: number = Number((err as BusinessError).code);
    if (code !== 16000001 && code !== 16000019) throw new Error('未打开轻启');
    await context.startAbility({
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: releasePage(offer)
    });
  }
}

async function openReleasePage(ui: UIContext): Promise<void> {
  const context = ui.getHostContext() as common.UIAbilityContext;
  await context.startAbility({
    action: 'ohos.want.action.viewData',
    entities: ['entity.system.browsable'],
    uri: 'https://github.com/Wyf841015/tvbox-harmony/releases'
  });
}

/** 关于页的「检查更新」；按官方文档校验包名/版本/intent，避免误跳 */
export class QuietStartUpdate {
  private busy: boolean = false;

  async check(ui: UIContext, manual: boolean = false): Promise<void> {
    hilog.info(0x0001, 'QuietStartUpdate', 'check start id=%{public}d manual=%{public}d', appId(), manual ? 1 : 0);
    if (this.busy) return;
    const prompt = ui.getPromptAction();
    if (appId() <= 0) {
      if (manual) prompt.showToast({ message: '请先填写轻启商店应用 ID' });
      return;
    }
    this.busy = true;
    try {
      const offer: UpdateOffer | null = await checkVersion();
      hilog.info(0x0001, 'QuietStartUpdate', 'checkVersion done hasOffer=%{public}d', offer === null ? 0 : 1);
      if (offer === null) {
        if (manual) prompt.showToast({ message: '当前已是最新版本' });
        return;
      }
      const notes: string = String(offer.notes || '').trim().slice(0, 140);
      const version: string = String(offer.version_name || offer.version_code).slice(0, 40);
      const choice = await prompt.showDialog({
        title: '发现新版本',
        message: '版本 ' + version + (notes ? '\n\n' + notes : ''),
        alignment: DialogAlignment.Center,
        buttons: [
          { text: '取消', color: $r('app.color.font_secondary') },
          { text: '去更新', color: $r('app.color.brand') }
        ]
      }).catch((): undefined => undefined);
      if (choice?.index !== 1) return;
      try {
        await openInstaller(ui, offer);
      } catch (_) {
        prompt.showToast({ message: '暂时无法打开更新页面，请稍后重试' });
      }
    } catch (err) {
      if (!manual) return;
      const reason: string = String((err as Error).message || '');
      hilog.error(0x0001, 'QuietStartUpdate', 'check failed reason=%{public}s', reason);
      if (reason === 'APP_NOT_FOUND') {
        prompt.showToast({ message: '商店应用暂未上架，已打开发布页' });
        try {
          await openReleasePage(ui);
        } catch (_) {
          prompt.showToast({ message: '无法打开发布页，请稍后重试' });
        }
      } else {
        prompt.showToast({ message: '暂时无法检查更新：' + reason });
      }
    } finally {
      this.busy = false;
    }
  }
}
