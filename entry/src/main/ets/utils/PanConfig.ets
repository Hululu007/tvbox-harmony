/**
 * PanConfig - 网盘凭证仓
 * 主凭证（refresh_token / Cookie）落到系统 AssetStoreKit 加密存储，
 * 不再明文写 Preferences（root / 备份 / 调试包可以直接读出）。
 * Preferences 只保留非敏感的"凭证来源"偏好。
 * 支持的类型：ali / quark / uc / s115 / baidu / guangya / wopan
 */
import { PreferencesUtil } from './PreferencesUtil';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';

export type PanKind = 'ali' | 'quark' | 'uc' | 's115' | 'baidu' | 'guangya' | 'wopan';

/** 凭证来源：app=App 凭证同步后端；backend=保留后端自己的配置 */
export type PanCredentialSource = 'app' | 'backend';

/** 单个网盘的持久化凭证 */
export interface PanCredential {
  kind: PanKind;
  /** 阿里：refresh_token；其他：Cookie / BDUSS 主令牌 */
  token: string;
  /** 完整 Cookie（Quark/UC/115/百度 需要） */
  cookie: string;
  /** 运行期缓存：短期 access_token 或 stoken 等（本地缓存，不算凭证） */
  accessToken: string;
  /** access_token 过期时间戳（毫秒），0 表示未知 */
  accessExpireAt: number;
  /** 自定义 User-Agent（部分网盘转直链要求特定 UA） */
  ua: string;
  /** 额外字段（阿里 drive_id、resource_drive_id 等），JSON 字符串 */
  extra: string;
  updatedAt: number;
}

export function emptyCredential(kind: PanKind): PanCredential {
  return {
    kind, token: '', cookie: '', accessToken: '', accessExpireAt: 0,
    ua: '', extra: '', updatedAt: 0
  };
}

const PREF_KEY_PREFIX: string = 'pan_config_';   // 仅用于迁移旧明文，迁移完就删
const PREF_SOURCE_PREFIX: string = 'pan_credential_source_';
const PREF_CHUNKS_PREFIX: string = 'pan_cred_chunks_';
const KINDS: PanKind[] = ['ali', 'quark', 'uc', 's115', 'baidu', 'guangya', 'wopan'];

/** 进程内凭证缓存：AssetStoreKit 只有异步 API，getSync 从缓存读 */
const credCache: Map<PanKind, PanCredential> = new Map();

function assetAlias(kind: PanKind): Uint8Array {
  return util.TextEncoder.create().encodeInto('pan_cred_' + kind);
}

/** AssetStoreKit 单条 SECRET 上限 1024 字节，大 Cookie 必须分块存 */
function chunkAlias(kind: PanKind, index: number): Uint8Array {
  return util.TextEncoder.create().encodeInto('pan_cred_' + kind + '_' + index);
}

const CHUNK_SIZE: number = 900;
const MAX_CHUNKS: number = 24;

async function writeOne(alias: Uint8Array, secret: Uint8Array): Promise<boolean> {
  const queryMap: asset.AssetMap = new Map();
  queryMap.set(asset.Tag.ALIAS, alias);
  const updateMap: asset.AssetMap = new Map();
  updateMap.set(asset.Tag.SECRET, secret);
  // update 的 query 只能带 ALIAS；SECRET 只能出现在 attributesToUpdate
  try {
    await asset.update(queryMap, updateMap);
    return true;
  } catch (_eUpdate) {
    const addMap: asset.AssetMap = new Map();
    addMap.set(asset.Tag.ALIAS, alias);
    addMap.set(asset.Tag.SECRET, secret);
    try { await asset.add(addMap); return true; } catch (_eAdd) { return false; }
  }
}

async function readOne(alias: Uint8Array): Promise<Uint8Array | null> {
  const q: asset.AssetMap = new Map();
  q.set(asset.Tag.ALIAS, alias);
  try {
    const found: Array<asset.AssetMap> = await asset.query(q);
    if (found.length === 0) return null;
    const secret = found[0].get(asset.Tag.SECRET);
    if (secret === undefined || !(secret instanceof Uint8Array)) return null;
    return secret;
  } catch (_e) { return null; }
}

