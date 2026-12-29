/**
 * UcTvLoginPage - UC 网盘 TV Token 扫码授权页
 */
import { router, promptAction, window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { util } from '@kit.ArkTS';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor } from '../utils/MaterialSpec';
import { BP_KEY, BP_XS, Breakpoint, getTopSafeAreaVp, getBottomSafeAreaVp, getLeftSafeAreaVp, getRightSafeAreaVp } from '../utils/ScreenAdapter';
import { createUcTvQr, pollUcTvCode, exchangeUcTvCode, UcTvQrResult, UcTvTokenResult } from '../api/pan/UcTvAuth';
import { PanConfig, PanCredential } from '../utils/PanConfig';
import { syncUcTvTokensToBackend } from '../util/BackendSync';
import { resetPanCredentialSync, syncPanCredentialsToJvm } from '../utils/PanCredentialBridge';
import { PageNav } from '../components/PageNav';

interface ToastOpt { message: string; duration?: number; }

@Entry
@Component
struct UcTvLoginPage {
  @StorageProp('isDarkMode') isDark: boolean = false;
  @StorageProp(BP_KEY) bp: Breakpoint = BP_XS;
  @State qrPixel: image.PixelMap | null = null;
  @State status: string = '正在获取二维码…';
  @State busy: boolean = false;
  @State topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @State bottomSafe: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State leftSafe: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightSafe: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;

  private deviceId: string = '';
  private queryToken: string = '';
  private timer: number = -1;
  private disposed: boolean = false;
  private avoidWin: window.Window | null = null;
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;

