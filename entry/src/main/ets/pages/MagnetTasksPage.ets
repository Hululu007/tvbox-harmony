/**
 * MagnetTasksPage.ets —— 磁力任务与播放页。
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

@Entry
@Component
struct MagnetTasksPage {
  @StorageProp('magnetTasksTick') @Watch('onTick') tick: number = 0;
  @State private magnetInput: string = '';
  @State private selectedTaskId: number = -1;
  @State private fileResult: MagnetListFilesResult = { ok: false, hasMeta: false, count: 0, files: [] };
  @State private selectedFiles: Set<number> = new Set<number>();
  @State private diagText: string = '';
  @State private showPlayer: boolean = false;
  @State private playingTitle: string = '';
  @State private buffering: boolean = false;
  @State private isPlaying: boolean = false;
  @State private currentTimeMs: number = 0;
  @State private durationMs: number = 0;
  @State private playerError: string = '';

  private manager: MagnetTaskManager = MagnetTaskManager.getInstance();
  private player: MagnetPlayerLauncher = new MagnetPlayerLauncher();
  private netCheckTimer: number = -1;
  private xComponentController: XComponentController = new XComponentController();
  private surfaceId: string = '';
  private activeTaskId: number = -1;
  private activeFileIdx: number = -1;
  /** 由详情页自动转交的磁力任务：元数据就绪后自动挑最大视频起播 */
  private autoPlayTaskId: number = -1;
  private autoPlayTriggered: boolean = false;

  aboutToAppear(): void {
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
    // 进入磁力工具页时懒初始化会话并刷新网络诊断（不参与应用冷启动）
    this.manager.ensureInit().then((ok: boolean): void => {
      if (ok) this.runNetCheck();
    }).catch((): void => {});
  }

  aboutToDisappear(): void {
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
    const list: MagnetTaskState[] = this.manager.getTasks() ?? [];
    for (const t of list) {
      if (typeof t.name !== 'string') t.name = '';
      if (typeof t.lastErr !== 'string') t.lastErr = '';
      if (typeof t.infoHash !== 'string') t.infoHash = '';
      if (typeof t.trkErr !== 'string') t.trkErr = '';
    }
    return list;
  }

  /** 轮询广播到达时补刷文件列表：元数据就绪后 native 才可能提供文件清单 */
  private onTick(): void {
    // 详情页播放链路命中磁力后转交：元数据就绪即自动起播，无需用户二次点击
    if (this.autoPlayTaskId > 0 && !this.autoPlayTriggered) {
      const autoTask: MagnetTaskState | null = this.manager.getTask(this.autoPlayTaskId);
      if (autoTask === null) {
        this.autoPlayTaskId = -1;
      } else if (autoTask.hasMeta) {
        this.autoPlayTriggered = true;
        this.selectedTaskId = autoTask.id;
        this.refreshFiles(autoTask.id);
        promptAction.showToast({ message: '磁力元数据就绪，开始边下边播' });
        this.playSelected().catch((): void => {});
      }
    }
    if (this.selectedTaskId <= 0) return;
    const task: MagnetTaskState | null = this.manager.getTask(this.selectedTaskId);
    if (task === null) {
      this.selectedTaskId = -1;
      this.fileResult = { ok: false, hasMeta: false, count: 0, files: [] };
      return;
    }
    if (task.hasMeta && !this.fileResult.hasMeta) {
      this.refreshFiles(this.selectedTaskId);
    } else if (!task.hasMeta && this.fileResult.hasMeta) {
      this.fileResult = { ok: false, hasMeta: false, count: 0, files: [] };
    }
  }

  private async addMagnet(uri: string): Promise<void> {
    const text: string = (uri ?? '').trim();
    if (text.length === 0) {
      try {
        const data: pasteboard.PasteData = pasteboard.getSystemPasteboard().getDataSync();
        const s: string = data.getPrimaryText();
        if (s.length > 0) this.magnetInput = s;
      } catch (_e) {}
      return;
    }
    if (!MagnetEngine.isMagnetUri(text)) {
      promptAction.showToast({ message: '不是有效的磁力链接' });
      return;
    }
    const id: number = await this.manager.addMagnet(text);
    if (id > 0) {
      this.magnetInput = '';
      this.selectedTaskId = id;
      this.refreshFiles(id);
      promptAction.showToast({ message: '已添加磁力任务 #' + id });
    } else {
      promptAction.showToast({ message: '添加失败，请检查引擎初始化' });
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
        this.selectedTaskId = id;
        this.refreshFiles(id);
        promptAction.showToast({ message: '已导入种子任务 #' + id });
      } else {
        promptAction.showToast({ message: '种子文件解析失败' });
      }
    } catch (_e) {
      promptAction.showToast({ message: '读取种子文件失败' });
    }
  }

  private refreshFiles(taskId: number): void {
    this.fileResult = this.manager.listFiles(taskId);
    this.selectedFiles = new Set<number>();
  }

  private stateLabel(state: MagnetTaskState): string {
    if (state.paused) return '已暂停';
    if (!state.hasMeta) return '获取元数据…';
    if (state.total > 0) {
      const pct: number = Math.floor(state.done * 100 / state.total);
      return '下载中 ' + pct + '%';
    }
    return '已连接';
  }

  private formatSize(n: number): string {
    if (n <= 0) return '0 B';
    if (n < 1024) return n + ' B';
    if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
    if (n < 1024 * 1024 * 1024) return (n / 1024 / 1024).toFixed(1) + ' MB';
    return (n / 1024 / 1024 / 1024).toFixed(2) + ' GB';
  }

  private async playSelected(): Promise<void> {
    const task: MagnetTaskState | null = this.manager.getTask(this.selectedTaskId);
    if (task === null || !task.hasMeta) {
      promptAction.showToast({ message: '元数据尚未就绪，请稍候' });
      return;
    }
    let fileIdx: number = this.selectedFiles.size > 0 ? Array.from(this.selectedFiles)[0] : -1;
    if (fileIdx < 0) {
      fileIdx = this.manager.pickBestMediaFile(this.fileResult.files);
    }
    if (fileIdx < 0) {
      promptAction.showToast({ message: '未找到可播放文件' });
      return;
    }
    const res = this.manager.openVideoStream(task.id, fileIdx);
    if (!res.ok || res.url === undefined) {
      promptAction.showToast({ message: '无法打开本地流，请确认元数据已就绪' });
      return;
    }
    this.activeTaskId = task.id;
    this.activeFileIdx = fileIdx;
    const f: MagnetFileItem | undefined = this.fileResult.files.find((x: MagnetFileItem): boolean => x.index === fileIdx);
    this.playingTitle = f !== undefined ? f.path.split('/').pop() ?? task.name : task.name;
    this.showPlayer = true;
    this.playerError = '';
    this.buffering = true;
    // 等待 XComponent surfaceId 就绪
    const sid: string = await this.waitSurfaceId();
    if (sid.length === 0) {
      this.playerError = '渲染表面初始化失败';
      return;
    }
    await this.player.start(res.url, sid, {
      onState: (state: string): void => { this.isPlaying = state === 'playing'; },
      onBuffering: (b: boolean): void => { this.buffering = b; },
      onTimeUpdate: (timeMs: number, durationMs: number): void => {
        this.currentTimeMs = timeMs;
        this.durationMs = durationMs;
      },
      onError: (msg: string): void => { this.playerError = msg; this.buffering = false; }
    });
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
  }

  private runNetCheck(): void {
    // 网络探测涉及多个超时请求，native 改为后台线程执行，避免阻塞 UI 主线程触发应用冻屏告警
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

  build() {
    Column() {
      Row() {
        Text('‹').fontSize(26).fontColor($r('app.color.font_primary'))
          .width(44).height(44).textAlign(TextAlign.Center)
          .onClick((): void => { router.back(); })
        Text('磁力引擎').fontSize(20).fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.font_primary'))
        Blank()
        Text('网络检测').fontSize(14).fontColor($r('app.color.brand'))
          .onClick((): void => { this.runNetCheck(); })
          .padding({ left: 8, right: 8 })
      }.width('100%').height(52).padding({ left: 8, right: 16 })

      Scroll() {
        Column() {
          if (this.showPlayer) {
            Column() {
              XComponent({ id: 'magnet_video', type: XComponentType.SURFACE, controller: this.xComponentController })
                .onLoad((): void => { this.surfaceId = this.xComponentController.getXComponentSurfaceId(); })
                .width('100%').height(220)
                .backgroundColor('#000000')
              if (this.buffering) {
                Text('缓冲中，正在顺序下载分片…').fontSize(13).fontColor($r('app.color.font_secondary'))
              }
              if (this.playerError.length > 0) {
                Text(this.playerError).fontSize(13).fontColor($r('app.color.warning'))
              }
              Text(this.playingTitle).fontSize(14).fontColor($r('app.color.font_primary'))
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
              Row() {
                Button(this.isPlaying ? '暂停' : '播放').fontSize(13)
                  .onClick((): void => {
                    if (this.isPlaying) this.player.pause(); else this.player.play();
                  })
                Slider({ value: this.currentTimeMs, min: 0, max: Math.max(1, this.durationMs), step: 1 })
                  .layoutWeight(1).margin({ left: 12, right: 12 })
                  .onChange((value: number, mode: SliderChangeMode): void => {
                    if (mode === SliderChangeMode.End) {
                      this.player.seek(value, (ms: number): void => {
                        this.manager.setSeekWindow(this.activeTaskId, this.activeFileIdx, ms);
                      });
                    }
                  })
                Button('关闭').fontSize(13).onClick((): void => { this.closePlayer(); })
              }.width('100%').margin({ top: 8 })
            }.width('100%').padding(12)
            .backgroundColor($r('app.color.comp_background_card'))
            .borderRadius(12).margin({ bottom: 12 })
          }

          Text('输入磁力链接').fontSize(13).fontColor($r('app.color.font_secondary'))
          Row() {
            TextInput({ text: this.magnetInput, placeholder: 'magnet:?xt=urn:btih:…（或留空读取剪贴板）' })
              .layoutWeight(1).fontSize(14)
              .onChange((v: string): void => { this.magnetInput = v; })
            Button('添加').margin({ left: 8 })
              .onClick((): void => { this.addMagnet(this.magnetInput); })
          }.width('100%').margin({ top: 6 })
          Row() {
            Button('剪贴板粘贴').fontSize(13).onClick((): void => { this.addMagnet(''); })
            Button('选择 .torrent 文件').fontSize(13).margin({ left: 8 })
              .onClick((): void => { this.pickTorrentFile(); })
          }.width('100%').margin({ top: 8, bottom: 12 })

          Text('任务列表（' + this.taskList().length + '）').fontSize(14).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.font_primary'))
          ForEach(this.taskList(), (task: MagnetTaskState): void => {
            Column() {
              Row() {
                Column() {
                  Text(task.name.length > 0 ? task.name : task.infoHash.slice(0, 16) + '…')
                    .fontSize(14).fontColor($r('app.color.font_primary'))
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(this.stateLabel(task) + ' · ↓' + this.formatSize(task.downRate) + '/s · '
                    + 'Peers ' + task.peers + ' · Seeds ' + task.seeds)
                    .fontSize(12).fontColor($r('app.color.font_secondary')).margin({ top: 3 })
                  if (task.lastErr.length > 0) {
                    Text(task.lastErr).fontSize(11).fontColor($r('app.color.warning'))
                      .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                }.layoutWeight(1)
                Button(this.selectedTaskId === task.id ? '已选中' : '选择').fontSize(12)
                  .onClick((): void => {
                    if (this.selectedTaskId === task.id) return;
                    this.selectedTaskId = task.id;
                    this.refreshFiles(task.id);
                  })
              }.width('100%')

              if (this.selectedTaskId === task.id) {
                Row() {
                  Button(task.paused ? '继续' : '暂停').fontSize(12)
                    .onClick((): void => {
                      if (task.paused) this.manager.resume(task.id); else this.manager.pause(task.id);
                    })
                  Button('边下边播').fontSize(12).margin({ left: 8 })
                    .onClick((): void => { this.playSelected(); })
                  Button('移除任务').fontSize(12).margin({ left: 8 })
                    .onClick((): void => {
                      this.closePlayer();
                      this.manager.remove(task.id, false);
                      this.selectedTaskId = -1;
                    })
                  Button('保存进度').fontSize(12).margin({ left: 8 })
                    .onClick((): void => { this.manager.saveResume(task.id); })
                }.width('100%').margin({ top: 10 })

                if (this.fileResult.hasMeta) {
                  Text('文件列表（点击选中用于播放）').fontSize(12)
                    .fontColor($r('app.color.font_secondary')).margin({ top: 10 })
                  ForEach(this.fileResult.files, (f: MagnetFileItem): void => {
                    Row() {
                      Text(f.path).fontSize(12).fontColor($r('app.color.font_primary'))
                        .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(this.formatSize(f.size)).fontSize(12)
                        .fontColor($r('app.color.font_secondary')).margin({ left: 8 })
                    }.width('100%').padding({ top: 6, bottom: 6 })
                    .onClick((): void => {
                      const next: Set<number> = new Set<number>(this.selectedFiles);
                      next.clear();
                      next.add(f.index);
                      this.selectedFiles = next;
                    })
                  })
                } else {
                  Text('正在通过 DHT / Tracker 获取元数据，冷门种子可能长时间无 peer…')
                    .fontSize(12).fontColor($r('app.color.font_secondary')).margin({ top: 8 })
                }
              }
            }.width('100%').padding(12).margin({ top: 8 })
            .backgroundColor($r('app.color.comp_background_card')).borderRadius(12)
          // MagnetTaskState 为普通接口（非 @Observed），ForEach 必须让 key 随状态变化，
          // 否则 ArkUI 复用旧 item 组件，卡片会冻结在首次渲染的「获取元数据…」
          }, (task: MagnetTaskState): string =>
            String(task.id) + ':' + (task.hasMeta ? 1 : 0) + ':' + (task.paused ? 1 : 0)
            + ':' + task.peers + ':' + task.seeds
            + ':' + Math.floor(task.done * 100 / Math.max(1, task.total)) + ':' + task.lastErr.length)

          if (this.taskList().length === 0) {
            Text('暂无任务。输入磁力链接或选择 .torrent 文件开始。')
              .fontSize(13).fontColor($r('app.color.font_secondary'))
              .margin({ top: 24 })
          }

          Row() {
            Button('网络检测').fontSize(12).onClick((): void => { this.runNetCheck(); })
            Button('导出诊断日志').fontSize(12).margin({ left: 12 }).onClick((): void => { this.runExportLog(); })
          }.margin({ top: 16 })
          if (this.diagText.length > 0) {
            Text(this.diagText).fontSize(11).fontColor($r('app.color.font_secondary'))
              .fontFamily('monospace').margin({ top: 8 }).width('100%')
          }
          Text('免责声明：本功能仅为本地 BT 协议解析与播放工具，不提供任何资源索引、搜索或推荐；'
            + '请仅对拥有合法授权的内容使用，并遵守所在地区法律法规。')
            .fontSize(11).fontColor($r('app.color.font_secondary'))
            .margin({ top: 20, bottom: 24 }).width('100%')
        }.width('100%').padding({ left: 16, right: 16 })
      }.layoutWeight(1)
    }.width('100%').height('100%')
    .backgroundColor($r('app.color.background_secondary'))
  }
}
