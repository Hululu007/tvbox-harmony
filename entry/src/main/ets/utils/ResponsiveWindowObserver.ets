import { window, UIContext } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { Breakpoint, VerticalBreakpoint, VB_LG, getBreakpointByUIContext, getVerticalBreakpointByUIContext, getBreakpointByVp, getVerticalBreakpointByVp, getBreakpoint } from './ScreenAdapter';

/**
 * 页面级窗口尺寸监听。
 * 官方建议：需要随窗口尺寸变化的页面，在 aboutToAppear 注册 on('windowSizeChange')，
 * aboutToDisappear 取消，避免分屏/悬浮窗/自由窗口下只靠 display.on('change') 不刷新。
 */
export class ResponsiveWindowObserver {
  private win: window.Window | null = null;
  private uiContext: UIContext | null = null;
  private readonly onChange: (bp: Breakpoint, isLand: boolean, vbp: VerticalBreakpoint) => void;
  private readonly cb: (size: window.Size) => void;
  private readonly densityCb: (density: number) => void;

  constructor(onChange: (bp: Breakpoint, isLand: boolean, vbp: VerticalBreakpoint) => void) {
    this.onChange = onChange;
    this.cb = (size: window.Size): void => {
      const wVp: number = px2vp(size.width);
      const hVp: number = px2vp(size.height);
      if (wVp <= 0 || hVp <= 0) return;
      if (this.uiContext) {
        this.onChange(getBreakpointByUIContext(this.uiContext), wVp > hVp, getVerticalBreakpointByUIContext(this.uiContext));
      } else {
        this.onChange(getBreakpointByVp(wVp), wVp > hVp, getVerticalBreakpointByVp(wVp, hVp));
      }
    };
    this.densityCb = (_density: number): void => {
      try {
        if (this.win) {
          const rect: window.Rect = this.win.getWindowProperties().windowRect;
          this.cb({ width: rect.width, height: rect.height });
        }
      } catch (_e) {}
    };
  }

  attach(ctx: common.UIAbilityContext): void {
    try {
      window.getLastWindow(ctx).then((win: window.Window): void => {
        this.win = win;
        this.uiContext = win.getUIContext();
        const rect: window.Rect = win.getWindowProperties().windowRect;
        this.cb({ width: rect.width, height: rect.height });
        win.on('windowSizeChange', this.cb);
        win.on('systemDensityChange', this.densityCb);
      }).catch((): void => {
        const bp: Breakpoint = getBreakpoint();
        this.onChange(bp, false, VB_LG);
      });
    } catch (_e) {
      const bp: Breakpoint = getBreakpoint();
      this.onChange(bp, false, VB_LG);
    }
  }

  detach(): void {
    try {
      if (this.win) {
        this.win.off('windowSizeChange', this.cb);
        this.win.off('systemDensityChange', this.densityCb);
      }
    } catch (_e) {}
    this.win = null;
    this.uiContext = null;
  }
}
