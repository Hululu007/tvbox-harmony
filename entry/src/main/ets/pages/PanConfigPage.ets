/**
 * PanConfigPage - 网盘凭证配置页（M1-M5）
 */
import { router } from '@kit.ArkUI';
import { promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { PanConfig, PanCredential, PanKind, PanCredentialSource, emptyCredential } from '../utils/PanConfig';
import { syncCredentialToBackend, syncUcTvTokensToBackend } from '../util/BackendSync';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor } from '../utils/MaterialSpec';
import { VerticalBreakpoint, getTopSafeAreaVp, getTopSafeAreaSync, getBottomSafeAreaVp, getLeftSafeAreaVp, getRightSafeAreaVp, getBreakpoint, Breakpoint, BP_SM } from '../utils/ScreenAdapter';
import { ResponsiveWindowObserver } from '../utils/ResponsiveWindowObserver';
import { BiliConfig } from '../utils/BiliConfig';
import { NetDriveConfig, NetDriveConfigData } from '../utils/NetDriveConfig';
import { resetPanCredentialSync, syncPanCredentialsToJvm } from '../utils/PanCredentialBridge';
import { normalizeManualCookie } from '../util/CookieUtil';
import { PageNav } from '../components/PageNav';
import { syncCatVodCredentials } from '../api/CatVodNodeRuntime';

interface ToastOpt { message: string; duration?: number; }

@Entry
@Component
struct PanConfigPage {
  @StorageProp('isDarkMode') isDark: boolean = false;
  @State bp: Breakpoint = BP_SM;
  @State scrollY: number = 0;
  @State private navTouching: boolean = false;
  private responsiveObserver = new ResponsiveWindowObserver((bp: Breakpoint, _isLand: boolean, _vbp: VerticalBreakpoint): void => {
    this.bp = bp;
});

  @State topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @State bottomSafe: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State keyboardHeight: number = 0;
  @State leftSafe: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightSafe: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;

  @State ali: PanCredential = emptyCredential('ali');
  @State quark: PanCredential = emptyCredential('quark');
  @State uc: PanCredential = emptyCredential('uc');
  @State s115: PanCredential = emptyCredential('s115');
  @State baidu: PanCredential = emptyCredential('baidu');
  @State guangya: PanCredential = emptyCredential('guangya');
  @State wopan: PanCredential = emptyCredential('wopan');
  @State alistBase: string = '';
  @State alistToken: string = '';
  @State alistPassword: string = '';
  @State webdavBase: string = '';
  @State webdavUser: string = '';
  @State webdavPassword: string = '';
  @State biliCookie: string = '';
  @State biliTime: number = 0;
  @State showRawBili: boolean = false;
  @State expanded: string = '';
  @State showRawAli: boolean = false;
  @State showRawQuark: boolean = false;
  @State showRawUc: boolean = false;
  @State showRawS115: boolean = false;
  @State showRawBaidu: boolean = false;
  @State showRawGuangya: boolean = false;
  @State showRawWopan: boolean = false;
  @State sourceAli: PanCredentialSource = 'app';
  @State sourceQuark: PanCredentialSource = 'app';
  @State sourceUc: PanCredentialSource = 'app';
  @State sourceS115: PanCredentialSource = 'app';
  @State sourceBaidu: PanCredentialSource = 'app';
  @State sourceGuangya: PanCredentialSource = 'app';
  @State sourceWopan: PanCredentialSource = 'app';
  /** avoidAreaChange 回调引用：匿名回调无法 off，会导致监听随进出页面累积并钉住整个页面实例 */
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;
  /** 注册监听时用的窗口实例，供 aboutToDisappear 里 off 用 */
  private avoidWin: window.Window | null = null;


