/**
 * DataCache — 源内容两级缓存（内存 LRU + 磁盘）
 *
 * 设计要点（与 HANDOFF / 缓存方案对齐）：
 * - 只缓存 spider 返回的原始 content，不缓存解析后的 UI 对象；
 * - key 由「配置版本哈希 + sourceKey + op + 参数」组成，换配置整体失效；
 * - 分级 LRU：P0 当前首页源、P1 分类首屏、P2 深页/筛选页优先淘汰；
 * - 高低水位批量回收（达到上限后回收到 80%），分档 TTL；
 * - 失败/空/加固 pending 占位内容一律不缓存；
 * - single-flight 按完整 key 去重；磁盘索引原子写、启动自愈清孤儿。
 *
 * 不缓存 detailContent / playerContent / searchContent：
 * 详情线路有时效性，播放地址强依赖网盘凭证与短时效签名，搜索关键词离散度高。
 */
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { PreferencesUtil, getInjectedContext } from './PreferencesUtil';
import { KeyedMutex } from './KeyedMutex';
import { isHostPendingContent } from './HttpUtil';
import { sha256Hex } from '../util/AESUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';

export const CACHE_TIER_OFF: string = 'off';
export const CACHE_TIER_LIGHT: string = 'light';
export const CACHE_TIER_STANDARD: string = 'standard';
export const CACHE_TIER_WIDE: string = 'wide';

const KEY_CACHE_TIER: string = 'data_cache_tier_v1';
const KEY_CACHE_VERSION: string = 'data_cache_version_v1';
const DIR_NAME: string = 'datacache/v1';
const INDEX_FILE: string = 'index.json';

/** 单条内容上限：超过则跳过缓存，避免单条撑爆内存或磁盘 */
const MAX_ITEM_BYTES: number = 512 * 1024;
/** 高水位触发后回收到该比例，避免逐条淘汰抖动 */
const LOW_WATER_RATIO: number = 0.8;

const TTL_HOME_MS: number = 10 * 60 * 1000;
const TTL_CAT_FIRST_MS: number = 5 * 60 * 1000;
const TTL_CAT_DEEP_MS: number = 2 * 60 * 1000;
/** 详情原始 content 短 TTL：线路有时效性，90s 内复用，过期由 SWR 后台刷新 */
const TTL_DETAIL_MS: number = 90 * 1000;
/** 搜索原始 content 短 TTL：重复搜索/切回关键词秒开，过期由 SWR 后台刷新 */
const TTL_SEARCH_MS: number = 90 * 1000;
const MEM_IDLE_TTL_MS: number = 10 * 60 * 1000;

interface TierSpec {
  memMaxEntries: number;
  memMaxBytes: number;
  diskMaxEntries: number;
  diskMaxBytes: number;
}

export interface DataCacheStats {
  tier: string;
  configVersion: string;
  memEntries: number;
  memBytes: number;
  diskEntries: number;
  diskBytes: number;
  hits: number;
  misses: number;
  evictions: number;
  diskWrites: number;
  diskReads: number;
}

interface MemEntry {
  content: string;
  bytes: number;
  tier: number;
  lastAccess: number;
}

interface DiskEntry {
  k: string;
  f: string;
  b: number;
  t: number;
  a: number;
}

interface CacheState {
  mem: Map<string, MemEntry>;
  memBytes: number;
  disk: Map<string, DiskEntry>;
  diskBytes: number;
  inflight: Map<string, Promise<string>>;
  hits: number;
  misses: number;
  evictions: number;
  diskWrites: number;
  diskReads: number;
  initialized: boolean;
  initPromise: Promise<void> | null;
}

const state: CacheState = {
  mem: new Map<string, MemEntry>(),
  memBytes: 0,
  disk: new Map<string, DiskEntry>(),
  diskBytes: 0,
  inflight: new Map<string, Promise<string>>(),
  hits: 0,
  misses: 0,
  evictions: 0,
  diskWrites: 0,
  diskReads: 0,
  initialized: false,
  initPromise: null
};

