/**
 * 屏幕适配工具 - 断点(vp) + 底部安全区(小白条)高度
 * 参考 HarmonyOS 多设备/折叠屏适配：断点基于 vp 宽度而非物理像素。
 */
import { display, window, UIContext } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';

export type Breakpoint = 'xs' | 'sm' | 'md' | 'lg' | 'xl';
export type VerticalBreakpoint = 'sm' | 'md' | 'lg';

export const BP_XS: Breakpoint = 'xs'; // <320vp 窄分屏
export const BP_SM: Breakpoint = 'sm'; // 320-600vp 手机竖屏
export const BP_MD: Breakpoint = 'md'; // 600-840vp 手机横屏/小平板
export const BP_LG: Breakpoint = 'lg'; // 840-1440vp 大平板/折叠展开
export const BP_XL: Breakpoint = 'xl'; // >=1440vp 2in1/超大屏

/** 应用窗口尺寸写入 AppStorage，所有页面断点/方向统一从这里读，避免分屏/自由窗口下用屏幕尺寸误判 */
export const BP_WIDTH: string = 'BP_WIDTH';
export const BP_HEIGHT: string = 'BP_HEIGHT';
/** 断点字符串与横竖屏状态写入 AppStorage，页面用 @StorageProp 订阅，分屏/自由窗口也能实时刷新 */
export const BP_KEY: string = 'BP_KEY';
export const BP_IS_LAND: string = 'BP_IS_LAND';
/** 纵向断点（高宽比），与横向断点组合决定方屏/横屏/竖屏布局 */
export const BP_ASPECT: string = 'BP_ASPECT';
export const VB_SM: VerticalBreakpoint = 'sm'; // 高宽比 <0.8，横向/超宽
export const VB_MD: VerticalBreakpoint = 'md'; // 0.8~1.2，方屏
export const VB_LG: VerticalBreakpoint = 'lg'; // >1.2，纵向

/** 使用系统 UIContext 断点 API 获取横向断点（HarmonyOS 官方推荐） */
export function getBreakpointByUIContext(uiContext: UIContext): Breakpoint {
  try {
    switch (uiContext.getWindowWidthBreakpoint()) {
      case WidthBreakpoint.WIDTH_XS: return BP_XS;
      case WidthBreakpoint.WIDTH_SM: return BP_SM;
      case WidthBreakpoint.WIDTH_MD: return BP_MD;
      case WidthBreakpoint.WIDTH_LG: return BP_LG;
      case WidthBreakpoint.WIDTH_XL: return BP_XL;
      default: return getBreakpoint();
    }
  } catch (_e) {
    return getBreakpoint();
  }
}

/** 使用系统 UIContext 断点 API 获取纵向断点（HarmonyOS 官方推荐） */
export function getVerticalBreakpointByUIContext(uiContext: UIContext): VerticalBreakpoint {
  try {
    switch (uiContext.getWindowHeightBreakpoint()) {
      case HeightBreakpoint.HEIGHT_SM: return VB_SM;
      case HeightBreakpoint.HEIGHT_MD: return VB_MD;
      case HeightBreakpoint.HEIGHT_LG: return VB_LG;
      default: return VB_LG;
    }
  } catch (_e) {
    return VB_LG;
  }
}

/** 依据窗口高宽比返回纵向断点（高/宽） */
export function getVerticalBreakpointByVp(widthVp: number, heightVp: number): VerticalBreakpoint {
  if (widthVp <= 0 || heightVp <= 0) return VB_LG;
  const ratio: number = heightVp / widthVp;
  if (ratio < 0.8) return VB_SM;
  if (ratio < 1.2) return VB_MD;
  return VB_LG;
}

/** 依据 vp 宽度返回五档断点 */
export function getGridColumns(bp: Breakpoint, vbp: VerticalBreakpoint = VB_LG): number {
  if (bp === BP_XS) return 2;
  if (bp === BP_SM) return 3;
  if (bp === BP_MD) return vbp === VB_MD ? 3 : 4;
  if (bp === BP_XL) return 6;
  return vbp === VB_SM ? 6 : 5;
}

export function getBreakpointByVp(widthVp: number): Breakpoint {
  if (widthVp < 320) return BP_XS;
  if (widthVp < 600) return BP_SM;
  if (widthVp < 840) return BP_MD;
  if (widthVp < 1440) return BP_LG;
  return BP_XL;
}

