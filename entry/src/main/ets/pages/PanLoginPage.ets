/**
 * PanLoginPage - 内嵌 WebView 登录页（方案 A + C）
 * 用户在该页完成对应网盘登录，登录成功后：
 *  - 方案 A（夸克/UC/115/百度）：从 WebCookieManager 抓取域下 Cookie 写回 PanConfig；
 *  - 方案 C（阿里）：登录成功后从 localStorage 中读 refresh_token 写回 PanConfig。
 *
 * 通过 router.pushUrl 传入参数：
 *   kind: PanKind
 */
import { router } from '@kit.ArkUI';
import { promptAction } from '@kit.ArkUI';
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { PanConfig, PanCredential, PanKind, PanCredentialSource } from '../utils/PanConfig';
import { syncCredentialToBackend } from '../util/BackendSync';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor } from '../utils/MaterialSpec';
import { getTopSafeAreaVp, getTopSafeAreaSync, getBottomSafeAreaVp, getLeftSafeAreaVp, getRightSafeAreaVp } from '../utils/ScreenAdapter';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PageNav } from '../components/PageNav';
import { syncCatVodCredentials } from '../api/CatVodNodeRuntime';
import { resetPanCredentialSync, syncPanCredentialsToJvm } from '../utils/PanCredentialBridge';
import { normalizeManualCookie } from '../util/CookieUtil';

interface ToastOpt { message: string; duration?: number; }
interface RouteParams { kind?: string; }

interface KindMeta {
  loginUrl: string;
  cookieDomains: string[];
  ua: string;
  finishHints: string[];
}

const META: Record<string, KindMeta> = {
  'ali': {
    loginUrl: 'https://www.alipan.com/sign/in',
    cookieDomains: ['https://www.alipan.com'],
    ua: 'Mozilla/5.0 (Linux; U; HarmonyOS 6.1; TVBox) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Mobile Safari/537.36',
    finishHints: ['drive', 'pan']
  },
  'quark': {
    loginUrl: 'https://pan.quark.cn/',
    cookieDomains: ['https://pan.quark.cn', 'https://drive-pc.quark.cn'],
    ua: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36',
    finishHints: ['/list', '/mypan', 'index']
  },
  'uc': {
    loginUrl: 'https://drive.uc.cn/?public=false',
    cookieDomains: ['https://drive.uc.cn', 'https://pc-api.uc.cn'],
    ua: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36',
    finishHints: ['/list', '/mypan', 'index']
  },
  's115': {
    loginUrl: 'https://115.com/?mode=login',
    cookieDomains: ['https://115.com', 'https://webapi.115.com'],
    ua: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36',
    finishHints: ['/?ct=file', '/home', '/desk']
  },
  'baidu': {
    loginUrl: 'https://pan.baidu.com/',
    cookieDomains: ['https://pan.baidu.com', 'https://passport.baidu.com'],
    ua: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36',
    finishHints: ['/disk/home', '/disk/main']
  },
  'guangya': {
    loginUrl: 'https://www.guangyapan.com/',
    cookieDomains: ['https://www.guangyapan.com', 'https://api.guangyapan.com', 'https://account.guangyapan.com'],
    ua: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
    finishHints: ['/drive', '/home', 'index']
  },
  'wopan': {
    loginUrl: 'https://pan.wo.cn/',
    cookieDomains: ['https://pan.wo.cn', 'https://panservice.mail.wo.cn'],
    ua: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
    finishHints: ['/home', '/disk', 'index']
  }
};

@Entry
@Component
struct PanLoginPage {
  @StorageProp('isDarkMode') isDark: boolean = false;
  @State kind: PanKind = 'ali';
  @State currentUrl: string = '';
  @State captured: boolean = false;
  @State busy: boolean = false;
  @State topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @State bottomSafe: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State leftSafe: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightSafe: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;

  private controller: webview.WebviewController = new webview.WebviewController();
  /** avoidAreaChange 回调引用：匿名回调无法 off，会导致监听随进出页面累积并钉住整个页面实例 */
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;
  /** 注册监听时用的窗口实例，供 aboutToDisappear 里 off 用 */
  private avoidWin: window.Window | null = null;


