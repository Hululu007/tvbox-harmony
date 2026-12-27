/**
 * MagnetTaskManager.ets —— 磁力任务单例管理与轮询（懒初始化，不参与冷启动）。
 *
 * 职责：
 *   - 首次使用磁力时才创建 libtorrent 会话（不影响冷启动）；
 *   - 500ms 轮询 NAPI 状态，仅在状态变化时广播给任务页；
 *   - 自动挑选视频文件、维护 streamId、fastresume 与诊断导出；
 *   - 元数据解析失败（超时/取消）的磁力任务自动从下载列表移除，只保留可用任务。
 */
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import * as MagnetEngine from '../api/MagnetEngine';
import { MagnetFileItem, MagnetListFilesResult, MagnetOpenStreamResult, MagnetParseResult, MagnetTaskState } from '../api/MagnetEngine';
import { MagnetTrackerService } from './MagnetTrackerService';
import { MagnetMetaCacheService } from './MagnetMetaCacheService';
import { MagnetDhtBootstrapService } from './MagnetDhtBootstrapService';

const POLL_INTERVAL_MS: number = 500;
const APP_STORAGE_KEY: string = 'magnetTasksTick';
const DROPPED_STORAGE_KEY: string = 'magnetDroppedRev';
/**
 * 播放链路等待 BT 元数据基础窗口：冷启动 DHT 引导与罕见种子首节点通常需 20~90 秒，
 * 原 30s 会把仍在推进的慢解析误判失败；放宽到 120s，有 peer 活跃时最多延至 240s。
 */
const MAGNET_META_TIMEOUT_MS: number = 120000;
/** 有 peer/seed 活跃连接但元数据尚未完成时的最长宽限上限 */
const MAGNET_META_HARD_TIMEOUT_MS: number = 240000;
const MAGNET_PREPARE_POLL_MS: number = 500;
/** 下载列表中无 peer 且一直未拿到元数据的任务超过该时长自动移除（保留自动清理规则） */
const META_DROP_TIMEOUT_MS: number = 120000;
/** 有 peer 连接但长期拉不到元数据（如 peer 无分片/假做种）的兜底清理上限 */
const META_DROP_ACTIVE_TIMEOUT_MS: number = 240000;

const VIDEO_EXT: string[] = ['.mp4', '.mkv', '.avi', '.ts', '.m4v', '.webm', '.mov', '.flv', '.rmvb', '.wmv'];

export interface MagnetPrepareProgress {
  waitedSec: number;
  peers: number;
  seeds: number;
  hasMeta: boolean;
}

export interface MagnetPrepareResult {
  ok: boolean;
  streamUrl: string;
  taskId: number;
  fileIdx: number;
  title: string;
  reason: string;
}

/** 种子内单个视频文件（fileIdx 为种子文件表下标，可直接传给 openVideoStream） */
export interface MagnetVideoItem {
  fileIdx: number;
  name: string;
  path: string;
  size: number;
}

/** 仅解析元数据的结果：不预先打开播放流，供详情页展示全部视频文件后再按用户点击开流 */
export interface MagnetMetadataResult {
  ok: boolean;
  taskId: number;
  magnet: string;
  name: string;
  videos: MagnetVideoItem[];
  reason: string;
  /** 本次调用新建的任务（区别于引擎里已存在/复用的任务） */
  createdHere: boolean;
}

export class MagnetTaskManager {
  private static instance: MagnetTaskManager | null = null;
  private initialized: boolean = false;
  private pollTimer: number = -1;
  private saveRoot: string = '';
  private dataDir: string = '';
  private logsDir: string = '';
  private states: MagnetTaskState[] = [];
  private streamByTask: Map<number, number> = new Map<number, number>();
  /** 状态摘要，用于判断是否需要广播 UI 刷新 */
  private lastSerialized: string = '';
  private revision: number = 0;
  private ticking: boolean = false;
  /** 无元数据且处于下载中的任务起始时间（等待元数据超时后自动移除） */
  private noMetaSince: Map<number, number> = new Map<number, number>();
  /** 正在播放链路中解析元数据的任务，watchdog 期间不自动移除（由 prepareForPlayback 负责收尾） */
  private preparingTasks: Set<number> = new Set<number>();
  /** 待提示的自动移除任务名 */
  private droppedLabels: string[] = [];

