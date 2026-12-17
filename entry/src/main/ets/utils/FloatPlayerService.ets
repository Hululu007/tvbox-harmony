/**
 * 小窗播放运行时服务
 *
 * 使用无需权限的应用子窗口(TYPE_DIALOG)加载 FloatPlayerPage。
 * 支持复用已存在窗口、拖动、缩放；播放参数经 AppStorage 传给小窗页面。
 */
import { window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PreferencesUtil, getInjectedContext } from '../utils/PreferencesUtil';

export interface FloatEpisode {
  name: string;
  url: string;
}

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
  episodes?: FloatEpisode[];
  epIndex?: number;
  /** 续播位置，毫秒，可选 */
  resumeMs?: number;
}

export const FLOAT_PLAY_ENABLED_KEY: string = 'float_play_enabled';
export const FLOAT_PARAMS_STORAGE_KEY: string = 'floatPlayParams';

const FLOAT_WINDOW_NAME: string = 'tvboxFloatPlayer';
const FLOAT_PAGE: string = 'pages/FloatPlayerPage';
const DOMAIN: number = 0x0001;
const TAG: string = 'FloatPlayerService';

class FloatPlayerServiceImpl {
  private floatWindow: window.Window | null = null;
  private entering: boolean = false;
  private x: number = 40;
  private y: number = 120;
  private width: number = 360;
  private height: number = 220;

  isFloatPlaying(): boolean {
    return this.floatWindow !== null;
  }

  /** 进入小窗播放。已存在同名窗口时复用，避免 createWindow 名称冲突导致时有时无。 */
  async enterFloatPlay(params: FloatPlayParams, ctx?: common.UIAbilityContext): Promise<boolean> {
    if (this.entering) { return false; }
    this.entering = true;
    try {
      const enabled: boolean = await PreferencesUtil.getBool(FLOAT_PLAY_ENABLED_KEY, false);
      if (!enabled || params.url.length === 0) { return false; }
      const context: common.UIAbilityContext | null = ctx !== undefined ? ctx : getInjectedContext();
      if (context === null) {
        hilog.warn(DOMAIN, TAG, 'enterFloatPlay: no UIAbilityContext');
        return false;
      }
      AppStorage.setOrCreate<FloatPlayParams>(FLOAT_PARAMS_STORAGE_KEY, params);

      let win: window.Window | null = null;
      try {
        win = window.findWindow(FLOAT_WINDOW_NAME);
      } catch (_e) {
        win = null;
      }
      if (win === null) {
        const config: window.Configuration = {
          name: FLOAT_WINDOW_NAME,
          windowType: window.WindowType.TYPE_DIALOG,
          ctx: context
        };
        win = await window.createWindow(config);
      }
      this.floatWindow = win;
      try { await win.setWindowLayoutFullScreen(false); } catch (_e) {}
      await win.resize(this.width, this.height);
      await win.moveWindowToAsync(this.x, this.y);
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

  /** 小窗内拖动：增量移动窗口 */
  async moveBy(dx: number, dy: number): Promise<void> {
    const win: window.Window | null = this.floatWindow;
    if (win === null) { return; }
    this.x = Math.max(0, this.x + Math.round(dx));
    this.y = Math.max(0, this.y + Math.round(dy));
    try { await win.moveWindowToAsync(this.x, this.y); } catch (_e) {}
  }

  /** 小窗右下角拖拽：增量调整大小 */
  async resizeBy(dw: number, dh: number): Promise<void> {
    const win: window.Window | null = this.floatWindow;
    if (win === null) { return; }
    this.width = Math.max(240, Math.min(1200, this.width + Math.round(dw)));
    this.height = Math.max(150, Math.min(800, this.height + Math.round(dh)));
    try { await win.resize(this.width, this.height); } catch (_e) {}
  }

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
