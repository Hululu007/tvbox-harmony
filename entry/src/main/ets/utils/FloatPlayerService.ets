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

export interface FloatWindowPosition {
  x: number;
  y: number;
}

export interface FloatSizePreset {
  label: string;
  width: number;
  height: number;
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
export const FLOAT_SIZE_PRESETS: FloatSizePreset[] = [
  { label: '1x', width: 280, height: 170 },
  { label: '2x', width: 360, height: 220 },
  { label: '3x', width: 480, height: 300 },
  { label: '4x', width: 640, height: 400 }
];

class FloatPlayerServiceImpl {
  private floatWindow: window.Window | null = null;
  private entering: boolean = false;
  private x: number = 40;
  private y: number = 120;
  private width: number = 360;
  private height: number = 220;
  private sizePresetIndex: number = 1;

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
      AppStorage.setOrCreate<number>('floatTargetX', this.x);
      AppStorage.setOrCreate<number>('floatTargetY', this.y);
      AppStorage.setOrCreate<boolean>('floatReady', false);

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
      await win.resize(vp2px(this.width), vp2px(this.height));
      await win.moveWindowToAsync(this.x, this.y);
      await win.setUIContent(FLOAT_PAGE);
      await win.showWindow();
      // 小窗不抢主窗口焦点，避免主应用无法操作；自身仍可触摸
      try { await win.setWindowFocusable(false); } catch (_e) {}
      try { await win.setWindowTouchable(true); } catch (_e) {}
      try { await win.setOutsideTouchable(true); } catch (_e) {}
      const mainWin: window.Window | undefined = AppStorage.get<window.Window>('mainWindow');
      if (mainWin !== undefined) {
        try { await mainWin.setWindowFocusable(true); } catch (_e) {}
      }
      // 先移出屏幕，等目标播放器 prepared/playing 后再移回，消除切换黑屏
      try { await win.moveWindowToAsync(-10000, -10000); } catch (_e) {}
      hilog.info(DOMAIN, TAG, 'enterFloatPlay: sub-window prepared offscreen');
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

  /** 当前窗口位置：拖动用“起始位置 + PanGesture 累计偏移”，避免增量坐标漂移 */
  getPosition(): FloatWindowPosition {
    return { x: this.x, y: this.y };
  }

  /** 绝对移动窗口 */
  async moveTo(x: number, y: number): Promise<void> {
    const win: window.Window | null = this.floatWindow;
    if (win === null) { return; }
    this.x = Math.max(0, Math.round(x));
    this.y = Math.max(0, Math.round(y));
    try { await win.moveWindowToAsync(this.x, this.y); } catch (_e) {}
  }

  /** 尺寸档位文案，如 1x / 2x */
  getSizeLabel(): string {
    return FLOAT_SIZE_PRESETS[this.sizePresetIndex].label;
  }

  /** 循环切换 4 档尺寸 */
  async cycleSizePreset(): Promise<void> {
    const win: window.Window | null = this.floatWindow;
    if (win === null) { return; }
    this.sizePresetIndex = (this.sizePresetIndex + 1) % FLOAT_SIZE_PRESETS.length;
    const preset: FloatSizePreset = FLOAT_SIZE_PRESETS[this.sizePresetIndex];
    this.width = preset.width;
    this.height = preset.height;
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