  static getInstance(): MagnetTaskManager {
    if (MagnetTaskManager.instance === null) {
      MagnetTaskManager.instance = new MagnetTaskManager();
    }
    return MagnetTaskManager.instance;
  }

  isInitialized(): boolean {
    return this.initialized;
  }

  getTasks(): MagnetTaskState[] {
    return this.states.slice();
  }

  getTask(taskId: number): MagnetTaskState | null {
    for (const t of this.states) {
      if (t.id === taskId) return t;
    }
    return null;
  }

  getLogDir(): string {
    return this.logsDir;
  }

  async ensureInit(ctx?: common.UIAbilityContext): Promise<boolean> {
    if (this.initialized) return true;
    let context: common.UIAbilityContext | null = ctx ?? null;
    if (context === null) {
      try {
        context = getContext() as common.UIAbilityContext;
      } catch (_e) {
        context = null;
      }
    }
    if (context === null) return false;
    try {
      const root: string = context.filesDir + '/torrents';
      this.saveRoot = root;
      this.dataDir = root + '/data';
      this.logsDir = root + '/logs';
      if (!fileIo.accessSync(this.dataDir)) { fileIo.mkdirSync(this.dataDir, true); }
      if (!fileIo.accessSync(root + '/meta')) { fileIo.mkdirSync(root + '/meta', true); }
      if (!fileIo.accessSync(root + '/resume')) { fileIo.mkdirSync(root + '/resume', true); }
      if (!fileIo.accessSync(this.logsDir)) { fileIo.mkdirSync(this.logsDir, true); }
      const ok: boolean = MagnetEngine.init(this.dataDir);
      if (!ok) return false;
      this.initialized = true;
      // 先把上一次保存的活跃 tracker 列表下发到 native，恢复任务与新建任务都会带上
      try { MagnetTrackerService.getInstance().applySavedToEngine(context); } catch (_eTrackers) {}
      MagnetEngine.restoreTasks();
      this.startPolling();
      // 用国内可达 DoH 解析 DHT 引导域名并注入真实 IP（绕过明文 DNS 污染）；失败不影响既有引导
      MagnetDhtBootstrapService.getInstance().bootstrap().catch((): void => {});
      // 每天自动更新一次 tracker（不阻塞启动，失败下次再试）
      MagnetTrackerService.getInstance().maybeAutoUpdate(context).catch((): void => {});
      return true;
    } catch (_e) {
      return false;
    }
  }

  private startPolling(): void {
    if (this.pollTimer !== -1) return;
    this.tick();
    this.pollTimer = setInterval((): void => {
      this.tick();
    }, POLL_INTERVAL_MS);
  }

  /**
   * 检查无元数据任务是否等待超时：暂停中的任务不计时（恢复任务启动即暂停，等用户点击开始/播放后才开始计时），
   * 超时仍无法解析元数据则自动从下载列表移除并清理来源记录。
   */
  private runMetaWatchdog(tasks: MagnetTaskState[]): boolean {
    const now: number = Date.now();
    let dropped: boolean = false;
    const alive: Set<number> = new Set<number>();
    for (const t of tasks) {
      alive.add(t.id);
      if (this.preparingTasks.has(t.id)) continue;
      if (t.hasMeta || t.paused) {
        this.noMetaSince.delete(t.id);
        continue;
      }
      const since: number | undefined = this.noMetaSince.get(t.id);
      if (since === undefined) {
        this.noMetaSince.set(t.id, now);
        continue;
      }
      // 有 peer/seed 的活跃任务给更长窗口（元数据分片仍在交换），0 peer 停滞任务按基础窗口清理
      const limitMs: number = (t.peers > 0 || t.seeds > 0) ? META_DROP_ACTIVE_TIMEOUT_MS : META_DROP_TIMEOUT_MS;
      if (now - since >= limitMs) {
        this.dropTaskInternal(t.id, t.name);
        dropped = true;
      }
    }
    for (const id of Array.from(this.noMetaSince.keys())) {
      if (!alive.has(id)) this.noMetaSince.delete(id);
    }
    return dropped;
  }

