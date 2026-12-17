/**
 * 小窗播放运行时服务
 *
 * 结论：真正的全局悬浮窗 window.WindowType.TYPE_FLOAT 需要受限权限
 * ohos.permission.SYSTEM_FLOAT_WINDOW，该权限仅对 2in1 设备受限开放；
 * 在 phone/tablet 上未申请证书就声明会导致安装失败，因此不采用。
 * 系统画中画(PiPWindow)需要持有正在播放的 XComponent 存活，现有播放器在
 * aboutToDisappear 会释放 AVPlayer，直接切 PiP 会得到黑屏。
 * 本实现使用无需权限的应用子窗口(TYPE_DIALOG)加载 FloatPlayerPage，
 * 作为最小可编译、可运行的小窗播放降级方案。
 */
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PreferencesUtil, getInjectedContext } from '../utils/PreferencesUtil';

/** 小窗播放参数（播放器页面退出时传入） */
export interface FloatPlayParams {
  url: string;
  title: string;
  headers: Record<string, string>;
  playerEngine: string;
  sourceKey: string;
  flag: string;
  vodId: string;
  pic: string;
  /** 续播位置，毫秒，可选 */
  resumeMs?: number;
}

/** 持久化开关 key（由主会话在 SettingsPage 写入） */
export const FLOAT_PLAY_ENABLED_KEY: string = 'float_play_enabled';
/** AppStorage 中向小窗页面传递参数的 key */
export const FLOAT_PARAMS_STORAGE_KEY: string = 'floatPlayParams';

const FLOAT_WINDOW_NAME: string = 'tvboxFloatPlayer';
const FLOAT_PAGE: string = 'pages/FloatPlayerPage';
const DOMAIN: number = 0x0001;
const TAG: string = 'FloatPlayerService';

class FloatPlayerServiceImpl {
  private floatWindow: window.Window | null = null;
  private entering: boolean = false;

  /** 当前是否存在小窗 */
  isFloatPlaying(): boolean {
    return this.floatWindow !== null;
  }

  /**
   * 进入小窗播放。仅当 float_play_enabled 打开且 url 有效时生效。
   * 幂等：已有小窗会先销毁再重建。
   * @param params 播放参数
   * @param ctx 调用方 UIAbilityContext（mpv 独立进程无注入 context，必须显式传入）
   */
  async enterFloatPlay(params: FloatPlayParams, ctx?: common.UIAbilityContext): Promise<boolean> {
    if (this.entering) { return false; }
    this.entering = true;
    try {
      const enabled: boolean = await PreferencesUtil.getBool(FLOAT_PLAY_ENABLED_KEY, false);
      if (!enabled || params.url.length === 0) { return false; }
      await this.destroyWindow();
      const context: common.UIAbilityContext | null = ctx !== undefined ? ctx : getInjectedContext();
      if (context === null) {
        hilog.warn(DOMAIN, TAG, 'enterFloatPlay: no UIAbilityContext');
        return false;
      }
      AppStorage.setOrCreate<FloatPlayParams>(FLOAT_PARAMS_STORAGE_KEY, params);
      const config: window.Configuration = {
        name: FLOAT_WINDOW_NAME,
        windowType: window.WindowType.TYPE_DIALOG,
        ctx: context
      };
      const win: window.Window = await window.createWindow(config);
      this.floatWindow = win;
      await win.resize(360, 220);
      await win.moveWindowToAsync(40, 120);
      await win.setUIContent(FLOAT_PAGE);
      await win.showWindow();
      hilog.info(DOMAIN, TAG, 'enterFloatPlay: sub-window shown');
      return true;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'enterFloatPlay failed: %{public}s', JSON.stringify(e) ?? '');
      await this.destroyWindow();
      return false;
    } finally {
      this.entering = false;
    }
  }

  /** 退出并销毁小窗（小窗页面关闭按钮调用） */
  exitFloatPlay(): void {
    this.destroyWindow().catch((): void => {});
  }

  private async destroyWindow(): Promise<void> {
    const win: window.Window | null = this.floatWindow;
    this.floatWindow = null;
    if (win === null) { return; }
    try {
      await win.destroyWindow();
    } catch (_e) {
      // 窗口可能已被系统回收，忽略
    }
  }
}

export const FloatPlayerService: FloatPlayerServiceImpl = new FloatPlayerServiceImpl();
