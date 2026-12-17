/**
 * NetDriveConfig - AList / WebDAV 目录源配置
 * token/密码属于敏感信息，沿用应用私有 Preferences 落盘，界面打码显示。
 */
import { PreferencesUtil } from './PreferencesUtil';

export interface NetDriveConfigData {
  alistBase: string;
  alistToken: string;
  alistPassword: string;
  webdavBase: string;
  webdavUser: string;
  webdavPassword: string;
}

const KEY: string = 'netdrive_config_v1';

export function emptyNetDriveConfig(): NetDriveConfigData {
  return {
    alistBase: '', alistToken: '', alistPassword: '',
    webdavBase: '', webdavUser: '', webdavPassword: ''
  };
}

export class NetDriveConfig {
  static async get(): Promise<NetDriveConfigData> {
    const raw: string = await PreferencesUtil.get(KEY, '');
    if (raw.length === 0) return emptyNetDriveConfig();
    try {
      const obj: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const d: NetDriveConfigData = emptyNetDriveConfig();
      if (obj['alistBase'] !== undefined) d.alistBase = String(obj['alistBase']);
      if (obj['alistToken'] !== undefined) d.alistToken = String(obj['alistToken']);
      if (obj['alistPassword'] !== undefined) d.alistPassword = String(obj['alistPassword']);
      if (obj['webdavBase'] !== undefined) d.webdavBase = String(obj['webdavBase']);
      if (obj['webdavUser'] !== undefined) d.webdavUser = String(obj['webdavUser']);
      if (obj['webdavPassword'] !== undefined) d.webdavPassword = String(obj['webdavPassword']);
      return d;
    } catch (_e) {
      return emptyNetDriveConfig();
    }
  }

  static async set(d: NetDriveConfigData): Promise<boolean> {
    return await PreferencesUtil.put(KEY, JSON.stringify(d));
  }
}
