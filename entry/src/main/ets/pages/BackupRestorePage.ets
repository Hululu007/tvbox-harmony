/**
 * 设置 - 备份还原页
 * 本地 / WebDAV 备份均带时间戳，多版本保留；还原时选择备份并支持删除。
 * WebDAV 使用备份专用配置，不与 Cookie/网盘配置共用。
 */
import { router, promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { BackupService, BackupFileInfo, BackupStatus, BackupWebDavConfig, WebDavBackupConfig } from '../utils/BackupService';
import { Palette } from '../utils/ThemeManager';
import { formatError } from '../utils/HttpUtil';

function pad2(n: number): string { return n < 10 ? '0' + n : String(n); }

function formatBackupTime(ms: number): string {
  if (ms <= 0) return '旧版备份';
  const d: Date = new Date(ms);
  return String(d.getFullYear()) + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate()) +
    ' ' + pad2(d.getHours()) + ':' + pad2(d.getMinutes()) + ':' + pad2(d.getSeconds());
}

function formatSize(size: number): string {
  if (size <= 0) return '';
  if (size < 1024) return size + ' B';
  if (size < 1024 * 1024) return (size / 1024).toFixed(1) + ' KB';
  return (size / 1024 / 1024).toFixed(1) + ' MB';
}

@CustomDialog
struct BackupFileDialog {
  controller: CustomDialogController;
  title: string = '';
  files: BackupFileInfo[] = [];
  onRestore: (file: BackupFileInfo) => void = (): void => {};
  onDelete: (file: BackupFileInfo) => void = (): void => {};

  build() {
    Column() {
      Row() {
        Text(this.title).fontSize(17).fontWeight(FontWeight.Bold).fontColor(Palette.textPrimary(true))
        Blank()
        Text('关闭').fontSize(14).fontColor(Palette.accent())
          .onClick(() => { this.controller.close(); })
      }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 10 })

      if (this.files.length === 0) {
        Text('暂无备份文件').fontSize(14).fontColor(Palette.textSecondary(true)).padding(24)
      } else {
        List() {
          ForEach(this.files, (file: BackupFileInfo): void => {
            ListItem() {
              Column() {
                Text(formatBackupTime(file.createdAt)).fontSize(15).fontColor(Palette.textPrimary(true))
                Text(file.name).fontSize(12).fontColor(Palette.textSecondary(true))
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).margin({ top: 3 })
                Row() {
                  Text('恢复').fontSize(13).fontColor('#FFFFFF').backgroundColor(Palette.accent())
                    .padding({ left: 14, right: 14, top: 6, bottom: 6 }).borderRadius(14)
                    .onClick(() => { this.controller.close(); this.onRestore(file); })
                  Text('删除').fontSize(13).fontColor('#E53935')
                    .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                    .onClick(() => { this.onDelete(file); })
                }.margin({ top: 8 })
              }
              .width('100%').alignItems(HorizontalAlign.Start)
              .padding({ left: 16, right: 16, top: 10, bottom: 10 })
              .border({ width: { bottom: 0.5 }, color: '#33000000' })
            }
          }, (file: BackupFileInfo): string => file.name)
        }.height('60%')
      }
    }
    .width('100%')
    .backgroundColor('#FFFFFF')
    .borderRadius(16)
    .padding({ bottom: 12 })
  }
}

@Entry
@Component
struct BackupRestorePage {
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

  private dialogFiles: BackupFileInfo[] = [];
  private dialogTitle: string = '';
  private dialogMode: 'local' | 'webdav' = 'local';
  private localDialog: CustomDialogController | null = null;
  private webDavDialog: CustomDialogController | null = null;
  private readonly intervalOptions: number[] = [6, 12, 24, 48, 72];
  private readonly targetOptions: string[] = ['local', 'webdav', 'both'];

  aboutToAppear(): void {
    this.localDialog = new CustomDialogController({
      builder: BackupFileDialog({
        title: '选择本地备份恢复',
        files: this.dialogFiles,
        onRestore: (file: BackupFileInfo): void => { this.restoreLocal(file); },
        onDelete: (file: BackupFileInfo): void => { this.deleteLocal(file); }
      }),
      customStyle: true,
      alignment: DialogAlignment.Center
    });
    this.webDavDialog = new CustomDialogController({
      builder: BackupFileDialog({
        title: '选择 WebDAV 备份恢复',
        files: this.dialogFiles,
        onRestore: (file: BackupFileInfo): void => { this.restoreWebDav(file); },
        onDelete: (file: BackupFileInfo): void => { this.deleteWebDav(file); }
      }),
      customStyle: true,
      alignment: DialogAlignment.Center
    });
    this.reload().catch((): void => {});
  }