/** 依据当前应用窗口宽度返回断点；未初始化时回退到屏幕宽度 */
export function getBreakpoint(): Breakpoint {
  const stored: number | undefined = AppStorage.get<number>(BP_WIDTH);
  if (stored !== undefined && stored > 0) {
    return getBreakpointByVp(stored);
  }
  try {
    const d = display.getDefaultDisplaySync();
    const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
    return getBreakpointByVp(d.width / density);
  } catch (e) {
    return BP_SM;
  }
}

/** 由窗口 px 宽度计算断点（兼容老调用） */
export function getBreakpointByWidth(widthPx: number): Breakpoint {
  try {
    const d = display.getDefaultDisplaySync();
    const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
    return getBreakpointByVp(widthPx / density);
  } catch (e) {
    return BP_SM;
  }
}

export function isWide(bp: Breakpoint): boolean {
  return bp === BP_MD || bp === BP_LG || bp === BP_XL;
}

/** 窗口方向判定：优先使用应用窗口尺寸，分屏/自由窗口下也能正确切换 */
export function isLandscape(): boolean {
  const w: number | undefined = AppStorage.get<number>(BP_WIDTH);
  const h: number | undefined = AppStorage.get<number>(BP_HEIGHT);
  if (w !== undefined && w > 0 && h !== undefined && h > 0) {
    return w > h;
  }
  try {
    const d = display.getDefaultDisplaySync();
    return d.width > d.height;
  } catch (e) {
    return false;
  }
}

/**
 * 获取底部导航条(小白条)高度(vp)。取系统避让区底部高度。
 * 无窗口上下文或异常时返回 0。
 */
export async function getBottomSafeAreaVp(ctx: common.UIAbilityContext | undefined): Promise<number> {
  try {
    const win: window.Window = ctx
      ? await window.getLastWindow(ctx)
      : await window.getLastWindow(getContext() as common.UIAbilityContext);
    const avoid = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
    const h: number = avoid.bottomRect.height;
    if (h > 0) {
      return px2vp(h);
    }
    const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
    return px2vp(sys.bottomRect.height);
  } catch (e) {
    return 0;
  }
}

/** 左侧安全区(vp)：横屏时摄像头挖孔/系统避让可能在左侧 */
export async function getLeftSafeAreaVp(ctx: common.UIAbilityContext | undefined): Promise<number> {
  try {
    const win: window.Window = ctx
      ? await window.getLastWindow(ctx)
      : await window.getLastWindow(getContext() as common.UIAbilityContext);
    const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
    const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
    const l: number = Math.max(cutout.leftRect.width, sys.leftRect.width);
    return l > 0 ? px2vp(l) : 0;
  } catch (e) {
    return 0;
  }
}

/** 右侧安全区(vp)：横屏时摄像头挖孔/系统避让可能在右侧 */
export async function getRightSafeAreaVp(ctx: common.UIAbilityContext | undefined): Promise<number> {
  try {
    const win: window.Window = ctx
      ? await window.getLastWindow(ctx)
      : await window.getLastWindow(getContext() as common.UIAbilityContext);
    const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
    const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
    const r: number = Math.max(cutout.rightRect.width, sys.rightRect.width);
    return r > 0 ? px2vp(r) : 0;
  } catch (e) {
    return 0;
  }
}

/** Sync top safe area (vp): max of status bar and cutout to avoid punch-hole overlap */
export function getTopSafeAreaSync(win: window.Window): number {
  try {
    const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
    const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
    const th: number = Math.max(sys.topRect.height, cutout.topRect.height);
    return th > 0 ? px2vp(th) : 0;
  } catch (e) {
    return 0;
  }
}


/** 顶部状态栏安全区高度(vp) */
export async function getTopSafeAreaVp(ctx: common.UIAbilityContext | undefined): Promise<number> {
  try {
    const win: window.Window = ctx
      ? await window.getLastWindow(ctx)
      : await window.getLastWindow(getContext() as common.UIAbilityContext);
    const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
    const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
    const th: number = Math.max(sys.topRect.height, cutout.topRect.height);
    return th > 0 ? px2vp(th) : 0;
  } catch (e) {
    return 0;
  }
}

/** 顶部挖孔/刘海摄像头避让高度(vp)。用于给标题等元素加一点下沉，避免被摄像头挡住。 */
export async function getTopCutoutVp(ctx: common.UIAbilityContext | undefined): Promise<number> {
  try {
    const win: window.Window = ctx
      ? await window.getLastWindow(ctx)
      : await window.getLastWindow(getContext() as common.UIAbilityContext);
    const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
    const h: number = cutout.topRect.height;
    return h > 0 ? px2vp(h) : 0;
  } catch (e) {
    return 0;
  }
}