  private tick(): void {
    if (!this.initialized || this.ticking) return;
    this.ticking = true;
    try {
      const first: MagnetTaskState[] = MagnetEngine.poll();
      const dropped: boolean = this.runMetaWatchdog(first);
      const next: MagnetTaskState[] = dropped ? MagnetEngine.poll() : first;
      this.states = next;
      // 仅在任务数据实际变化时广播，空闲时不再每次轮询都刷新整页
      const serialized: string = JSON.stringify(next);
      if (serialized !== this.lastSerialized) {
        this.lastSerialized = serialized;
        this.revision++;
        AppStorage.setOrCreate<number>(APP_STORAGE_KEY, this.revision);
      }
    } catch (_e) {
      // 忽略单次轮询异常，下一轮重试
    } finally {
      this.ticking = false;
    }
  }

  private closeTaskStream(taskId: number): void {
    const sid: number | undefined = this.streamByTask.get(taskId);
    if (sid !== undefined) {
      MagnetEngine.closeStream(sid);
      this.streamByTask.delete(taskId);
    }
  }

  /** 内部移除任务（不触发嵌套轮询）：关闭关联流、清理 native 任务与持久化元数据 */
  private dropTaskInternal(taskId: number, name: string): void {
    this.closeTaskStream(taskId);
    try {
      MagnetEngine.remove(taskId, false);
    } catch (_e) {}
    this.noMetaSince.delete(taskId);
    this.preparingTasks.delete(taskId);
    try { MagnetMetaCacheService.getInstance().forgetTask(taskId); } catch (_eCache) {}
    const label: string = name !== undefined && name.length > 0 ? name : ('任务 #' + taskId);
    this.droppedLabels.push(label);
    if (this.droppedLabels.length > 8) this.droppedLabels.shift();
    try {
      AppStorage.setOrCreate<number>(DROPPED_STORAGE_KEY, Date.now());
    } catch (_eRev) {}
  }

  private dropTaskAndBroadcast(taskId: number, name: string): void {
    this.dropTaskInternal(taskId, name);
    if (!this.ticking) this.tick();
  }

  /** 取出待提示的自动移除任务名（设置页/任务页轮询后可弹 toast） */
  takeDroppedNotices(): string[] {
    if (this.droppedLabels.length === 0) return [];
    const out: string[] = this.droppedLabels.slice();
    this.droppedLabels = [];
    return out;
  }

  async addMagnet(uri: string, ctx?: common.UIAbilityContext): Promise<number> {
    if (!MagnetEngine.isMagnetUri(uri)) return -1;
    if (!(await this.ensureInit(ctx))) return -1;
    const id: number = MagnetEngine.addMagnet(uri);
    if (id > 0) {
      this.tick();
      // 任务页直接添加的磁力同样受 DHT 污染/弱网影响：并发走一次缓存站竞速，命中即注入元数据
      const parsed: MagnetParseResult | null = MagnetEngine.parseMagnet(uri);
      const hash: string = parsed !== null ? parsed.infoHash : (this.getTask(id)?.infoHash ?? '');
      MagnetMetaCacheService.getInstance().tryInject(id, hash).catch((): void => {});
    }
    return id;
  }

  async addTorrentBytes(data: Uint8Array, ctx?: common.UIAbilityContext): Promise<number> {
    if (!MagnetEngine.isTorrentFileData(data)) return -1;
    if (!(await this.ensureInit(ctx))) return -1;
    const id: number = MagnetEngine.addTorrentBuffer(data);
    if (id > 0) this.tick();
    return id;
  }

  listFiles(taskId: number): MagnetListFilesResult {
    return MagnetEngine.listFiles(taskId);
  }

