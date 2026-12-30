/**
 * 设置 - 备份还原面板
 * 直接嵌入设置页的「备份还原」Tab，不额外套一层入口。
 */
import { promptAction, UIContext, ComponentContent } from '@kit.ArkUI';
import { picker } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { readRuleTextFromUri, writeRuleTextToUri } from '../api/GuardRuleStore';
import { BackupService, BackupFileInfo, BackupRestoreProgress, BackupStatus, BackupTarget, BackupWebDavConfig, RestoreProgressCallback, WebDavBackupConfig } from '../utils/BackupService';
import { Palette } from '../utils/ThemeManager';
import { formatError } from '../utils/HttpUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { GlassScene, materialFor } from '../utils/MaterialSpec';
import { ArrayDataSource } from './ListDataSource';
import { BottomSheet } from './BottomSheet';

function pad2(n: number): string { return n < 10 ? '0' + n : String(n); }

function formatBackupTime(ms: number): string {
  if (ms <= 0) return '旧版备份';
  const d: Date = new Date(ms);
  return String(d.getFullYear()) + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate()) +
    ' ' + pad2(d.getHours()) + ':' + pad2(d.getMinutes()) + ':' + pad2(d.getSeconds());
}

/** 恢复进度弹窗参数：每次回调通过 ComponentContent.update 刷新 */
class RestoreProgressDialogParams {
  title: string = '正在恢复备份';
  detail: string = '';
  done: number = 0;
  total: number = 1;
  controller: promptAction.DialogController;

  constructor(controller: promptAction.DialogController) {
    this.controller = controller;
  }
}