  private toast(msg: string): void {
    try { promptAction.showToast({ message: msg, duration: 2000 }); } catch (_e) {}
  }

  private async reload(): Promise<void> {
    const cfg: BackupWebDavConfig = await BackupService.getBackupWebDavConfig();
    this.wdUrl = cfg.url;
    this.wdUser = cfg.user;
    this.wdPassword = cfg.password;
    this.wdDir = cfg.remoteDir;
    this.status = await BackupService.getBackupStatus();
    await this.loadLocalFiles();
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
    await BackupService.setBackupWebDavConfig({
      url: this.wdUrl, user: this.wdUser, password: this.wdPassword, remoteDir: this.wdDir
    });
    this.toast('备份 WebDAV 设置已保存');
  }

  private async loadWebDavFiles(): Promise<void> {
    if (this.wdUrl.trim().length === 0) {
      this.toast('请先填写备份 WebDAV 地址');
      return;
    }
    this.busy = '正在读取 WebDAV 备份列表';
    try {
      await this.saveWebDavConfig();
      this.webdavFiles = await BackupService.listWebDavBackups(this.config());
      this.toast('已读取 ' + this.webdavFiles.length + ' 个远端备份');
    } catch (e) {
      this.toast('读取 WebDAV 备份失败：' + formatError(e));
    } finally {
      this.busy = '';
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
    this.dialogMode = 'local';
    this.dialogTitle = '选择本地备份恢复';
    this.dialogFiles.splice(0, this.dialogFiles.length, ...this.localFiles);
    if (this.localDialog !== null) this.localDialog.open();
  }

  private openWebDavDialog(): void {
    this.dialogMode = 'webdav';
    this.dialogTitle = '选择 WebDAV 备份恢复';
    this.dialogFiles.splice(0, this.dialogFiles.length, ...this.webdavFiles);
    if (this.webDavDialog !== null) this.webDavDialog.open();
  }

  private async restoreLocal(file: BackupFileInfo): Promise<void> {
    this.busy = '正在恢复本地备份';
    try {
      await BackupService.restoreFromLocalFile(file.name);
      this.toast('恢复完成，请重启应用');
    } catch (e) {
      this.toast('恢复失败：' + formatError(e));
    } finally {
      this.busy = '';
    }
  }

  private async restoreWebDav(file: BackupFileInfo): Promise<void> {
    this.busy = '正在恢复 WebDAV 备份';
    try {
      await BackupService.restoreFromWebDavFile(file.name, this.config());
      this.toast('恢复完成，请重启应用');
    } catch (e) {
      this.toast('恢复失败：' + formatError(e));
    } finally {
      this.busy = '';
    }
  }

  private async deleteLocal(file: BackupFileInfo): Promise<void> {
    try {
      await BackupService.deleteLocalBackup(file.name);
      await this.loadLocalFiles();
      this.dialogFiles.splice(0, this.dialogFiles.length, ...this.localFiles);
      this.toast('已删除本地备份');
    } catch (e) {
      this.toast('删除失败：' + formatError(e));
    }
  }

  private async deleteWebDav(file: BackupFileInfo): Promise<void> {
    try {
      await BackupService.deleteWebDavBackup(file.name, this.config());
      await this.loadWebDavFiles();
      this.dialogFiles.splice(0, this.dialogFiles.length, ...this.webdavFiles);
      this.toast('已删除 WebDAV 备份');
    } catch (e) {
      this.toast('删除失败：' + formatError(e));
    }
  }

  private cycleInterval(): void {
    const idx: number = this.intervalOptions.indexOf(this.status.intervalHours);
    this.status.intervalHours = this.intervalOptions[(idx + 1) % this.intervalOptions.length];
    BackupService.setSchedule(this.status.scheduleEnabled, this.status.intervalHours).catch((): void => {});
  }

  private cycleTarget(): void {
    const idx: number = this.targetOptions.indexOf(this.status.target);
    this.status.target = this.targetOptions[(idx + 1) % this.targetOptions.length];
    BackupService.setBackupTarget(this.status.target as 'local' | 'webdav' | 'both').catch((): void => {});
  }

  @Builder
  SectionTitle(text: string) {
    Text(text).fontSize(13).fontColor(Palette.textSecondary(this.isDark))
      .margin({ left: 20, top: 14, bottom: 6 })
  }

  @Builder
  SimpleRow(label: string, subtitle: string, value: string, action: () => void) {
    Row() {
      Column() {
        Text(label).fontSize(15).fontColor(Palette.textPrimary(this.isDark))
        Text(subtitle).fontSize(12).fontColor(Palette.textSecondary(this.isDark)).margin({ top: 3 })
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      Text(value).fontSize(13).fontColor(Palette.accent()).onClick(action)
    }
    .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
    .onClick(action)
  }

  build() {
    Column() {
      Row() {
        Text('‹').fontSize(28).fontColor(Palette.textPrimary(this.isDark)).width(40)
          .onClick(() => { router.back(); })
        Text('备份还原').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Palette.textPrimary(this.isDark)).layoutWeight(1)
        Text('刷新').fontSize(14).fontColor(Palette.accent())
          .onClick(() => { this.reload().catch((): void => {}); })
      }
      .width('100%').height(52).padding({ left: 12, right: 16 })
      .backgroundColor(Palette.surface(this.isDark))

      Scroll() {
        Column() {
          this.SectionTitle('备份设置')
          Column() {
            this.SimpleRow('定时备份', '按间隔自动备份线路/历史/收藏/设置',
              this.status.scheduleEnabled ? '已开启' : '已关闭', () => {
                this.status.scheduleEnabled = !this.status.scheduleEnabled;
                BackupService.setSchedule(this.status.scheduleEnabled, this.status.intervalHours).catch((): void => {});
              })
            this.SimpleRow('备份间隔', '距上次备份达到该时长后自动执行',
              this.status.intervalHours + '小时', (): void => { this.cycleInterval(); })
            this.SimpleRow('自动备份目标', '定时与退出备份共用',
              this.status.target === 'local' ? '本地' : this.status.target === 'webdav' ? 'WebDAV' : '本地+WebDAV',
              (): void => { this.cycleTarget(); })
            this.SimpleRow('退出应用时备份', '退出前自动备份一次，短时间不重复',
              this.status.exitEnabled ? '已开启' : '已关闭', () => {
                this.status.exitEnabled = !this.status.exitEnabled;
                BackupService.setBackupOnExit(this.status.exitEnabled).catch((): void => {});
              })
          }
          .width('calc(100% - 40vp)').margin({ left: 20, right: 20 })
          .backgroundColor(Palette.surface(this.isDark)).borderRadius(14)

          this.SectionTitle('本地备份')
          Column() {
            this.SimpleRow('本地备份', '生成带时间戳的备份，不覆盖旧备份', '备份', (): void => { this.doLocalBackup(); })
            this.SimpleRow('本地还原', '从备份列表选择，可删除指定备份',
              this.localFiles.length + '个备份', (): void => { this.openLocalDialog(); })
          }
          .width('calc(100% - 40vp)').margin({ left: 20, right: 20 })
          .backgroundColor(Palette.surface(this.isDark)).borderRadius(14)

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
            TextInput({ text: this.wdDir, placeholder: '远端目录（可空，如 tvbox）' })
              .fontSize(14).fontColor(Palette.textPrimary(this.isDark)).margin({ top: 8 })
              .onChange((v: string): void => { this.wdDir = v; })
            Row() {
              Text('保存设置').fontSize(13).fontColor('#FFFFFF').backgroundColor(Palette.accent())
                .padding({ left: 14, right: 14, top: 7, bottom: 7 }).borderRadius(14)
                .onClick(() => { this.saveWebDavConfig().catch((): void => {}); })
              Text('读取远端列表').fontSize(13).fontColor(Palette.accent()).margin({ left: 16 })
                .onClick(() => { this.loadWebDavFiles(); })
            }.margin({ top: 12 })
          }
          .width('calc(100% - 40vp)').padding(16).margin({ left: 20, right: 20 })
          .backgroundColor(Palette.surface(this.isDark)).borderRadius(14)

          Column() {
            this.SimpleRow('WebDAV 备份', '上传到备份专用 WebDAV，带时间戳', '备份', (): void => { this.doWebDavBackup(); })
            this.SimpleRow('WebDAV 还原', '从远端列表选择，可删除指定备份',
              this.webdavFiles.length + '个备份', (): void => { this.openWebDavDialog(); })
          }
          .width('calc(100% - 40vp)').margin({ left: 20, top: 8, right: 20, bottom: 24 })
          .backgroundColor(Palette.surface(this.isDark)).borderRadius(14)
        }
        .width('100%')
      }
      .layoutWeight(1)

      if (this.busy.length > 0) {
        Text(this.busy).fontSize(13).fontColor(Palette.textSecondary(this.isDark))
          .padding({ bottom: 16 })
      }
    }
    .width('100%').height('100%')
    .backgroundColor(Palette.surface(this.isDark))
  }
}