  setFilePriority(taskId: number, idxs: number[], prio: number): boolean {
    return MagnetEngine.setFilePriority(taskId, idxs, prio);
  }

  pause(taskId: number): boolean {
    return MagnetEngine.pause(taskId);
  }

  resume(taskId: number): boolean {
    return MagnetEngine.resume(taskId);
  }

  remove(taskId: number, deleteFiles: boolean = false): boolean {
    this.closeTaskStream(taskId);
    const ok: boolean = MagnetEngine.remove(taskId, deleteFiles);
    if (ok) {
      this.noMetaSince.delete(taskId);
      this.preparingTasks.delete(taskId);
      this.tick();
    }
    return ok;
  }

  /** 挑选体积最大的视频文件；没有视频文件时返回 -1（不再退回 txt/nfo 等非媒体文件） */
  pickBestMediaFile(files: MagnetFileItem[]): number {
    if (files.length === 0) return -1;
    let bestIdx: number = -1;
    let bestSize: number = -1;
    for (const f of files) {
      const lower: string = f.path.toLowerCase();
      const isVideo: boolean = VIDEO_EXT.some((ext: string): boolean => lower.endsWith(ext));
      if (isVideo && f.size > bestSize) {
        bestIdx = f.index;
        bestSize = f.size;
      }
    }
    return bestIdx;
  }

  /** 选中指定视频文件、置高优先级并打开本地 HTTP Range 流（暂停任务会先恢复下载） */
  openVideoStream(taskId: number, fileIdx: number): MagnetOpenStreamResult {
    const state: MagnetTaskState | null = this.getTask(taskId);
    if (state === null || !state.hasMeta) return { ok: false, hasMeta: false };
    if (state.paused) {
      MagnetEngine.resume(taskId);
    }
    const previous: number | undefined = this.streamByTask.get(taskId);
    if (previous !== undefined) {
      MagnetEngine.closeStream(previous);
      this.streamByTask.delete(taskId);
    }
    // libtorrent 官方说明：sequential_download 按低索引优先挑片，不适合流媒体；
    // 改用 set_piece_deadline（由 openStream 设置分片窗口）实现精确流式调度。
    MagnetEngine.setSequential(taskId, false);
    MagnetEngine.setFilePriority(taskId, [fileIdx], 4);
    const res: MagnetOpenStreamResult = MagnetEngine.openStream(taskId, fileIdx);
    if (res.ok && res.streamId !== undefined) {
      this.streamByTask.set(taskId, res.streamId);
    }
    return res;
  }

  setSeekWindow(taskId: number, fileIdx: number, byteOffset: number): boolean {
    return MagnetEngine.setSeekWindow(taskId, fileIdx, byteOffset);
  }

  closeStream(taskId: number): void {
    this.closeTaskStream(taskId);
  }

  netCheck(): string {
    return MagnetEngine.netCheck();
  }

  /** 切换前后台时请求所有进行中任务落盘 fastresume（非阻塞） */
  saveAllResume(): number {
    if (!this.initialized) return 0;
    try {
      return MagnetEngine.saveAllResume();
    } catch (_e) {
      return 0;
    }
  }

  /**
   * 播放器启动失败时清理本次播放任务：尚未下载任何数据则移除任务，避免留下无法起播的残留条目；
   * 已下载数据（如持久化恢复的任务）保留，方便稍后重试。
   */
  discardPlaybackTask(taskId: number): void {
    if (taskId <= 0) return;
    this.tick();
    const task: MagnetTaskState | null = this.getTask(taskId);
    if (task === null) return;
    if (task.done > 0) return;
    this.closeTaskStream(taskId);
    try {
      MagnetEngine.remove(taskId, true);
    } catch (_e) {}
    this.noMetaSince.delete(taskId);
    this.preparingTasks.delete(taskId);
    this.tick();
  }