let g_tier: string = CACHE_TIER_STANDARD;
let g_configVersion: string = '';
/** 磁盘索引合并落盘：避免每次 put 都全量 JSON.stringify + 原子重写 */
let indexPersistTimer: number = -1;
let indexDirty: boolean = false;
let indexDirtyCount: number = 0;

function specFor(tier: string): TierSpec {
  if (tier === CACHE_TIER_LIGHT) {
    return { memMaxEntries: 32, memMaxBytes: 2 * 1024 * 1024, diskMaxEntries: 120, diskMaxBytes: 8 * 1024 * 1024 };
  }
  if (tier === CACHE_TIER_WIDE) {
    return { memMaxEntries: 96, memMaxBytes: 6 * 1024 * 1024, diskMaxEntries: 500, diskMaxBytes: 32 * 1024 * 1024 };
  }
  return { memMaxEntries: 64, memMaxBytes: 4 * 1024 * 1024, diskMaxEntries: 300, diskMaxBytes: 16 * 1024 * 1024 };
}

function enabled(): boolean {
  return g_tier !== CACHE_TIER_OFF && g_configVersion.length > 0;
}

function dirPath(): string {
  const ctx = getInjectedContext();
  return ctx === null ? '' : ctx.cacheDir + '/' + DIR_NAME;
}

function ensureDir(dir: string): boolean {
  try {
    if (fileIo.accessSync(dir)) return true;
    const parent: number = dir.lastIndexOf('/');
    if (parent > 0) {
      const p: string = dir.substring(0, parent);
      if (!fileIo.accessSync(p)) {
        try { fileIo.mkdirSync(p); } catch (_e) {}
      }
    }
    fileIo.mkdirSync(dir);
    return true;
  } catch (_e) {
    return fileIo.accessSync(dir);
  }
}

function ttlFor(tier: number): number {
  if (tier === 0) return TTL_HOME_MS;
  if (tier === 1) return TTL_CAT_FIRST_MS;
  if (tier === 3) return TTL_DETAIL_MS;
  if (tier === 4) return TTL_SEARCH_MS;
  return TTL_CAT_DEEP_MS;
}

function utf8Bytes(s: string): number {
  try {
    return new util.TextEncoder().encodeInto(s).byteLength;
  } catch (_e) {
    return s.length;
  }
}

function readText(path: string): string {
  const st = fileIo.statSync(path);
  if (st.size <= 0) return '';
  const buf = new ArrayBuffer(st.size);
  const f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
  try {
    fileIo.readSync(f.fd, buf);
  } finally {
    fileIo.closeSync(f);
  }
  return new util.TextDecoder().decodeToString(new Uint8Array(buf));
}

