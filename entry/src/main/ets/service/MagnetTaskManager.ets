/**
 * MagnetTaskManager.ets —— 磁力任务单例管理与轮询（懒初始化，不参与冷启动）。
 *
 * 职责：
 *   - 首次使用磁力时才创建 libtorrent 会话（不影响冷启动）；
 *   - 500ms 轮询 NAPI 状态并广播给任务页；
 *   - 自动挑选最大视频文件、维护 streamId、fastresume 与诊断导出。
 */
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import * as MagnetEngine from '../api/MagnetEngine';
import { MagnetFileItem, MagnetListFilesResult, MagnetOpenStreamResult, MagnetParseResult, MagnetTaskState } from '../api/MagnetEngine';
import { MagnetTrackerService } from './MagnetTrackerService';

const POLL_INTERVAL_MS: number = 500;
const APP_STORAGE_KEY: string = 'magnetTasksTick';
/** 播放链路等待 BT 元数据上限：超时即判定无可用种子文件，不进入播放器 */
const MAGNET_META_TIMEOUT_MS: number = 30000;
const MAGNET_PREPARE_POLL_MS: number = 500;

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

export class MagnetTaskManager {
  private static instance: MagnetTaskManager | null = null;
  private initialized: boolean = false;
  private pollTimer: number = -1;
  private saveRoot: string = '';
  private dataDir: string = '';
  private logsDir: string = '';
  private states: MagnetTaskState[] = [];
  private streamByTask: Map<number, number> = new Map<number, number>();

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

  private tick(): void {
    if (!this.initialized) return;
    const next: MagnetTaskState[] = MagnetEngine.poll();
    this.states = next;
    AppStorage.setOrCreate<number>(APP_STORAGE_KEY, Date.now());
    // 选中文件完成元数据后自动设高优先级（仅尚未开流时）
    for (const s of next) {
      if (s.hasMeta && s.id > 0) {
        // 由任务页显式调用 setFilePriority，避免自动下载整包占用带宽
      }
    }
  }

  async addMagnet(uri: string, ctx?: common.UIAbilityContext): Promise<number> {
    if (!MagnetEngine.isMagnetUri(uri)) return -1;
    if (!(await this.ensureInit(ctx))) return -1;
    const id: number = MagnetEngine.addMagnet(uri);
    if (id > 0) this.tick();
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
    const sid: number | undefined = this.streamByTask.get(taskId);
    if (sid !== undefined) {
      MagnetEngine.closeStream(sid);
      this.streamByTask.delete(taskId);
    }
    const ok: boolean = MagnetEngine.remove(taskId, deleteFiles);
    if (ok) this.tick();
    return ok;
  }