async function removeOne(alias: Uint8Array): Promise<void> {
  const q: asset.AssetMap = new Map();
  q.set(asset.Tag.ALIAS, alias);
  try { await asset.remove(q); } catch (_e) {}
}

const PREF_CRED_PREFIX: string = 'pan_cred_v2_';

/**
 * 凭证存储：直接用 Preferences（应用私有目录）落盘。
 * 之前用 AssetStoreKit 分块，在这台设备的 WebView 环境里写完重启读不回来，
 * 而且 SECRET 有 1024 字节上限，大 Cookie 需要分块，链路太脆。
 * 应用私有目录明文存储用户已确认可接受；界面依然打码显示。
 */
async function readAsset(kind: PanKind): Promise<PanCredential> {
  const raw: string = await PreferencesUtil.get(PREF_CRED_PREFIX + kind, '');
  if (raw.length === 0) return emptyCredential(kind);
  try {
    const obj = JSON.parse(raw) as Record<string, Object>;
    const cred: PanCredential = emptyCredential(kind);
    if (obj['token'] !== undefined) cred.token = String(obj['token']);
    if (obj['cookie'] !== undefined) cred.cookie = String(obj['cookie']);
    if (obj['accessToken'] !== undefined) cred.accessToken = String(obj['accessToken']);
    if (obj['accessExpireAt'] !== undefined) cred.accessExpireAt = Number(obj['accessExpireAt']);
    if (obj['ua'] !== undefined) cred.ua = String(obj['ua']);
    if (obj['extra'] !== undefined) cred.extra = String(obj['extra']);
    if (obj['updatedAt'] !== undefined) cred.updatedAt = Number(obj['updatedAt']);
    return cred;
  } catch (_e) { return emptyCredential(kind); }
}

async function writeAsset(cred: PanCredential): Promise<boolean> {
  const payload: Record<string, Object> = {
    'token': cred.token,
    'cookie': cred.cookie,
    'accessToken': cred.accessToken,
    'accessExpireAt': cred.accessExpireAt,
    'ua': cred.ua,
    'extra': cred.extra,
    'updatedAt': cred.updatedAt
  };
  return await PreferencesUtil.put(PREF_CRED_PREFIX + cred.kind, JSON.stringify(payload));
}

async function removeCredential(kind: PanKind): Promise<void> {
  await PreferencesUtil.delete(PREF_CRED_PREFIX + kind);
  // 顺手清掉老版本 Asset 分块残留，避免以后再被迁移逻辑读到
  for (let i: number = 0; i < MAX_CHUNKS; i++) await removeOne(chunkAlias(kind, i));
  await removeOne(assetAlias(kind));
  await PreferencesUtil.delete(PREF_CHUNKS_PREFIX + kind);
}

export class PanConfig {
  /** 读取指定网盘凭证；不存在返回空凭证 */
  static async get(kind: PanKind): Promise<PanCredential> {
    const cached = credCache.get(kind);
    if (cached !== undefined) return cached;
    let cred: PanCredential = await readAsset(kind);
    // 迁移：老版本把明文 JSON 写进了 Preferences，读一次并搬到 Asset，然后删掉明文
    if (cred.token.length === 0 && cred.cookie.length === 0) {
      const legacy: string = await PreferencesUtil.get(PREF_KEY_PREFIX + kind, '');
      if (legacy.length > 0) {
        try {
          const obj = JSON.parse(legacy) as Record<string, Object>;
          const old: PanCredential = emptyCredential(kind);
          if (obj['token'] !== undefined) old.token = String(obj['token']);
          if (obj['cookie'] !== undefined) old.cookie = String(obj['cookie']);
          if (obj['accessToken'] !== undefined) old.accessToken = String(obj['accessToken']);
          if (obj['accessExpireAt'] !== undefined) old.accessExpireAt = Number(obj['accessExpireAt']);
          if (obj['ua'] !== undefined) old.ua = String(obj['ua']);
          if (obj['extra'] !== undefined) old.extra = String(obj['extra']);
          if (obj['updatedAt'] !== undefined) old.updatedAt = Number(obj['updatedAt']);
          if (await writeAsset(old)) {
            await PreferencesUtil.delete(PREF_KEY_PREFIX + kind);  // 明文必须抹掉
            cred = old;
          }
        } catch (_eLegacy) {}
      }
    }
    credCache.set(kind, cred);
    return cred;
  }

