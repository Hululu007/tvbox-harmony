/**
 * 相册图片查看页（独立页面，弹窗式转场）
 * - 双指捏合放大/缩小，放大后单指拖动
 * - 双击快速放大/还原
 * - 未放大时左右滑动切换图片、下滑关闭
 * - 图片自适应屏幕完整显示，点击图片外空白处返回
 */
import { router, window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';

interface ViewerParams {
  images: string[];
  index: number;
}

interface ImageCompleteEvent {
  width: number;
  height: number;
  componentWidth: number;
  componentHeight: number;
  loadingStatus: number;
  contentWidth: number;
  contentHeight: number;
  contentOffsetX: number;
  contentOffsetY: number;
}

const MIN_SCALE: number = 1;
const MAX_SCALE: number = 5;
const DOUBLE_TAP_SCALE: number = 2.5;
/** 左右滑动切换阈值（vp） */
const SWIPE_THRESHOLD: number = 64;
/** 下滑关闭阈值（vp） */
const DISMISS_THRESHOLD: number = 110;

@Entry
@Component
struct ImageViewerPage {
  @State images: string[] = [];
  @State index: number = 0;
  @State zoomScale: number = 1;
  @State offsetX: number = 0;
  @State offsetY: number = 0;
  /** 未放大时的拖动位移（用于切图/下滑关闭） */
  @State dragX: number = 0;
  @State dragY: number = 0;
  /** 原图宽高（px，仅用于计算宽高比） */
  @State imgNaturalW: number = 0;
  @State imgNaturalH: number = 0;
  @State viewW: number = 0;
  @State viewH: number = 0;
  @State loadFailed: boolean = false;
  @State topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  private baseScale: number = 1;
  private panStartOffsetX: number = 0;
  private panStartOffsetY: number = 0;
  private switching: boolean = false;
  private closing: boolean = false;

  aboutToAppear(): void {
    const params: ViewerParams = router.getParams() as ViewerParams;
    if (params !== undefined && params !== null && params.images !== undefined &&
      params.images !== null && params.images.length > 0) {
      this.images = params.images.slice();
      const idx: number = Number(params.index);
      this.index = isFinite(idx) && idx >= 0 && idx < this.images.length ? Math.floor(idx) : 0;
    }
    this.setImmersive(true);
  }

  aboutToDisappear(): void {
    this.setImmersive(false);
  }

  /** 查看页隐藏系统栏，退出时恢复，避免深色背景上状态栏图标看不清 */
  private async setImmersive(hide: boolean): Promise<void> {
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const win: window.Window = await window.getLastWindow(ctx);
      if (hide) {
        await win.setWindowSystemBarEnable([]);
      } else {
        await win.setWindowSystemBarEnable(['status', 'navigation']);
      }
    } catch (_e) {}
  }

  /** 按原始宽高比适配屏幕后的显示宽度（vp） */
  private fitW(): number {
    const nw: number = this.imgNaturalW;
    const nh: number = this.imgNaturalH;
    if (nw <= 0 || nh <= 0 || this.viewW <= 0 || this.viewH <= 0) {
      return this.viewW;
    }
    const ratio: number = nw / nh;
    let w: number = this.viewW;
    let h: number = w / ratio;
    if (h > this.viewH) {
      h = this.viewH;
      w = h * ratio;
    }
    return w;
  }

  private fitH(): number {
    const nw: number = this.imgNaturalW;
    const nh: number = this.imgNaturalH;
    if (nw <= 0 || nh <= 0 || this.viewW <= 0 || this.viewH <= 0) {
      return this.viewH;
    }
    const ratio: number = nw / nh;
    let w: number = this.viewW;
    let h: number = w / ratio;
    if (h > this.viewH) {
      h = this.viewH;
      w = h * ratio;
    }
    return h;
  }

  private clampScale(s: number): number {
    if (s < MIN_SCALE) { return MIN_SCALE; }
    if (s > MAX_SCALE) { return MAX_SCALE; }
    return s;
  }

  private maxOffsetX(): number {
    const overflow: number = this.fitW() * this.zoomScale - this.viewW;
    return overflow > 0 ? overflow / 2 : 0;
  }

  private maxOffsetY(): number {
    const overflow: number = this.fitH() * this.zoomScale - this.viewH;
    return overflow > 0 ? overflow / 2 : 0;
  }

  private clampX(v: number): number {
    const m: number = this.maxOffsetX();
    if (v > m) { return m; }
    if (v < -m) { return -m; }
    return v;
  }

  private clampY(v: number): number {
    const m: number = this.maxOffsetY();
    if (v > m) { return m; }
    if (v < -m) { return -m; }
    return v;
  }

  private toggleDoubleTap(): void {
    if (this.switching || this.closing) { return; }
    if (this.zoomScale > 1.05) {
      this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, (): void => {
        this.zoomScale = MIN_SCALE;
        this.offsetX = 0;
        this.offsetY = 0;
      });
    } else {
      this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, (): void => {
        this.zoomScale = DOUBLE_TAP_SCALE;
        this.offsetX = 0;
        this.offsetY = 0;
      });
    }
  }

  private snapOffsets(): void {
    const tx: number = this.clampX(this.offsetX);
    const ty: number = this.clampY(this.offsetY);
    if (tx !== this.offsetX || ty !== this.offsetY) {
      this.getUIContext().animateTo({ duration: 140, curve: Curve.EaseOut }, (): void => {
        this.offsetX = tx;
        this.offsetY = ty;
      });
    }
  }

  private springBackDrag(): void {
    this.getUIContext().animateTo({ duration: 150, curve: Curve.EaseOut }, (): void => {
      this.dragX = 0;
      this.dragY = 0;
    });
  }

  private settleSwipe(dx: number, dy: number): void {
    if (this.switching || this.closing) { return; }
    const absX: number = Math.abs(dx);
    const absY: number = Math.abs(dy);
    if (absX >= SWIPE_THRESHOLD && absX >= absY) {
      this.switchImage(dx < 0 ? 1 : -1);
      return;
    }
    if (dy > DISMISS_THRESHOLD && absY > absX) {
      this.dismissByDrag();
      return;
    }
    this.springBackDrag();
  }

  /** direction: 1 = 下一张（向左滑出），-1 = 上一张（向右滑出） */
  private switchImage(direction: number): void {
    const next: number = this.index + direction;
    if (next < 0 || next >= this.images.length || this.switching) {
      this.springBackDrag();
      return;
    }
    this.switching = true;
    const exitX: number = direction > 0 ? -this.viewW : this.viewW;
    this.getUIContext().animateTo({
      duration: 170,
      curve: Curve.EaseOut,
      onFinish: (): void => {
        this.index = next;
        this.zoomScale = MIN_SCALE;
        this.offsetX = 0;
        this.offsetY = 0;
        this.dragX = 0;
        this.dragY = 0;
        this.imgNaturalW = 0;
        this.imgNaturalH = 0;
        this.loadFailed = false;
        this.switching = false;
      }
    }, (): void => {
      this.dragX = exitX;
    });
  }

  private dismissByDrag(): void {
    if (this.closing) { return; }
    this.closing = true;
    this.getUIContext().animateTo({
      duration: 180,
      curve: Curve.EaseOut,
      onFinish: (): void => {
        router.back();
      }
    }, (): void => {
      this.dragY = this.viewH;
    });
  }

  private close(): void {
    if (this.closing) { return; }
    this.closing = true;
    router.back();
  }

  // 弹窗式转场：淡入 + 轻微放大，返回时淡出缩小
  pageTransition() {
    PageTransitionEnter({ type: RouteType.None, duration: 220, curve: Curve.EaseOut })
      .opacity(0)
      .scale({ x: 0.92, y: 0.92 })
    PageTransitionExit({ type: RouteType.None, duration: 180, curve: Curve.EaseIn })
      .opacity(0)
      .scale({ x: 0.92, y: 0.92 })
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      // 背景层：点击图片外的空白区域返回
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
        .onClick((): void => { this.close(); })

      if (this.images.length > 0) {
        Image(this.images[this.index])
          .width(this.fitW())
          .height(this.fitH())
          .objectFit(ImageFit.Contain)
          .interpolation(ImageInterpolation.High)
          .scale({ x: this.zoomScale, y: this.zoomScale })
          .translate({ x: this.offsetX + this.dragX, y: this.offsetY + this.dragY })
          .onComplete((event?: ImageCompleteEvent): void => {
            if (event === undefined) { return; }
            if (event.width > 0 && event.height > 0) {
              this.imgNaturalW = event.width;
              this.imgNaturalH = event.height;
            }
            this.loadFailed = false;
          })
          .onError((): void => {
            this.loadFailed = true;
          })
          .gesture(
            GestureGroup(GestureMode.Parallel,
              TapGesture({ count: 2, fingers: 1 })
                .onAction((_event: GestureEvent): void => { this.toggleDoubleTap(); }),
              PinchGesture({ fingers: 2, distance: 3 })
                .onActionStart((_event: GestureEvent): void => {
                  this.baseScale = this.zoomScale;
                  this.switching = false;
                })
                .onActionUpdate((event: GestureEvent): void => {
                  if (this.closing) { return; }
                  this.zoomScale = this.clampScale(this.baseScale * event.scale);
                  this.offsetX = this.clampX(this.offsetX);
                  this.offsetY = this.clampY(this.offsetY);
                })
                .onActionEnd((_event: GestureEvent): void => {
                  if (this.closing) { return; }
                  if (this.zoomScale < 1.02) {
                    this.getUIContext().animateTo({ duration: 160, curve: Curve.EaseOut }, (): void => {
                      this.zoomScale = MIN_SCALE;
                      this.offsetX = 0;
                      this.offsetY = 0;
                    });
                  } else {
                    this.snapOffsets();
                  }
                })
                .onActionCancel((): void => {
                  this.snapOffsets();
                }),
              PanGesture({ fingers: 1, distance: 4 })
                .onActionStart((_event: GestureEvent): void => {
                  this.panStartOffsetX = this.offsetX;
                  this.panStartOffsetY = this.offsetY;
                })
                .onActionUpdate((event: GestureEvent): void => {
                  if (this.closing || this.switching) { return; }
                  if (this.zoomScale > 1.01) {
                    this.offsetX = this.clampX(this.panStartOffsetX + event.offsetX);
                    this.offsetY = this.clampY(this.panStartOffsetY + event.offsetY);
                  } else {
                    let dx: number = event.offsetX;
                    const atEdge: boolean = (this.index === 0 && dx > 0) ||
                      (this.index === this.images.length - 1 && dx < 0);
                    if (atEdge) { dx = dx * 0.35; }
                    this.dragX = dx;
                    this.dragY = event.offsetY > 0 ? event.offsetY * 0.55 : event.offsetY * 0.2;
                  }
                })
                .onActionEnd((event: GestureEvent): void => {
                  if (this.closing || this.switching) { return; }
                  if (this.zoomScale > 1.01) {
                    this.snapOffsets();
                    return;
                  }
                  this.settleSwipe(event.offsetX, event.offsetY);
                })
                .onActionCancel((): void => {
                  if (this.zoomScale <= 1.01) {
                    this.springBackDrag();
                  }
                })
            )
          )
          .onClick((): void => {})
      }

      if (this.loadFailed) {
        Text('图片加载失败')
          .fontSize(15)
          .fontColor('#B3FFFFFF')
      }

      // 顶部：页码 + 关闭按钮
      Row() {
        Text(String(this.index + 1) + ' / ' + String(this.images.length))
          .fontSize(14)
          .fontColor(Color.White)
          .backgroundColor('#66000000')
          .borderRadius(12)
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
        Blank()
        Text('×')
          .fontSize(28)
          .fontColor(Color.White)
          .width(44)
          .height(44)
          .textAlign(TextAlign.Center)
          .backgroundColor('#66000000')
          .borderRadius(22)
          .onClick((): void => { this.close(); })
      }
      .width('100%')
      .position({ x: 0, y: 0 })
      .padding({ left: 16, right: 16, top: this.topSafe + 8 })
      .hitTestBehavior(HitTestMode.Transparent)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#E6000000')
    .onAreaChange((_old: Area, area: Area): void => {
      const w: number = Number(area.width);
      const h: number = Number(area.height);
      if (w > 0 && h > 0) {
        this.viewW = w;
        this.viewH = h;
      }
    })
  }
}
