/**
 * BackupService - 设置数据备份 / 还原服务层
 *
 * 备份范围：偏好设置、网盘凭证、Bili Cookie、网盘配置、播放历史、收藏，
 * 以及本地文件形态的海阔规则（hiker/index.json、rules、files）与本地 Python 源 / 本地包（localpkg）。
 * 每个备份文件都带时间戳，新备份不覆盖旧备份。
 * WebDAV 备份使用独立配置（backup_wd_*），不与 Cookie/网盘配置里的 WebDAV 共用。
 */
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { getInjectedContext, PreferencesUtil } from './PreferencesUtil';
import { HistoryRepository, CollectRepository, HistoryRecord, CollectRecord } from '../data/Database';
import { PanConfig, PanKind, PanCredential, PanCredentialSource } from './PanConfig';
import { NetDriveConfig, NetDriveConfigData } from './NetDriveConfig';
import { BiliConfig } from './BiliConfig';
import { panRequest, PanHttpResponse } from '../api/pan/PanHttp';
import { formatError } from './HttpUtil';
import { getApiConfig } from '../api/ApiConfig';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { resetPanCredentialSync } from './PanCredentialBridge';
import { base64Encode, base64Decode } from '../util/AESUtil';

export type BackupTarget = 'local' | 'webdav' | 'both';

/** 备份专用 WebDAV 配置，独立于 Cookie/网盘配置 */
export interface BackupWebDavConfig {
  url: string;
  user: string;
  password: string;
  remoteDir: string;
}

/** 备份文件信息（本地与 WebDAV 共用） */
export interface BackupFileInfo {
  name: string;
  path: string;
  size: number;
  createdAt: number;
}

/** WebDAV 备份参数；filename/name 指定具体文件，缺省时生成带时间戳的新文件 */
export interface WebDavBackupConfig {
  url?: string;
  user?: string;
  password?: string;
  filename?: string;
  name?: string;
}

export interface BackupPanItem {
  kind: PanKind;
  credentials: PanCredential;
  source: PanCredentialSource;
}

/** 备份内的本地文件条目：path 相对应用 filesDir，内容 base64 保真 */
export interface BackupFileEntry {
  path: string;
  base64: string;
  size: number;
}

/** 恢复进度：总项数、已完成项数、本地文件数、当前类别与条目名 */
export interface BackupRestoreProgress {
  total: number;
  done: number;
  files: number;
  legacy: boolean;
  category: string;
  label: string;
}

export type RestoreProgressCallback = (progress: BackupRestoreProgress) => void;

export interface BackupPayload {
  version: number;
  app: string;
  createdAt: number;
  preferences: Record<string, Object>;
  pan: BackupPanItem[];
  biliCookie: string;
  netDrive: NetDriveConfigData;
  history: HistoryRecord[];
  collect: CollectRecord[];
  /** v2 新增：海阔规则与本地 Python 源 / 本地包文件；旧版备份可缺省 */
  files?: BackupFileEntry[];
}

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
  remoteDir: string;
}

const BACKUP_VERSION: number = 2;
const APP_TAG: string = 'tvbox-harmony';
const STATE_PREFIX: string = 'backup_state_';
const K_SCHEDULE_ENABLED: string = STATE_PREFIX + 'schedule_enabled';
const K_INTERVAL_HOURS: string = STATE_PREFIX + 'interval_hours';
const K_HOUR: string = STATE_PREFIX + 'hour';
const K_LAST_BACKUP_AT: string = STATE_PREFIX + 'last_backup_at';
const K_EXIT_ENABLED: string = STATE_PREFIX + 'exit_enabled';
const K_TARGET: string = STATE_PREFIX + 'target';

/** 备份专用 WebDAV 配置键：不与 cookie 配置里的 webdav 共用 */
const WD_PREFIX: string = 'backup_wd_';
const K_WD_URL: string = WD_PREFIX + 'url';
const K_WD_USER: string = WD_PREFIX + 'user';
const K_WD_PASSWORD: string = WD_PREFIX + 'password';
const K_WD_DIR: string = WD_PREFIX + 'dir';

const BACKUP_PREFIX: string = 'tvbox_backup_';
const BACKUP_SUFFIX: string = '.json';
const LEGACY_BACKUP_FILE: string = 'tvbox_backup.json';
const DEFAULT_WEBDAV_BACKUP_DIR: string = 'hmtvbox';
/** 本地与 WebDAV 备份最多保留的文件数，超出时按时间倒序删除最早保存的文件 */
const MAX_BACKUP_FILES: number = 20;
/** 对齐 legado-harmony 的 PROPFIND 请求体（自定义方法请求体走 body 字段） */
const DAV_PROPFIND_BODY: string =
  '<?xml version="1.0" encoding="utf-8"?>' +
  '<d:propfind xmlns:d="DAV:"><d:prop>' +
  '<d:displayname/><d:resourcetype/><d:getcontentlength/>' +
  '<d:getlastmodified/><d:getcontenttype/>' +
  '</d:prop></d:propfind>';
const MIN_AUTO_GAP_MS: number = 60 * 1000;

let autoRunning: boolean = false;
let exitBackupHandled: boolean = false;
let exitBackupDone: boolean = false;

function timestampName(now: number): string {
  const d: Date = new Date(now);
  const pad = (n: number): string => n < 10 ? '0' + n : String(n);
  return BACKUP_PREFIX + String(d.getFullYear()) + pad(d.getMonth() + 1) + pad(d.getDate()) +
    '_' + pad(d.getHours()) + pad(d.getMinutes()) + pad(d.getSeconds()) + BACKUP_SUFFIX;
}