  /** 清空目录内容但保留目录本身（供“清除缓存-磁力下载”使用） */
  private clearDirKeepSelf(dir: string): boolean {
    if (dir.length === 0) return false;
    let ok: boolean = true;
    try {
      if (!fileIo.accessSync(dir)) {
        return true;
      }
      const names: string[] = fileIo.listFileSync(dir);
      for (let i: number = 0; i < names.length; i++) {
        const child: string = dir + '/' + names[i];
        try {
          const st: fileIo.Stat = fileIo.statSync(child);
          if (st.isDirectory()) {
            if (!this.clearDirKeepSelf(child)) ok = false;
          } else {
            fileIo.unlinkSync(child);
          }
        } catch (_eChild) {
          try {
            fileIo.rmdirSync(child);
          } catch (_eDir) {
            ok = false;
          }
        }
      }
    } catch (_e) {
      ok = false;
    }
    return ok;
  }

  /**
   * 清除全部磁力任务与本地缓存（任务列表、元数据、fastresume、已下载数据与诊断日志）。
   * 引擎已初始化时只解除 native 任务登记（deleteFiles=false），文件由下方同步清理，
   * 避免 libtorrent 异步删除与目录清理互相竞争；
   * 无论引擎是否初始化都会清理磁盘残留目录，供设置-清除缓存调用。
   */
  clearAll(deleteFiles: boolean = true, baseDir?: string): boolean {
    let ok: boolean = true;
    if (this.initialized) {
      const tasks: MagnetTaskState[] = MagnetEngine.poll();
      for (const t of tasks) {
        try {
          this.closeTaskStream(t.id);
          if (!MagnetEngine.remove(t.id, false)) ok = false;
        } catch (_e) {
          ok = false;
        }
      }
      this.streamByTask.clear();
      this.noMetaSince.clear();
      this.preparingTasks.clear();
      this.droppedLabels = [];
      this.states = [];
      this.lastSerialized = '';
      this.revision++;
      AppStorage.setOrCreate<number>(APP_STORAGE_KEY, this.revision);
    }
    let root: string = baseDir !== undefined ? baseDir : this.saveRoot;
    if (root.length === 0) {
      try {
        const ctx: common.UIAbilityContext = getContext() as common.UIAbilityContext;
        root = ctx.filesDir + '/torrents';
      } catch (_eCtx) {
        root = '';
      }
    }
    if (root.length > 0) {
      try {
        const trackerFile: string = root + '/trackers.txt';
        if (fileIo.accessSync(trackerFile)) fileIo.unlinkSync(trackerFile);
      } catch (_eTrackerFile) {}
      const subDirs: string[] = ['/meta', '/resume', '/logs', '/data'];
      for (const sub of subDirs) {
        if (!this.clearDirKeepSelf(root + sub)) ok = false;
      }
    }
    try { MagnetEngine.setTrackers(''); } catch (_eClearTrackers) {}
    // 同步重置 tracker 同步状态，避免 24h 内认为已同步而不再拉取
    MagnetTrackerService.getInstance().resetForClear(false).catch((): void => {});
    return ok;
  }

  exportDiagnostics(): string {
    if (this.logsDir.length === 0) return '';
    const path: string = this.logsDir + '/magnet_diag_' + Date.now() + '.txt';
    return MagnetEngine.exportLog(path);
  }

  saveResume(taskId: number): boolean {
    return MagnetEngine.saveResume(taskId);
  }

  /** 自然顺序比较（第2集 < 第10集，S01E2 < S01E10），纯字符串下标比较避免 locale 差异 */
  private compareNaturalPath(a: string, b: string): number {
    const sa: string = a.toLowerCase();
    const sb: string = b.toLowerCase();
    let i: number = 0;
    let j: number = 0;
    while (i < sa.length && j < sb.length) {
      const ca: number = sa.charCodeAt(i);
      const cb: number = sb.charCodeAt(j);
      const da: boolean = ca >= 48 && ca <= 57;
      const db: boolean = cb >= 48 && cb <= 57;
      if (da && db) {
        let ie: number = i;
        let je: number = j;
        while (ie < sa.length && sa.charCodeAt(ie) >= 48 && sa.charCodeAt(ie) <= 57) ie++;
        while (je < sb.length && sb.charCodeAt(je) >= 48 && sb.charCodeAt(je) <= 57) je++;
        const na: number = Number(sa.substring(i, ie));
        const nb: number = Number(sb.substring(j, je));
        if (na !== nb) return na - nb;
        i = ie;
        j = je;
      } else {
        if (ca !== cb) return ca - cb;
        i++;
        j++;
      }
    }
    return sa.length - sb.length;
  }

