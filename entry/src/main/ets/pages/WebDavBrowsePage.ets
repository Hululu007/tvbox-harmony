/**
 * WebDavBrowsePage - WebDAV 目录源入口
 */
import { router } from '@kit.ArkUI';
import { promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { SafeAreaBinding } from '../utils/SafeAreaHelper';
import { Palette } from '../utils/ThemeManager';
import { NetDriveConfig, NetDriveConfigData } from '../utils/NetDriveConfig';
import { WebDavClient, WebDavFile } from '../api/pan/WebDavClient';
import { PageNav } from '../components/PageNav';
import { ArrayDataSource } from '../components/ListDataSource';

@Entry
@Component
struct WebDavBrowsePage {
  @StorageProp('isDarkMode') isDark: boolean = false;
  @State base: string = '';
  @State user: string = '';
  @State password: string = '';
  @State path: string = '/';
  @State files: WebDavFile[] = [];
  private filesDS: ArrayDataSource<WebDavFile> = new ArrayDataSource<WebDavFile>((): WebDavFile => {
    return { name: '', path: '', isDir: false, size: 0 };
  });
  @State loading: boolean = false;
  @State error: string = '';
  @State topInset: number = 38;
  @State bottomInset: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State leftInset: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightInset: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  private safeArea: SafeAreaBinding = new SafeAreaBinding();

  aboutToAppear(): void {
    this.safeArea.init(this.getUIContext().getHostContext() as common.UIAbilityContext, {
      setTop: (v: number): void => { if (v > 0) this.topInset = v; },
      setBottom: (v: number): void => { this.bottomInset = v; },
      setLeft: (v: number): void => { this.leftInset = v; },
      setRight: (v: number): void => { this.rightInset = v; }
    });
    NetDriveConfig.get().then((d: NetDriveConfigData): void => {
      this.base = d.webdavBase;
      this.user = d.webdavUser;
      this.password = d.webdavPassword;
      if (this.base.length > 0) this.browse().catch((): void => {});
    }).catch((): void => {});
  }

  private async saveConfig(): Promise<void> {
    const cfg: NetDriveConfigData = await NetDriveConfig.get();
    cfg.webdavBase = this.base;
    cfg.webdavUser = this.user;
    cfg.webdavPassword = this.password;
    await NetDriveConfig.set(cfg);
  }

  private async browse(): Promise<void> {
    this.loading = true;
    this.error = '';
    this.files = [];
    this.filesDS.setData([]);
    try {
      await this.saveConfig();
      const list: WebDavFile[] = await WebDavClient.listFiles(this.base, this.path, this.user, this.password);
      this.files = list.sort((a: WebDavFile, b: WebDavFile): number => {
        if (a.isDir !== b.isDir) return a.isDir ? -1 : 1;
        return a.name.localeCompare(b.name);
      });
      this.filesDS.setData(this.files);
    } catch (e) {
      this.error = (e as Error).message;
    }
    this.loading = false;
  }

  private async open(item: WebDavFile): Promise<void> {
    if (item.isDir) {
      this.path = item.path;
      await this.browse();
      return;
    }
    const q: string = 'base=' + encodeURIComponent(this.base)
      + '&path=' + encodeURIComponent(item.path)
      + '&user=' + encodeURIComponent(this.user)
      + '&pass=' + encodeURIComponent(this.password);
    router.pushUrl({
      url: 'pages/PlayerPage',
      params: {
        vodId: 'webdav:' + item.path,
        sourceKey: 'webdav',
        name: item.name,
        flag: 'WebDAV',
        epIndex: 0,
        epName: item.name,
        epUrl: 'webdav://browse?' + q
      }
    }).catch((e: Error): void => {
      promptAction.showToast({ message: '打开失败：' + e.message });
    });
  }

  // 统一页面转场：淡入淡出替代系统默认滑动，消除大屏切换跳切感
  pageTransition() {
    PageTransitionEnter({ type: RouteType.None, duration: 150, curve: Curve.EaseOut })
      .opacity(0)
    PageTransitionExit({ type: RouteType.None, duration: 120, curve: Curve.EaseIn })
      .opacity(0)
  }

  build() {
    Stack() {
      PageNav({ title: 'WebDAV 网盘', topInset: this.topInset, isDark: this.isDark }) {
        Column() {
          Column() {
            TextInput({ text: this.base, placeholder: 'WebDAV 地址，如 http://192.168.1.10:5005/dav' })
              .onChange((v: string): void => { this.base = v; })
              .width('100%')
            TextInput({ text: this.user, placeholder: '用户名' })
              .onChange((v: string): void => { this.user = v; })
              .width('100%').margin({ top: 8 })
            TextInput({ text: this.password, placeholder: '密码' })
              .onChange((v: string): void => { this.password = v; })
              .width('100%').margin({ top: 8 })
            Row() {
              TextInput({ text: this.path, placeholder: '路径，如 /video' })
                .onChange((v: string): void => { this.path = v; })
                .layoutWeight(1)
              Button('浏览').margin({ left: 8 }).stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => {
                this.browse().catch((): void => {});
              })
            }.width('100%').margin({ top: 8 })
            if (this.error.length > 0) {
              Text(this.error).fontSize(14).fontColor($r('app.color.danger')).margin({ top: 8 })
            }
          }
          .width('100%').padding(16)
          .backgroundColor(Palette.surface(this.isDark))

          if (this.loading) {
            Text('加载中…').fontColor(Palette.textSecondary(this.isDark)).margin({ top: 24 })
          } else if (this.files.length === 0) {
            Text('暂无文件').fontColor(Palette.textSecondary(this.isDark)).margin({ top: 24 })
          } else {
            List({ space: 2 }) {
              LazyForEach(this.filesDS, (item: WebDavFile, index: number): void => {
                ListItem() {
                  Row() {
                    Text(item.isDir ? '📁' : '🎬').fontSize(24).margin({ right: 12 })
                    Column() {
                      Text(item.name).fontSize(16).fontColor(Palette.textPrimary(this.isDark))
                        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(item.isDir ? '目录' : this.formatSize(item.size))
                        .fontSize(12).fontColor(Palette.textSecondary(this.isDark))
                    }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                  }
                  .width('100%').padding(12)
                  .backgroundColor(Palette.surface(this.isDark))
                  .borderRadius(8)
                  .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick((): void => { this.open(item).catch((): void => {}); })
                }
              }, (item: WebDavFile, index: number): string => item.path + '#' + index)
            }
            .layoutWeight(1).width('100%').padding({ left: 12, right: 12, bottom: 12 })
          }
        }
        .width('100%').height('100%')
    .padding({ top: this.topInset + 56, bottom: this.bottomInset, left: this.leftInset, right: this.rightInset })
        .backgroundColor(Palette.surface(this.isDark))
      }
    }
    .width('100%')
    .height('100%')
  }

  aboutToDisappear(): void { this.safeArea.close(); }

  private formatSize(size: number): string {
    if (size <= 0) return '文件';
    if (size < 1024) return String(size) + ' B';
    if (size < 1024 * 1024) return (size / 1024).toFixed(1) + ' KB';
    if (size < 1024 * 1024 * 1024) return (size / 1024 / 1024).toFixed(1) + ' MB';
    return (size / 1024 / 1024 / 1024).toFixed(2) + ' GB';
  }
}
