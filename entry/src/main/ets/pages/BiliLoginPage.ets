/**
 * BiliLoginPage - 内嵌 WebView 登录 B站，抓取 Cookie 供 BiliYs DASH 代理使用。
 * 模式与 PanLoginPage（百度网盘等）完全一致：
 *   用户在 WebView 里登录 bilibili.com → 点【抓取 Cookie】
 *   → WebCookieManager.fetchCookie(domain) 抓域下 Cookie → BiliConfig 落盘
 *   → 同步到 JVM 的 Wex_bili_cookie。
 */
import { router } from '@kit.ArkUI';
import { promptAction } from '@kit.ArkUI';
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { BiliConfig } from '../utils/BiliConfig';
import { resetPanCredentialSync, syncPanCredentialsToJvm } from '../utils/PanCredentialBridge';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor } from '../utils/MaterialSpec';
import { getTopSafeAreaVp, getTopSafeAreaSync, getBottomSafeAreaVp, getLeftSafeAreaVp, getRightSafeAreaVp } from '../utils/ScreenAdapter';
import { PageNav } from '../components/PageNav';
import { syncCatVodCredentials } from '../api/CatVodNodeRuntime';

interface ToastOpt { message: string; duration?: number; }

const LOGIN_URL: string = 'https://www.bilibili.com/';
const COOKIE_DOMAINS: string[] = ['https://www.bilibili.com', 'https://api.bilibili.com', 'https://passport.bilibili.com'];
const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36';

@Entry
@Component
struct BiliLoginPage {
  @StorageProp('isDarkMode') isDark: boolean = false;
  @State currentUrl: string = '';
  @State captured: boolean = false;
  @State busy: boolean = false;
  @State topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @State bottomSafe: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State leftSafe: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightSafe: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  private controller: webview.WebviewController = new webview.WebviewController();
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;
  private avoidWin: window.Window | null = null;

  aboutToDisappear(): void {
    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_e) {}
      this.avoidCb = null;
      this.avoidWin = null;
    }
  }

  aboutToAppear(): void {
    this.initSafeArea();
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
  }

  private toast(msg: string): void {
    const opt: ToastOpt = { message: msg, duration: 1800 };
    promptAction.showToast(opt);
  }

  /** 合并 bilibili.com 各域下 Cookie，去重（同 PanLoginPage.collectCookies） */
  private async collectCookies(): Promise<string> {
    const seen: Map<string, string> = new Map();
    for (const domain of COOKIE_DOMAINS) {
      try {
        const c: string = await webview.WebCookieManager.fetchCookie(domain);
        if (c && c.length > 0) {
          for (const kv of c.split(';')) {
            const eq: number = kv.indexOf('=');
            if (eq <= 0) continue;
            const k: string = kv.substring(0, eq).trim();
            const v: string = kv.substring(eq + 1).trim();
            if (k.length > 0) seen.set(k, v);
          }
        }
      } catch (e) {}
    }
    const kvs: string[] = [];
    seen.forEach((v: string, k: string) => { kvs.push(k + '=' + v); });
    return kvs.join('; ');
  }

  private async doCapture(): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    try {
      const cookie: string = await this.collectCookies();
      if (cookie.length === 0) {
        this.toast('未抓到 Cookie，请确认已在页面完成登录');
        return;
      }
      await BiliConfig.set(cookie);
      await syncCatVodCredentials();
      resetPanCredentialSync();
      await syncPanCredentialsToJvm();
      this.captured = true;
      this.toast('B站 Cookie 已保存并同步到 JVM（长度 ' + cookie.length + '）');
    } finally {
      this.busy = false;
    }
  }

  private async doClearCookies(): Promise<void> {
    try {
      await webview.WebCookieManager.clearAllCookies();
      await BiliConfig.clear();
      resetPanCredentialSync();
      await syncPanCredentialsToJvm();
      this.captured = false;
      this.toast('WebView Cookie 与已存 B站 Cookie 已清空');
    } catch (_e) {
      this.toast('清 Cookie 失败');
    }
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
      PageNav({ title: '登录哔哩哔哩', topInset: this.topSafe, isDark: this.isDark, actionText: '抓取 Cookie', onAction: () => { this.doCapture(); }, onBack: () => { this.goBack(); } }) {
        Column() {
          Text('登录后点右上角【抓取 Cookie】。需要含 buvid3（建议也登录以获取 SESSDATA）。')
            .fontSize(12).fontColor(Palette.textTertiary(this.isDark))
            .width('100%').padding({ left: 12 + this.leftSafe, right: 12 + this.rightSafe, top: 2, bottom: 4 })

          Text(this.currentUrl)
            .fontSize(12).fontColor(Palette.textTertiary(this.isDark))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%').padding({ left: 12 + this.leftSafe, right: 12 + this.rightSafe, bottom: 4 })

          Web({ src: LOGIN_URL, controller: this.controller })
            .javaScriptAccess(true).domStorageAccess(true).fileAccess(true).onlineImageAccess(true)
            .userAgent(UA)
            .width('100%').layoutWeight(1)
            .onPageBegin((e) => { if (e && e.url) this.currentUrl = e.url; })
            .onPageEnd((e) => { if (e && e.url) this.currentUrl = e.url; })

          Row({ space: 12 }) {
            Text('清 Cookie').fontSize(14).fontColor(Palette.textPrimary(this.isDark))
              .backgroundColor($r('app.color.overlay_subtle')).borderRadius(8)
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .onClick(() => this.doClearCookies())
            Text('重新加载').fontSize(14).fontColor(Palette.textPrimary(this.isDark))
              .backgroundColor($r('app.color.overlay_subtle')).borderRadius(8)
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .onClick(() => { try { this.controller.loadUrl(LOGIN_URL); } catch (_e) {} })
            Blank()
            if (this.captured) {
              Text('已捕获').fontSize(12).fontColor(Palette.textPrimary(this.isDark))
            }
          }
          .width('100%')
          .padding({ left: 12 + this.leftSafe, right: 12 + this.rightSafe, top: 8, bottom: 8 + this.bottomSafe })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%').height('100%')
        .padding({ top: this.topSafe + 56 })
        .backgroundColor(Palette.bg(this.isDark))
      }
    }
    .width('100%')
    .height('100%')
  }
}