  aboutToDisappear(): void {
    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_eOff) {}
      this.avoidCb = null;
      this.avoidWin = null;
    }


  }



  aboutToAppear(): void {
    const p = router.getParams() as RouteParams;
    const raw: string = p && typeof p.kind === 'string' ? p.kind : 'ali';
    if (raw === 'ali' || raw === 'quark' || raw === 'uc' || raw === 's115' || raw === 'baidu' || raw === 'guangya' || raw === 'wopan') {
      this.kind = raw as PanKind;
    }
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

  private meta(): KindMeta {
    const m = META[this.kind];
    return m ? m : META['ali'];
  }

  /** 尝试合并同域名下的所有 Cookie */
  private async collectCookies(): Promise<string> {
    const m = this.meta();
    const seen: Map<string, string> = new Map();
    for (const domain of m.cookieDomains) {
      try {
        const c: string = await webview.WebCookieManager.fetchCookie(domain);
        if (c && c.length > 0) {
          const parts: string[] = c.split(';');
          for (const kv of parts) {
            const eq: number = kv.indexOf('=');
            if (eq <= 0) continue;
            const k: string = kv.substring(0, eq).trim();
            const v: string = kv.substring(eq + 1).trim();
            if (k.length > 0) seen.set(k, v);
          }
        }
      } catch (e) {
        hilog.warn(0x0001, 'YSC', 'fetchCookie failed %{public}s', String(e));
      }
    }
    const kvs: string[] = [];
    seen.forEach((v: string, k: string) => { kvs.push(k + '=' + v); });
    return kvs.join('; ');
  }

  /** 阿里通过读取网页 localStorage 的 token 内包含的 refresh_token */
  private async fetchAliRefreshToken(): Promise<string> {
    const js: string = "(function(){try{var t=localStorage.getItem('token');if(!t){var keys=Object.keys(localStorage);for(var i=0;i<keys.length;i++){if(keys[i].indexOf('token')>=0){t=localStorage.getItem(keys[i]);break;}}}if(!t) return '';var obj=JSON.parse(t);return obj.refresh_token||obj.refreshToken||'';}catch(e){return '';}})();";
    try {
      const r: string = await this.controller.runJavaScript(js);
      if (!r) return '';
      const s: string = String(r);
      // runJavaScript 常见返回带引号字符串
      if (s.startsWith('"') && s.endsWith('"')) return s.substring(1, s.length - 1);
      if (s === 'null' || s === 'undefined') return '';
      return s;
    } catch (e) {
      hilog.warn(0x0001, 'YSC', 'aliRefreshToken JS failed %{public}s', String(e));
      return '';
    }
  }
  /** runJavaScript 返回的 JSON 字符串可能带外层引号 */
  private normalizeJsString(raw: string): string {
    let s: string = raw.trim();
    if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
      try { return String(JSON.parse(s)); } catch (_e) { return s.substring(1, s.length - 1); }
    }
    if (s === 'null' || s === 'undefined') return '';
    return s;
  }

  private extractTokenValue(v: string): string {
    const s: string = v.trim();
    if (s.length === 0) return '';
    if (s.startsWith('{')) {
      try {
        const obj = JSON.parse(s) as Record<string, Object>;
        const keys: string[] = Object.keys(obj);
        for (let i: number = 0; i < keys.length; i++) {
          const k: string = keys[i].toLowerCase();
          if (k.indexOf('accesstoken') >= 0 || k.indexOf('access_token') >= 0 || k === 'token') {
            const val: string = String(obj[keys[i]]).trim();
            if (val.length > 0) return val;
          }
        }
      } catch (_e) {}
    }
    return s;
  }

  /** 从 WebView localStorage 抓取 token（光鸭/联通登录后 token 存在 localStorage） */
  private async fetchStorageCredential(kind: PanKind): Promise<string> {
    const keyList: string[] = kind === 'wopan'
      ? ['WoCloud-Web-Token', 'WoCloud-Web-Refresh-Token']
      : ['access_token', 'accessToken', 'refresh_token', 'token'];
    const js: string = '(function(){try{var keys=' + JSON.stringify(keyList)
      + ';var out={};for(var i=0;i<keys.length;i++){var v=localStorage.getItem(keys[i]);if(v)out[keys[i]]=v;}var all=Object.keys(localStorage);for(var j=0;j<all.length;j++){var k=all[j];if(!out[k]&&/token/i.test(k)){var v2=localStorage.getItem(k);if(v2)out[k]=v2;}}return JSON.stringify(out);}catch(e){return \'{}\';}})();';
    let raw: string = '';
    try {
      const r: string = await this.controller.runJavaScript(js);
      raw = this.normalizeJsString(r ?? '');
    } catch (_e) {
      return '';
    }
    if (raw.length === 0) return '';
    try {
      const obj = JSON.parse(raw) as Record<string, Object>;
      let access: string = '';
      let refresh: string = '';
      const keys: string[] = Object.keys(obj);
      for (let i: number = 0; i < keys.length; i++) {
        const k: string = keys[i];
        const lower: string = k.toLowerCase();
        const val: string = String(obj[k] ?? '');
        if (val.length === 0) continue;
        if (lower.indexOf('refresh') >= 0) {
          if (refresh.length === 0) refresh = this.extractTokenValue(val);
        } else if (lower.indexOf('accesstoken') >= 0 || lower.indexOf('access_token') >= 0 || lower === 'token' || lower.indexOf('wocloud-web-token') >= 0) {
          if (access.length === 0) access = this.extractTokenValue(val);
        }
      }
      if (access.length > 0) {
        return JSON.stringify({ 'accessToken': access, 'refreshToken': refresh });
      }
    } catch (_e) {}
    return '';
  }

  private async doCapture(): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    try {
      if (this.kind === 'ali') {
        const rt: string = await this.fetchAliRefreshToken();
        if (rt.length === 0) {
          this.toast('未在页面 localStorage 中找到 refresh_token，请先完成登录再点【抓取凭证】');
          return;
        }
        const cred: PanCredential = await PanConfig.get('ali');
        cred.token = rt;
        cred.accessToken = '';
        cred.accessExpireAt = 0;
        if (!(await PanConfig.set(cred))) {
          this.toast('阿里 refresh_token 保存失败（存储写入失败）');
          return;
        }
        resetPanCredentialSync();
        await syncPanCredentialsToJvm();
        await syncCatVodCredentials();
        this.captured = true;
        const sourceAli: PanCredentialSource = await PanConfig.getCredentialSource('ali');
        if (sourceAli === 'app') {
          await syncCredentialToBackend('ali', rt);
          this.toast('阿里 refresh_token 已保存并同步后端');
        } else {
          this.toast('阿里 refresh_token 已保存（后端优先，不覆盖后端配置）');
        }
        return;
      }
      const cookie: string = await this.collectCookies();
      let value: string = cookie;
      if (this.kind === 'guangya' || this.kind === 'wopan') {
        const storage: string = await this.fetchStorageCredential(this.kind);
        if (storage.length > 0) value = storage;
      }
      if (value.length === 0) {
        this.toast('未抓到 Cookie，请确认已完成登录');
        return;
      }
      const cred: PanCredential = await PanConfig.get(this.kind);
      cred.cookie = normalizeManualCookie(value);
      cred.ua = this.meta().ua;
      if (!(await PanConfig.set(cred))) {
        this.toast('保存失败（存储写入失败，请稍后重试）');
        return;
      }
      resetPanCredentialSync();
      await syncPanCredentialsToJvm();
      await syncCatVodCredentials();
      this.captured = true;
      const source: PanCredentialSource = await PanConfig.getCredentialSource(this.kind);
      if (source === 'app') {
        const synced: boolean = await syncCredentialToBackend(this.kind, value);
        this.toast(PanConfig.kindLabel(this.kind) + ' 凭证已保存' + (synced ? '并同步后端' : ''));
      } else {
        this.toast(PanConfig.kindLabel(this.kind) + ' 凭证已保存（后端优先，不覆盖后端配置）');
      }
    } finally {
      this.busy = false;
    }
  }

  private async doClearCookies(): Promise<void> {
    try {
      await webview.WebCookieManager.clearAllCookies();
      this.toast('WebView Cookie 已清空，可重新登录');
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
      PageNav({ title: '登录 ' + PanConfig.kindLabel(this.kind), topInset: this.topSafe, isDark: this.isDark, actionText: '抓取凭证', onAction: () => { this.doCapture(); }, onBack: () => { this.goBack(); } }) {
        Column() {
          Text(this.currentUrl)
            .fontSize(12)
            .fontColor(Palette.textTertiary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .padding({ left: 12 + this.leftSafe, right: 12 + this.rightSafe, top: 2, bottom: 4 })

          Web({ src: this.meta().loginUrl, controller: this.controller })
            .javaScriptAccess(true)
            .domStorageAccess(true)
            .fileAccess(true)
            .onlineImageAccess(true)
            .userAgent(this.meta().ua)
            .width('100%')
            .layoutWeight(1)
            .onPageBegin((e) => {
              if (e && e.url) this.currentUrl = e.url;
            })
            .onPageEnd((e) => {
              if (e && e.url) this.currentUrl = e.url;
            })

          Row({ space: 12 }) {
            Text('清 Cookie')
              .fontSize(14)
              .fontColor(Palette.textPrimary(this.isDark))
              .backgroundColor($r('app.color.overlay_subtle'))
              .borderRadius(8)
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => this.doClearCookies())

            Text('重新加载')
              .fontSize(14)
              .fontColor(Palette.textPrimary(this.isDark))
              .backgroundColor($r('app.color.overlay_subtle'))
              .borderRadius(8)
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .clickEffect({ level: ClickEffectLevel.LIGHT })
              .onClick(() => {
                try { this.controller.loadUrl(this.meta().loginUrl); } catch (_e) {}
              })

            Blank()

            if (this.captured) {
              Text('已捕获')
                .fontSize(12)
                .fontColor(Palette.textPrimary(this.isDark))
            }
          }
          .width('100%')
          .padding({ left: 12 + this.leftSafe, right: 12 + this.rightSafe, top: 8, bottom: 8 + this.bottomSafe })
          .alignItems(VerticalAlign.Center)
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