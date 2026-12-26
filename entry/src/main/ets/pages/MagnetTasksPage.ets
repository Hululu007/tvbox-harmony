/**
 * MagnetTasksPage.ets —— 磁力下载管理页（设置-拓展-磁力下载）。
 *
 * 合规声明：本页仅提供本地 BT 协议解析与播放工具能力，不内置任何资源索引、搜索或排行榜；
 * 请仅用于已获合法授权的内容。
 */
import { router, promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { MagnetTaskManager } from '../service/MagnetTaskManager';
import * as MagnetEngine from '../api/MagnetEngine';
import { MagnetFileItem, MagnetListFilesResult, MagnetTaskState } from '../api/MagnetEngine';
import { MagnetPlayerLauncher } from '../utils/MagnetPlayerLauncher';
import { Palette } from '../utils/ThemeManager';
import { PageNav } from '../components/PageNav';
import { SafeAreaBinding } from '../utils/SafeAreaHelper';
import { MagnetTrackerService, MagnetTrackerStatus, MagnetTrackerUpdateResult } from '../service/MagnetTrackerService';
import { TrackerSubscriptionSheet } from '../components/TrackerSubscriptionSheet';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { launchMpvPlayer } from '../utils/MpvLaunchHelper';
import { buildMpvWant } from '../utils/MpvLaunchPayload';

const MAX_COLLAPSED_FILES: number = 6;
const EMPTY_HEADERS: Record<string, string> = {};

@Entry
@Component
struct MagnetTasksPage {
  @StorageProp('isDarkMode') isDark: boolean = false;
  @StorageProp('magnetTasksTick') @Watch('onTick') tick: number = 0;
  @StorageProp('magnetTrackerRevision') @Watch('onTrackerRevision') trackerRevision: number = 0;
  @State private trackerCount: number = 0;
  @State private trackerUpdating: boolean = false;
  @State private trackerSourceCount: number = 1;
  @State private showTrackerSheet: boolean = false;
  @State private magnetInput: string = '';
  @State private expandedTaskId: number = -1;
  @State private fileResult: MagnetListFilesResult = { ok: false, hasMeta: false, count: 0, files: [] };
  @State private selectedFiles: Set<number> = new Set<number>();
  @State private filesExpandedAll: boolean = false;
  @State private diagText: string = '';
  @State private showDiagPanel: boolean = false;
  @State private showPlayer: boolean = false;
  /** 仅调试使用：开启后在页内用 AVPlayer 小播放器起播，默认关闭并交给播放设置选择的外部播放器 */
  @State private debugInlinePlayer: boolean = false;
  @State private playingTitle: string = '';
  @State private buffering: boolean = false;
  @State private isPlaying: boolean = false;
  @State private currentTimeMs: number = 0;
  @State private durationMs: number = 0;
  @State private playerError: string = '';
  @State private scrollY: number = 0;
  @State private navTouching: boolean = false;
  @State private topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @State private bottomSafe: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State private leftSafe: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State private rightSafe: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;

  private manager: MagnetTaskManager = MagnetTaskManager.getInstance();
  private player: MagnetPlayerLauncher = new MagnetPlayerLauncher();
  private safeArea: SafeAreaBinding = new SafeAreaBinding();
  private netCheckTimer: number = -1;
  private xComponentController: XComponentController = new XComponentController();
  private pageScroller: Scroller = new Scroller();
  private surfaceId: string = '';
  private activeTaskId: number = -1;
  private activeFileIdx: number = -1;
  /** 由详情页自动转交的磁力任务：元数据就绪后自动挑最大视频起播 */
  private autoPlayTaskId: number = -1;
  private autoPlayTriggered: boolean = false;

  aboutToAppear(): void {
    this.safeArea.init(this.getUIContext().getHostContext() as common.UIAbilityContext, {
      setTop: (v: number): void => { if (v > 0) this.topSafe = v; },
      setBottom: (v: number): void => { this.bottomSafe = v; },
      setLeft: (v: number): void => { this.leftSafe = v; },
      setRight: (v: number): void => { this.rightSafe = v; }
    }).catch((): void => {});
    const params = router.getParams() as Record<string, Object> | undefined;
    if (params !== undefined) {
      const auto: string = params['autoMagnet'] as string;
      if (typeof auto === 'string' && auto.length > 0) {
        this.magnetInput = auto;
        this.addMagnet(auto);
      }
      const autoPlayTask: number = Number(params['autoPlayTaskId']);
      if (Number.isFinite(autoPlayTask) && autoPlayTask > 0) {
        this.autoPlayTaskId = autoPlayTask;
      }
    }
    // 进入磁力管理页时懒初始化会话（不参与应用冷启动）
    this.manager.ensureInit().then((ok: boolean): void => {
      if (ok) this.runNetCheck();
    }).catch((): void => {});
    this.refreshTrackerStatus();
    try {
      const ctx: common.UIAbilityContext = getContext() as common.UIAbilityContext;
      MagnetTrackerService.getInstance().maybeAutoUpdate(ctx).then((updated: boolean): void => {
        if (updated) this.refreshTrackerStatus();
      }).catch((): void => {});
    } catch (_eTrackerAuto) {}
  }

  aboutToDisappear(): void {
    this.safeArea.close();
    this.stopNetCheckPoll();
    this.player.release().catch((): void => {});
    if (this.activeTaskId > 0) this.manager.closeStream(this.activeTaskId);
  }

  private stopNetCheckPoll(): void {
    if (this.netCheckTimer !== -1) {
      clearInterval(this.netCheckTimer);
      this.netCheckTimer = -1;
    }
  }

  private taskList(): MagnetTaskState[] {
    // 读取 tick 以触发 UI 刷新
    const _t: number = this.tick;
    const list: MagnetTaskState[] = (this.manager.getTasks() ?? []).slice();
    for (const t of list) {
      if (typeof t.name !== 'string') t.name = '';
      if (typeof t.lastErr !== 'string') t.lastErr = '';
      if (typeof t.infoHash !== 'string') t.infoHash = '';
      if (typeof t.trkErr !== 'string') t.trkErr = '';
    }
    // 新添加的任务排在最前
    list.sort((a: MagnetTaskState, b: MagnetTaskState): number => b.id - a.id);
    return list;
  }

  private activeTaskCount(): number {
    let n: number = 0;
    for (const t of this.taskList()) {
      if (!t.paused) n++;
    }
    return n;
  }

  private totalSpeed(): number {
    let s: number = 0;
    for (const t of this.taskList()) {
      if (!t.paused && t.downRate > 0) s += t.downRate;
    }
    return s;
  }

  private selectedFileKey(): number {
    if (this.selectedFiles.size === 0) return -1;
    return Array.from(this.selectedFiles)[0];
  }

  /** 轮询广播到达时补刷展开的文件列表 */
  private onTick(): void {
    // 详情页播放链路命中磁力后转交：元数据就绪即自动起播
    if (this.autoPlayTaskId > 0 && !this.autoPlayTriggered) {
      const autoTask: MagnetTaskState | null = this.manager.getTask(this.autoPlayTaskId);
      if (autoTask === null) {
        this.autoPlayTaskId = -1;
      } else if (autoTask.hasMeta) {
        this.autoPlayTriggered = true;
        promptAction.showToast({ message: '磁力元数据就绪，开始边下边播' });
        this.playTask(autoTask.id).catch((): void => {});
      }
    }
    if (this.expandedTaskId <= 0) return;
    const task: MagnetTaskState | null = this.manager.getTask(this.expandedTaskId);
    if (task === null) {
      this.expandedTaskId = -1;
      this.fileResult = this.emptyFiles();
      this.filesExpandedAll = false;
      return;
    }
    if (task.hasMeta && !this.fileResult.hasMeta) {
      this.refreshFiles(this.expandedTaskId);
    } else if (!task.hasMeta && this.fileResult.hasMeta) {
      this.fileResult = this.emptyFiles();
    }
  }

  private emptyFiles(): MagnetListFilesResult {
    return { ok: false, hasMeta: false, count: 0, files: [] };
  }

  private async readClipboardText(): Promise<string> {
    try {
      const data: pasteboard.PasteData = pasteboard.getSystemPasteboard().getDataSync();
      const s: string = data.getPrimaryText();
      return (s ?? '').trim();
    } catch (_e) {
      return '';
    }
  }

  private async addMagnet(uri: string): Promise<void> {
    let text: string = (uri ?? '').trim();
    if (text.length === 0) {
      text = await this.readClipboardText();
      if (text.length === 0) {
        promptAction.showToast({ message: '剪贴板为空，请先复制磁力链接' });
        return;
      }
      this.magnetInput = text;
    }
    if (!MagnetEngine.isMagnetUri(text)) {
      promptAction.showToast({ message: '不是有效的磁力链接' });
      return;
    }
    const parsed = MagnetEngine.parseMagnet(text);
    if (parsed !== null) {
      for (const t of this.taskList()) {
        if (t.infoHash === parsed.infoHash) {
          promptAction.showToast({ message: '该任务已在下载列表中' });
          this.expandedTaskId = t.id;
          this.refreshFiles(t.id);
          return;
        }
      }
    }
    const id: number = await this.manager.addMagnet(text);
    if (id > 0) {
      this.magnetInput = '';
      promptAction.showToast({ message: '已添加下载任务' });
    } else {
      promptAction.showToast({ message: '添加失败，请检查链接或引擎状态' });
    }
  }

  private async pickTorrentFile(): Promise<void> {
    try {
      const ctx = getContext() as common.UIAbilityContext;
      const dp = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.fileSuffixFilters = ['.torrent'];
      const uris: string[] = await dp.select(opt);
      if (uris.length === 0) return;
      const f: fileIo.File = fileIo.openSync(uris[0], fileIo.OpenMode.READ_ONLY);
      const st: fileIo.Stat = fileIo.statSync(f.fd);
      const buf: ArrayBuffer = new ArrayBuffer(st.size);
      fileIo.readSync(f.fd, buf);
      fileIo.closeSync(f);
      const bytes: Uint8Array = new Uint8Array(buf);
      const id: number = await this.manager.addTorrentBytes(bytes);
      if (id > 0) {
        promptAction.showToast({ message: '已导入种子任务' });
      } else {
        promptAction.showToast({ message: '种子文件解析失败' });
      }
    } catch (_e) {
      promptAction.showToast({ message: '读取种子文件失败' });
    }
  }

  private refreshFiles(taskId: number): void {
    this.fileResult = this.manager.listFiles(taskId);
    const next: Set<number> = new Set<number>();
    this.selectedFiles = next;
  }

  private taskTitle(task: MagnetTaskState): string {
    if (task.name.length > 0) return task.name;
    if (task.infoHash.length > 0) return task.infoHash.slice(0, 16) + '…';
    return '任务 #' + task.id;
  }

  private stateLabel(task: MagnetTaskState): string {
    if (task.paused) return '已暂停';
    if (!task.hasMeta) return '获取元数据';
    if (task.total > 0 && task.done >= task.total) return '已完成';
    return '下载中';
  }

  private stateColor(task: MagnetTaskState): Resource {
    if (task.paused) return Palette.textSecondary(this.isDark);
    if (!task.hasMeta) return Palette.accent();
    if (task.total > 0 && task.done >= task.total) return $r('app.color.success');
    return Palette.accent();
  }

  private stateChipBg(task: MagnetTaskState): Resource {
    if (task.paused) return $r('app.color.comp_background_chip');
    return $r('app.color.brand_container');
  }

  private progressPercent(task: MagnetTaskState): number {
    if (!task.hasMeta || task.total <= 0) return 0;
    const p: number = Math.floor(task.done * 100 / task.total);
    if (p < 0) return 0;
    if (p > 100) return 100;
    return p;
  }

  private progressColor(task: MagnetTaskState): Resource {
    if (task.paused) return $r('app.color.font_tertiary');
    if (task.hasMeta && task.total > 0 && task.done >= task.total) return $r('app.color.success');
    return $r('app.color.brand_fill');
  }

  private sizeLine(task: MagnetTaskState): string {
    if (!task.hasMeta) return '正在通过 DHT / Tracker 获取元数据…';
    if (task.total > 0) {
      return this.formatSize(task.done) + ' / ' + this.formatSize(task.total) + ' · ' + this.progressPercent(task) + '%';
    }
    return this.formatSize(task.done);
  }

  private formatSize(n: number): string {
    if (n <= 0) return '0 B';
    if (n < 1024) return n + ' B';
    if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
    if (n < 1024 * 1024 * 1024) return (n / 1024 / 1024).toFixed(1) + ' MB';
    return (n / 1024 / 1024 / 1024).toFixed(2) + ' GB';
  }

  private formatTime(ms: number): string {
    const total: number = Math.floor(Math.max(0, ms) / 1000);
    const m: number = Math.floor(total / 60);
    const s: number = total % 60;
    return (m < 10 ? '0' : '') + m + ':' + (s < 10 ? '0' : '') + s;
  }

  private togglePause(task: MagnetTaskState): void {
    const ok: boolean = task.paused ? this.manager.resume(task.id) : this.manager.pause(task.id);
    if (!ok) promptAction.showToast({ message: '操作失败，请稍后重试' });
  }

  private confirmRemove(task: MagnetTaskState): void {
    const name: string = this.taskTitle(task);
    promptAction.showDialog({
      title: '删除任务',
      message: '确定删除「' + name + '」吗？\n仅删除任务会保留已下载文件；同时删除文件会清理该任务的下载数据。',
      buttons: [
        { text: '取消', color: $r('app.color.dialog_action_secondary') },
        { text: '仅删除任务', color: $r('app.color.dialog_action_primary') },
        { text: '删除文件', color: $r('app.color.warning') }
      ]
    }).then((r): void => {
      if (r.index === 1) {
        this.removeTask(task.id, false);
      } else if (r.index === 2) {
        this.removeTask(task.id, true);
      }
    }).catch((_e: Error): void => {});
  }

  private removeTask(taskId: number, deleteFiles: boolean): void {
    if (this.activeTaskId === taskId) this.closePlayer();
    const ok: boolean = this.manager.remove(taskId, deleteFiles);
    if (this.expandedTaskId === taskId) {
      this.expandedTaskId = -1;
      this.fileResult = this.emptyFiles();
      this.filesExpandedAll = false;
    }
    const next: Set<number> = new Set<number>();
    this.selectedFiles = next;
    promptAction.showToast({ message: ok ? (deleteFiles ? '已删除任务与文件' : '已删除任务') : '删除失败，请稍后重试' });
  }

  private toggleExpand(task: MagnetTaskState): void {
    if (this.expandedTaskId === task.id) {
      this.expandedTaskId = -1;
      this.fileResult = this.emptyFiles();
      this.filesExpandedAll = false;
      return;
    }
    if (!task.hasMeta) {
      promptAction.showToast({ message: '元数据就绪后可查看文件列表' });
      return;
    }
    this.expandedTaskId = task.id;
    this.filesExpandedAll = false;
    this.refreshFiles(task.id);
  }

  private visibleFiles(): MagnetFileItem[] {
    const all: MagnetFileItem[] = this.fileResult.files ?? [];
    if (this.filesExpandedAll || all.length <= MAX_COLLAPSED_FILES) return all;
    return all.slice(0, MAX_COLLAPSED_FILES);
  }

  private selectFile(index: number): void {
    const next: Set<number> = new Set<number>();
    next.add(index);
    this.selectedFiles = next;
  }

  private isFileSelected(index: number): boolean {
    return this.selectedFiles.has(index);
  }

  private async playTask(taskId: number): Promise<void> {
    const task: MagnetTaskState | null = this.manager.getTask(taskId);
    if (task === null) return;
    if (!task.hasMeta) {
      promptAction.showToast({ message: '元数据尚未就绪，请稍候' });
      return;
    }
    if (task.paused) this.manager.resume(taskId);
    const filesRes: MagnetListFilesResult = this.manager.listFiles(taskId);
    let fileIdx: number = -1;
    if (this.expandedTaskId === taskId && this.selectedFiles.size > 0) {
      fileIdx = this.selectedFileKey();
    }
    if (fileIdx < 0) fileIdx = this.manager.pickBestMediaFile(filesRes.files);
    if (fileIdx < 0) {
      promptAction.showToast({ message: '未找到可播放文件' });
      return;
    }
    if (this.activeTaskId > 0 && this.activeTaskId !== taskId) {
      this.manager.closeStream(this.activeTaskId);
    }
    const res = this.manager.openVideoStream(taskId, fileIdx);
    if (!res.ok || res.url === undefined) {
      promptAction.showToast({ message: '无法打开本地播放流，请确认元数据已就绪' });
      return;
    }
    this.activeTaskId = taskId;
    this.activeFileIdx = fileIdx;
    const f: MagnetFileItem | undefined = filesRes.files.find((x: MagnetFileItem): boolean => x.index === fileIdx);
    const title: string = f !== undefined ? (f.path.split('/').pop() ?? task.name) : task.name;
    this.playingTitle = title;
    // 默认交给外部播放器（按播放设置选择 mpv / 系统内核）；页内小播放器仅调试时启用
    if (!this.debugInlinePlayer) {
      await this.launchExternalPlayer(res.url, title);
      return;
    }
    if (!this.showPlayer) this.surfaceId = '';
    this.showPlayer = true;
    this.playerError = '';
    this.buffering = true;
    this.isPlaying = false;
    this.currentTimeMs = 0;
    this.durationMs = 0;
    try { this.pageScroller.scrollEdge(Edge.Top); } catch (_e) {}
    // 等待 XComponent surfaceId 就绪
    const sid: string = await this.waitSurfaceId();
    if (sid.length === 0) {
      this.playerError = '渲染表面初始化失败';
      this.buffering = false;
      return;
    }
    await this.player.start(res.url, sid, {
      onState: (state: string): void => { this.isPlaying = state === 'playing'; },
      onBuffering: (b: boolean): void => { this.buffering = b; },
      onTimeUpdate: (timeMs: number, durationMs: number): void => {
        this.currentTimeMs = timeMs;
        this.durationMs = durationMs;
      },
      onError: (msg: string): void => { this.playerError = msg; this.buffering = false; this.isPlaying = false; }
    });
  }

  /** 按播放设置把本地磁力流交给 mpv 或系统播放器（PlayerPage 强制 AVPlayer 直链播放） */
  private async launchExternalPlayer(streamUrl: string, title: string): Promise<void> {
    let engine: string = 'mpv 内核';
    try { engine = PreferencesUtil.getSync('player_engine', 'mpv 内核'); } catch (_ePref) {}
    if (engine === 'mpv 内核') {
      try {
        const ctx: common.UIAbilityContext = getContext() as common.UIAbilityContext;
        const launched: boolean = await launchMpvPlayer(ctx, buildMpvWant(ctx, {
          bundleName: 'com.wyf.tvbox',
          abilityName: 'MpvPlayerAbility',
          parameters: {
            returnToApp: true,
            url: streamUrl,
            title: title,
            headers: EMPTY_HEADERS,
            resolved: true,
            epIndex: 0,
            resumeMs: 0,
            episodes: [],
            speed: Number(PreferencesUtil.getSync('default_play_speed', '1')) || 1
          }
        }));
        if (launched) return;
        promptAction.showToast({ message: '启动 mpv 失败，已改用系统播放器' });
      } catch (_eMpv) {
        promptAction.showToast({ message: '启动 mpv 失败，已改用系统播放器' });
      }
    }
    try {
      await router.pushUrl({
        url: 'pages/PlayerPage',
        params: {
          vodId: '',
          sourceKey: '',
          name: title,
          flag: '磁力引擎',
          epIndex: 0,
          epName: '',
          epUrl: '',
          pic: '',
          resumeMs: 0,
          directUrl: streamUrl,
          directTitle: title,
          directHeaders: EMPTY_HEADERS,
          forceSystemEngine: true
        }
      });
    } catch (_ePush) {
      promptAction.showToast({ message: '打开播放器失败' });
    }
  }

  private waitSurfaceId(): Promise<string> {
    return new Promise<string>((resolve: (v: string) => void): void => {
      if (this.surfaceId.length > 0) { resolve(this.surfaceId); return; }
      let tries: number = 0;
      const timer = setInterval((): void => {
        tries++;
        if (this.surfaceId.length > 0) {
          clearInterval(timer);
          resolve(this.surfaceId);
        } else if (tries > 30) {
          clearInterval(timer);
          resolve('');
        }
      }, 100);
    });
  }

  private closePlayer(): void {
    this.player.release().catch((): void => {});
    if (this.activeTaskId > 0) this.manager.closeStream(this.activeTaskId);
    this.activeTaskId = -1;
    this.activeFileIdx = -1;
    this.showPlayer = false;
    this.isPlaying = false;
    this.buffering = false;
    this.playerError = '';
    this.surfaceId = '';
    this.currentTimeMs = 0;
    this.durationMs = 0;
  }

  private refreshTrackerStatus(): void {
    try {
      const ctx: common.UIAbilityContext = getContext() as common.UIAbilityContext;
      const st: MagnetTrackerStatus = MagnetTrackerService.getInstance().status(ctx);
      this.trackerCount = st.count;
      this.trackerUpdating = MagnetTrackerService.getInstance().isUpdating();
      this.trackerSourceCount = MagnetTrackerService.getInstance().getSubscriptionUrls().length;
    } catch (_e) {}
  }

  private onTrackerRevision(): void {
    this.refreshTrackerStatus();
  }

  private async updateTrackers(): Promise<void> {
    if (this.trackerUpdating) return;
    this.trackerUpdating = true;
    try {
      const ctx: common.UIAbilityContext = getContext() as common.UIAbilityContext;
      const res: MagnetTrackerUpdateResult = await MagnetTrackerService.getInstance().updateNow(ctx);
      this.trackerUpdating = false;
      if (res.ok) this.trackerCount = res.count;
      promptAction.showToast({ message: res.message });
    } catch (_e) {
      this.trackerUpdating = false;
      promptAction.showToast({ message: 'Tracker 更新失败' });
    }
  }

  private runNetCheck(): void {
    // 网络探测涉及多个超时请求，native 改为后台线程执行，避免阻塞 UI 主线程
    this.stopNetCheckPoll();
    const first: string = this.manager.netCheck();
    if (first !== 'pending') {
      this.diagText = first;
      return;
    }
    this.diagText = '网络检测中…';
    let tries: number = 0;
    this.netCheckTimer = setInterval((): void => {
      tries++;
      const r: string = this.manager.netCheck();
      if (r !== 'pending') {
        this.stopNetCheckPoll();
        this.diagText = r;
      } else if (tries >= 40) {
        this.stopNetCheckPoll();
        this.diagText = '网络检测超时';
      }
    }, 400);
  }

  private runExportLog(): void {
    const text: string = this.manager.exportDiagnostics();
    this.diagText = text.length > 6000 ? text.slice(0, 6000) + '\n…（已截断）' : text;
    if (text.length > 0) promptAction.showToast({ message: '诊断日志已导出到应用沙箱' });
  }

  private taskKey(task: MagnetTaskState): string {
    const pct: number = this.progressPercent(task);
    return String(task.id) + ':' + (task.hasMeta ? 1 : 0) + ':' + (task.paused ? 1 : 0)
      + ':' + task.peers + ':' + task.seeds + ':' + pct
      + ':' + Math.floor(task.downRate / 1024)
      + ':' + task.lastErr.length + ':' + (task.trkOk ? 1 : 0)
      + ':' + (this.expandedTaskId === task.id ? 1 : 0)
      + ':' + (this.filesExpandedAll ? 1 : 0)
      + ':' + this.selectedFileKey();
  }

  @Builder
  SummaryBar() {
    Row() {
      Column({ space: 3 }) {
        Text(String(this.taskList().length))
          .fontSize(20)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.textPrimary(this.isDark))
        Text('全部任务')
          .fontSize(11)
          .fontColor(Palette.textSecondary(this.isDark))
      }
      .layoutWeight(1)

      Divider().vertical(true).height(26).color(Palette.border(this.isDark))

      Column({ space: 3 }) {
        Text(String(this.activeTaskCount()))
          .fontSize(20)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.accent())
        Text('下载中')
          .fontSize(11)
          .fontColor(Palette.textSecondary(this.isDark))
      }
      .layoutWeight(1)

      Divider().vertical(true).height(26).color(Palette.border(this.isDark))

      Column({ space: 3 }) {
        Text(this.formatSize(this.totalSpeed()) + '/s')
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text('总下载速度')
          .fontSize(11)
          .fontColor(Palette.textSecondary(this.isDark))
      }
      .layoutWeight(1)
    }
    .width('100%')
    .padding({ top: 14, bottom: 14 })
    .backgroundColor(Palette.surface(this.isDark))
    .borderRadius(16)
    .border({ width: 0.5, color: Palette.border(this.isDark) })
    .margin({ bottom: 12 })
  }

  @Builder
  PlayerPanel() {
    Column() {
      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text('正在播放')
            .fontSize(11)
            .fontColor(Palette.textSecondary(this.isDark))
          Text(this.playingTitle)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(Palette.textPrimary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Text('关闭')
          .fontSize(13)
          .fontColor(Palette.accent())
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .borderRadius(12)
          .backgroundColor($r('app.color.brand_container'))
          .onClick((): void => { this.closePlayer(); })
      }
      .width('100%')

      Stack({ alignContent: Alignment.Center }) {
        XComponent({ id: 'magnet_video', type: XComponentType.SURFACE, controller: this.xComponentController })
          .onLoad((): void => { this.surfaceId = this.xComponentController.getXComponentSurfaceId(); })
          .width('100%')
          .aspectRatio(16 / 9)
          .backgroundColor('#000000')
        if (this.buffering && this.playerError.length === 0) {
          Row({ space: 8 }) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color($r('app.color.media_text'))
            Text('缓冲中，正在顺序下载分片…')
              .fontSize(12)
              .fontColor($r('app.color.media_text'))
          }
          .padding({ left: 12, right: 12, top: 8, bottom: 8 })
          .borderRadius(18)
          .backgroundColor($r('app.color.media_overlay'))
        }
        if (this.playerError.length > 0) {
          Text(this.playerError)
            .fontSize(12)
            .fontColor($r('app.color.media_text'))
            .padding({ left: 12, right: 12, top: 8, bottom: 8 })
            .borderRadius(12)
            .backgroundColor($r('app.color.media_overlay'))
            .margin({ left: 16, right: 16 })
            .textAlign(TextAlign.Center)
        }
      }
      .width('100%')
      .borderRadius(12)
      .clip(true)
      .margin({ top: 10 })

      Row({ space: 8 }) {
        Button() {
          SymbolGlyph(this.isPlaying ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'))
            .fontSize(16)
            .fontColor([$r('app.color.font_on_brand')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(36)
        .height(36)
        .padding(0)
        .borderRadius(18)
        .backgroundColor(Palette.accentFill())
        .accessibilityDescription(this.isPlaying ? '暂停播放' : '继续播放')
        .onClick((): void => {
          if (this.isPlaying) this.player.pause(); else this.player.play();
        })

        Text(this.formatTime(this.currentTimeMs))
          .fontSize(11)
          .fontColor(Palette.textSecondary(this.isDark))

        Slider({ value: this.currentTimeMs, min: 0, max: Math.max(1, this.durationMs), step: 1 })
          .layoutWeight(1)
          .selectedColor(Palette.accentFill())
          .trackColor($r('app.color.border_divider'))
          .blockColor(Palette.accentFill())
          .onChange((value: number, mode: SliderChangeMode): void => {
            if (mode === SliderChangeMode.End) {
              this.currentTimeMs = value;
              this.player.seek(value, (ms: number): void => {
                this.manager.setSeekWindow(this.activeTaskId, this.activeFileIdx, ms);
              });
            }
          })

        Text(this.formatTime(this.durationMs))
          .fontSize(11)
          .fontColor(Palette.textSecondary(this.isDark))
      }
      .width('100%')
      .margin({ top: 10 })
    }
    .width('100%')
    .padding(14)
    .backgroundColor(Palette.surface(this.isDark))
    .borderRadius(16)
    .border({ width: 0.5, color: Palette.border(this.isDark) })
    .margin({ bottom: 12 })
  }

  @Builder
  AddCard() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        TextInput({ text: this.magnetInput, placeholder: '粘贴磁力链接 magnet:?xt=urn:btih:…' })
          .layoutWeight(1)
          .height(42)
          .fontSize(13)
          .fontColor(Palette.textPrimary(this.isDark))
          .placeholderColor(Palette.textTertiary(this.isDark))
          .backgroundColor($r('app.color.comp_background_chip'))
          .borderRadius(12)
          .padding({ left: 12, right: 12 })
          .onChange((v: string): void => { this.magnetInput = v; })
          .onSubmit((): void => { this.addMagnet(this.magnetInput); })
        Button('添加')
          .height(42)
          .padding({ left: 18, right: 18 })
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.font_on_brand'))
          .backgroundColor(Palette.accentFill())
          .borderRadius(12)
          .onClick((): void => { this.addMagnet(this.magnetInput); })
      }
      .width('100%')

      Row({ space: 8 }) {
        Text('粘贴')
          .fontSize(12)
          .fontColor(Palette.textPrimary(this.isDark))
          .padding({ left: 12, right: 12, top: 7, bottom: 7 })
          .borderRadius(14)
          .backgroundColor($r('app.color.comp_background_chip'))
          .onClick((): void => { this.addMagnet(''); })
        Text('导入种子')
          .fontSize(12)
          .fontColor(Palette.textPrimary(this.isDark))
          .padding({ left: 12, right: 12, top: 7, bottom: 7 })
          .borderRadius(14)
          .backgroundColor($r('app.color.comp_background_chip'))
          .onClick((): void => { this.pickTorrentFile(); })
        Blank()
        Text(this.trackerUpdating ? '更新中…' : '更新Tracker')
          .fontSize(12)
          .fontColor(this.trackerUpdating ? Palette.textTertiary(this.isDark) : Palette.accent())
          .padding({ left: 12, right: 12, top: 7, bottom: 7 })
          .borderRadius(14)
          .backgroundColor(this.trackerUpdating ? $r('app.color.comp_background_chip') : $r('app.color.brand_container'))
          .onClick((): void => { this.updateTrackers(); })
      }
      .width('100%')

      Row() {
        Text('Tracker 订阅源 ' + this.trackerSourceCount + ' 个')
          .fontSize(11)
          .fontColor(Palette.textTertiary(this.isDark))
        Blank()
        Text('修改订阅源')
          .fontSize(11)
          .fontColor(Palette.accent())
          .padding({ top: 2, bottom: 2 })
          .onClick((): void => { this.showTrackerSheet = true; })
      }
      .width('100%')
      .margin({ top: 2 })
    }
    .width('100%')
    .padding(12)
    .backgroundColor(Palette.surface(this.isDark))
    .borderRadius(16)
    .border({ width: 0.5, color: Palette.border(this.isDark) })
    .margin({ bottom: 12 })
  }

  @Builder
  FileRow(taskId: number, f: MagnetFileItem) {
    Row({ space: 8 }) {
      Text(f.path)
        .fontSize(12)
        .fontColor(this.isFileSelected(f.index) ? Palette.accent() : Palette.textPrimary(this.isDark))
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.formatSize(f.size))
        .fontSize(11)
        .fontColor(Palette.textSecondary(this.isDark))
      if (this.isFileSelected(f.index)) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(14)
          .fontColor([Palette.accent()])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
    }
    .width('100%')
    .padding({ left: 8, right: 8, top: 8, bottom: 8 })
    .borderRadius(8)
    .backgroundColor(this.isFileSelected(f.index) ? $r('app.color.brand_container') : Color.Transparent)
    .onClick((): void => { this.selectFile(f.index); })
  }

  @Builder
  TaskCard(task: MagnetTaskState) {
    Column() {
      Row({ space: 8 }) {
        Text(this.taskTitle(task))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (!task.hasMeta && !task.paused) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color(Palette.accent())
        }
        Text(this.stateLabel(task))
          .fontSize(11)
          .fontColor(this.stateColor(task))
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .borderRadius(9)
          .backgroundColor(this.stateChipBg(task))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width('100%')
          .height(5)
          .borderRadius(2.5)
          .backgroundColor($r('app.color.border_divider'))
        Row()
          .width(this.progressPercent(task) + '%')
          .height(5)
          .borderRadius(2.5)
          .backgroundColor(this.progressColor(task))
      }
      .width('100%')
      .height(5)
      .margin({ top: 10 })

      Row() {
        Text(this.sizeLine(task))
          .fontSize(11)
          .fontColor(Palette.textSecondary(this.isDark))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (task.hasMeta && !task.paused && task.downRate > 0) {
          Text('↓ ' + this.formatSize(task.downRate) + '/s')
            .fontSize(11)
            .fontColor(Palette.accent())
            .margin({ left: 8 })
        }
      }
      .width('100%')
      .margin({ top: 6 })

      Text(task.lastErr.length > 0
        ? ('提示：' + task.lastErr)
        : ('Peers ' + task.peers + ' · Seeds ' + task.seeds))
        .fontSize(11)
        .fontColor(task.lastErr.length > 0 ? $r('app.color.warning') : Palette.textTertiary(this.isDark))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .margin({ top: 4 })

      Row({ space: 8 }) {
        Button('播放')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.font_on_brand'))
          .backgroundColor(Palette.accentFill())
          .height(34)
          .layoutWeight(1)
          .padding(0)
          .borderRadius(17)
          .enabled(task.hasMeta)
          .opacity(task.hasMeta ? 1 : 0.45)
          .onClick((): void => { this.playTask(task.id).catch((): void => {}); })
        Button(task.paused ? '开始' : '暂停')
          .fontSize(13)
          .fontColor(Palette.textPrimary(this.isDark))
          .backgroundColor($r('app.color.comp_background_chip'))
          .height(34)
          .layoutWeight(1)
          .padding(0)
          .borderRadius(17)
          .onClick((): void => { this.togglePause(task); })
        Button('删除')
          .fontSize(13)
          .fontColor($r('app.color.danger'))
          .backgroundColor($r('app.color.comp_background_chip'))
          .height(34)
          .layoutWeight(1)
          .padding(0)
          .borderRadius(17)
          .onClick((): void => { this.confirmRemove(task); })
        if (task.hasMeta) {
          Button(this.expandedTaskId === task.id ? '收起' : '文件')
            .fontSize(13)
            .fontColor(Palette.textPrimary(this.isDark))
            .backgroundColor($r('app.color.comp_background_chip'))
            .height(34)
            .layoutWeight(1)
            .padding(0)
            .borderRadius(17)
            .onClick((): void => { this.toggleExpand(task); })
        }
      }
      .width('100%')
      .margin({ top: 10 })

      if (this.expandedTaskId === task.id) {
        Divider()
          .strokeWidth(0.5)
          .color(Palette.border(this.isDark))
          .margin({ top: 10, bottom: 8 })
        Row() {
          Text('文件列表（' + this.fileResult.count + '）')
            .fontSize(12)
            .fontColor(Palette.textSecondary(this.isDark))
          Blank()
          Text('点击文件可指定播放')
            .fontSize(11)
            .fontColor(Palette.textTertiary(this.isDark))
        }
        .width('100%')

        if (this.fileResult.hasMeta) {
          ForEach(this.visibleFiles(), (f: MagnetFileItem): void => {
            this.FileRow(task.id, f)
          }, (f: MagnetFileItem): string => String(task.id) + '_' + f.index + '_' + (this.isFileSelected(f.index) ? 1 : 0))

          if (this.fileResult.files.length > MAX_COLLAPSED_FILES) {
            Row() {
              Text(this.filesExpandedAll
                ? '收起文件列表'
                : ('展开全部 ' + this.fileResult.files.length + ' 个文件'))
                .fontSize(12)
                .fontColor(Palette.accent())
            }
            .width('100%')
            .justifyContent(FlexAlign.Center)
            .padding({ top: 8, bottom: 4 })
            .onClick((): void => { this.filesExpandedAll = !this.filesExpandedAll; })
          }
        } else {
          Row({ space: 8 }) {
            LoadingProgress()
              .width(14)
              .height(14)
              .color(Palette.accent())
            Text('正在读取文件列表…')
              .fontSize(12)
              .fontColor(Palette.textSecondary(this.isDark))
          }
          .width('100%')
          .padding({ top: 8, bottom: 4 })
        }
      }
    }
    .width('100%')
    .padding(14)
    .backgroundColor(Palette.surface(this.isDark))
    .borderRadius(16)
    .border({ width: 0.5, color: Palette.border(this.isDark) })
    .margin({ bottom: 10 })
  }

  @Builder
  EmptyState() {
    Column({ space: 10 }) {
      Stack() {
        Text('↓')
          .fontSize(30)
          .fontWeight(FontWeight.Bold)
          .fontColor(Palette.accent())
      }
      .width(72)
      .height(72)
      .borderRadius(24)
      .backgroundColor($r('app.color.brand_container'))

      Text('暂无下载任务')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(Palette.textPrimary(this.isDark))
        .margin({ top: 4 })
      Text('在上方粘贴磁力链接或导入 .torrent 种子文件\n即可开始下载、暂停管理与边下边播')
        .fontSize(12)
        .fontColor(Palette.textSecondary(this.isDark))
        .textAlign(TextAlign.Center)
        .lineHeight(20)
    }
    .width('100%')
    .padding({ top: 34, bottom: 34, left: 16, right: 16 })
  }

  @Builder
  DiagSection() {
    Column() {
      Row() {
        Text('引擎诊断')
          .fontSize(13)
          .fontColor(Palette.textSecondary(this.isDark))
        Blank()
        Text(this.showDiagPanel ? '收起' : '展开')
          .fontSize(12)
          .fontColor(Palette.accent())
        SymbolGlyph(this.showDiagPanel ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
          .fontSize(14)
          .fontColor([Palette.textTertiary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .margin({ left: 4 })
      }
      .width('100%')
      .height(44)
      .padding({ left: 14, right: 14 })
      .onClick((): void => { this.showDiagPanel = !this.showDiagPanel; })

      if (this.showDiagPanel) {
        Column({ space: 8 }) {
          Text('Tracker 列表：' + (this.trackerCount > 0 ? this.trackerCount + ' 个活跃节点' : '未更新'))
            .fontSize(12)
            .fontColor(Palette.textSecondary(this.isDark))
            .width('100%')
          Row({ space: 8 }) {
            Text('网络检测')
              .fontSize(12)
              .fontColor(Palette.textPrimary(this.isDark))
              .padding({ left: 12, right: 12, top: 7, bottom: 7 })
              .borderRadius(14)
              .backgroundColor($r('app.color.comp_background_chip'))
              .onClick((): void => { this.runNetCheck(); })
            Text('导出诊断日志')
              .fontSize(12)
              .fontColor(Palette.textPrimary(this.isDark))
              .padding({ left: 12, right: 12, top: 7, bottom: 7 })
              .borderRadius(14)
              .backgroundColor($r('app.color.comp_background_chip'))
              .onClick((): void => { this.runExportLog(); })
          }
          .width('100%')

          Row() {
            Column({ space: 2 }) {
              Text('页内调试播放器')
                .fontSize(12)
                .fontColor(Palette.textPrimary(this.isDark))
              Text('仅调试用：开启后点播放使用本页小播放器，默认交给 mpv / 系统播放器')
                .fontSize(11)
                .fontColor(Palette.textSecondary(this.isDark))
                .maxLines(2)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.debugInlinePlayer })
              .selectedColor(Palette.accentFill())
              .onChange((on: boolean): void => {
                this.debugInlinePlayer = on;
                if (!on && this.showPlayer) this.closePlayer();
              })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          if (this.diagText.length > 0) {
            Text(this.diagText)
              .fontSize(11)
              .fontColor(Palette.textSecondary(this.isDark))
              .fontFamily('monospace')
              .width('100%')
              .lineHeight(16)
          }
        }
        .width('100%')
        .padding({ left: 14, right: 14, bottom: 12 })
      }
    }
    .width('100%')
    .backgroundColor(Palette.surface(this.isDark))
    .borderRadius(16)
    .border({ width: 0.5, color: Palette.border(this.isDark) })
  }

  build() {
    Stack() {
      PageNav({
        title: '磁力引擎',
        topInset: this.topSafe,
        isDark: this.isDark,
        autoHideTopBar: true,
        scrollY: this.scrollY,
        onBack: (): void => { router.back(); }
      }) {
        Scroll(this.pageScroller) {
          Row() {
            Column() {
              if (this.showPlayer && this.debugInlinePlayer) {
                this.PlayerPanel()
              }

              if (this.taskList().length > 0) {
                this.SummaryBar()
              }

              this.AddCard()

              if (this.taskList().length > 0) {
                Row() {
                  Text('下载任务')
                    .fontSize(16)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(Palette.textPrimary(this.isDark))
                  Text(String(this.taskList().length))
                    .fontSize(12)
                    .fontColor(Palette.textSecondary(this.isDark))
                    .margin({ left: 6 })
                  Blank()
                }
                .width('100%')
                .padding({ left: 4, right: 4 })
                .margin({ top: 2, bottom: 8 })

                ForEach(this.taskList(), (task: MagnetTaskState): void => {
                  this.TaskCard(task)
                }, (task: MagnetTaskState): string => this.taskKey(task))
              } else {
                this.EmptyState()
              }

              this.DiagSection()

              Text('免责声明：本功能仅为本地 BT 协议解析与播放工具，不提供任何资源索引、搜索或推荐；'
                + '请仅对拥有合法授权的内容使用，并遵守所在地区法律法规。')
                .fontSize(11)
                .fontColor(Palette.textTertiary(this.isDark))
                .lineHeight(16)
                .width('100%')
                .padding({ left: 4, right: 4 })
                .margin({ top: 14 })
            }
            .width('100%')
            .constraintSize({ maxWidth: 680 })
            .padding({
              left: 16 + this.leftSafe,
              right: 16 + this.rightSafe,
              top: this.topSafe + 56 + 6,
              bottom: 24 + this.bottomSafe
            })
          }
          .width('100%')
          .justifyContent(FlexAlign.Center)
          .alignItems(VerticalAlign.Top)
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .onDidScroll((_x: number, y: number): void => {
          if (this.navTouching) this.scrollY = y;
        })
        .onTouch((event: TouchEvent): void => {
          this.navTouching = event.type === TouchType.Down || event.type === TouchType.Move;
        })
      }

      if (this.showTrackerSheet) {
        TrackerSubscriptionSheet({
          isDark: this.isDark,
          onClose: (): void => { this.showTrackerSheet = false; },
          onChanged: (): void => { this.refreshTrackerStatus(); }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Palette.bg(this.isDark))
  }
}
