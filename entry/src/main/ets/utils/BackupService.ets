/**
 * BackupService - 设置数据备份 / 还原服务层
 *
 * 备份范围：
 *   - PreferencesUtil 全部关键设置（含线路 config_history / live_history、
 *     播放器设置、搜索历史、排序、Cookie/Pan、AList/WebDAV 等，统一走 preferences 快照）
 *   - history 表（播放历史） / collect 表（收藏）
 *
 * 目标：本地文件（应用 filesDir/backup）与 WebDAV（HTTP PUT / GET）。
 * 定时 / 退出备份的状态用 PreferencesUtil 持久化，避免重复触发。
 *
 * 本文件只提供服务层 API，不含任何 UI。
 */
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { getInjectedContext, PreferencesUtil } from './PreferencesUtil';
import { HistoryRepository, CollectRepository, HistoryRecord, CollectRecord } from '../data/Database';
import { PanConfig, PanKind, PanCredential, PanCredentialSource } from './PanConfig';
import { NetDriveConfig, NetDriveConfigData } from './NetDriveConfig';
import { BiliConfig } from './BiliConfig';
import { panRequest } from '../api/pan/PanHttp';
import { resetPanCredentialSync } from './PanCredentialBridge';

/** 备份目标：仅本地 / 仅 WebDAV / 两者都写 */
export type BackupTarget = 'local' | 'webdav' | 'both';

/** WebDAV 备份参数；user/password/url 缺省时从 NetDriveConfig 读取，不硬编码 */
export interface WebDavBackupConfig {
  url?: string;
  user?: string;
  password?: string;
  filename?: string;
}

/** 单条网盘凭证备份项 */
export interface BackupPanItem {
  kind: PanKind;
  credentials: PanCredential;
  source: PanCredentialSource;
}

/** 备份文件顶层结构（version=1） */
export interface BackupPayload {
  version: number;
  app: string;
  createdAt: number;
  /** 除备份服务自身状态外的全部偏好项（string / number / boolean） */
  preferences: Record<string, Object>;
  pan: BackupPanItem[];
  biliCookie: string;
  netDrive: NetDriveConfigData;
  history: HistoryRecord[];
  collect: CollectRecord[];
}

/** 定时 / 退出备份当前状态（供设置页展示） */
export interface BackupStatus {
  scheduleEnabled: boolean;
  intervalHours: number;
  hour: number;
  exitEnabled: boolean;
  target: string;
  lastBackupAt: number;
}

interface ResolvedWebDav {
  url: string;
  user: string;
  password: string;
  filename: string;
}

const BACKUP_VERSION: number = 1;
const APP_TAG: string = 'tvbox-harmony';
/** 备份服务自身状态前缀：不写入备份文件，还原时也不覆盖 */
const STATE_PREFIX: string = 'backup_state_';
const K_SCHEDULE_ENABLED: string = STATE_PREFIX + 'schedule_enabled';
const K_INTERVAL_HOURS: string = STATE_PREFIX + 'interval_hours';
const K_HOUR: string = STATE_PREFIX + 'hour';
const K_LAST_BACKUP_AT: string = STATE_PREFIX + 'last_backup_at';
const K_EXIT_ENABLED: string = STATE_PREFIX + 'exit_enabled';
const K_TARGET: string = STATE_PREFIX + 'target';

const LOCAL_BACKUP_FILE: string = 'tvbox_backup.json';
const DEFAULT_WEBDAV_FILE: string = 'tvbox_backup.json';
/** 自动备份最小间隔：避免定时与退出备份在短时间内重复写盘 */
const MIN_AUTO_GAP_MS: number = 60 * 1000;

let autoRunning: boolean = false;
let exitBackupDone: boolean = false;

export class BackupService {
  // ---------------------------------------------------------------- 导出 / 导入

  /** 把全部设置与数据库内容序列化为备份 JSON 字符串 */
  static async exportBackup(): Promise<string> {
    const raw: Record<string, Object> = await PreferencesUtil.getAll();
    const prefs: Record<string, Object> = {};
    for (const key of Object.keys(raw)) {
      if (key.startsWith(STATE_PREFIX)) continue;
      prefs[key] = raw[key];
    }

    const panList: BackupPanItem[] = [];
    for (const kind of PanConfig.kinds()) {
      const cred: PanCredential = await PanConfig.get(kind);
      const source: PanCredentialSource = await PanConfig.getCredentialSource(kind);
      panList.push({ kind: kind, credentials: cred, source: source });
    }
    const biliCookie: string = await BiliConfig.get();
    const netDrive: NetDriveConfigData = await NetDriveConfig.get();
    const history: HistoryRecord[] = await HistoryRepository.getAllForBackup();
    const collect: CollectRecord[] = await CollectRepository.getAllForBackup();

    const payload: BackupPayload = {
      version: BACKUP_VERSION,
      app: APP_TAG,
      createdAt: Date.now(),
      preferences: prefs,
      pan: panList,
      biliCookie: biliCookie,
      netDrive: netDrive,
      history: history,
      collect: collect
    };
    return JSON.stringify(payload);
  }

