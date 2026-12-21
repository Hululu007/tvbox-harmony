/**
 * 应用图标库管理
 * - 15 个备选图标在 AppScope/app.json5 的 alternateIcons 中声明
 * - API 26+ 通过 bundleManager.setAlternateIcon 运行时切换桌面图标
 * - 用户选择用 PreferencesUtil 持久化，并通过 AppStorage('appIconId') 驱动 UI 即时刷新
 */
import { bundleManager } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PreferencesUtil } from './PreferencesUtil';

const DOMAIN: number = 0x0000;
const TAG: string = 'AppIconManager';
const PREF_KEY: string = 'app_icon_id';

/** 默认图标：白底纯色暖金 */
export const DEFAULT_ICON_ID: string = 'white_gold';

export interface IconItem {
  id: string;
  label: string;
  res: Resource;
}

/** 图标库顺序与 app.json5 alternateIcons 顺序一致 */
export const APP_ICONS: IconItem[] = [
  { id: 'blue_white', label: '蓝底·白', res: $r('app.media.app_icon_blue_white') },
  { id: 'blue_purewhite', label: '蓝底·纯白', res: $r('app.media.app_icon_blue_purewhite') },
  { id: 'blue_gold', label: '蓝底·暖金', res: $r('app.media.app_icon_blue_gold') },
  { id: 'blue_purple', label: '蓝底·紫粉', res: $r('app.media.app_icon_blue_purple') },
  { id: 'blue_mint', label: '蓝底·青绿', res: $r('app.media.app_icon_blue_mint') },
  { id: 'white_blue', label: '白底·品牌蓝', res: $r('app.media.app_icon_white_blue') },
  { id: 'white_ink', label: '白底·墨蓝', res: $r('app.media.app_icon_white_ink') },
  { id: 'white_gold', label: '白底·暖金', res: $r('app.media.app_icon_white_gold') },
  { id: 'white_purple', label: '白底·紫粉', res: $r('app.media.app_icon_white_purple') },
  { id: 'white_mint', label: '白底·青绿', res: $r('app.media.app_icon_white_mint') },
  { id: 'ios_blue', label: '悬浮·蓝底', res: $r('app.media.app_icon_ios_blue') },
  { id: 'ios_gold', label: '悬浮·蓝底金', res: $r('app.media.app_icon_ios_gold') },
  { id: 'ios_white_blue', label: '悬浮·白底蓝', res: $r('app.media.app_icon_ios_white_blue') },
  { id: 'ios_white_ink', label: '悬浮·白底墨', res: $r('app.media.app_icon_ios_white_ink') },
  { id: 'ios_white_mint', label: '悬浮·白底青', res: $r('app.media.app_icon_ios_white_mint') }
];

/** 根据 id 取图标项，非法 id 回退到默认 */
export function getIconById(id: string): IconItem {
  for (const item of APP_ICONS) {
    if (item.id === id) {
      return item;
    }
  }
  for (const item of APP_ICONS) {
    if (item.id === DEFAULT_ICON_ID) {
      return item;
    }
  }
  return APP_ICONS[0];
}

/** 读取用户选择的图标 id */
export async function loadIconId(): Promise<string> {
  let id: string = '';
  try {
    id = await PreferencesUtil.get(PREF_KEY, DEFAULT_ICON_ID);
  } catch (_e) {
    id = '';
  }
  for (const item of APP_ICONS) {
    if (item.id === id) {
      return id;
    }
  }
  return DEFAULT_ICON_ID;
}

/** 初始化：读取持久化选择并写入 AppStorage */
export async function initAppIcon(): Promise<string> {
  const id: string = await loadIconId();
  AppStorage.setOrCreate<string>('appIconId', id);
  return id;
}

/** 当前设备是否支持运行时切换桌面图标（API 26+） */
export function isAlternateIconSupported(): boolean {
  try {
    return typeof bundleManager.setAlternateIcon === 'function';
  } catch (_e) {
    return false;
  }
}

/**
 * 切换图标：桌面图标 + 应用内 UI
 * @param id alternateIcons 中声明的 name
 * @returns 是否成功
 */
export async function applyAppIcon(id: string): Promise<boolean> {
  const icon: IconItem = getIconById(id);
  let desktopOk: boolean = false;
  if (isAlternateIconSupported()) {
    try {
      await bundleManager.setAlternateIcon(icon.id);
      desktopOk = true;
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'setAlternateIcon failed: %{public}d %{public}s', err.code, err.message);
    }
  }
  try {
    await PreferencesUtil.put(PREF_KEY, icon.id);
  } catch (_ePref) {
    // 持久化失败不影响本次会话的 UI 切换
  }
  AppStorage.setOrCreate<string>('appIconId', icon.id);
  return desktopOk;
}