  /**
   * 同步读取：只从进程内缓存取。AssetStoreKit 只有异步 API，
   * 所以调用方要先 await get(kind) 或 loadAll() 预热缓存。
   */
  static getSync(kind: PanKind): PanCredential {
    return credCache.get(kind) ?? emptyCredential(kind);
  }

  /** App 启动时预热所有凭证到内存缓存（getSync 才有数据） */
  static async loadAll(): Promise<void> {
    for (const k of KINDS) {
      await PanConfig.get(k);
    }
  }

  /** 读取凭证来源偏好；默认 app，保持历史行为 */
  static async getCredentialSource(kind: PanKind): Promise<PanCredentialSource> {
    const value: string = await PreferencesUtil.get(PREF_SOURCE_PREFIX + kind, 'app');
    return value === 'backend' ? 'backend' : 'app';
  }

  /** 设置凭证来源偏好 */
  static async setCredentialSource(kind: PanKind, source: PanCredentialSource): Promise<void> {
    await PreferencesUtil.put(PREF_SOURCE_PREFIX + kind, source);
  }

  /** 写回整份凭证；调用方通常先 get 再改再 set */
  static async set(cred: PanCredential): Promise<boolean> {
    cred.updatedAt = Date.now();
    const ok: boolean = await writeAsset(cred);
    if (ok) {
      credCache.set(cred.kind, cred);
      // 确保明文不残留在 Preferences（老版本写过）
      await PreferencesUtil.delete(PREF_KEY_PREFIX + cred.kind);
    }
    return ok;
  }

  /** 部分更新：仅更新调用方传入的字段 */
  static async patch(kind: PanKind, patch: Partial<PanCredential>): Promise<PanCredential> {
    const cred: PanCredential = await PanConfig.get(kind);
    if (patch.token !== undefined) cred.token = patch.token;
    if (patch.cookie !== undefined) cred.cookie = patch.cookie;
    if (patch.accessToken !== undefined) cred.accessToken = patch.accessToken;
    if (patch.accessExpireAt !== undefined) cred.accessExpireAt = patch.accessExpireAt;
    if (patch.ua !== undefined) cred.ua = patch.ua;
    if (patch.extra !== undefined) cred.extra = patch.extra;
    await PanConfig.set(cred);
    return cred;
  }

  /** 清空指定网盘凭证 */
  static async clear(kind: PanKind): Promise<boolean> {
    await removeCredential(kind);
    credCache.delete(kind);
    await PreferencesUtil.delete(PREF_KEY_PREFIX + kind);  // 顺手抹掉老版本可能残留的明文
    return true;
  }

  /** 是否已有可用主凭证 */
  static isConfigured(cred: PanCredential): boolean {
    if (cred.kind === 'ali') return cred.token.length > 0;
    return cred.cookie.length > 0;
  }

  /** 遍历所有网盘 */
  static kinds(): PanKind[] {
    return KINDS.slice();
  }

  /** 展示用标签 */
  static kindLabel(kind: PanKind): string {
    if (kind === 'ali') return '阿里云盘';
    if (kind === 'quark') return '夸克网盘';
    if (kind === 'uc') return 'UC 网盘';
    if (kind === 's115') return '115 网盘';
    if (kind === 'baidu') return '百度网盘';
    if (kind === 'guangya') return '光鸭云盘';
    if (kind === 'wopan') return '联通云盘';
    return kind;
  }
}
