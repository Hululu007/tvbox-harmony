/**
 * 安全区绑定助手：主 Ability 开启全屏后，页面用它统一接入四边安全区。
 * 负责同步/异步取初值、avoidAreaChange 动态更新、离开页面时解绑监听。
 */
import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import {
  getTopSafeAreaSync, getTopSafeAreaVp, getBottomSafeAreaVp,
  getLeftSafeAreaVp, getRightSafeAreaVp
} from './ScreenAdapter';

export interface SafeAreaSetters {
  setTop: (v: number) => void;
  setBottom: (v: number) => void;
  setLeft: (v: number) => void;
  setRight: (v: number) => void;
}

export class SafeAreaBinding {
  private win: window.Window | null = null;
  private cb: ((data: window.AvoidAreaOptions) => void) | null = null;
  private setters: SafeAreaSetters | null = null;

  async init(ctx: common.UIAbilityContext, setters: SafeAreaSetters): Promise<void> {
    this.setters = setters;
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      this.win = win;
      const th: number = getTopSafeAreaSync(win);
      if (th > 0) setters.setTop(th);
      this.cb = (data: window.AvoidAreaOptions): void => {
        if (data.type === window.AvoidAreaType.TYPE_SYSTEM || data.type === window.AvoidAreaType.TYPE_CUTOUT) {
          const top: number = getTopSafeAreaSync(win);
          if (top > 0) setters.setTop(top);
          setters.setLeft(px2vp(data.area.leftRect.width));
          setters.setRight(px2vp(data.area.rightRect.width));
        } else if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          const bottom: number = data.area.bottomRect.height;
          if (bottom > 0) setters.setBottom(px2vp(bottom));
        }
      };
      win.on('avoidAreaChange', this.cb);
    } catch (_e) {}
    const topVp: number = await getTopSafeAreaVp(ctx);
    if (topVp > 0) setters.setTop(topVp);
    setters.setBottom(await getBottomSafeAreaVp(ctx));
    setters.setLeft(await getLeftSafeAreaVp(ctx));
    setters.setRight(await getRightSafeAreaVp(ctx));
  }

  refresh(ctx: common.UIAbilityContext, setters: SafeAreaSetters): void {
    getTopSafeAreaVp(ctx).then((v: number): void => { if (v > 0) setters.setTop(v); });
    getBottomSafeAreaVp(ctx).then((v: number): void => { setters.setBottom(v); });
    getLeftSafeAreaVp(ctx).then((v: number): void => { setters.setLeft(v); });
    getRightSafeAreaVp(ctx).then((v: number): void => { setters.setRight(v); });
  }

  close(): void {
    if (this.win && this.cb) {
      try { this.win.off('avoidAreaChange', this.cb); } catch (_e) {}
    }
    this.win = null;
    this.cb = null;
    this.setters = null;
  }
}