function parseStamp(name: string): number {
  if (name === LEGACY_BACKUP_FILE) return 0;
  const core: string = name.startsWith(BACKUP_PREFIX) && name.endsWith(BACKUP_SUFFIX)
    ? name.substring(BACKUP_PREFIX.length, name.length - BACKUP_SUFFIX.length) : '';
  if (core.length !== 15 || core[8] !== '_') return 0;
  const y: number = Number(core.substring(0, 4));
  const mo: number = Number(core.substring(4, 6));
  const d: number = Number(core.substring(6, 8));
  const h: number = Number(core.substring(9, 11));
  const mi: number = Number(core.substring(11, 13));
  const s: number = Number(core.substring(13, 15));
  if (y < 2000 || mo < 1 || mo > 12 || d < 1 || d > 31) return 0;
  return new Date(y, mo - 1, d, h, mi, s).getTime();
}

/** 写入完整 UTF-8 内容，处理短写 */
function writeAllSync(fd: number, text: string): void {
  const encoded: Uint8Array = new util.TextEncoder().encodeInto(text);
  const buf: ArrayBuffer = new ArrayBuffer(encoded.length);
  new Uint8Array(buf).set(encoded);
  let written: number = 0;
  while (written < encoded.length) {
    const n: number = fileIo.writeSync(fd, buf, { offset: written, length: encoded.length - written });
    if (n <= 0) {
      throw new Error('本地备份写入未完整完成，磁盘空间可能不足');
    }
    written += n;
  }
}

/** 读取完整内容，处理短读 */
function readAllSync(fd: number, size: number): string {
  const buf: ArrayBuffer = new ArrayBuffer(size);
  let read: number = 0;
  while (read < size) {
    const n: number = fileIo.readSync(fd, buf, { offset: read, length: size - read });
    if (n <= 0) {
      throw new Error('本地备份读取未完整完成，文件可能已被截断');
    }
    read += n;
  }
  return new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf));
}

function fileNameFromPath(raw: string): string {
  let decoded: string = raw;
  if (raw.indexOf('%') >= 0) {
    try {
      decoded = decodeURIComponent(raw);
    } catch (_e) {
      hilog.warn(0x0001, 'BackupService', 'fileNameFromPath decode failed: %{public}s', raw);
    }
  }
  const idx: number = decoded.lastIndexOf('/');
  return idx >= 0 ? decoded.substring(idx + 1) : decoded;
}

function isBackupName(name: string): boolean {
  return name === LEGACY_BACKUP_FILE ||
    (name.startsWith(BACKUP_PREFIX) && name.endsWith(BACKUP_SUFFIX));
}

/** 纳入备份的 filesDir 相对路径白名单；排除 hiker/import_tmp 等临时目录 */
const BACKUP_FILE_ROOTS: string[] = [
  'hiker/index.json', 'hiker/rules', 'hiker/files', 'localpkg/files', 'localpkg/pkgs'
];
const MAX_BACKUP_FILE_ENTRY_BYTES: number = 8 * 1024 * 1024;
const MAX_BACKUP_FILES_BYTES: number = 64 * 1024 * 1024;
const MAX_BACKUP_FILE_COUNT: number = 512;

/** 与 LocalPackageManager.sandboxAbsolute 口径对齐 */
function sandboxAbsolute(path: string): string {
  if (path.startsWith('/')) return path;
  if (path.startsWith('data/storage/')) return '/' + path;
  return path;
}

function fileBaseDir(ctx: common.Context, rel: string): string {
  return rel.startsWith('localpkg/') ? sandboxAbsolute(ctx.filesDir) : ctx.filesDir;
}

function fileCategory(rel: string): string {
  if (rel.startsWith('hiker/rules/')) return '海阔规则';
  if (rel.startsWith('hiker/')) return '海阔文件';
  if (rel.startsWith('localpkg/') && rel.endsWith('.py')) return '本地 Python 源';
  if (rel.startsWith('localpkg/')) return '本地包文件';
  return '本地文件';
}

function isSafeBackupRelPath(rel: string): boolean {
  if (rel.length === 0 || rel.startsWith('/') || rel.indexOf('\\') >= 0) return false;
  const segs: string[] = rel.split('/');
  for (const seg of segs) {
    if (seg.length === 0 || seg === '.' || seg === '..') return false;
  }
  return /^[A-Za-z0-9._\u4e00-\u9fa5-]+$/.test(rel);
}

function readBytesSync(path: string, maxBytes: number): Uint8Array {
  const st = fileIo.statSync(path);
  if (st.size < 0 || st.size > maxBytes) throw new Error('文件超过备份大小上限');
  const buf: ArrayBuffer = new ArrayBuffer(st.size);
  const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
  try {
    let read: number = 0;
    while (read < st.size) {
      const n: number = fileIo.readSync(file.fd, buf, { offset: read, length: st.size - read });
      if (n <= 0) throw new Error('文件读取未完整完成');
      read += n;
    }
  } finally {
    fileIo.closeSync(file);
  }
  return new Uint8Array(buf);
}