  aboutToDisappear(): void {
    this.responsiveObserver.detach();
    if (this.kbWin && this.kbCb) {
      try { this.kbWin.off('keyboardHeightChange', this.kbCb); } catch (_eOffKb) {}
      this.kbCb = null;
      this.kbWin = null;
    }

    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_eOff) {}
      this.avoidCb = null;
      this.avoidWin = null;
    }


  }
  /** keyboardHeightChange 回调引用，同上：匿名回调无法 off */
  private kbCb: ((h: number) => void) | null = null;
  private kbWin: window.Window | null = null;




  private loadedOnce: boolean = false;

  aboutToAppear() {
    try { this.responsiveObserver.attach(this.getUIContext().getHostContext() as common.UIAbilityContext); } catch (_eResp) {}
    this.initSafeArea();
    this.reload();
  }

  onPageShow() {
    // 首次进入 aboutToAppear 已 reload，onPageShow 会再触发一次；只在从登录页返回等场景刷新
    if (this.loadedOnce) this.reload();
  }

  private async initSafeArea(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.topSafe = await getTopSafeAreaVp(ctx);
    this.bottomSafe = await getBottomSafeAreaVp(ctx);
    this.leftSafe = await getLeftSafeAreaVp(ctx);
    this.rightSafe = await getRightSafeAreaVp(ctx);
    try {
      const win = await window.getLastWindow(ctx);
      this.avoidWin = win;
      this.avoidCb = (data): void => {
        if (data.type === window.AvoidAreaType.TYPE_SYSTEM || data.type === window.AvoidAreaType.TYPE_CUTOUT) {
          const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
          const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
          this.topSafe = px2vp(Math.max(sys.topRect.height, cutout.topRect.height));
          this.leftSafe = px2vp(Math.max(sys.leftRect.width, cutout.leftRect.width));
          this.rightSafe = px2vp(Math.max(sys.rightRect.width, cutout.rightRect.width));
        } else if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          const bh: number = data.area.bottomRect.height;
          if (bh > 0) this.bottomSafe = px2vp(bh);
        }
      };
      win.on('avoidAreaChange', this.avoidCb);
    } catch (_e) {}
      try {
        const win2 = await window.getLastWindow(ctx);
        const kb = win2.getWindowAvoidArea(window.AvoidAreaType.TYPE_KEYBOARD);
        const kh = kb && kb.bottomRect ? kb.bottomRect.height : 0;
        this.keyboardHeight = kh > 0 ? px2vp(kh) : 0;
        this.kbWin = win2;
      this.kbCb = (h: number): void => {
          this.keyboardHeight = h > 0 ? px2vp(h) : 0;
        };
      win2.on('keyboardHeightChange', this.kbCb);
      } catch (_e2) {}
  }

  private async reload(): Promise<void> {
    this.loadedOnce = true;
    this.ali = await PanConfig.get('ali');
    this.quark = await PanConfig.get('quark');
    this.uc = await PanConfig.get('uc');
    this.s115 = await PanConfig.get('s115');
    this.baidu = await PanConfig.get('baidu');
    this.guangya = await PanConfig.get('guangya');
    this.wopan = await PanConfig.get('wopan');
    const netDrive: NetDriveConfigData = await NetDriveConfig.get();
    this.alistBase = netDrive.alistBase;
    this.alistToken = netDrive.alistToken;
    this.alistPassword = netDrive.alistPassword;
    this.webdavBase = netDrive.webdavBase;
    this.webdavUser = netDrive.webdavUser;
    this.webdavPassword = netDrive.webdavPassword;
    this.biliCookie = await BiliConfig.get();
    this.biliTime = await BiliConfig.getTime();
    this.sourceAli = await PanConfig.getCredentialSource('ali');
    this.sourceQuark = await PanConfig.getCredentialSource('quark');
    this.sourceUc = await PanConfig.getCredentialSource('uc');
    this.sourceS115 = await PanConfig.getCredentialSource('s115');
    this.sourceBaidu = await PanConfig.getCredentialSource('baidu');
    this.sourceGuangya = await PanConfig.getCredentialSource('guangya');
    this.sourceWopan = await PanConfig.getCredentialSource('wopan');
  }

  private toast(msg: string): void {
    const opt: ToastOpt = { message: msg, duration: 1500 };
    promptAction.showToast(opt);
  }

  private getSourceByKind(kind: PanKind): PanCredentialSource {
    if (kind === 'ali') return this.sourceAli;
    if (kind === 'quark') return this.sourceQuark;
    if (kind === 'uc') return this.sourceUc;
    if (kind === 's115') return this.sourceS115;
    if (kind === 'baidu') return this.sourceBaidu;
    if (kind === 'guangya') return this.sourceGuangya;
    return this.sourceWopan;
  }

  private setSourceByKind(kind: PanKind, source: PanCredentialSource): void {
    if (kind === 'ali') this.sourceAli = source;
    else if (kind === 'quark') this.sourceQuark = source;
    else if (kind === 'uc') this.sourceUc = source;
    else if (kind === 's115') this.sourceS115 = source;
    else if (kind === 'baidu') this.sourceBaidu = source;
    else if (kind === 'guangya') this.sourceGuangya = source;
    else this.sourceWopan = source;
  }

  private async changeSource(kind: PanKind, source: PanCredentialSource): Promise<void> {
    this.setSourceByKind(kind, source);
    await PanConfig.setCredentialSource(kind, source);
    const label: string = source === 'app' ? 'App 凭证优先' : '后端配置优先';
    this.toast(PanConfig.kindLabel(kind) + '已切换为' + label);
  }

  private getStateByKind(kind: PanKind): PanCredential {
    if (kind === 'ali') return this.ali;
    if (kind === 'quark') return this.quark;
    if (kind === 'uc') return this.uc;
    if (kind === 's115') return this.s115;
    if (kind === 'baidu') return this.baidu;
    if (kind === 'guangya') return this.guangya;
    return this.wopan;
  }

  private setStateByKind(kind: PanKind, cred: PanCredential): void {
    if (kind === 'ali') this.ali = cred;
    else if (kind === 'quark') this.quark = cred;
    else if (kind === 'uc') this.uc = cred;
    else if (kind === 's115') this.s115 = cred;
    else if (kind === 'baidu') this.baidu = cred;
    else if (kind === 'guangya') this.guangya = cred;
    else this.wopan = cred;
  }

  private async saveAlistConfig(): Promise<void> {
    const cfg: NetDriveConfigData = await NetDriveConfig.get();
    cfg.alistBase = this.alistBase.trim();
    cfg.alistToken = this.alistToken.trim();
    cfg.alistPassword = this.alistPassword.trim();
    if (await NetDriveConfig.set(cfg)) this.toast('AList 配置已保存');
    else this.toast('AList 配置保存失败');
  }

  private async clearAlistConfig(): Promise<void> {
    this.alistBase = '';
    this.alistToken = '';
    this.alistPassword = '';
    await this.saveAlistConfig();
  }

  private async saveWebDavConfig(): Promise<void> {
    const cfg: NetDriveConfigData = await NetDriveConfig.get();
    cfg.webdavBase = this.webdavBase.trim();
    cfg.webdavUser = this.webdavUser.trim();
    cfg.webdavPassword = this.webdavPassword.trim();
    if (await NetDriveConfig.set(cfg)) this.toast('WebDAV 配置已保存');
    else this.toast('WebDAV 配置保存失败');
  }

  private async clearWebDavConfig(): Promise<void> {
    this.webdavBase = '';
    this.webdavUser = '';
    this.webdavPassword = '';
    await this.saveWebDavConfig();
  }

  private openNetDrivePage(url: string): void {
    router.pushUrl({ url: url }).catch((e: Error): void => {
      this.toast('打开失败：' + e.message);
    });
  }

  private async saveAli(): Promise<void> {
    const cred: PanCredential = await PanConfig.get('ali');
    cred.token = this.ali.token.trim();
    cred.ua = this.ali.ua.trim();
    cred.accessToken = '';
    cred.accessExpireAt = 0;
    if (!(await PanConfig.set(cred))) { this.toast('阿里云盘凭证保存失败（存储写入失败）'); return; }
    this.ali = cred;
    await syncCatVodCredentials();
    let suffix: string = '';
    if (this.sourceAli === 'app' && cred.token.length > 0) {
      const synced: boolean = await syncCredentialToBackend('ali', cred.token);
      suffix = synced ? '，已同步后端' : '';
    }
    this.toast('阿里云盘已保存' + suffix);
  }

  private async saveCookieKind(kind: PanKind): Promise<void> {
    const cred: PanCredential = await PanConfig.get(kind);
    const src: PanCredential = this.getStateByKind(kind);
    cred.cookie = normalizeManualCookie(src.cookie);
    if (kind === 'uc') cred.token = src.token.trim();
    cred.ua = src.ua.trim();
    if (!(await PanConfig.set(cred))) { this.toast('保存失败（存储写入失败，请缩短 Cookie 后重试）'); return; }
    this.setStateByKind(kind, cred);
    resetPanCredentialSync();
    await syncPanCredentialsToJvm();
    await syncCatVodCredentials();
    let suffix: string = '';
    if (this.getSourceByKind(kind) === 'app' && cred.cookie.length > 0) {
      const synced: boolean = await syncCredentialToBackend(kind, cred.cookie);
      suffix = synced ? '，已同步后端' : '';
    }
    if (kind === 'uc' && cred.token.length > 0) {
      await syncUcTvTokensToBackend(cred);
    }
    this.toast(PanConfig.kindLabel(kind) + '已保存' + suffix);
  }

  private async clearKind(kind: PanKind): Promise<void> {
    await PanConfig.clear(kind);
    this.setStateByKind(kind, emptyCredential(kind));
    resetPanCredentialSync();
    await syncPanCredentialsToJvm();
    this.toast(PanConfig.kindLabel(kind) + '已清除');
  }

  private isLogged(kind: PanKind): boolean {
    const c: PanCredential = this.getStateByKind(kind);
    if (kind === 'ali') return c.token.trim().length > 0;
    return c.cookie.trim().length > 0;
  }

  private loginTimeStr(kind: PanKind): string {
    const t: number = this.getStateByKind(kind).updatedAt;
    if (t <= 0) return '';
    const d: Date = new Date(t);
    const pad = (n: number): string => n < 10 ? '0' + n : String(n);
    return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' + pad(d.getHours()) + ':' + pad(d.getMinutes());
  }

  private formatTime(t: number): string {
    if (t <= 0) return '';
    const d: Date = new Date(t);
    const pad = (n: number): string => n < 10 ? '0' + n : String(n);
    return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' + pad(d.getHours()) + ':' + pad(d.getMinutes());
  }

  private getShowRaw(kind: PanKind): boolean {
    if (kind === 'ali') return this.showRawAli;
    if (kind === 'quark') return this.showRawQuark;
    if (kind === 'uc') return this.showRawUc;
    if (kind === 's115') return this.showRawS115;
    if (kind === 'baidu') return this.showRawBaidu;
    if (kind === 'guangya') return this.showRawGuangya;
    return this.showRawWopan;
  }

  private toggleShowRaw(kind: PanKind): void {
    if (kind === 'ali') this.showRawAli = !this.showRawAli;
    else if (kind === 'quark') this.showRawQuark = !this.showRawQuark;
    else if (kind === 'uc') this.showRawUc = !this.showRawUc;
    else if (kind === 's115') this.showRawS115 = !this.showRawS115;
    else if (kind === 'baidu') this.showRawBaidu = !this.showRawBaidu;
    else if (kind === 'guangya') this.showRawGuangya = !this.showRawGuangya;
    else this.showRawWopan = !this.showRawWopan;
  }

  private goBack(): void {
    router.back();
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
      PageNav({ title: 'Cookie 配置', topInset: this.topSafe, isDark: this.isDark, onBack: () => { this.goBack(); } , autoHideTopBar: true, scrollY: this.scrollY }) {
        Column() {
          Scroll() {
            Column({ space: 12 }) {
              this.AliSection()
              this.CookieSection('quark', '夸克网盘', '在浏览器登录 pan.quark.cn 后复制完整 Cookie')
              this.CookieSection('uc', 'UC 网盘', '登录 drive.uc.cn 后复制完整 Cookie；TV Token 可选（UC TV 版 access_token）')
              this.CookieSection('s115', '115 网盘', '登录 115.com 后复制含 UID/CID/SEID 的 Cookie')
              this.CookieSection('baidu', '百度网盘', '登录 pan.baidu.com 后复制含 BDUSS/STOKEN 的 Cookie')
              this.CookieSection('guangya', '光鸭云盘', '登录 guangyapan.com 后复制 Cookie 或 accessToken（支持分享解析）')
              this.CookieSection('wopan', '联通云盘', '登录 pan.wo.cn 后复制 Cookie 或 accessToken（分享直链需登录态）')
              this.AListSection()
              this.WebDavSection()
              this.BiliSection()
              Column().height(24 + this.bottomSafe + this.keyboardHeight)
            }
            .width('100%')
            .padding({ left: 16 + this.leftSafe, right: 16 + this.rightSafe, top: 8 })
          }
          .padding({ top: this.topSafe + 56 })
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
          .layoutWeight(1)
            .onDidScroll((_x: number, y: number): void => { if (this.navTouching) { this.scrollY = y; } })
            .onTouch((event: TouchEvent): void => { this.navTouching = event.type === TouchType.Down || event.type === TouchType.Move; })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(Palette.bg(this.isDark))
      }
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  AliSection() {
    Column() {
      this.SectionHeader('ali', '阿里云盘', 'refresh_token（open.alipan.com）')
      if (this.expanded === 'ali') {
        Column({ space: 10 }) {
          this.CredentialSourceRow('ali')
          this.StatusRow('ali')
          if (this.getShowRaw('ali') || !this.isLogged('ali')) {
            this.LabeledInput('refresh_token', this.ali.token, (v: string): void => { this.ali.token = v; })
            this.LabeledInput('User-Agent（可选）', this.ali.ua, (v: string): void => { this.ali.ua = v; })
            this.ActionRow('ali', (): void => { this.saveAli(); }, (): void => { this.clearKind('ali'); })
          }
        }
        .padding({ left: 12, right: 12, top: 4, bottom: 12 })
        .alignItems(HorizontalAlign.Start)
        .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -8 })).animation({ duration: 240, curve: Curve.EaseOut }))
      }
    }
    .width('100%')
    .backgroundColor(tintFor(GlassScene.PANEL))
    .backgroundBlurStyle(blurStyleFor(GlassScene.PANEL), blurOptions(this.isDark))
    .borderRadius(16)
    .border({ width: 1, color: Palette.glassBorder(this.isDark) })
  }

  @Builder
  CookieSection(kind: PanKind, title: string, hint: string) {
    Column() {
      this.SectionHeader(kind, title, hint)
      if (this.expanded === kind) {
        Column({ space: 10 }) {
          this.CredentialSourceRow(kind)
          this.StatusRow(kind)
          if (kind === 'uc') {
            Row() {
              Text('扫码自动获取 TV Token')
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(Palette.textPrimary(this.isDark))
                .backgroundColor(Palette.accentFill())
                .borderRadius(8)
                .padding({ left: 12, right: 12, top: 7, bottom: 7 })
                .height(36)
                .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
                .clickEffect({ level: ClickEffectLevel.LIGHT })
                .accessibilityDescription('扫码自动获取 TV Token')
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .onClick(() => {
                  router.pushUrl({ url: 'pages/UcTvLoginPage' }).catch((e: Error): void => {
                    this.toast('打开失败：' + e.message);
                  });
                })
            }
            .width('100%')
          }
          if (this.getShowRaw(kind) || !this.isLogged(kind)) {
            this.LabeledInput('Cookie', this.getStateByKind(kind).cookie, (v: string): void => {
              const cred: PanCredential = this.getStateByKind(kind);
              cred.cookie = v; // 直接改对象草稿，不重赋 @State：避免每次击键整页重建
            })
            if (kind === 'uc') {
              this.LabeledInput('TV Token（可选）', this.getStateByKind(kind).token, (v: string): void => {
                const cred: PanCredential = this.getStateByKind(kind);
                cred.token = v;
              })
            }
            this.LabeledInput('User-Agent（可选）', this.getStateByKind(kind).ua, (v: string): void => {
              const cred: PanCredential = this.getStateByKind(kind);
              cred.ua = v;
            })
            this.ActionRow(kind, (): void => { this.saveCookieKind(kind); }, (): void => { this.clearKind(kind); })
          }
        }
        .padding({ left: 12, right: 12, top: 4, bottom: 12 })
        .alignItems(HorizontalAlign.Start)
        .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -8 })).animation({ duration: 240, curve: Curve.EaseOut }))
      }
    }
    .width('100%')
    .backgroundColor(tintFor(GlassScene.PANEL))
    .backgroundBlurStyle(blurStyleFor(GlassScene.PANEL), blurOptions(this.isDark))
    .borderRadius(16)
    .border({ width: 1, color: Palette.glassBorder(this.isDark) })
  }

  @Builder
  CredentialSourceRow(kind: PanKind) {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        Text('凭证来源')
          .fontSize(12)
          .fontColor(Palette.textSecondary(this.isDark))
        Text(this.getSourceByKind(kind) === 'app' ? 'App 优先' : '后端优先')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.textPrimary(this.isDark))
          .layoutWeight(1)
        Text('App 优先')
          .fontSize(12)
          .fontColor(this.getSourceByKind(kind) === 'app' ? $r('app.color.font_on_brand') : Palette.textPrimary(this.isDark))
          .backgroundColor(this.getSourceByKind(kind) === 'app' ? Palette.accentFill() : ($r('app.color.overlay_subtle')))
          .borderRadius(8)
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .height(36)
          .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .accessibilityDescription('凭证来源设为 App 优先')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .onClick(() => { this.changeSource(kind, 'app'); })
        Text('后端优先')
          .fontSize(12)
          .fontColor(this.getSourceByKind(kind) === 'backend' ? $r('app.color.font_on_brand') : Palette.textPrimary(this.isDark))
          .backgroundColor(this.getSourceByKind(kind) === 'backend' ? Palette.accentFill() : ($r('app.color.overlay_subtle')))
          .borderRadius(8)
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .height(36)
          .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .accessibilityDescription('凭证来源设为后端优先')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .onClick(() => { this.changeSource(kind, 'backend'); })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Text(this.getSourceByKind(kind) === 'app'
        ? 'App 优先：保存/登录后同步 App 凭证到 T4 后端，后端使用该凭证解析。'
        : '后端优先：不覆盖后端已有 Cookie/Token，适合局域网自建后端已配置网盘。')
        .fontSize(12)
        .fontColor(Palette.textTertiary(this.isDark))
        .width('100%')
    }
    .width('100%')
    .padding({ top: 2, bottom: 2 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  StatusRow(kind: PanKind) {
    Row({ space: 10 }) {
      if (this.isLogged(kind)) {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
          .fontSize(18)
          .fontColor([Palette.textPrimary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        Column() {
          Text('已登录')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(Palette.textPrimary(this.isDark))
          if (this.loginTimeStr(kind).length > 0) {
            Text('登录时间：' + this.loginTimeStr(kind))
              .fontSize(12)
              .fontColor(Palette.textTertiary(this.isDark))
              .margin({ top: 2 })
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Text('重新登录')
          .fontSize(12)
          .fontColor(Palette.textPrimary(this.isDark))
          .backgroundColor($r('app.color.overlay_subtle'))
          .borderRadius(8)
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .height(36)
          .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .accessibilityDescription('重新登录网盘')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .onClick(() => { router.pushUrl({ url: 'pages/PanLoginPage', params: { kind: kind } }); })

        Text(this.getShowRaw(kind) ? '收起' : '查看凭证')
          .fontSize(12)
          .fontColor(Palette.textPrimary(this.isDark))
          .backgroundColor($r('app.color.overlay_subtle'))
          .borderRadius(8)
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .height(36)
          .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .accessibilityDescription('查看或收起凭证')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .onClick(() => { this.toggleShowRaw(kind); })

        Text('退出')
          .fontSize(12)
          .fontColor(Palette.textPrimary(this.isDark))
          .backgroundColor($r('app.color.overlay_subtle'))
          .borderRadius(8)
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .height(36)
          .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .accessibilityDescription('退出网盘登录')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .onClick(() => { this.clearKind(kind); })
      } else {
        SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
          .fontSize(18)
          .fontColor([Palette.textSecondary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        Text('未登录')
          .fontSize(14)
          .fontColor(Palette.textSecondary(this.isDark))
          .layoutWeight(1)

        Text('登录')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.textPrimary(this.isDark))
          .backgroundColor($r('app.color.glass_border'))
          .borderRadius(8)
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })
          .height(36)
          .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
          .clickEffect({ level: ClickEffectLevel.LIGHT })
          .accessibilityDescription('登录网盘')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .onClick(() => { router.pushUrl({ url: 'pages/PanLoginPage', params: { kind: kind } }); })
      }
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  SectionHeader(kind: string, title: string, hint: string) {
    Row() {
      Column() {
        Text(title)
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(Palette.textPrimary(this.isDark))
        Text(hint)
          .fontSize(12)
          .fontColor(Palette.textTertiary(this.isDark))
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      SymbolGlyph(this.expanded === kind ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
        .fontSize(18)
        .fontColor([Palette.textSecondary(this.isDark)])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: this.expanded === kind ? 4 : 14 })
    .animation({ duration: 200, curve: Curve.EaseOut })
    .clickEffect({ level: ClickEffectLevel.LIGHT })
    .accessibilityDescription('展开或收起该网盘配置')
    .accessibilityRole(AccessibilityRoleType.BUTTON)
    .onClick(() => {
      this.getUIContext()?.animateTo({ duration: 240, curve: Curve.EaseOut }, () => {
        this.expanded = this.expanded === kind ? '' : kind;
      });
    })
  }

  @Builder
  LabeledInput(label: string, value: string, onChange: (v: string) => void) {
    Column() {
      Text(label)
        .fontSize(12)
        .fontColor(Palette.textSecondary(this.isDark))
        .margin({ bottom: 4 })
      TextArea({ text: value })
        .fontSize(14)
        .fontColor(Palette.textPrimary(this.isDark))
        .backgroundColor($r('app.color.comp_background_elevated'))
        .borderRadius(8)
        .padding(10)
        .width('100%')
        .height(72)
        .copyOption(CopyOptions.LocalDevice)
        .onChange((v: string) => { onChange(v); })
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
  }

  @Builder
  NetDriveStatus(configured: boolean) {
    Row({ space: 10 }) {
      if (configured) {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
          .fontSize(18)
          .fontColor([Palette.textPrimary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        Text('已配置')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.textPrimary(this.isDark))
      } else {
        SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
          .fontSize(18)
          .fontColor([Palette.textSecondary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        Text('未配置')
          .fontSize(14)
          .fontColor(Palette.textSecondary(this.isDark))
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  NetDriveActions(save: () => void, clear: () => void, browse: () => void) {
    Row({ space: 12 }) {
      Text('保存配置')
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(Palette.textPrimary(this.isDark))
        .backgroundColor($r('app.color.glass_border'))
        .borderRadius(8)
        .padding({ left: 18, right: 18, top: 8, bottom: 8 })
        .height(36)
        .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .accessibilityDescription('保存网盘配置')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => save())

      Text('清除')
        .fontSize(14)
        .fontColor(Palette.textPrimary(this.isDark))
        .backgroundColor($r('app.color.overlay_subtle'))
        .borderRadius(8)
        .padding({ left: 18, right: 18, top: 8, bottom: 8 })
        .height(36)
        .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .accessibilityDescription('清除网盘配置')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => clear())

      Text('浏览目录')
        .fontSize(14)
        .fontColor(Palette.textPrimary(this.isDark))
        .backgroundColor($r('app.color.overlay_subtle'))
        .borderRadius(8)
        .padding({ left: 18, right: 18, top: 8, bottom: 8 })
        .height(36)
        .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .accessibilityDescription('浏览网盘目录')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => browse())
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 4 })
  }

  @Builder
  AListSection() {
    Column() {
      this.SectionHeader('alist', 'AList 网盘', '服务地址 / Token / 分享密码')
      if (this.expanded === 'alist') {
        Column({ space: 10 }) {
          this.NetDriveStatus(this.alistBase.trim().length > 0)
          this.LabeledSingleInput('服务地址', this.alistBase, (v: string): void => { this.alistBase = v; })
          this.LabeledSingleInput('Token（可选）', this.alistToken, (v: string): void => { this.alistToken = v; })
          this.LabeledSingleInput('分享密码（可选）', this.alistPassword, (v: string): void => { this.alistPassword = v; })
          this.NetDriveActions(
            (): void => { this.saveAlistConfig().catch((e: Error): void => { this.toast('保存失败：' + e.message); }); },
            (): void => { this.clearAlistConfig().catch((e: Error): void => { this.toast('清除失败：' + e.message); }); },
            (): void => { this.openNetDrivePage('pages/PanBrowsePage'); }
          )
        }
        .padding({ left: 12, right: 12, top: 4, bottom: 12 })
        .alignItems(HorizontalAlign.Start)
        .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -8 })).animation({ duration: 240, curve: Curve.EaseOut }))
      }
    }
    .width('100%')
    .backgroundColor(tintFor(GlassScene.PANEL))
    .backgroundBlurStyle(blurStyleFor(GlassScene.PANEL), blurOptions(this.isDark))
    .borderRadius(16)
    .border({ width: 1, color: Palette.glassBorder(this.isDark) })
  }

  @Builder
  WebDavSection() {
    Column() {
      this.SectionHeader('webdav', 'WebDAV 网盘', '服务地址 / 用户名 / 密码')
      if (this.expanded === 'webdav') {
        Column({ space: 10 }) {
          this.NetDriveStatus(this.webdavBase.trim().length > 0)
          this.LabeledSingleInput('服务地址', this.webdavBase, (v: string): void => { this.webdavBase = v; })
          this.LabeledSingleInput('用户名', this.webdavUser, (v: string): void => { this.webdavUser = v; })
          this.LabeledSingleInput('密码', this.webdavPassword, (v: string): void => { this.webdavPassword = v; })
          this.NetDriveActions(
            (): void => { this.saveWebDavConfig().catch((e: Error): void => { this.toast('保存失败：' + e.message); }); },
            (): void => { this.clearWebDavConfig().catch((e: Error): void => { this.toast('清除失败：' + e.message); }); },
            (): void => { this.openNetDrivePage('pages/WebDavBrowsePage'); }
          )
        }
        .padding({ left: 12, right: 12, top: 4, bottom: 12 })
        .alignItems(HorizontalAlign.Start)
        .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -8 })).animation({ duration: 240, curve: Curve.EaseOut }))
      }
    }
    .width('100%')
    .backgroundColor(tintFor(GlassScene.PANEL))
    .backgroundBlurStyle(blurStyleFor(GlassScene.PANEL), blurOptions(this.isDark))
    .borderRadius(16)
    .border({ width: 1, color: Palette.glassBorder(this.isDark) })
  }

  @Builder
  LabeledSingleInput(label: string, value: string, onChange: (v: string) => void) {
    Column() {
      Text(label)
        .fontSize(12)
        .fontColor(Palette.textSecondary(this.isDark))
        .margin({ bottom: 4 })
      TextInput({ text: value })
        .fontSize(14)
        .fontColor(Palette.textPrimary(this.isDark))
        .backgroundColor($r('app.color.comp_background_elevated'))
        .borderRadius(8)
        .padding({ left: 10, right: 10 })
        .width('100%')
        .height(40)
        .copyOption(CopyOptions.LocalDevice)
        .onChange((v: string) => { onChange(v); })
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
  }

  @Builder
  BiliSection() {
    Column() {
      this.SectionHeader('bili', '哔哩哔哩', 'DASH 播放 Cookie · 内置浏览器登录获取')
      if (this.expanded === 'bili') {
        Column({ space: 10 }) {
          if (this.biliCookie.trim().length > 0) {
            Row({ space: 10 }) {
              SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
                .fontSize(18).fontColor([Palette.textPrimary(this.isDark)])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              Column() {
                Text('已登录').fontSize(14).fontWeight(FontWeight.Medium)
                  .fontColor(Palette.textPrimary(this.isDark))
                if (this.biliTime > 0) {
                  Text('登录时间：' + this.formatTime(this.biliTime))
                    .fontSize(12).fontColor(Palette.textTertiary(this.isDark)).margin({ top: 2 })
                }
              }.layoutWeight(1).alignItems(HorizontalAlign.Start)

              Text('重新登录').fontSize(12).fontColor(Palette.textPrimary(this.isDark))
                .backgroundColor($r('app.color.overlay_subtle')).borderRadius(8)
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .height(36)
                .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
                .clickEffect({ level: ClickEffectLevel.LIGHT })
                .accessibilityDescription('重新登录哔哩哔哩')
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .onClick(() => { router.pushUrl({ url: 'pages/BiliLoginPage' }); })
              Text(this.showRawBili ? '收起' : '查看凭证').fontSize(12).fontColor(Palette.textPrimary(this.isDark))
                .backgroundColor($r('app.color.overlay_subtle')).borderRadius(8)
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .height(36)
                .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
                .clickEffect({ level: ClickEffectLevel.LIGHT })
                .accessibilityDescription('查看或收起哔哩哔哩凭证')
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .onClick(() => { this.showRawBili = !this.showRawBili; })
              Text('退出').fontSize(12).fontColor(Palette.textPrimary(this.isDark))
                .backgroundColor($r('app.color.overlay_subtle')).borderRadius(8)
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .height(36)
                .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
                .clickEffect({ level: ClickEffectLevel.LIGHT })
                .accessibilityDescription('清除哔哩哔哩 Cookie')
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .onClick(async () => {
                  await BiliConfig.clear();
                  this.biliCookie = '';
                  this.biliTime = 0;
                  resetPanCredentialSync();
                  await syncPanCredentialsToJvm();
                  this.toast('B站 Cookie 已清除');
                })
            }.width('100%')
          } else {
            Row({ space: 10 }) {
              SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
                .fontSize(18).fontColor([Palette.textSecondary(this.isDark)])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              Text('未登录').fontSize(14).fontColor(Palette.textSecondary(this.isDark)).layoutWeight(1)
              Text('登录').fontSize(14).fontWeight(FontWeight.Medium)
                .fontColor(Palette.textPrimary(this.isDark))
                .backgroundColor($r('app.color.glass_border')).borderRadius(8)
                .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                .height(36)
                .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
                .clickEffect({ level: ClickEffectLevel.LIGHT })
                .accessibilityDescription('登录哔哩哔哩')
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .onClick(() => { router.pushUrl({ url: 'pages/BiliLoginPage' }); })
            }.width('100%')
          }
          if (this.showRawBili && this.biliCookie.length > 0) {
            TextArea({ text: this.biliCookie })
              .fontSize(12).fontColor(Palette.textPrimary(this.isDark))
              .backgroundColor($r('app.color.comp_background_elevated'))
              .borderRadius(8).padding(10).width('100%').height(80)
              .copyOption(CopyOptions.LocalDevice)
              .onChange((v: string) => { this.biliCookie = v; })
            Row() {
              Text('保存修改').fontSize(14).fontColor(Palette.textPrimary(this.isDark))
                .backgroundColor($r('app.color.glass_border')).borderRadius(8)
                .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                .height(36)
                .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
                .clickEffect({ level: ClickEffectLevel.LIGHT })
                .accessibilityDescription('保存哔哩哔哩 Cookie')
                .accessibilityRole(AccessibilityRoleType.BUTTON)
                .onClick(async () => {
                  this.biliCookie = normalizeManualCookie(this.biliCookie);
                  await BiliConfig.set(this.biliCookie);
                  await syncCatVodCredentials();
                  this.biliTime = await BiliConfig.getTime();
                  resetPanCredentialSync();
                  await syncPanCredentialsToJvm();
                  this.toast('B站 Cookie 已保存');
                })
            }.width('100%')
          }
        }
        .padding({ left: 12, right: 12, top: 4, bottom: 12 })
        .alignItems(HorizontalAlign.Start)
        .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -8 })).animation({ duration: 240, curve: Curve.EaseOut }))
      }
    }
    .width('100%')
    .backgroundColor(tintFor(GlassScene.PANEL))
    .backgroundBlurStyle(blurStyleFor(GlassScene.PANEL), blurOptions(this.isDark))
    .borderRadius(16)
    .border({ width: 1, color: Palette.glassBorder(this.isDark) })
  }

  @Builder
  ActionRow(kind: PanKind, save: () => void, clear: () => void) {
    Row({ space: 12 }) {
      Text('保存凭证')
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(Palette.textPrimary(this.isDark))
        .backgroundColor($r('app.color.glass_border'))
        .borderRadius(8)
        .padding({ left: 18, right: 18, top: 8, bottom: 8 })
        .height(36)
        .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .accessibilityDescription('保存网盘凭证')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => save())

      Text('清除')
        .fontSize(14)
        .fontColor(Palette.textPrimary(this.isDark))
        .backgroundColor($r('app.color.overlay_subtle'))
        .borderRadius(8)
        .padding({ left: 18, right: 18, top: 8, bottom: 8 })
        .height(36)
        .responseRegion({ x: -2, y: -6, width: '100%', height: 48 })
        .clickEffect({ level: ClickEffectLevel.LIGHT })
        .accessibilityDescription('清除网盘凭证')
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => clear())
    }
    .width('100%')
    .justifyContent(FlexAlign.Start)
    .margin({ top: 4 })
  }
}