function writeTextAtomic(path: string, content: string): void {
  const tmp: string = path + '.tmp';
  const f = fileIo.openSync(tmp, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
  try {
    fileIo.writeSync(f.fd, content);
  } finally {
    fileIo.closeSync(f);
  }
  fileIo.renameSync(tmp, path);
}

function safeUnlink(path: string): void {
  try {
    if (fileIo.accessSync(path)) fileIo.unlinkSync(path);
  } catch (_e) {}
}

/** 启动自愈：加载索引、清过期项与孤儿文件 */
function loadDiskIndex(): void {
  const dir: string = dirPath();
  if (dir.length === 0 || !ensureDir(dir)) return;
  const indexPath: string = dir + '/' + INDEX_FILE;
  const now: number = Date.now();
  const validFiles: Set<string> = new Set<string>();
  try {
    if (fileIo.accessSync(indexPath)) {
      const raw: string = readText(indexPath);
      if (raw.length > 0) {
        const arr: DiskEntry[] = JSON.parse(raw) as DiskEntry[];
        for (const it of arr) {
          if (it === null || it.k === undefined || it.f === undefined) continue;
          if (!Number.isFinite(it.b) || it.b <= 0 || !Number.isFinite(it.a) || it.a <= 0) continue;
          if (now - it.a > ttlFor(it.t)) {
            safeUnlink(dir + '/' + it.f);
            continue;
          }
          const p: string = dir + '/' + it.f;
          if (!fileIo.accessSync(p)) continue;
          validFiles.add(it.f);
          state.disk.set(it.k, it);
          state.diskBytes += it.b;
        }
      }
    }
  } catch (_e) {
    state.disk.clear();
    state.diskBytes = 0;
  }
  // 清理 .tmp 与索引外的孤儿 .dat
  try {
    const names: string[] = fileIo.listFileSync(dir);
    for (const name of names) {
      if (name === INDEX_FILE) continue;
      if (name.endsWith('.tmp') || (name.endsWith('.dat') && !validFiles.has(name))) {
        safeUnlink(dir + '/' + name);
      }
    }
  } catch (_e) {}
}

async function ensureInit(): Promise<void> {
  if (state.initialized) return;
  if (state.initPromise !== null) return await state.initPromise;
  state.initPromise = new Promise<void>((resolve: () => void): void => {
    try {
      loadDiskIndex();
      state.initialized = true;
      hilog.info(0x0001, 'DataCache', 'init dir=%{public}s tier=%{public}s version=%{public}s diskEntries=%{public}d',
        dirPath(), g_tier, g_configVersion.substring(0, 8), state.disk.size);
    } catch (_e) {
      state.initialized = true;
    }
    resolve();
  });
  return await state.initPromise;
}

/** 按 LRU 顺序（lastAccess 升序）淘汰内存条目 */
function evictMemory(): void {
  const spec: TierSpec = specFor(g_tier);
  const now: number = Date.now();
  for (const k of Array.from(state.mem.keys())) {
    const e: MemEntry | undefined = state.mem.get(k);
    if (e !== undefined && now - e.lastAccess > MEM_IDLE_TTL_MS) {
      state.memBytes -= e.bytes;
      state.mem.delete(k);
      state.evictions++;
    }
  }
  if (state.mem.size <= spec.memMaxEntries && state.memBytes <= spec.memMaxBytes) return;
  const entries: Array<[string, MemEntry]> = Array.from(state.mem.entries())
    .sort((a: [string, MemEntry], b: [string, MemEntry]): number => a[1].lastAccess - b[1].lastAccess);
  for (const pair of entries) {
    if (state.mem.size <= spec.memMaxEntries && state.memBytes <= spec.memMaxBytes) break;
    state.memBytes -= pair[1].bytes;
    state.mem.delete(pair[0]);
    state.evictions++;
  }
}

/**
 * 磁盘回收：先 TTL 过期 → 再 P2 深页/筛选页 → 最后 LRU 最旧。
 * 回收到低水位（80%）即可，避免每次写入都触发全量扫描。
 */
function evictDisk(): void {
  const spec: TierSpec = specFor(g_tier);
  const dir: string = dirPath();
  if (dir.length === 0) return;
  const now: number = Date.now();
  const targetEntries: number = Math.floor(spec.diskMaxEntries * LOW_WATER_RATIO);
  const targetBytes: number = Math.floor(spec.diskMaxBytes * LOW_WATER_RATIO);

  const drop = (k: string, e: DiskEntry): void => {
    safeUnlink(dir + '/' + e.f);
    state.disk.delete(k);
    state.diskBytes = Math.max(0, state.diskBytes - e.b);
    state.evictions++;
  };

  for (const k of Array.from(state.disk.keys())) {
    const e: DiskEntry | undefined = state.disk.get(k);
    if (e !== undefined && now - e.a > ttlFor(e.t)) drop(k, e);
  }
  if (state.disk.size <= targetEntries && state.diskBytes <= targetBytes) return;

  const all: Array<[string, DiskEntry]> = Array.from(state.disk.entries());
  // P2 最先淘汰，同级按 lastAccess 升序
  all.sort((a: [string, DiskEntry], b: [string, DiskEntry]): number => {
    if (a[1].t !== b[1].t) return b[1].t - a[1].t;
    return a[1].a - b[1].a;
  });
  for (const pair of all) {
    if (state.disk.size <= targetEntries && state.diskBytes <= targetBytes) break;
    const cur: DiskEntry | undefined = state.disk.get(pair[0]);
    if (cur !== undefined) drop(pair[0], cur);
  }
}

function persistIndex(): void {
  const dir: string = dirPath();
  if (dir.length === 0 || !ensureDir(dir)) return;
  const arr: DiskEntry[] = Array.from(state.disk.values());
  try {
    writeTextAtomic(dir + '/' + INDEX_FILE, JSON.stringify(arr));
    indexDirty = false;
    indexDirtyCount = 0;
  } catch (_e) {}
}

/** 索引延迟合并落盘：1.5s 内多次写入只落一次；累计 16 次或强制刷盘时立即写 */
function scheduleIndexPersist(force: boolean = false): void {
  indexDirty = true;
  indexDirtyCount++;
  if (indexPersistTimer >= 0) {
    clearTimeout(indexPersistTimer);
    indexPersistTimer = -1;
  }
  if (force || indexDirtyCount >= 16) {
    persistIndex();
    return;
  }
  indexPersistTimer = setTimeout((): void => {
    indexPersistTimer = -1;
    if (indexDirty) persistIndex();
  }, 1500);
}

export class DataCache {
  /** 读取缓存档位（设置页展示用） */
  static getTier(): string {
    return PreferencesUtil.getSync(KEY_CACHE_TIER, CACHE_TIER_STANDARD);
  }

  /** 切换缓存档位，切到 off 或切换容量时立即清空旧缓存 */
  static async setTier(tier: string): Promise<void> {
    g_tier = tier;
    await PreferencesUtil.put(KEY_CACHE_TIER, tier);
    await DataCache.clear();
  }

  /** 从偏好恢复档位与上次配置版本；版本未变时保留磁盘缓存，避免每次启动误清 */
  static loadTier(): void {
    g_tier = PreferencesUtil.getSync(KEY_CACHE_TIER, CACHE_TIER_STANDARD);
    g_configVersion = PreferencesUtil.getSync(KEY_CACHE_VERSION, '');
  }

  /** 设置当前配置版本哈希；仅当版本变化时才清空旧缓存 */
  static async setConfigVersion(v: string): Promise<void> {
    if (v.length === 0 || v === g_configVersion) return;
    g_configVersion = v;
    await PreferencesUtil.put(KEY_CACHE_VERSION, v);
    await DataCache.clear();
  }

  static getConfigVersion(): string {
    return g_configVersion;
  }

  /** 生成完整缓存 key：配置版本 + 源 + 操作 + 参数 */
  static buildKey(sourceKey: string, op: string, arg: string): string {
    return g_configVersion + '|' + sourceKey + '|' + op + '|' + arg;
  }

  /** 生成源级/操作级前缀，供「清除当前页缓存」精准失效使用 */
  static keyPrefix(sourceKey: string, op: string): string {
    return g_configVersion + '|' + sourceKey + '|' + op;
  }

  /** 分级：0=首页(P0保留)，1=分类首屏，2=深页/筛选页，3=详情短TTL，4=搜索短TTL(最先淘汰) */
  static tierFor(op: string, page: number, hasFilter: boolean): number {
    if (op === 'home' || op === 'homeVideo') return 0;
    if (op === 'detail') return 3;
    if (op === 'search') return 4;
    if (page <= 1 && !hasFilter) return 1;
    return 2;
  }

  /** 读缓存：内存 → 磁盘 → 未命中 */
  static async get(key: string, tier: number): Promise<string> {
    if (!enabled()) return '';
    await ensureInit();
    const now: number = Date.now();
    const m: MemEntry | undefined = state.mem.get(key);
    if (m !== undefined) {
      if (now - m.lastAccess <= ttlFor(m.tier)) {
        m.lastAccess = now;
        state.hits++;
        return m.content;
      }
      state.memBytes -= m.bytes;
      state.mem.delete(key);
    }

    const d: DiskEntry | undefined = state.disk.get(key);
    if (d !== undefined) {
      if (now - d.a > ttlFor(d.t)) {
        safeUnlink(dirPath() + '/' + d.f);
        state.disk.delete(key);
        state.diskBytes -= d.b;
        scheduleIndexPersist();
        state.misses++;
        return '';
      }
      try {
        const content: string = readText(dirPath() + '/' + d.f);
        if (content.length > 0) {
          d.a = now;
          state.diskReads++;
          state.hits++;
          state.mem.set(key, { content: content, bytes: utf8Bytes(content), tier: d.t, lastAccess: now });
          state.memBytes += utf8Bytes(content);
          evictMemory();
          return content;
        }
      } catch (_e) {
        safeUnlink(dirPath() + '/' + d.f);
        state.disk.delete(key);
        state.diskBytes -= d.b;
        scheduleIndexPersist();
      }
    }
    state.misses++;
    return '';
  }

  /** 读取已过期但仍保存在内存/磁盘的内容，供 stale-while-revalidate 先渲染（不计命中率） */
  static async getStale(key: string): Promise<string> {
    if (!enabled()) return '';
    await ensureInit();
    return DataCache.readStale(key);
  }

  private static readStale(key: string): string {
    const m: MemEntry | undefined = state.mem.get(key);
    if (m !== undefined && m.content.length > 0) return m.content;
    const d: DiskEntry | undefined = state.disk.get(key);
    if (d === undefined) return '';
    try {
      return readText(dirPath() + '/' + d.f);
    } catch (_e) {
      return '';
    }
  }

  /** 写缓存：只接受非空、非 hostPending、未超单条上限的内容 */
  static async put(key: string, content: string, tier: number): Promise<void> {
    if (!enabled()) return;
    if (content.trim().length === 0 || isHostPendingContent(content)) return;
    // 海阔详情异常诊断占位（list 为空）不得进入缓存，否则 90s 内重试仍被空结果挡住
    if (content.indexOf('"__hiker_error"') >= 0) return;
    const bytes: number = utf8Bytes(content);
    if (bytes > MAX_ITEM_BYTES) return;
    // 短内容且不含任何条目标记 => 基类默认空占位（如 {"class":[],"list":[]}），不值得缓存
    if (bytes < 128 && content.indexOf('vod_id') < 0 && content.indexOf('<video>') < 0
      && content.indexOf('"id"') < 0) return;
    await ensureInit();
    const now: number = Date.now();
    const prev: MemEntry | undefined = state.mem.get(key);
    if (prev !== undefined) state.memBytes -= prev.bytes;
    state.mem.set(key, { content: content, bytes: bytes, tier: tier, lastAccess: now });
    state.memBytes += bytes;
    evictMemory();

    // 磁盘写异步串行，不阻塞首页渲染
    const unlock: () => void = await KeyedMutex.acquire('datacache:index');
    try {
      const dir: string = dirPath();
      if (!enabled() || dir.length === 0 || !ensureDir(dir)) return;
      // 同一 key 刷新时复用已有文件名，省去 sha256Hex 且避免留下孤儿 .dat
      const existing: DiskEntry | undefined = state.disk.get(key);
      const fname: string = existing !== undefined
        ? existing.f : (await sha256Hex(key)).substring(0, 24) + '.dat';
      const p: string = dir + '/' + fname;
      try {
        writeTextAtomic(p, content);
        const prevBytes: number = existing !== undefined ? existing.b : 0;
        const entry: DiskEntry = { k: key, f: fname, b: bytes, t: tier, a: now };
        state.disk.set(key, entry);
        state.diskBytes = Math.max(0, state.diskBytes - prevBytes + bytes);
        state.diskWrites++;
        evictDisk();
        scheduleIndexPersist();
        hilog.info(0x0001, 'DataCache', 'diskPut key=%{public}s bytes=%{public}d total=%{public}d entries=%{public}d',
          key.substring(0, 72), bytes, state.diskBytes, state.disk.size);
      } catch (_e) {
        safeUnlink(p);
        safeUnlink(p + '.tmp');
      }
    } finally {
      unlock();
    }
  }

  /**
   * 读缓存或执行 fetcher（single-flight 按完整 key 去重）。
   * fetcher 失败或返回空/pending 内容不会写入缓存。
   * staleWhileRevalidate=true 时命中过期缓存先返回旧内容，后台单飞刷新，不阻塞首屏渲染。
   */
  static async getOrFetch(key: string, tier: number, fetcher: () => Promise<string>,
    staleWhileRevalidate: boolean = false): Promise<string> {
    const hit: string = await DataCache.get(key, tier);
    if (hit.length > 0) return hit;
    if (staleWhileRevalidate) {
      const stale: string = DataCache.readStale(key);
      if (stale.length > 0) {
        if (!state.inflight.has(key)) {
          const task: Promise<string> = (async (): Promise<string> => {
            const content: string = await fetcher();
            if (content.trim().length > 0 && !isHostPendingContent(content)) {
              await DataCache.put(key, content, tier);
            }
            return content;
          })().catch((): string => '');
          state.inflight.set(key, task);
          task.then((): void => {
            if (state.inflight.get(key) === task) state.inflight.delete(key);
          });
        }
        return stale;
      }
    }
    const running: Promise<string> | undefined = state.inflight.get(key);
    if (running !== undefined) return await running;
    const task: Promise<string> = (async (): Promise<string> => {
      const content: string = await fetcher();
      if (content.trim().length > 0 && !isHostPendingContent(content)) {
        await DataCache.put(key, content, tier);
      }
      return content;
    })();
    state.inflight.set(key, task);
    try {
      return await task;
    } finally {
      if (state.inflight.get(key) === task) state.inflight.delete(key);
    }
  }

  /** 按 key 前缀清除内存与磁盘缓存，返回清除条数；用于强制刷新当前页 */
  static async clearPrefix(prefix: string): Promise<number> {
    if (prefix.length === 0) return 0;
    const unlock: () => void = await KeyedMutex.acquire('datacache:index');
    try {
      let removed: number = 0;
      for (const k of Array.from(state.mem.keys())) {
        if (k.startsWith(prefix)) {
          state.mem.delete(k);
          removed++;
        }
      }
      // 内存字节数重算，避免增量误差
      state.memBytes = 0;
      state.mem.forEach((e: MemEntry): void => { state.memBytes += e.bytes; });

      const dir: string = dirPath();
      state.disk.forEach((e: DiskEntry, k: string): void => {
        if (k.startsWith(prefix)) {
          if (dir.length > 0) safeUnlink(dir + '/' + e.f);
          state.disk.delete(k);
          state.diskBytes = Math.max(0, state.diskBytes - e.b);
          removed++;
        }
      });
      if (removed > 0) scheduleIndexPersist();
      return removed;
    } finally {
      unlock();
    }
  }

  /** 清除全部内存与磁盘缓存（换配置 / 手动清缓存 / 应用重置调用） */
  static async clear(): Promise<void> {
    const unlock: () => void = await KeyedMutex.acquire('datacache:index');
    try {
      state.mem.clear();
      state.memBytes = 0;
      state.disk.clear();
      state.diskBytes = 0;
      if (indexPersistTimer >= 0) {
        clearTimeout(indexPersistTimer);
        indexPersistTimer = -1;
      }
      indexDirty = false;
      indexDirtyCount = 0;
      const dir: string = dirPath();
      if (dir.length === 0 || !fileIo.accessSync(dir)) return;
      try {
        const names: string[] = fileIo.listFileSync(dir);
        for (const name of names) {
          safeUnlink(dir + '/' + name);
        }
      } catch (_e) {}
    } finally {
      unlock();
    }
  }

  /** 立即合并落盘磁盘索引（进后台 / 退出前调用，避免延迟窗口内丢失索引更新） */
  static flush(): void {
    scheduleIndexPersist(true);
  }

  /** 诊断统计 */
  static stats(): DataCacheStats {
    return {
      tier: g_tier,
      configVersion: g_configVersion.substring(0, 8),
      memEntries: state.mem.size,
      memBytes: state.memBytes,
      diskEntries: state.disk.size,
      diskBytes: state.diskBytes,
      hits: state.hits,
      misses: state.misses,
      evictions: state.evictions,
      diskWrites: state.diskWrites,
      diskReads: state.diskReads
    };
  }
}
