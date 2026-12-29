/**
 * PanBrowsePage - AList / WebDAV 目录源入口
 * 先做 AList v3 目录浏览；WebDAV 直链可在后续配置里接入。
 */
import { router } from '@kit.ArkUI';
import { promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { SafeAreaBinding } from '../utils/SafeAreaHelper';
import { Palette } from '../utils/ThemeManager';
import { NetDriveConfig, NetDriveConfigData } from '../utils/NetDriveConfig';
import { AListClient, AListFile } from '../api/pan/AListClient';
import { PageNav } from '../components/PageNav';
import { ArrayDataSource } from '../components/ListDataSource';

@Entry
@Component
struct PanBrowsePage {
  @StorageProp('isDarkMode') isDark: boolean = false;
  @State base: string = '';
  @State token: string = '';
  @State password: string = '';
  @State path: string = '/';
  @State files: AListFile[] = [];
  private filesDS: ArrayDataSource<AListFile> = new ArrayDataSource<AListFile>((): AListFile => {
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
      this.base = d.alistBase;
      this.token = d.alistToken;
      this.password = d.alistPassword;
      if (this.base.length > 0) this.browse().catch((): void => {});
    }).catch((): void => {});
  }

  private async saveConfig(): Promise<void> {
    const cfg: NetDriveConfigData = await NetDriveConfig.get();
    cfg.alistBase = this.base;
    cfg.alistToken = this.token;
    cfg.alistPassword = this.password;
    await NetDriveConfig.set(cfg);
  }

  private async browse(): Promise<void> {
    this.loading = true;
    this.error = '';
    this.files = [];
    this.filesDS.setData([]);
    try {
      await this.saveConfig();
      const list: AListFile[] = await AListClient.listFiles(this.base, this.path, this.password);
      this.files = list.sort((a: AListFile, b: AListFile): number => {
        if (a.isDir !== b.isDir) return a.isDir ? -1 : 1;
        return a.name.localeCompare(b.name);
      });
      this.filesDS.setData(this.files);
    } catch (e) {
      this.error = (e as Error).message;
    }
    this.loading = false;
  }

  private async open(item: AListFile): Promise<void> {
    if (item.isDir) {
      this.path = item.path;
      await this.browse();
      return;
    }
    const q: string = 'base=' + encodeURIComponent(this.base)
      + '&path=' + encodeURIComponent(item.path)
      + '&pwd=' + encodeURIComponent(this.password);
    router.pushUrl({
      url: 'pages/PlayerPage',
      params: {
        vodId: 'alist:' + item.path,
        sourceKey: 'alist',
        name: item.name,
        flag: 'AList',
        epIndex: 0,
        epName: item.name,
        epUrl: 'alist://browse?' + q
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
      PageNav({ title: 'AList 网盘', topInset: this.topInset, isDark: this.isDark }) {
        Column() {
          Column() {
            TextInput({ text: this.base, placeholder: 'AList 地址，如 http://192.168.1.10:5244' })
              .onChange((v: string): void => { this.base = v; })
              .width('100%')
            TextInput({ text: this.token, placeholder: 'Token（可选，私密目录需要）' })
              .onChange((v: string): void => { this.token = v; })
              .width('100%').margin({ top: 8 })
            TextInput({ text: this.password, placeholder: '分享密码（可选）' })
              .onChange((v: string): void => { this.password = v; })
              .width('100%').margin({ top: 8 })
            Row() {
              TextInput({ text: this.path, placeholder: '路径，如 /电影' })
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
              LazyForEach(this.filesDS, (item: AListFile, index: number): void => {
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
              }, (item: AListFile, index: number): string => item.path + '#' + index)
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