  /** 校验并还原一份备份 JSON；格式错误直接抛错，不改动任何数据 */
  static async importBackup(json: string): Promise<void> {
    if (json === null || json.length === 0) throw new Error('备份数据为空');
    let parsed: Object;
    try {
      parsed = JSON.parse(json) as Object;
    } catch (_e) {
      throw new Error('备份数据不是合法 JSON');
    }
    if (parsed === null || typeof parsed !== 'object') throw new Error('备份数据格式无效');
    const payload: BackupPayload = parsed as BackupPayload;
    if (typeof payload.version !== 'number' || payload.version > BACKUP_VERSION) {
      throw new Error('备份版本不兼容');
    }
    if (payload.preferences === undefined || payload.preferences === null ||
        typeof payload.preferences !== 'object') {
      throw new Error('备份数据缺少设置项');
    }

    // 1) 通用偏好项：按原始类型写回（string -> put，number -> putInt，boolean -> putBool）
    const prefs: Record<string, Object> = payload.preferences;
    for (const key of Object.keys(prefs)) {
      if (key.startsWith(STATE_PREFIX)) continue;
      const value: Object = prefs[key];
      if (typeof value === 'boolean') {
        await PreferencesUtil.putBool(key, value === true);
      } else if (typeof value === 'number') {
        await PreferencesUtil.putInt(key, Number(value));
      } else {
        await PreferencesUtil.put(key, value === null || value === undefined ? '' : String(value));
      }
    }

    // 2) Cookie / Pan 配置：走公共 API 以同步进程内凭证缓存
    const panList: BackupPanItem[] = Array.isArray(payload.pan) ? payload.pan : [];
    for (const item of panList) {
      if (item === null || item.kind === undefined) continue;
      if (item.credentials !== undefined) await PanConfig.set(item.credentials);
      if (item.source !== undefined) await PanConfig.setCredentialSource(item.kind, item.source);
    }
    if (typeof payload.biliCookie === 'string') await BiliConfig.set(payload.biliCookie);
    if (payload.netDrive !== undefined && payload.netDrive !== null) {
      await NetDriveConfig.set(payload.netDrive);
    }

    // 3) 数据库：整表替换播放历史与收藏
    const history: HistoryRecord[] = Array.isArray(payload.history) ? payload.history : [];
    const collect: CollectRecord[] = Array.isArray(payload.collect) ? payload.collect : [];
    await HistoryRepository.replaceAll(history);
    await CollectRepository.replaceAll(collect);

    // 4) 凭证变更后强制重新同步到内嵌 JVM（下次抓流即生效）
    resetPanCredentialSync();
  }

  // ---------------------------------------------------------------- 本地备份

  /** 备份到本地文件，返回文件绝对路径 */
  static async backupToLocal(): Promise<string> {
    const dir: string = BackupService.localBackupDir();
    try {
      if (!fileIo.accessSync(dir)) fileIo.mkdirSync(dir, true);
    } catch (_e) {}
    const path: string = dir + '/' + LOCAL_BACKUP_FILE;
    const json: string = await BackupService.exportBackup();
    let file: fileIo.File | null = null;
    try {
      file = fileIo.openSync(path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.READ_WRITE);
      fileIo.writeSync(file.fd, json);
    } catch (e) {
      const msg: string = e instanceof Error ? e.message : String(e);
      throw new Error('本地备份写入失败：' + msg);
    } finally {
      if (file !== null) {
        try { fileIo.closeSync(file); } catch (_eClose) {}
      }
    }
    return path;
  }