  /** 从文件列表中挑选体积最大的视频文件；没有视频时退到最大文件 */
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
    if (bestIdx >= 0) return bestIdx;
    for (const f of files) {
      if (f.size > bestSize) {
        bestIdx = f.index;
        bestSize = f.size;
      }
    }
    return bestIdx;
  }

  /** 选中指定视频文件、置高优先级并打开本地 HTTP Range 流 */
  openVideoStream(taskId: number, fileIdx: number): MagnetOpenStreamResult {
    const state: MagnetTaskState | null = this.getTask(taskId);
    if (state === null || !state.hasMeta) return { ok: false, hasMeta: false };
    const previous: number | undefined = this.streamByTask.get(taskId);
    if (previous !== undefined) {
      MagnetEngine.closeStream(previous);
      this.streamByTask.delete(taskId);
    }
    MagnetEngine.setSequential(taskId, true);
    MagnetEngine.setFilePriority(taskId, [fileIdx], 2);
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
    const sid: number | undefined = this.streamByTask.get(taskId);
    if (sid !== undefined) {
      MagnetEngine.closeStream(sid);
      this.streamByTask.delete(taskId);
    }
  }

  netCheck(): string {
    return MagnetEngine.netCheck();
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
   * 引擎已初始化时逐个 remove（deleteFiles=true）再由 libtorrent 释放对应文件；
   * 无论引擎是否初始化都会清理磁盘残留目录，供设置-清除缓存调用。
   */
  clearAll(deleteFiles: boolean = true, baseDir?: string): boolean {
    let ok: boolean = true;
    if (this.initialized) {
      const tasks: MagnetTaskState[] = MagnetEngine.poll();
      for (const t of tasks) {
        try {
          if (!MagnetEngine.remove(t.id, deleteFiles)) ok = false;
        } catch (_e) {
          ok = false;
        }
      }
      this.streamByTask.clear();
      this.states = [];
      AppStorage.setOrCreate<number>(APP_STORAGE_KEY, Date.now());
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

  /**
   * 后台等待磁力元数据并打开本地 HTTP Range 流，供详情页解析加载层直接转交播放器。
   * - 同 infoHash 已存在时复用任务，不重复 add_torrent；
   * - 元数据就绪后挑最大视频文件并开流；无元数据/无可播文件/超时返回 ok=false；
   * - 调用方通过 isCanceled 提前中止，中止后不跳转播放器。
   */
  async prepareForPlayback(
    uri: string,
    onProgress?: (p: MagnetPrepareProgress) => void,
    isCanceled?: () => boolean,
    timeoutMs: number = MAGNET_META_TIMEOUT_MS
  ): Promise<MagnetPrepareResult> {
    const startAt: number = Date.now();
    let taskId: number = -1;
    const parsed: MagnetParseResult | null = MagnetEngine.parseMagnet(uri);
    if (parsed !== null) {
      this.tick();
      for (const t of this.states) {
        if (t.infoHash === parsed.infoHash) { taskId = t.id; break; }
      }
    }
    if (taskId <= 0) {
      taskId = await this.addMagnet(uri);
    }
    if (taskId <= 0) {
      return { ok: false, streamUrl: '', taskId: -1, fileIdx: -1, title: '', reason: '磁力引擎初始化失败' };
    }

    while (true) {
      if (isCanceled !== undefined && isCanceled()) {
        return { ok: false, streamUrl: '', taskId: taskId, fileIdx: -1, title: '', reason: '已取消解析' };
      }
      this.tick();
      const task: MagnetTaskState | null = this.getTask(taskId);
      if (task === null) {
        return { ok: false, streamUrl: '', taskId: taskId, fileIdx: -1, title: '', reason: '磁力任务已丢失' };
      }
      const waitedSec: number = Math.floor((Date.now() - startAt) / 1000);
      if (onProgress !== undefined) {
        onProgress({ waitedSec: waitedSec, peers: task.peers, seeds: task.seeds, hasMeta: task.hasMeta });
      }
      if (task.hasMeta) {
        const list: MagnetListFilesResult = this.listFiles(taskId);
        const fileIdx: number = this.pickBestMediaFile(list.files);
        if (fileIdx < 0) {
          return { ok: false, streamUrl: '', taskId: taskId, fileIdx: -1, title: '', reason: '未找到可播放的种子文件' };
        }
        const res: MagnetOpenStreamResult = this.openVideoStream(taskId, fileIdx);
        if (!res.ok || res.url === undefined || res.url.length === 0) {
          return { ok: false, streamUrl: '', taskId: taskId, fileIdx: -1, title: '', reason: '无法打开本地播放流' };
        }
        const file: MagnetFileItem | undefined = list.files.find((x: MagnetFileItem): boolean => x.index === fileIdx);
        const title: string = file !== undefined ? (file.path.split('/').pop() ?? task.name) : task.name;
        return { ok: true, streamUrl: res.url, taskId: taskId, fileIdx: fileIdx, title: title, reason: '' };
      }
      if (Date.now() - startAt >= timeoutMs) {
        return { ok: false, streamUrl: '', taskId: taskId, fileIdx: -1, title: '', reason: '未检测到种子元数据' };
      }
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, MAGNET_PREPARE_POLL_MS);
      });
    }
  }
}