@Builder
function RestoreProgressDialogContent(params: RestoreProgressDialogParams): void {
  Column({ space: 12 }) {
    Text(params.title)
      .fontSize(18)
      .fontWeight(FontWeight.Bold)
      .fontColor($r('app.color.font_primary'))
      .width('100%')
      .textAlign(TextAlign.Start)
    Text(params.detail)
      .fontSize(14)
      .fontColor($r('app.color.font_secondary'))
      .maxLines(2)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .width('100%')
    Row({ space: 10 }) {
      Progress({ value: params.done, total: params.total > 0 ? params.total : 1, type: ProgressType.Linear })
        .layoutWeight(1).height(8).color($r('app.color.brand'))
      Text(params.total > 0 ? Math.floor(params.done * 100 / params.total) + '%' : '')
        .fontSize(13).fontColor($r('app.color.font_secondary'))
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }
  .width('100%')
  .padding(22)
  .backgroundColor($r('app.color.comp_background_card'))
  .borderRadius(20)
  .alignItems(HorizontalAlign.Start)
}

@Component
export struct BackupRestorePanel {
  // 恢复完成后由宿主（设置页）触发：弹线路选择并自动检测
  onRestored: () => void = () => {};
  @StorageProp('isDarkMode') isDark: boolean = true;
  @State wdUrl: string = '';
  @State wdUser: string = '';
  @State wdPassword: string = '';
  @State wdDir: string = '';
  @State status: BackupStatus = {
    scheduleEnabled: false, intervalHours: 24, hour: -1,
    exitEnabled: false, target: 'local', lastBackupAt: 0
  };
  @State localFiles: BackupFileInfo[] = [];
  @State webdavFiles: BackupFileInfo[] = [];
  @State busy: string = '';
  @State restoreTotal: number = 0;
  @State restoreDone: number = 0;
  @State restoreFiles: number = 0;
  @State restoreLegacy: boolean = false;

  @State showFileDialog: boolean = false;
  @State fileDialogWebDav: boolean = false;
  private fileDS: ArrayDataSource<BackupFileInfo> =
    new ArrayDataSource<BackupFileInfo>((): BackupFileInfo => ({ name: '', path: '', size: 0, createdAt: 0 }));
  private readonly intervalOptions: number[] = [6, 12, 24, 48, 72];
  private readonly targetOptions: string[] = ['local', 'webdav', 'both'];
  private restoreDlgController: promptAction.DialogController | null = null;
  private restoreDlgContent: ComponentContent<RestoreProgressDialogParams> | null = null;
  private restoreDlgParams: RestoreProgressDialogParams | null = null;

  aboutToAppear(): void {
    this.reload().catch((): void => {});
  }

  aboutToDisappear(): void {
    this.closeRestoreDialog();
  }

  /** 恢复进度用独立浮层弹窗，避免长页面底部的静态进度条不在可视区 */
  private openRestoreDialog(initial: string): void {
    this.closeRestoreDialog();
    try {
      const ui: UIContext = this.getUIContext();
      const controller: promptAction.DialogController = new promptAction.DialogController();
      const params: RestoreProgressDialogParams = new RestoreProgressDialogParams(controller);
      params.title = '正在恢复备份';
      params.detail = initial;
      const content: ComponentContent<RestoreProgressDialogParams> =
        new ComponentContent<RestoreProgressDialogParams>(ui, wrapBuilder(RestoreProgressDialogContent), params);
      ui.getPromptAction().openCustomDialogWithController(content, controller, { autoCancel: false })
        .catch((_e: Error): void => {});
      this.restoreDlgController = controller;
      this.restoreDlgContent = content;
      this.restoreDlgParams = params;
    } catch (e) {
      hilog.warn(0x0001, 'BackupRestorePanel', 'open restore dialog failed: %{public}s', String(e));
    }
  }

  private updateRestoreDialog(detail: string, done: number, total: number): void {
    const params: RestoreProgressDialogParams | null = this.restoreDlgParams;
    const content: ComponentContent<RestoreProgressDialogParams> | null = this.restoreDlgContent;
    if (params === null || content === null) return;
    params.detail = detail;
    params.done = done;
    params.total = total;
    try { content.update(params); } catch (_e) {}
  }

  private closeRestoreDialog(): void {
    const controller: promptAction.DialogController | null = this.restoreDlgController;
    const content: ComponentContent<RestoreProgressDialogParams> | null = this.restoreDlgContent;
    this.restoreDlgController = null;
    this.restoreDlgContent = null;
    this.restoreDlgParams = null;
    if (controller !== null) {
      try { controller.close(); } catch (_e) {}
    }
    if (content !== null) {
      try { content.dispose(); } catch (_e) {}
    }
  }

  private toast(msg: string): void {
    try { promptAction.showToast({ message: msg, duration: 2000 }); } catch (_e) {}
  }

  private buildMenuElements(options: string[], current: string, onSelect: (index: number) => void): MenuElement[] {
    const list: MenuElement[] = [];
    for (let i = 0; i < options.length; i++) {
      const idx: number = i;
      list.push({
        value: options[i] + (options[i] === current ? ' ✓' : ''),
        action: (): void => { onSelect(idx); }
      } as MenuElement);
    }
    return list;
  }

  private async reload(): Promise<void> {
    const cfg: BackupWebDavConfig = await BackupService.getBackupWebDavConfig();
    this.wdUrl = cfg.url;
    this.wdUser = cfg.user;
    this.wdPassword = cfg.password;
    this.wdDir = cfg.remoteDir;
    this.status = await BackupService.getBackupStatus();
    await this.loadLocalFiles();
    await this.loadWebDavFiles(true);
    hilog.info(0x0001, 'BackupRestorePanel', 'loaded local=%{public}d webdav=%{public}d', this.localFiles.length, this.webdavFiles.length);
  }

  private async loadLocalFiles(): Promise<void> {
    try {
      this.localFiles = await BackupService.listLocalBackups();
    } catch (e) {
      this.toast('读取本地备份失败：' + formatError(e));
    }
  }

  private config(): WebDavBackupConfig {
    return { url: this.wdUrl, user: this.wdUser, password: this.wdPassword };
  }

  private async saveWebDavConfig(): Promise<void> {
    this.wdDir = this.wdDir.trim() || 'hmtvbox';
    await BackupService.setBackupWebDavConfig({
      url: this.wdUrl, user: this.wdUser, password: this.wdPassword, remoteDir: this.wdDir
    });
    await BackupService.ensureBackupWebDavDir(this.config());
    this.toast('备份 WebDAV 设置已保存');
  }

  private async loadWebDavFiles(silent: boolean = false): Promise<void> {
    if (this.wdUrl.trim().length === 0) {
      if (!silent) { this.toast('请先填写备份 WebDAV 地址'); }
      return;
    }
    if (!silent) {
      this.busy = '正在读取 WebDAV 备份列表';
      await this.saveWebDavConfig();
    }
    try {
      this.webdavFiles = await BackupService.listWebDavBackups(this.config());
      if (!silent) { this.toast('已读取 ' + this.webdavFiles.length + ' 个远端备份'); }
    } catch (e) {
      if (!silent) { this.toast('读取 WebDAV 备份失败：' + formatError(e)); }
    } finally {
      if (!silent) { this.busy = ''; }
    }
  }

  private async doLocalBackup(): Promise<void> {
    this.busy = '正在本地备份';
    try {
      const path: string = await BackupService.backupToLocal();
      await this.loadLocalFiles();
      this.toast('本地备份完成：' + path.substring(path.lastIndexOf('/') + 1));
    } catch (e) {
      this.toast('本地备份失败：' + formatError(e));
    } finally {
      this.busy = '';
    }
  }

  private async doWebDavBackup(): Promise<void> {
    this.busy = '正在上传 WebDAV 备份';
    try {
      await this.saveWebDavConfig();
      await BackupService.backupToWebDav(this.config());
      await this.loadWebDavFiles();
      this.toast('WebDAV 备份完成');
    } catch (e) {
      this.toast('WebDAV 备份失败：' + formatError(e));
    } finally {
      this.busy = '';
    }
  }

  private openLocalDialog(): void {
    if (this.localFiles.length === 0) { this.toast('暂无本地备份'); return; }
    this.fileDialogWebDav = false;
    this.fileDS.setData(this.localFiles);
    this.showFileDialog = true;
  }

  private async openWebDavDialog(): Promise<void> {
    await this.loadWebDavFiles();
    this.fileDialogWebDav = true;
    this.fileDS.setData(this.webdavFiles);
    this.showFileDialog = true;
  }

  private restoreSelected(file: BackupFileInfo): void {
    this.showFileDialog = false;
    if (this.fileDialogWebDav) { this.restoreWebDav(file); } else { this.restoreLocal(file); }
  }

  private deleteSelected(file: BackupFileInfo): void {
    this.showFileDialog = false;
    if (this.fileDialogWebDav) { this.deleteWebDav(file); } else { this.deleteLocal(file); }
  }

  private downloadSelected(file: BackupFileInfo): void {
    this.downloadBackup(file, this.fileDialogWebDav);
  }

  @Builder
  BackupFileList() {
    if (this.fileDS.totalCount() === 0) {
      Text('暂无备份文件').fontSize(14).fontColor(Palette.textSecondary(this.isDark)).padding(24)
    } else {
      List() {
        LazyForEach(this.fileDS, (file: BackupFileInfo): void => {
          ListItem() {
            Column() {
              Text(formatBackupTime(file.createdAt)).fontSize(16).fontColor(Palette.textPrimary(this.isDark))
              Text(file.name).fontSize(12).fontColor(Palette.textSecondary(this.isDark))
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).margin({ top: 3 })
              Row({ space: 10 }) {
                Text('恢复').fontSize(14).fontColor($r('app.color.font_on_brand')).backgroundColor(Palette.accentFill())
                  .padding({ left: 14, right: 14, top: 6, bottom: 6 }).borderRadius(16).height(36)
                  .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
                  .accessibilityDescription('恢复备份 ' + file.name)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                  .onClick(() => { this.restoreSelected(file); })
                Text('下载').fontSize(14).fontColor(Palette.accent())
                  .padding({ left: 14, right: 14, top: 6, bottom: 6 }).borderRadius(16).height(36)
                  .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
                  .accessibilityDescription('下载备份 ' + file.name)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                  .onClick(() => { this.downloadSelected(file); })
                Text('删除').fontSize(14).fontColor($r('app.color.danger'))
                  .padding({ left: 14, right: 14, top: 6, bottom: 6 }).borderRadius(16).height(36)
                  .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
                  .accessibilityDescription('删除备份 ' + file.name)
                  .accessibilityRole(AccessibilityRoleType.BUTTON)
                  .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
                  .onClick(() => { this.deleteSelected(file); })
              }.margin({ top: 8 })
            }
            .width('100%').alignItems(HorizontalAlign.Start)
            .padding({ left: 4, right: 4, top: 10, bottom: 10 })
            .border({ width: { bottom: 0.5 }, color: Palette.border(this.isDark) })
          }
        }, (file: BackupFileInfo): string => file.name)
      }
      .width('100%')
      .height(360)
      .scrollBar(BarState.Off)
    }
  }

  private applyRestoreProgress(p: BackupRestoreProgress): void {
    this.restoreTotal = p.total;
    this.restoreDone = p.done;
    this.restoreFiles = p.files;
    this.restoreLegacy = p.legacy;
    this.busy = '正在恢复第 ' + p.done + ' / ' + p.total + ' 项：' + p.category + ' · ' + p.label;
    this.updateRestoreDialog(this.busy, p.done, p.total);
  }

  /** 统一恢复流程：浮层弹窗展示总项数、当前类别/条目与进度条，完成后热更新配置 */
  private async runRestore(loadingText: string,
    execute: (onProgress: RestoreProgressCallback) => Promise<void>): Promise<void> {
    this.restoreTotal = 0;
    this.restoreDone = 0;
    this.restoreFiles = 0;
    this.restoreLegacy = false;
    this.busy = loadingText;
    this.openRestoreDialog(loadingText);
    try {
      await execute((p: BackupRestoreProgress): void => { this.applyRestoreProgress(p); });
      this.updateRestoreDialog('恢复完成，正在刷新设置', this.restoreTotal, this.restoreTotal);
      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 220); });
      this.closeRestoreDialog();
      this.busy = '';
      const detail: string = this.restoreFiles > 0
        ? '，含 ' + this.restoreFiles + ' 个本地源/规则文件'
        : (this.restoreLegacy ? '（旧版备份不含本地源文件）' : '，配置已热更新');
      this.toast('恢复完成：共 ' + this.restoreTotal + ' 项' + detail);
      await this.reload();
      setTimeout((): void => { this.onRestored(); }, 300);
    } catch (e) {
      this.toast('恢复失败：' + formatError(e));
    } finally {
      this.closeRestoreDialog();
      this.restoreTotal = 0;
      this.restoreDone = 0;
      this.restoreFiles = 0;
      this.restoreLegacy = false;
      this.busy = '';
    }
  }

  private async restoreLocal(file: BackupFileInfo): Promise<void> {
    await this.runRestore('正在读取本地备份', (cb: RestoreProgressCallback): Promise<void> =>
      BackupService.restoreFromLocalFile(file.name, cb));
  }

  private async restoreWebDav(file: BackupFileInfo): Promise<void> {
    await this.runRestore('正在读取 WebDAV 备份', (cb: RestoreProgressCallback): Promise<void> =>
      BackupService.restoreFromWebDavFile(file.name, this.config(), cb));
  }

  private async deleteLocal(file: BackupFileInfo): Promise<void> {
    try {
      await BackupService.deleteLocalBackup(file.name);
      await this.loadLocalFiles();
      this.fileDS.setData(this.localFiles);
      this.toast('已删除本地备份');
    } catch (e) {
      this.toast('删除失败：' + formatError(e));
    }
  }

  private async deleteWebDav(file: BackupFileInfo): Promise<void> {
    try {
      await BackupService.deleteWebDavBackup(file.name, this.config());
      await this.loadWebDavFiles();
      this.fileDS.setData(this.webdavFiles);
      this.toast('已删除 WebDAV 备份');
    } catch (e) {
      this.toast('删除失败：' + formatError(e));
    }
  }

  /** 将本地或 WebDAV 备份导出到用户选择的文件位置 */
  private async downloadBackup(file: BackupFileInfo, fromWebDav: boolean): Promise<void> {
    this.busy = '正在导出备份';
    try {
      const text: string = fromWebDav
        ? await BackupService.readWebDavBackup(file.name, this.config())
        : await BackupService.readLocalBackup(file.name);
      const ctx = getContext(this) as common.UIAbilityContext;
      const dp = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSaveOptions();
      opt.newFileNames = [file.name];
      const uris: string[] = await dp.save(opt);
      if (uris.length === 0) return;
      const ok: boolean = writeRuleTextToUri(uris[0], text);
      this.toast(ok ? '备份已保存到所选位置' : '备份保存失败');
    } catch (e) {
      this.toast('导出备份失败：' + formatError(e));
    } finally {
      this.busy = '';
    }
  }

  /** 从用户选择的本地 JSON 备份文件恢复 */
  private async restoreFromPickedFile(): Promise<void> {
    this.busy = '正在读取本地备份文件';
    let text: string = '';
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const dp = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.fileSuffixFilters = ['.json'];
      const uris: string[] = await dp.select(opt);
      if (uris.length === 0) return;
      text = readRuleTextFromUri(uris[0]);
      if (text.length === 0) {
        this.toast('文件读取失败或内容为空');
        return;
      }
    } catch (e) {
      this.toast('恢复失败：' + formatError(e));
      return;
    } finally {
      this.busy = '';
    }
    await this.runRestore('正在恢复本地备份文件', (cb: RestoreProgressCallback): Promise<void> =>
      BackupService.importBackup(text, cb));
  }

  private cycleInterval(): void {
    const idx: number = this.intervalOptions.indexOf(this.status.intervalHours);
    this.status = { scheduleEnabled: this.status.scheduleEnabled, intervalHours: this.intervalOptions[(idx + 1) % this.intervalOptions.length], hour: this.status.hour, exitEnabled: this.status.exitEnabled, target: this.status.target, lastBackupAt: this.status.lastBackupAt };
    BackupService.setSchedule(this.status.scheduleEnabled, this.status.intervalHours).catch((): void => {});
  }

  private cycleTarget(): void {
    const idx: number = this.targetOptions.indexOf(this.status.target);
    this.status = { scheduleEnabled: this.status.scheduleEnabled, intervalHours: this.status.intervalHours, hour: this.status.hour, exitEnabled: this.status.exitEnabled, target: this.targetOptions[(idx + 1) % this.targetOptions.length], lastBackupAt: this.status.lastBackupAt };
    BackupService.setBackupTarget(this.status.target as 'webdav' | 'local' | 'both').catch((): void => {});
  }

  @Builder
  SectionTitle(text: string) {
    Text(text)
      .fontSize(14)
      .fontColor(Palette.textSecondary(this.isDark))
      .fontWeight(FontWeight.Medium)
      .width('100%')
      .textAlign(TextAlign.Center)
      .margin({ top: 14, bottom: 8 })
  }

  build() {
    Column() {
      this.SectionTitle('备份设置')
      Column() {
        Row() {
          Column() {
            Text('定时备份').fontSize(16).fontColor(Palette.textPrimary(this.isDark))
            Text('按间隔自动备份线路/历史/收藏/设置').fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 3 })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Toggle({ type: ToggleType.Switch, isOn: this.status.scheduleEnabled })
            .systemMaterial(materialFor(GlassScene.FLOATING_PILL))
            .selectedColor(Palette.accentFill())
            .switchPointColor($r('app.color.font_on_brand'))
            .accessibilityDescription('定时备份，当前' + (this.status.scheduleEnabled ? '已开启' : '已关闭'))
            .onChange((v: boolean): void => {
              this.status = { scheduleEnabled: v, intervalHours: this.status.intervalHours, hour: this.status.hour, exitEnabled: this.status.exitEnabled, target: this.status.target, lastBackupAt: this.status.lastBackupAt };
              BackupService.setSchedule(v, this.status.intervalHours).catch((): void => {});
            })
        }
        .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })

        Row() {
          Column() {
            Text('备份时间').fontSize(16).fontColor(Palette.textPrimary(this.isDark))
            Text('距上次备份达到该时长后自动执行').fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 3 })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Row() {
            Text(this.status.intervalHours + '小时').fontSize(14).fontColor(Palette.textPrimary(this.isDark))
            SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(14)
              .fontColor([Palette.textSecondary(this.isDark)]).margin({ left: 6 })
          }
          .padding({ left: 14, right: 14, top: 7, bottom: 7 })
          .backgroundColor($r('app.color.comp_background_chip')).borderRadius(16)
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
          .accessibilityDescription('备份时间，当前' + this.status.intervalHours + '小时')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .bindMenu(this.buildMenuElements(
            this.intervalOptions.map((h: number): string => h + '小时'),
            this.status.intervalHours + '小时',
            (idx: number): void => {
              const hours: number = this.intervalOptions[idx];
              this.status = { scheduleEnabled: this.status.scheduleEnabled, intervalHours: hours, hour: this.status.hour, exitEnabled: this.status.exitEnabled, target: this.status.target, lastBackupAt: this.status.lastBackupAt };
              BackupService.setSchedule(this.status.scheduleEnabled, hours).catch((): void => {});
            }
          ), { systemMaterial: materialFor(GlassScene.POPUP_MENU) })
        }
        .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })

        Row() {
          Column() {
            Text('备份目标').fontSize(16).fontColor(Palette.textPrimary(this.isDark))
            Text('定时与退出备份共用').fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 3 })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Row() {
            Text(this.status.target === 'local' ? '本地' : this.status.target === 'webdav' ? 'WebDAV' : '本地+WebDAV').fontSize(14).fontColor(Palette.textPrimary(this.isDark))
            SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(14)
              .fontColor([Palette.textSecondary(this.isDark)]).margin({ left: 6 })
          }
          .padding({ left: 14, right: 14, top: 7, bottom: 7 })
          .backgroundColor($r('app.color.comp_background_chip')).borderRadius(16)
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
          .accessibilityDescription('备份目标，当前' + (this.status.target === 'local' ? '本地' : this.status.target === 'webdav' ? 'WebDAV' : '本地+WebDAV'))
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .bindMenu(this.buildMenuElements(
            ['本地', 'WebDAV', '本地+WebDAV'],
            this.status.target === 'local' ? '本地' : this.status.target === 'webdav' ? 'WebDAV' : '本地+WebDAV',
            (idx: number): void => {
              const target: BackupTarget = (['local', 'webdav', 'both'] as BackupTarget[])[idx];
              this.status = { scheduleEnabled: this.status.scheduleEnabled, intervalHours: this.status.intervalHours, hour: this.status.hour, exitEnabled: this.status.exitEnabled, target: target, lastBackupAt: this.status.lastBackupAt };
              BackupService.setBackupTarget(target).catch((): void => {});
            }
          ), { systemMaterial: materialFor(GlassScene.POPUP_MENU) })
        }
        .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })

        Row() {
          Column() {
            Text('退出应用时备份').fontSize(16).fontColor(Palette.textPrimary(this.isDark))
            Text('退出前自动备份一次，短时间不重复').fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 3 })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Toggle({ type: ToggleType.Switch, isOn: this.status.exitEnabled })
            .systemMaterial(materialFor(GlassScene.FLOATING_PILL))
            .selectedColor(Palette.accentFill())
            .switchPointColor($r('app.color.font_on_brand'))
            .accessibilityDescription('退出应用时备份，当前' + (this.status.exitEnabled ? '已开启' : '已关闭'))
            .onChange((v: boolean): void => {
              this.status = { scheduleEnabled: this.status.scheduleEnabled, intervalHours: this.status.intervalHours, hour: this.status.hour, exitEnabled: v, target: this.status.target, lastBackupAt: this.status.lastBackupAt };
              BackupService.setBackupOnExit(v).catch((): void => {});
            })
        }
        .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
      }
      .width('calc(100% - 40vp)').margin({ left: 20, right: 20 })
      .backgroundColor(Palette.surface(this.isDark)).borderRadius(16)

      this.SectionTitle('本地备份')
      Column() {
        Row() {
          Column() {
            Text('本地备份').fontSize(16).fontColor(Palette.textPrimary(this.isDark))
            Text('生成带时间戳的备份，不覆盖旧备份').fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 3 })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Text('备份').fontSize(14).fontColor(Palette.accent())
        }
        .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .accessibilityDescription('本地备份')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { this.doLocalBackup(); })

        Row() {
          Column() {
            Text('本地还原').fontSize(16).fontColor(Palette.textPrimary(this.isDark))
            Text('从备份列表选择，可删除指定备份').fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 3 })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Text(this.localFiles.length + '个备份').fontSize(14).fontColor(Palette.accent())
        }
        .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .accessibilityDescription('本地还原')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { this.openLocalDialog(); })

        Row() {
          Column() {
            Text('从本地文件恢复').fontSize(16).fontColor(Palette.textPrimary(this.isDark))
            Text('浏览并选择本机 .json 备份文件恢复').fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 3 })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16)
            .fontColor([Palette.textSecondary(this.isDark)])
        }
        .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .accessibilityDescription('从本地文件恢复')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { this.restoreFromPickedFile(); })
      }
      .width('calc(100% - 40vp)').margin({ left: 20, right: 20 })
      .backgroundColor(Palette.surface(this.isDark)).borderRadius(16)

      this.SectionTitle('备份专用 WebDAV')
      Column() {
        TextInput({ text: this.wdUrl, placeholder: 'https://dav.example.com/remote.php/dav/files/user' })
          .fontSize(14).fontColor(Palette.textPrimary(this.isDark))
          .onChange((v: string): void => { this.wdUrl = v; })
        TextInput({ text: this.wdUser, placeholder: '账号' })
          .fontSize(14).fontColor(Palette.textPrimary(this.isDark)).margin({ top: 8 })
          .onChange((v: string): void => { this.wdUser = v; })
        TextInput({ text: this.wdPassword, placeholder: '密码' })
          .type(InputType.Password)
          .fontSize(14).fontColor(Palette.textPrimary(this.isDark)).margin({ top: 8 })
          .onChange((v: string): void => { this.wdPassword = v; })
        TextInput({ text: this.wdDir, placeholder: '远端目录（可空，默认 hmtvbox）' })
          .fontSize(14).fontColor(Palette.textPrimary(this.isDark)).margin({ top: 8 })
          .onChange((v: string): void => { this.wdDir = v; })
        Row() {
          Text('保存设置').fontSize(14).fontColor($r('app.color.font_on_brand')).backgroundColor(Palette.accentFill())
            .padding({ left: 14, right: 14, top: 7, bottom: 7 }).borderRadius(16).height(36)
            .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
            .accessibilityDescription('保存 WebDAV 设置')
            .accessibilityRole(AccessibilityRoleType.BUTTON)
            .onClick(() => { this.saveWebDavConfig().catch((): void => {}); })
        }.margin({ top: 12 })
      }
      .width('calc(100% - 40vp)').padding(16).margin({ left: 20, right: 20 })
      .backgroundColor(Palette.surface(this.isDark)).borderRadius(16)

      Column() {
        Row() {
          Column() {
            Text('WebDAV 备份').fontSize(16).fontColor(Palette.textPrimary(this.isDark))
            Text('上传到备份专用 WebDAV，带时间戳').fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 3 })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Text('备份').fontSize(14).fontColor(Palette.accent())
        }
        .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .accessibilityDescription('WebDAV 备份')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { this.doWebDavBackup(); })

        Row() {
          Column() {
            Text('WebDAV 还原').fontSize(16).fontColor(Palette.textPrimary(this.isDark))
            Text('从远端列表选择，可删除指定备份').fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 3 })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Text(this.webdavFiles.length + '个备份').fontSize(14).fontColor(Palette.accent())
        }
        .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .accessibilityDescription('WebDAV 还原')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => { this.openWebDavDialog(); })
      }
      .width('calc(100% - 40vp)').margin({ left: 20, top: 8, right: 20, bottom: 24 })
      .backgroundColor(Palette.surface(this.isDark)).borderRadius(16)

      if (this.busy.length > 0) {
        Column() {
          Text(this.busy).fontSize(14).fontColor(Palette.textPrimary(this.isDark))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.restoreTotal > 0) {
            Progress({ value: this.restoreDone, total: this.restoreTotal, type: ProgressType.Linear })
              .width('100%').height(6).margin({ top: 8 })
              .color(Palette.accent())
          }
        }
        .width('calc(100% - 40vp)').padding({ left: 20, right: 20, top: 4, bottom: 16 })
        .alignItems(HorizontalAlign.Start)
      }

      if (this.showFileDialog) {
        BottomSheet({
          show: true,
          title: this.fileDialogWebDav ? '选择 WebDAV 备份恢复' : '选择本地备份恢复',
          sheetHeight: 480,
          onClose: () => { this.showFileDialog = false; }
        }) {
          this.BackupFileList()
        }
      }
    }
    .width('100%')
  }
}