  /** 从本地文件还原 */
  static async restoreFromLocal(): Promise<void> {
    const path: string = BackupService.localBackupDir() + '/' + LOCAL_BACKUP_FILE;
    let text: string = '';
    try {
      if (!fileIo.accessSync(path)) throw new Error('本地备份文件不存在');
      const st = fileIo.statSync(path);
      const buf = new ArrayBuffer(st.size);
      const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      try {
        fileIo.readSync(file.fd, buf);
      } finally {
        fileIo.closeSync(file);
      }
      text = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf));
    } catch (e) {
      const msg: string = e instanceof Error ? e.message : String(e);
      if (msg.indexOf('本地备份文件') >= 0) throw new Error(msg);
      throw new Error('读取本地备份失败：' + msg);
    }
    if (text.length === 0) throw new Error('本地备份文件为空');
    await BackupService.importBackup(text);
  }

  // ---------------------------------------------------------------- WebDAV 备份

  /** 备份到 WebDAV（HTTP PUT）；凭据缺省时从 NetDriveConfig 读取 */
  static async backupToWebDav(cfg: WebDavBackupConfig): Promise<void> {
    const conf: ResolvedWebDav = await BackupService.resolveWebDavCfg(cfg);
    const json: string = await BackupService.exportBackup();
    const headers: Map<string, string> = BackupService.authHeaders(conf.user, conf.password, true);
    const resp = await panRequest(conf.url + '/' + conf.filename, {
      method: 'PUT',
      body: json,
      headers: headers,
      connectTimeout: 20000,
      readTimeout: 30000
    });
    if (resp.status < 200 || resp.status >= 300) {
      throw new Error('WebDAV 备份失败：HTTP ' + String(resp.status));
    }
  }

  /** 从 WebDAV 还原（HTTP GET） */
  static async restoreFromWebDav(cfg: WebDavBackupConfig): Promise<void> {
    const conf: ResolvedWebDav = await BackupService.resolveWebDavCfg(cfg);
    const headers: Map<string, string> = BackupService.authHeaders(conf.user, conf.password, false);
    const resp = await panRequest(conf.url + '/' + conf.filename, {
      method: 'GET',
      headers: headers,
      connectTimeout: 20000,
      readTimeout: 30000
    });
    if (resp.status < 200 || resp.status >= 300) {
      throw new Error('WebDAV 还原失败：HTTP ' + String(resp.status));
    }
    if (resp.body.length === 0) throw new Error('WebDAV 备份文件为空');
    await BackupService.importBackup(resp.body);
  }

  // ---------------------------------------------------------------- 定时 / 退出备份

  /** 设置定时备份：enabled 开关、intervalHours 间隔小时、hour 可选指定每天整点 */
  static async setSchedule(enabled: boolean, intervalHours: number, hour?: number): Promise<void> {
    await PreferencesUtil.putBool(K_SCHEDULE_ENABLED, enabled);
    if (intervalHours > 0) await PreferencesUtil.putInt(K_INTERVAL_HOURS, intervalHours);
    if (hour !== undefined && hour >= 0 && hour <= 23) await PreferencesUtil.putInt(K_HOUR, hour);
  }

  /** 设置退出 App 时是否备份 */
  static async setBackupOnExit(enabled: boolean): Promise<void> {
    await PreferencesUtil.putBool(K_EXIT_ENABLED, enabled);
    if (!enabled) exitBackupDone = false;
  }

  /** 设置自动备份目标（定时与退出共用） */
  static async setBackupTarget(target: BackupTarget): Promise<void> {
    await PreferencesUtil.put(K_TARGET, target);
  }

  /** 读取当前定时/退出备份状态 */
  static async getBackupStatus(): Promise<BackupStatus> {
    return {
      scheduleEnabled: await PreferencesUtil.getBool(K_SCHEDULE_ENABLED, false),
      intervalHours: await PreferencesUtil.getInt(K_INTERVAL_HOURS, 24),
      hour: await PreferencesUtil.getInt(K_HOUR, -1),
      exitEnabled: await PreferencesUtil.getBool(K_EXIT_ENABLED, false),
      target: await PreferencesUtil.get(K_TARGET, 'local'),
      lastBackupAt: await PreferencesUtil.getInt(K_LAST_BACKUP_AT, 0)
    };
  }

  /** 到期则执行一次自动备份；返回是否实际执行。重复调用/短时间重复触发会被拦截 */
  static async runScheduledIfDue(): Promise<boolean> {
    if (autoRunning) return false;
    const enabled: boolean = await PreferencesUtil.getBool(K_SCHEDULE_ENABLED, false);
    if (!enabled) return false;
    const intervalH: number = await PreferencesUtil.getInt(K_INTERVAL_HOURS, 24);
    if (intervalH <= 0) return false;
    const now: number = Date.now();
    if (await BackupService.recentlyBackedUp(now)) return false;
    const last: number = await PreferencesUtil.getInt(K_LAST_BACKUP_AT, 0);
    if (last > 0 && (now - last) < intervalH * 3600 * 1000) return false;
    const hour: number = await PreferencesUtil.getInt(K_HOUR, -1);
    if (hour >= 0 && new Date(now).getHours() !== hour) return false;

    autoRunning = true;
    try {
      const ok: boolean = await BackupService.performAutoBackup();
      if (ok) await PreferencesUtil.putInt(K_LAST_BACKUP_AT, Date.now());
      return ok;
    } finally {
      autoRunning = false;
    }
  }

  /** 退出 App 时按配置备份；每个进程只执行一次，且与定时备份共用去重窗口 */
  static async backupOnExitIfEnabled(): Promise<boolean> {
    if (exitBackupDone || autoRunning) return false;
    const enabled: boolean = await PreferencesUtil.getBool(K_EXIT_ENABLED, false);
    if (!enabled) return false;
    if (await BackupService.recentlyBackedUp(Date.now())) return false;

    exitBackupDone = true;
    autoRunning = true;
    try {
      const ok: boolean = await BackupService.performAutoBackup();
      if (ok) await PreferencesUtil.putInt(K_LAST_BACKUP_AT, Date.now());
      return ok;
    } finally {
      autoRunning = false;
    }
  }

  // ---------------------------------------------------------------- 内部辅助

  private static async performAutoBackup(): Promise<boolean> {
    const target: string = await PreferencesUtil.get(K_TARGET, 'local');
    let ok: boolean = false;
    if (target === 'local' || target === 'both') {
      try { await BackupService.backupToLocal(); ok = true; } catch (_eLocal) {}
    }
    if (target === 'webdav' || target === 'both') {
      try { await BackupService.backupToWebDav({}); ok = true; } catch (_eWebDav) {}
    }
    return ok;
  }

  private static async recentlyBackedUp(now: number): Promise<boolean> {
    const last: number = await PreferencesUtil.getInt(K_LAST_BACKUP_AT, 0);
    return last > 0 && (now - last) < MIN_AUTO_GAP_MS;
  }

  private static localBackupDir(): string {
    let ctx: common.UIAbilityContext | null = getInjectedContext();
    if (ctx === null) {
      try {
        ctx = getContext() as common.UIAbilityContext;
      } catch (_e) {
        ctx = null;
      }
    }
    if (ctx === null) throw new Error('无法获取应用文件目录（context 未就绪）');
    return ctx.filesDir + '/backup';
  }

  private static async resolveWebDavCfg(cfg: WebDavBackupConfig): Promise<ResolvedWebDav> {
    const c: WebDavBackupConfig = cfg === undefined || cfg === null ? {} : cfg;
    const nd: NetDriveConfigData = await NetDriveConfig.get();
    let url: string = (c.url ?? '').trim();
    if (url.length === 0) url = nd.webdavBase.trim();
    let user: string = c.user ?? '';
    if (user.length === 0) user = nd.webdavUser;
    let password: string = c.password ?? '';
    if (password.length === 0) password = nd.webdavPassword;
    const nameCfg: string = c.filename ?? '';
    let filename: string = nameCfg.length > 0 ? nameCfg : DEFAULT_WEBDAV_FILE;
    if (url.length === 0) {
      throw new Error('WebDAV 地址未配置（请在网盘配置中填写，或传入 cfg.url）');
    }
    while (url.endsWith('/')) url = url.substring(0, url.length - 1);
    while (filename.startsWith('/')) filename = filename.substring(1);
    if (filename.length === 0) filename = DEFAULT_WEBDAV_FILE;
    return { url: url, user: user, password: password, filename: filename };
  }

  private static authHeaders(user: string, password: string, json: boolean): Map<string, string> {
    const headers: Map<string, string> = new Map<string, string>();
    if (json) headers.set('Content-Type', 'application/json; charset=utf-8');
    if (user.length > 0 || password.length > 0) {
      const bytes: Uint8Array = new util.TextEncoder().encodeInto(user + ':' + password);
      headers.set('Authorization', 'Basic ' + new util.Base64Helper().encodeToStringSync(bytes));
    }
    return headers;
  }
}

// 同时导出同名模块级函数，方便按函数式风格调用（与 BackupService 静态方法等价）
export async function exportBackup(): Promise<string> { return await BackupService.exportBackup(); }
export async function importBackup(json: string): Promise<void> { await BackupService.importBackup(json); }
export async function backupToLocal(): Promise<string> { return await BackupService.backupToLocal(); }
export async function restoreFromLocal(): Promise<void> { await BackupService.restoreFromLocal(); }
export async function backupToWebDav(cfg: WebDavBackupConfig): Promise<void> { await BackupService.backupToWebDav(cfg); }
export async function restoreFromWebDav(cfg: WebDavBackupConfig): Promise<void> { await BackupService.restoreFromWebDav(cfg); }
export async function setSchedule(enabled: boolean, intervalHours: number, hour?: number): Promise<void> {
  await BackupService.setSchedule(enabled, intervalHours, hour);
}
export async function runScheduledIfDue(): Promise<boolean> { return await BackupService.runScheduledIfDue(); }
export async function backupOnExitIfEnabled(): Promise<boolean> { return await BackupService.backupOnExitIfEnabled(); }