  aboutToAppear(): void {
    this.initSafeArea();
    this.startQr();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.stopTimer();
    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_eOff) {}
      this.avoidCb = null;
    }
    if (this.qrPixel !== null) {
      try { this.qrPixel.release(); } catch (_e) {}
      this.qrPixel = null;
    }
  }

  private async initSafeArea(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.topSafe = await getTopSafeAreaVp(ctx);
      this.bottomSafe = await getBottomSafeAreaVp(ctx);
      this.leftSafe = await getLeftSafeAreaVp(ctx);
      this.rightSafe = await getRightSafeAreaVp(ctx);
      const win: window.Window = await window.getLastWindow(ctx);
      this.avoidWin = win;
      this.avoidCb = (data: window.AvoidAreaOptions): void => {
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
  }

  private stopTimer(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  private toast(msg: string): void {
    const opt: ToastOpt = { message: msg, duration: 1800 };
    promptAction.showToast(opt);
  }

  private async decodeQr(base64: string): Promise<image.PixelMap | null> {
    try {
      const clean: string = base64.replace(/\s+/g, '');
      const helper: util.Base64Helper = new util.Base64Helper();
      const bytes: Uint8Array = helper.decodeSync(clean);
      const src: image.ImageSource = image.createImageSource(bytes.buffer as ArrayBuffer);
      return await src.createPixelMap();
    } catch (_e) {
      return null;
    }
  }

  private async startQr(): Promise<void> {
    if (this.busy) return;
    this.stopTimer();
    this.busy = true;
    this.status = '正在获取二维码…';
    this.qrPixel = null;
    try {
      const qr: UcTvQrResult = await createUcTvQr();
      if (this.disposed) return;
      this.deviceId = qr.deviceId;
      this.queryToken = qr.queryToken;
      const pm: image.PixelMap | null = await this.decodeQr(qr.qrData);
      if (this.disposed) return;
      this.qrPixel = pm;
      this.status = '请使用 UC 网盘 App 扫码并确认授权';
      this.timer = setInterval((): void => {
        this.poll().catch((): void => {});
      }, 2000);
    } catch (e) {
      this.status = '获取二维码失败：' + (e as Error).message;
    } finally {
      this.busy = false;
    }
  }

  private async poll(): Promise<void> {
    if (this.disposed || this.busy || this.queryToken.length === 0) return;
    try {
      const code: string = await pollUcTvCode(this.deviceId, this.queryToken);
      if (code.length === 0 || this.disposed) return;
      this.stopTimer();
      this.busy = true;
      this.status = '授权成功，正在获取 Token…';
      const token: UcTvTokenResult = await exchangeUcTvCode(code, this.deviceId);
      const cred: PanCredential = await PanConfig.get('uc');
      cred.token = token.accessToken;
      cred.extra = JSON.stringify({ 'tvRefreshToken': token.refreshToken, 'tvDeviceId': this.deviceId });
      cred.accessExpireAt = token.expiresIn > 0 ? Date.now() + token.expiresIn * 1000 : 0;
      const ok: boolean = await PanConfig.set(cred);
      if (!ok) throw new Error('保存凭证失败');
      resetPanCredentialSync();
      await syncPanCredentialsToJvm();
      await syncUcTvTokensToBackend(cred);
      this.busy = false;
      this.toast('UC TV Token 已获取并保存');
      router.back();
    } catch (e) {
      this.busy = false;
      this.stopTimer();
      this.status = '获取失败：' + (e as Error).message;
    }
  }

  // 统一页面转场：淡入淡出替代系统默认滑动，消除大屏切换跳切感
  pageTransition() {
    PageTransitionEnter({ type: RouteType.None, duration: 150, curve: Curve.EaseOut })
      .opacity(0)
    PageTransitionExit({ type: RouteType.None, duration: 120, curve: Curve.EaseIn })
      .opacity(0)
  }

  /** xs 窄屏分屏下缩小二维码卡片，避免固定宽度溢出 */
  private qrBoxSize(): number {
    return this.bp === BP_XS ? 220 : 284;
  }

  build() {
    Stack() {
      PageNav({ title: 'UC TV Token 登录', topInset: this.topSafe, isDark: this.isDark, onBack: () => { router.back(); } }) {
        Column() {
          Column({ space: 16 }) {
            Text('使用 UC 网盘 App 扫描二维码并确认授权')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(Palette.textPrimary(this.isDark))
              .textAlign(TextAlign.Center)

            Stack() {
              if (this.qrPixel !== null) {
                Image(this.qrPixel)
                  .width('92%')
                  .height('92%')
                  .objectFit(ImageFit.Contain)
              } else {
                LoadingProgress()
                  .width(48)
                  .height(48)
                  .color(Palette.textPrimary(this.isDark))
              }
            }
            .width(this.qrBoxSize())
            .height(this.qrBoxSize())
            .constraintSize({ maxWidth: '100%' })
            .backgroundColor($r('app.color.font_on_brand'))
            .borderRadius(16)
            .alignContent(Alignment.Center)

            Text(this.status)
              .fontSize(14)
              .fontColor(Palette.textSecondary(this.isDark))
              .textAlign(TextAlign.Center)
              .width('100%')

            Text('授权成功后会自动写入 UC TV Token，并支持自动刷新。')
              .fontSize(12)
              .fontColor(Palette.textTertiary(this.isDark))
              .textAlign(TextAlign.Center)
              .width('100%')

            Row({ space: 12 }) {
              Button('刷新二维码')
                .fontSize(14)
                .fontColor(Palette.textPrimary(this.isDark))
                .backgroundColor($r('app.color.comp_background_chip'))
                .borderRadius(8)
                .height(48)
                .responseRegion({ x: 0, y: 0, width: '100%', height: '100%' })
                .layoutWeight(1)
                .enabled(!this.busy)
                .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => { this.startQr().catch((): void => {}); })

              Button('返回')
                .fontSize(14)
                .fontColor(Palette.textPrimary(this.isDark))
                .backgroundColor($r('app.color.comp_background_chip'))
                .borderRadius(8)
                .height(48)
                .responseRegion({ x: 0, y: 0, width: '100%', height: '100%' })
                .layoutWeight(1)
                .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => { router.back(); })
            }
            .width('100%')
            .margin({ top: 8 })
          }
          .width('100%')
          .padding({ left: 24 + this.leftSafe, right: 24 + this.rightSafe, top: 12 })
          .alignItems(HorizontalAlign.Center)
          .layoutWeight(1)
        }
        .width('100%')
        .height('100%')
        .padding({ top: this.topSafe + 56 })
        .backgroundColor(Palette.bg(this.isDark))
      }
    }
    .width('100%')
    .height('100%')
  }
}