  /** 提取种子内全部视频文件并按自然路径排序，文件下标仍保留原始 torrent index */
  listVideoFiles(taskId: number): MagnetVideoItem[] {
    const list: MagnetListFilesResult = this.listFiles(taskId);
    if (!list.ok || !list.hasMeta) return [];
    const out: MagnetVideoItem[] = [];
    for (const f of list.files) {
      const lower: string = f.path.toLowerCase();
      if (VIDEO_EXT.some((ext: string): boolean => lower.endsWith(ext))) {
        const parts: string[] = f.path.split('/');
        const base: string = parts[parts.length - 1];
        out.push({ fileIdx: f.index, name: base.length > 0 ? base : f.path, path: f.path, size: f.size });
      }
    }
    out.sort((a: MagnetVideoItem, b: MagnetVideoItem): number => {
      const c: number = this.compareNaturalPath(a.path, b.path);
      return c !== 0 ? c : (a.fileIdx - b.fileIdx);
    });
    return out;
  }

  /**
   * 仅解析磁力元数据并返回全部视频文件列表（不预先打开播放流、不选定文件）。
   * - 同 infoHash 已存在时复用任务（已暂停则先恢复下载），不重复 add_torrent；
   * - 元数据超时（基础 120s，有 peer 活跃宽限至 240s）或取消且任务无元数据时自动从下载列表移除；
   * - 供「进入详情页前先解析元数据，成功后在播放线路展示所有视频文件」流程使用。
   */
  async prepareMetadata(
    uri: string,
    onProgress?: (p: MagnetPrepareProgress) => void,
    isCanceled?: () => boolean,
    timeoutMs: number = MAGNET_META_TIMEOUT_MS
  ): Promise<MagnetMetadataResult> {
    const startAt: number = Date.now();
    let taskId: number = -1;
    let createdHere: boolean = false;
    if (!(await this.ensureInit())) {
      return { ok: false, taskId: -1, magnet: uri, name: '', videos: [], reason: '磁力引擎初始化失败', createdHere: false };
    }
    this.tick();
    const knownIds: Set<number> = new Set<number>();
    for (const t of this.states) knownIds.add(t.id);
    const parsed: MagnetParseResult | null = MagnetEngine.parseMagnet(uri);
    if (parsed !== null) {
      for (const t of this.states) {
        if (t.infoHash.toLowerCase() === parsed.infoHash.toLowerCase()) { taskId = t.id; break; }
      }
    }
    if (taskId <= 0) {
      const newId: number = await this.addMagnet(uri);
      if (newId > 0) {
        taskId = newId;
        // native 对相同 infoHash 会去重复用已有任务，只有确实不在旧列表里的才算本次新建
        createdHere = !knownIds.has(newId);
      }
    }
    if (taskId <= 0) {
      return { ok: false, taskId: -1, magnet: uri, name: '', videos: [], reason: '磁力引擎初始化失败', createdHere: false };
    }
    this.preparingTasks.add(taskId);
    // 元数据双路竞速：一边继续走 DHT/Tracker 找 peer，一边并发向公共种子缓存站按 info-hash 要 .torrent。
    // 命中即由 native 注入（会校验 info-hash），国内弱网/死链场景下常能把解析从几十秒压到几秒。
    // 不 await：缓存站慢或全失败都不影响原有路径。
    const cacheHash: string = parsed !== null ? parsed.infoHash : (this.getTask(taskId)?.infoHash ?? '');
    MagnetMetaCacheService.getInstance().tryInject(taskId, cacheHash).catch((): void => {});
    try {
      this.tick();
      const initial: MagnetTaskState | null = this.getTask(taskId);
      if (initial !== null && initial.paused) {
        MagnetEngine.resume(taskId);
        this.tick();
      }
      while (true) {
        this.tick();
        const task: MagnetTaskState | null = this.getTask(taskId);
        if (task === null) {
          return { ok: false, taskId: taskId, magnet: uri, name: '', videos: [], reason: '磁力任务已丢失', createdHere: createdHere };
        }
        if (isCanceled !== undefined && isCanceled()) {
          if (createdHere || !task.hasMeta) this.dropTaskAndBroadcast(taskId, task.name);
          return { ok: false, taskId: taskId, magnet: uri, name: task.name, videos: [], reason: '已取消解析', createdHere: createdHere };
        }
        const waitedSec: number = Math.floor((Date.now() - startAt) / 1000);
        if (onProgress !== undefined) {
          onProgress({ waitedSec: waitedSec, peers: task.peers, seeds: task.seeds, hasMeta: task.hasMeta });
        }
        if (task.hasMeta) {
          const videos: MagnetVideoItem[] = this.listVideoFiles(taskId);
          if (videos.length === 0) {
            if (createdHere) this.dropTaskAndBroadcast(taskId, task.name);
            return { ok: false, taskId: taskId, magnet: uri, name: task.name, videos: [], reason: '未找到可播放的种子文件', createdHere: createdHere };
          }
          return { ok: true, taskId: taskId, magnet: uri, name: task.name, videos: videos, reason: '', createdHere: createdHere };
        }
        const elapsedMs: number = Date.now() - startAt;
        const hasActivePeers: boolean = task.peers > 0 || task.seeds > 0;
        const effectiveTimeout: number = hasActivePeers
          ? Math.max(timeoutMs, MAGNET_META_HARD_TIMEOUT_MS) : timeoutMs;
        if (elapsedMs >= effectiveTimeout) {
          // 仅在元数据始终未解析成功时移除该任务；已有元数据不会走到这里
          if (!task.hasMeta) this.dropTaskAndBroadcast(taskId, task.name);
          return { ok: false, taskId: taskId, magnet: uri, name: task.name, videos: [], reason: '未检测到种子元数据', createdHere: createdHere };
        }
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, MAGNET_PREPARE_POLL_MS);
        });
      }
    } finally {
      this.preparingTasks.delete(taskId);
    }
  }

  /**
   * 后台等待磁力元数据并打开本地 HTTP Range 流，供播放器内部磁力解析兜底。
   * - 元数据就绪后默认打开第一个视频文件（自然顺序），与「未选择时默认从第一个播放」一致；
   * - 元数据解析失败（超时/取消）且任务尚无元数据时，自动从下载列表移除该任务。
   */
  async prepareForPlayback(
    uri: string,
    onProgress?: (p: MagnetPrepareProgress) => void,
    isCanceled?: () => boolean,
    timeoutMs: number = MAGNET_META_TIMEOUT_MS
  ): Promise<MagnetPrepareResult> {
    const meta: MagnetMetadataResult = await this.prepareMetadata(uri, onProgress, isCanceled, timeoutMs);
    if (!meta.ok || meta.videos.length === 0) {
      return { ok: false, streamUrl: '', taskId: meta.taskId, fileIdx: -1, title: '', reason: meta.reason };
    }
    const fileIdx: number = meta.videos[0].fileIdx;
    const res: MagnetOpenStreamResult = this.openVideoStream(meta.taskId, fileIdx);
    if (!res.ok || res.url === undefined || res.url.length === 0) {
      if (meta.createdHere) this.dropTaskAndBroadcast(meta.taskId, meta.name);
      return { ok: false, streamUrl: '', taskId: meta.taskId, fileIdx: -1, title: '', reason: '无法打开本地播放流' };
    }
    return { ok: true, streamUrl: res.url, taskId: meta.taskId, fileIdx: fileIdx, title: meta.videos[0].name, reason: '' };
  }
}