function writeBytesSync(path: string, data: Uint8Array): void {
  const parent: string = path.substring(0, path.lastIndexOf('/'));
  if (parent.length > 0 && !fileIo.accessSync(parent)) fileIo.mkdirSync(parent, true);
  const buf: ArrayBuffer = new ArrayBuffer(data.length);
  new Uint8Array(buf).set(data);
  const file = fileIo.openSync(path,
    fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
  try {
    let off: number = 0;
    while (off < data.length) {
      const n: number = fileIo.writeSync(file.fd, buf, { offset: off, length: data.length - off });
      if (n <= 0) throw new Error('文件写入未完整完成');
      off += n;
    }
  } finally {
    fileIo.closeSync(file);
  }
}

function scanBackupRelPaths(baseDir: string, relDir: string, out: string[]): void {
  const full: string = baseDir + '/' + relDir;
  let names: string[];
  try {
    if (!fileIo.accessSync(full)) return;
    names = fileIo.listFileSync(full);
  } catch (e) {
    hilog.warn(0x0001, 'BackupService', 'scan list failed: %{public}s', formatError(e));
    return;
  }
  for (const name of names) {
    const rel: string = relDir.length > 0 ? relDir + '/' + name : name;
    const p: string = baseDir + '/' + rel;
    try {
      if (fileIo.statSync(p).isDirectory()) {
        scanBackupRelPaths(baseDir, rel, out);
      } else {
        out.push(rel);
      }
    } catch (_e) { /* 跳过失效条目 */ }
  }
}

export class BackupService {
  // ---------------------------------------------------------------- 导出 / 导入

  static async exportBackup(): Promise<string> {
    hilog.info(0x0001, 'BackupService', 'exportBackup start');
    const raw: Record<string, Object> = await PreferencesUtil.getAll();
    hilog.info(0x0001, 'BackupService', 'exportBackup prefs=%{public}d', Object.keys(raw).length);
    const prefs: Record<string, Object> = {};
    for (const key of Object.keys(raw)) {
      if (key.startsWith(STATE_PREFIX) || key.startsWith(WD_PREFIX)) continue;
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
    hilog.info(0x0001, 'BackupService', 'exportBackup pan done');
    const history: HistoryRecord[] = await HistoryRepository.getAllForBackup();
    const collect: CollectRecord[] = await CollectRepository.getAllForBackup();
    hilog.info(0x0001, 'BackupService', 'exportBackup db done');
    const files: BackupFileEntry[] = BackupService.collectBackupFiles();
    hilog.info(0x0001, 'BackupService', 'exportBackup files=%{public}d', files.length);

    const payload: BackupPayload = {
      version: BACKUP_VERSION,
      app: APP_TAG,
      createdAt: Date.now(),
      preferences: prefs,
      pan: panList,
      biliCookie: biliCookie,
      netDrive: netDrive,
      history: history,
      collect: collect,
      files: files
    };
    return JSON.stringify(payload);
  }

  /** 收集海阔规则与本地 Python 源 / 本地包文件，编码进备份 */
  static collectBackupFiles(): BackupFileEntry[] {
    const ctx: common.UIAbilityContext | null = getInjectedContext();
    if (ctx === null) {
      hilog.warn(0x0001, 'BackupService', 'collectBackupFiles skipped: context not ready');
      return [];
    }
    const candidates: string[] = [];
    for (const root of BACKUP_FILE_ROOTS) {
      const base: string = fileBaseDir(ctx, root);
      if (root.endsWith('.json')) {
        if (fileIo.accessSync(base + '/' + root)) candidates.push(root);
      } else {
        scanBackupRelPaths(base, root, candidates);
      }
    }
    const entries: BackupFileEntry[] = [];
    let totalBytes: number = 0;
    let skipped: number = 0;
    for (const rel of candidates) {
      if (entries.length >= MAX_BACKUP_FILE_COUNT) { skipped++; continue; }
      const full: string = fileBaseDir(ctx, rel) + '/' + rel;
      try {
        const bytes: Uint8Array = readBytesSync(full, MAX_BACKUP_FILE_ENTRY_BYTES);
        if (totalBytes + bytes.length > MAX_BACKUP_FILES_BYTES) { skipped++; continue; }
        entries.push({ path: rel, base64: base64Encode(bytes), size: bytes.length });
        totalBytes += bytes.length;
      } catch (e) {
        skipped++;
        hilog.warn(0x0001, 'BackupService', 'backup file skipped: %{public}s err=%{public}s', rel, formatError(e));
      }
    }
    hilog.info(0x0001, 'BackupService', 'collectBackupFiles count=%{public}d bytes=%{public}d skipped=%{public}d',
      entries.length, totalBytes, skipped);
    return entries;
  }

  static async importBackup(json: string, onProgress?: RestoreProgressCallback): Promise<void> {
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

    const prefs: Record<string, Object> = payload.preferences;
    const prefKeys: string[] = Object.keys(prefs).filter((key: string): boolean =>
      !key.startsWith(STATE_PREFIX) && !key.startsWith(WD_PREFIX));
    const panList: BackupPanItem[] = Array.isArray(payload.pan) ? payload.pan : [];
    const fileEntries: BackupFileEntry[] = Array.isArray(payload.files)
      ? payload.files as BackupFileEntry[] : [];
    const history: HistoryRecord[] = Array.isArray(payload.history) ? payload.history : [];
    const collect: CollectRecord[] = Array.isArray(payload.collect) ? payload.collect : [];
    const hasBili: boolean = typeof payload.biliCookie === 'string';
    const hasNetDrive: boolean = payload.netDrive !== undefined && payload.netDrive !== null;
    const total: number = prefKeys.length + panList.length + fileEntries.length +
      (hasBili ? 1 : 0) + (hasNetDrive ? 1 : 0) + 4;
    let done: number = 0;
    const emit = async (category: string, label: string): Promise<void> => {
      done++;
      if (onProgress !== undefined) {
        onProgress({ total: total, done: done, files: fileEntries.length,
          legacy: payload.version < BACKUP_VERSION, category: category, label: label });
        // 让出至少一帧事件循环，保证 ArkUI 能逐项刷新进度文案与进度条
        await new Promise<void>((resolve: () => void): void => { setTimeout((): void => { resolve(); }, 16); });
      }
    };

    for (const key of prefKeys) {
      const value: Object = prefs[key];
      if (typeof value === 'boolean') {
        await PreferencesUtil.putBool(key, value === true);
      } else if (typeof value === 'number') {
        await PreferencesUtil.putInt(key, Number(value));
      } else {
        await PreferencesUtil.put(key, value === null || value === undefined ? '' : String(value));
      }
      await emit('设置项', key);
    }

    // 本地文件先于重载配置落盘，保证海阔规则与本地 .py 脚本在解析时已存在
    const ctx: common.UIAbilityContext | null = getInjectedContext();
    if (fileEntries.length > 0 && ctx !== null) {
      // index.json 排最后，避免索引先于规则文件生效
      const sortedFiles: BackupFileEntry[] = fileEntries.slice().sort(
        (a: BackupFileEntry, b: BackupFileEntry): number => {
          const ai: number = a !== null && a.path === 'hiker/index.json' ? 1 : 0;
          const bi: number = b !== null && b.path === 'hiker/index.json' ? 1 : 0;
          return ai - bi;
        });
      for (const entry of sortedFiles) {
        if (entry === null || typeof entry.path !== 'string' || typeof entry.base64 !== 'string'
          || !isSafeBackupRelPath(entry.path)) {
          hilog.warn(0x0001, 'BackupService', 'restore file skipped unsafe path');
          await emit('本地文件', '跳过非法路径');
          continue;
        }
        try {
          writeBytesSync(fileBaseDir(ctx, entry.path) + '/' + entry.path, base64Decode(entry.base64));
        } catch (e) {
          hilog.warn(0x0001, 'BackupService', 'restore file failed: %{public}s err=%{public}s',
            entry.path, formatError(e));
        }
        await emit(fileCategory(entry.path), entry.path.substring(entry.path.lastIndexOf('/') + 1));
      }
    } else if (fileEntries.length > 0) {
      hilog.warn(0x0001, 'BackupService', 'restore files skipped: context not ready');
      await emit('本地文件', '上下文未就绪，已跳过');
    }

    for (const item of panList) {
      if (item === null || item.kind === undefined) {
        await emit('网盘凭证', '跳过无效项');
        continue;
      }
      if (item.credentials !== undefined) await PanConfig.set(item.credentials);
      if (item.source !== undefined) await PanConfig.setCredentialSource(item.kind, item.source);
      await emit('网盘凭证', String(item.kind));
    }
    // 恢复配置后立刻重载内存配置，避免“源检测”仍用恢复前的旧配置
    try {
      const reloaded: boolean = await getApiConfig().reloadFromPreferences();
      hilog.info(0x0001, 'BackupService', 'importBackup config reloaded=%{public}s', String(reloaded));
    } catch (e) {
      hilog.warn(0x0001, 'BackupService', 'importBackup config reload failed: %{public}s', formatError(e));
    }
    await emit('源配置', '重载配置与本地源文件');

    if (hasBili) {
      await BiliConfig.set(payload.biliCookie);
      await emit('账号凭证', 'B站 Cookie');
    }
    if (hasNetDrive) {
      await NetDriveConfig.set(payload.netDrive);
      await emit('网盘配置', '网盘设置');
    }

    await HistoryRepository.replaceAll(history);
    await emit('播放历史', history.length + ' 条');
    await CollectRepository.replaceAll(collect);
    await emit('收藏', collect.length + ' 条');

    resetPanCredentialSync();
    await emit('凭证同步', '刷新凭证桥');
    hilog.info(0x0001, 'BackupService', 'importBackup done total=%{public}d files=%{public}d',
      total, fileEntries.length);
  }

  // ---------------------------------------------------------------- 备份专用 WebDAV 配置

  static async getBackupWebDavConfig(): Promise<BackupWebDavConfig> {
    return {
      url: await PreferencesUtil.get(K_WD_URL, ''),
      user: await PreferencesUtil.get(K_WD_USER, ''),
      password: await PreferencesUtil.get(K_WD_PASSWORD, ''),
      remoteDir: (await PreferencesUtil.get(K_WD_DIR, '')).trim() || DEFAULT_WEBDAV_BACKUP_DIR
    };
  }

  static async setBackupWebDavConfig(cfg: BackupWebDavConfig): Promise<void> {
    const dir: string = (cfg.remoteDir ?? '').trim() || DEFAULT_WEBDAV_BACKUP_DIR;
    await PreferencesUtil.put(K_WD_URL, (cfg.url ?? '').trim());
    await PreferencesUtil.put(K_WD_USER, cfg.user ?? '');
    await PreferencesUtil.put(K_WD_PASSWORD, cfg.password ?? '');
    await PreferencesUtil.put(K_WD_DIR, dir);
  }

  /** 用 PROPFIND Depth:0 判断远端目录是否已存在 */
  private static async webDavDirExists(url: string, headers: Map<string, string>): Promise<boolean> {
    const h: Map<string, string> = new Map<string, string>(headers);
    h.set('Depth', '0');
    h.set('Content-Type', 'application/xml; charset=utf-8');
    try {
      const resp: PanHttpResponse = await panRequest(url, {
        method: 'PROPFIND', headers: h, body: DAV_PROPFIND_BODY,
        connectTimeout: 15000, readTimeout: 15000
      });
      return resp.status >= 200 && resp.status < 300;
    } catch (_e) {
      return false;
    }
  }

  /** 确保备份专用 WebDAV 远端目录存在（先探测，不存在再逐级 MKCOL） */
  static async ensureBackupWebDavDir(cfg?: WebDavBackupConfig): Promise<void> {
    const conf: ResolvedWebDav = await BackupService.resolveWebDavCfg(cfg ?? {});
    if (conf.url.length === 0) return;
    const headers: Map<string, string> = BackupService.authHeaders(conf.user, conf.password, false);
    const target: string = BackupService.joinUrl(conf.url, conf.remoteDir, '');
    if (await BackupService.webDavDirExists(target, headers)) return;
    const parts: string[] = conf.remoteDir.split('/').filter((p: string): boolean => p.length > 0);
    let current: string = conf.url;
    for (const part of parts) {
      current = current + '/' + part;
      if (await BackupService.webDavDirExists(current, headers)) continue;
      let resp: PanHttpResponse;
      try {
        resp = await panRequest(current, { method: 'MKCOL', headers: headers, connectTimeout: 20000, readTimeout: 20000 });
      } catch (_e) {
        return;
      }
      const code: number = resp.status;
      if ((code >= 200 && code < 300) || code === 405 || code === 409) continue;
      return;
    }
  }

  // ---------------------------------------------------------------- 本地备份

  /** 备份到本地文件，返回文件绝对路径（文件名带时间戳，不覆盖旧备份） */
  static async backupToLocal(): Promise<string> {
    const dir: string = BackupService.localBackupDir();
    try {
      if (!fileIo.accessSync(dir)) fileIo.mkdirSync(dir, true);
    } catch (_e) {}
    const name: string = timestampName(Date.now());
    const path: string = dir + '/' + name;
    hilog.info(0x0001, 'BackupService', 'backupToLocal export start');
    const json: string = await BackupService.exportBackup();
    hilog.info(0x0001, 'BackupService', 'backupToLocal export done len=%{public}d', json.length);
    let file: fileIo.File | null = null;
    try {
      file = fileIo.openSync(path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.READ_WRITE);
      writeAllSync(file.fd, json);
    } catch (e) {
      const msg: string = e instanceof Error ? e.message : String(e);
      throw new Error('本地备份写入失败：' + msg);
    } finally {
      if (file !== null) {
        try { fileIo.closeSync(file); } catch (_eClose) {}
      }
    }
    try {
      await BackupService.pruneLocalBackups(name);
    } catch (_e) {
      hilog.warn(0x0001, 'BackupService', 'pruneLocalBackups skipped after backup');
    }
    return path;
  }

  /** 本地备份裁剪：仅保留最近 MAX_BACKUP_FILES 个，删除最早保存的文件 */
  private static async pruneLocalBackups(keepName: string): Promise<void> {
    const list: BackupFileInfo[] = await BackupService.listLocalBackups();
    if (list.length <= MAX_BACKUP_FILES) return;
    const keepInList: boolean = list.some((item: BackupFileInfo): boolean => item.name === keepName);
    const keepCount: number = MAX_BACKUP_FILES - (keepInList ? 1 : 0);
    const candidates: BackupFileInfo[] = list.filter((item: BackupFileInfo): boolean => item.name !== keepName);
    let deleted: number = 0;
    let oldest: string = '';
    for (let i = keepCount; i < candidates.length; i++) {
      try {
        if (fileIo.accessSync(candidates[i].path)) {
          fileIo.unlinkSync(candidates[i].path);
          deleted++;
          oldest = candidates[i].name;
        }
      } catch (e) {
        hilog.warn(0x0001, 'BackupService', 'pruneLocalBackups unlink failed: %{public}s err=%{public}s',
          candidates[i].name, formatError(e));
      }
    }
    hilog.info(0x0001, 'BackupService', 'pruneLocalBackups total=%{public}d keep=%{public}d deleted=%{public}d oldestDeleted=%{public}s',
      list.length, MAX_BACKUP_FILES, deleted, oldest);
  }

  /** 列出本地备份，按时间倒序 */
  static async listLocalBackups(): Promise<BackupFileInfo[]> {
    const dir: string = BackupService.localBackupDir();
    const out: BackupFileInfo[] = [];
    try {
      if (!fileIo.accessSync(dir)) return out;
      const names: string[] = fileIo.listFileSync(dir);
      for (const rawName of names) {
        const name: string = fileNameFromPath(rawName);
        if (!isBackupName(name)) continue;
        const path: string = dir + '/' + name;
        try {
          const st = fileIo.statSync(path);
          // listFileSync 在部分系统版本返回带目录项，统一取文件名；不依赖 isFile()
          if (st.size <= 0) continue;
          out.push({ name: name, path: path, size: st.size, createdAt: parseStamp(name) });
        } catch (_e) {}
      }
    } catch (_e) {}
    out.sort((a: BackupFileInfo, b: BackupFileInfo): number => b.createdAt - a.createdAt);
    return out;
  }

  /** 读取本地备份原文，供导出/下载使用 */
  static async readLocalBackup(name: string): Promise<string> {
    const safeName: string = fileNameFromPath(name);
    if (!isBackupName(safeName)) throw new Error('备份文件名无效');
    const path: string = BackupService.localBackupDir() + '/' + safeName;
    if (!fileIo.accessSync(path)) throw new Error('本地备份文件不存在');
    const st = fileIo.statSync(path);
    if (st.size <= 0) throw new Error('本地备份文件为空');
    const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    try {
      return readAllSync(file.fd, st.size);
    } finally {
      fileIo.closeSync(file);
    }
  }

  static async restoreFromLocalFile(name: string, onProgress?: RestoreProgressCallback): Promise<void> {
    const safeName: string = fileNameFromPath(name);
    if (!isBackupName(safeName)) throw new Error('备份文件名无效');
    let text: string = '';
    try {
      text = await BackupService.readLocalBackup(safeName);
    } catch (e) {
      const msg: string = e instanceof Error ? e.message : String(e);
      if (msg.indexOf('本地备份文件') >= 0) throw new Error(msg);
      throw new Error('读取本地备份失败：' + msg);
    }
    if (text.length === 0) throw new Error('本地备份文件为空');
    await BackupService.importBackup(text, onProgress);
  }

  /** 兼容旧调用：还原最新本地备份 */
  static async restoreFromLocal(): Promise<void> {
    const list: BackupFileInfo[] = await BackupService.listLocalBackups();
    if (list.length === 0) throw new Error('没有本地备份文件');
    await BackupService.restoreFromLocalFile(list[0].name);
  }

  /** 删除指定本地备份 */
  static async deleteLocalBackup(name: string): Promise<void> {
    const safeName: string = fileNameFromPath(name);
    if (!isBackupName(safeName)) throw new Error('备份文件名无效');
    const path: string = BackupService.localBackupDir() + '/' + safeName;
    try {
      if (fileIo.accessSync(path)) fileIo.unlinkSync(path);
    } catch (e) {
      const msg: string = e instanceof Error ? e.message : String(e);
      throw new Error('删除本地备份失败：' + msg);
    }
  }

  // ---------------------------------------------------------------- WebDAV 备份

  /** 备份到 WebDAV（HTTP PUT），使用备份专用配置，文件名带时间戳 */
  static async backupToWebDav(cfg: WebDavBackupConfig): Promise<void> {
    const conf: ResolvedWebDav = await BackupService.resolveWebDavCfg(cfg);
    await BackupService.ensureBackupWebDavDir(cfg);
    const name: string = cfg && cfg.filename && cfg.filename.length > 0
      ? cfg.filename : timestampName(Date.now());
    const json: string = await BackupService.exportBackup();
    const headers: Map<string, string> = BackupService.authHeaders(conf.user, conf.password, true);
    const url: string = BackupService.joinUrl(conf.url, conf.remoteDir, name);
    const resp = await panRequest(url, {
      method: 'PUT',
      body: json,
      headers: headers,
      connectTimeout: 20000,
      readTimeout: 90000
    });
    if (resp.status < 200 || resp.status >= 300) {
      throw new Error('WebDAV 备份失败：HTTP ' + String(resp.status));
    }
    try {
      await BackupService.pruneWebDavBackups(cfg, name);
    } catch (_e) {
      hilog.warn(0x0001, 'BackupService', 'pruneWebDavBackups skipped after backup');
    }
  }

  /** WebDAV 备份裁剪：仅保留最近 MAX_BACKUP_FILES 个，删除最早保存的文件 */
  private static async pruneWebDavBackups(cfg: WebDavBackupConfig, keepName: string): Promise<void> {
    const list: BackupFileInfo[] = await BackupService.listWebDavBackups(cfg);
    if (list.length <= MAX_BACKUP_FILES) return;
    const keepInList: boolean = list.some((item: BackupFileInfo): boolean => item.name === keepName);
    const keepCount: number = MAX_BACKUP_FILES - (keepInList ? 1 : 0);
    const candidates: BackupFileInfo[] = list.filter((item: BackupFileInfo): boolean => item.name !== keepName);
    let deleted: number = 0;
    let oldest: string = '';
    for (let i = keepCount; i < candidates.length; i++) {
      try {
        await BackupService.deleteWebDavBackup(candidates[i].name, cfg);
        deleted++;
        oldest = candidates[i].name;
      } catch (e) {
        hilog.warn(0x0001, 'BackupService', 'pruneWebDavBackups delete failed: %{public}s err=%{public}s',
          candidates[i].name, formatError(e));
      }
    }
    hilog.info(0x0001, 'BackupService', 'pruneWebDavBackups total=%{public}d keep=%{public}d deleted=%{public}d oldestDeleted=%{public}s',
      list.length, MAX_BACKUP_FILES, deleted, oldest);
  }

  /** 列出 WebDAV 远端备份（PROPFIND Depth:1） */
  static async listWebDavBackups(cfg: WebDavBackupConfig): Promise<BackupFileInfo[]> {
    const conf: ResolvedWebDav = await BackupService.resolveWebDavCfg(cfg);
    const headers: Map<string, string> = BackupService.authHeaders(conf.user, conf.password, false);
    headers.set('Depth', '1');
    headers.set('Content-Type', 'application/xml; charset=utf-8');
    const url: string = BackupService.joinUrl(conf.url, conf.remoteDir, '');
    const resp = await panRequest(url, {
      method: 'PROPFIND',
      headers: headers,
      body: DAV_PROPFIND_BODY,
      connectTimeout: 20000,
      readTimeout: 30000
    });
    if (resp.status < 200 || resp.status >= 300) {
      throw new Error('读取 WebDAV 备份列表失败：HTTP ' + String(resp.status));
    }
    const names: string[] = [];
    const re = /<(?:[A-Za-z0-9]+:)?href>([^<]+)<\/(?:[A-Za-z0-9]+:)?href>/g;
    let m: RegExpExecArray | null = re.exec(resp.body);
    while (m !== null) {
      const raw: string = m[1];
      if (!raw.endsWith('/')) {
        const name: string = fileNameFromPath(raw);
        if (isBackupName(name) && names.indexOf(name) < 0) names.push(name);
      }
      m = re.exec(resp.body);
    }
    const out: BackupFileInfo[] = [];
    for (const name of names) {
      out.push({
        name: name,
        path: BackupService.joinUrl(conf.url, conf.remoteDir, name),
        size: 0,
        createdAt: parseStamp(name)
      });
    }
    out.sort((a: BackupFileInfo, b: BackupFileInfo): number => b.createdAt - a.createdAt);
    return out;
  }

  /** 读取指定 WebDAV 备份原文，供导出/下载使用 */
  static async readWebDavBackup(name: string, cfg: WebDavBackupConfig): Promise<string> {
    const conf: ResolvedWebDav = await BackupService.resolveWebDavCfg(cfg);
    const safeName: string = fileNameFromPath(name);
    if (!isBackupName(safeName)) throw new Error('备份文件名无效');
    const headers: Map<string, string> = BackupService.authHeaders(conf.user, conf.password, false);
    const url: string = BackupService.joinUrl(conf.url, conf.remoteDir, safeName);
    const resp = await panRequest(url, {
      method: 'GET',
      headers: headers,
      connectTimeout: 20000,
      readTimeout: 90000
    });
    if (resp.status < 200 || resp.status >= 300) {
      throw new Error('读取 WebDAV 备份失败：HTTP ' + String(resp.status));
    }
    if (resp.body.length === 0) throw new Error('WebDAV 备份文件为空');
    return resp.body;
  }

  /** 从 WebDAV 还原指定文件 */
  static async restoreFromWebDavFile(name: string, cfg: WebDavBackupConfig,
    onProgress?: RestoreProgressCallback): Promise<void> {
    const conf: ResolvedWebDav = await BackupService.resolveWebDavCfg(cfg);
    const safeName: string = fileNameFromPath(name);
    if (!isBackupName(safeName)) throw new Error('备份文件名无效');
    const headers: Map<string, string> = BackupService.authHeaders(conf.user, conf.password, false);
    const url: string = BackupService.joinUrl(conf.url, conf.remoteDir, safeName);
    const resp = await panRequest(url, {
      method: 'GET',
      headers: headers,
      connectTimeout: 20000,
      readTimeout: 90000
    });
    if (resp.status < 200 || resp.status >= 300) {
      throw new Error('WebDAV 还原失败：HTTP ' + String(resp.status));
    }
    if (resp.body.length === 0) throw new Error('WebDAV 备份文件为空');
    await BackupService.importBackup(resp.body, onProgress);
  }

  /** 兼容旧调用：还原固定文件名 */
  static async restoreFromWebDav(cfg: WebDavBackupConfig): Promise<void> {
    const name: string = cfg && (cfg.name ?? cfg.filename ?? '').length > 0
      ? ((cfg.name ?? cfg.filename) as string) : LEGACY_BACKUP_FILE;
    await BackupService.restoreFromWebDavFile(name, cfg);
  }

  /** 删除指定 WebDAV 备份 */
  static async deleteWebDavBackup(name: string, cfg: WebDavBackupConfig): Promise<void> {
    const conf: ResolvedWebDav = await BackupService.resolveWebDavCfg(cfg);
    const safeName: string = fileNameFromPath(name);
    if (!isBackupName(safeName)) throw new Error('备份文件名无效');
    const headers: Map<string, string> = BackupService.authHeaders(conf.user, conf.password, false);
    const url: string = BackupService.joinUrl(conf.url, conf.remoteDir, safeName);
    const resp = await panRequest(url, {
      method: 'DELETE',
      headers: headers,
      connectTimeout: 20000,
      readTimeout: 30000
    });
    if (resp.status < 200 || resp.status >= 300) {
      throw new Error('删除 WebDAV 备份失败：HTTP ' + String(resp.status));
    }
  }

  // ---------------------------------------------------------------- 定时 / 退出备份

  static async setSchedule(enabled: boolean, intervalHours: number, hour?: number): Promise<void> {
    await PreferencesUtil.putBool(K_SCHEDULE_ENABLED, enabled);
    if (intervalHours > 0) await PreferencesUtil.putInt(K_INTERVAL_HOURS, intervalHours);
    if (hour !== undefined && hour >= 0 && hour <= 23) await PreferencesUtil.putInt(K_HOUR, hour);
  }

  static async setBackupOnExit(enabled: boolean): Promise<void> {
    await PreferencesUtil.putBool(K_EXIT_ENABLED, enabled);
    if (!enabled) exitBackupDone = false;
  }

  static async setBackupTarget(target: BackupTarget): Promise<void> {
    await PreferencesUtil.put(K_TARGET, target);
  }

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

  static resetExitBackupHandled(): void {
    exitBackupHandled = false;
  }

  static async isExitBackupEnabled(): Promise<boolean> {
    return await PreferencesUtil.getBool(K_EXIT_ENABLED, false);
  }

  /** 退出前同步等待的备份；与 onBackground 去重 */
  static async backupBeforeExit(): Promise<boolean> {
    if (exitBackupHandled) { return true; }
    return await BackupService.backupOnExitIfEnabled(true);
  }

  static async backupOnExitIfEnabled(force: boolean = false): Promise<boolean> {
    if (!force && exitBackupHandled) { return false; }
    if (autoRunning) {
      hilog.info(0x0001, 'BackupService', 'backupOnExit skipped: autoRunning');
      return false;
    }
    autoRunning = true;
    try {
      const enabled: boolean = await PreferencesUtil.getBool(K_EXIT_ENABLED, false);
      hilog.info(0x0001, 'BackupService', 'backupOnExit enabled=%{public}s', enabled ? 'true' : 'false');
      if (!enabled) return false;
      // 1 分钟内已备份过则跳过，避免连续退出/重启重复生成备份
      const now: number = Date.now();
      if (await BackupService.recentlyBackedUp(now)) {
        hilog.info(0x0001, 'BackupService', 'backupOnExit skipped: recently backed up (1min)');
        return false;
      }
      const target: string = await PreferencesUtil.get(K_TARGET, 'local');
      hilog.info(0x0001, 'BackupService', 'backupOnExit target=%{public}s', target);
      const ok: boolean = await BackupService.performAutoBackup(target);
      hilog.info(0x0001, 'BackupService', 'backupOnExit result=%{public}s', ok ? 'true' : 'false');
      if (ok) await PreferencesUtil.putInt(K_LAST_BACKUP_AT, Date.now());
      return ok;
    } catch (e) {
      hilog.error(0x0001, 'BackupService', 'backupOnExit error=%{public}s', formatError(e));
      return false;
    } finally {
      autoRunning = false;
      exitBackupHandled = true;
    }
  }

  // ---------------------------------------------------------------- 内部辅助

  private static async performAutoBackup(target?: string): Promise<boolean> {
    const t: string = target ?? (await PreferencesUtil.get(K_TARGET, 'local'));
    let ok: boolean = false;
    if (t === 'local' || t === 'both') {
      try {
        hilog.info(0x0001, 'BackupService', 'autoBackup local start');
        await BackupService.backupToLocal();
        hilog.info(0x0001, 'BackupService', 'autoBackup local done');
        ok = true;
      } catch (eLocal) {
        hilog.error(0x0001, 'BackupService', 'autoBackup local error=%{public}s', formatError(eLocal));
      }
    }
    if (t === 'webdav' || t === 'both') {
      try {
        hilog.info(0x0001, 'BackupService', 'autoBackup webdav start');
        await BackupService.backupToWebDav({});
        hilog.info(0x0001, 'BackupService', 'autoBackup webdav done');
        ok = true;
      } catch (eWebDav) {
        hilog.error(0x0001, 'BackupService', 'autoBackup webdav error=%{public}s', formatError(eWebDav));
      }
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

  private static joinUrl(base: string, dir: string, name: string): string {
    let url: string = (base ?? '').trim();
    while (url.endsWith('/')) url = url.substring(0, url.length - 1);
    let d: string = (dir ?? '').trim();
    while (d.startsWith('/')) d = d.substring(1);
    while (d.endsWith('/')) d = d.substring(0, d.length - 1);
    if (d.length > 0) url = url + '/' + d;
    if (name.length > 0) url = url + '/' + name;
    return url;
  }

  private static async resolveWebDavCfg(cfg: WebDavBackupConfig): Promise<ResolvedWebDav> {
    const c: WebDavBackupConfig = cfg === undefined || cfg === null ? {} : cfg;
    const saved: BackupWebDavConfig = await BackupService.getBackupWebDavConfig();
    let url: string = (c.url ?? '').trim();
    if (url.length === 0) url = saved.url.trim();
    let user: string = c.user ?? '';
    if (user.length === 0) user = saved.user;
    let password: string = c.password ?? '';
    if (password.length === 0) password = saved.password;
    let dir: string = (saved.remoteDir ?? '').trim() || DEFAULT_WEBDAV_BACKUP_DIR;
    if (url.length === 0) {
      throw new Error('备份 WebDAV 地址未配置（请在 备份还原 页填写）');
    }
    while (url.endsWith('/')) url = url.substring(0, url.length - 1);
    while (dir.startsWith('/')) dir = dir.substring(1);
    while (dir.endsWith('/')) dir = dir.substring(0, dir.length - 1);
    return { url: url, user: user, password: password, remoteDir: dir };
  }

  private static authHeaders(user: string, password: string, json: boolean): Map<string, string> {
    const headers: Map<string, string> = new Map<string, string>();
    if (json) headers.set('Content-Type', 'application/json; charset=utf-8');
    if (user.length > 0 || password.length > 0) {
      const src: string = user + ':' + password;
      const buf: Uint8Array = new Uint8Array(src.length * 4);
      const info = new util.TextEncoder().encodeInto(src, buf);
      const bytes: Uint8Array = buf.slice(0, info.written);
      const token: string = 'Basic ' + new util.Base64Helper().encodeToStringSync(bytes);
      headers.set('Authorization', token);
      hilog.info(0x0001, 'BackupService', 'auth header len=%{public}d', token.length);
    }
    return headers;
  }
}

export async function exportBackup(): Promise<string> { return await BackupService.exportBackup(); }
export async function importBackup(json: string, onProgress?: RestoreProgressCallback): Promise<void> {
  await BackupService.importBackup(json, onProgress);
}
export async function backupToLocal(): Promise<string> { return await BackupService.backupToLocal(); }
export async function restoreFromLocal(): Promise<void> { await BackupService.restoreFromLocal(); }
export async function backupToWebDav(cfg: WebDavBackupConfig): Promise<void> { await BackupService.backupToWebDav(cfg); }
export async function restoreFromWebDav(cfg: WebDavBackupConfig): Promise<void> { await BackupService.restoreFromWebDav(cfg); }
export async function setSchedule(enabled: boolean, intervalHours: number, hour?: number): Promise<void> {
  await BackupService.setSchedule(enabled, intervalHours, hour);
}
export async function runScheduledIfDue(): Promise<boolean> { return await BackupService.runScheduledIfDue(); }
export async function backupOnExitIfEnabled(): Promise<boolean> { return await BackupService.backupOnExitIfEnabled(); }
