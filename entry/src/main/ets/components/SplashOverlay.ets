/**
 * 开机闪屏：动态画出选中图标外围的光环，图标与文字一起放大淡入，再进入应用
 * - 光环用 Progress Ring 实现真正的"画一圈"动画（Circle 的 strokeDashOffset 动画不生效）
 * - 图标与"鸿视"文字共用缩放/淡入状态，同步出现（同一时间源逐帧驱动，图标放大完 = 圆环画满）
 * - 背景/圆环/文字配色跟随深浅主题（各 1 套），图标本身颜色不变
 * - 约 2.7 秒后完成回调，父组件关闭闪屏
 */
import { getIconById, DEFAULT_ICON_ID } from '../utils/AppIconManager';
import { ThemeManager } from '../utils/ThemeManager';

// RING_SIZE=224 / strokeWidth=10 → 内圆半径 = 112 - 10 = 102
// ICON_SIZE=164 / 圆角34 → 圆角矩形最远点 = (82-34)*1.414 + 34 ≈ 102，四角正好抵到内圆、不压盖
const RING_SIZE: number = 224;
const ICON_SIZE: number = 164;
/** 圆环绘制与图标/文字放大共用同一时长，确保图标放大完时圆环刚好画完 */
const DRAW_DURATION: number = 1400;

@Component
export struct SplashOverlay {
  @Prop iconId: string = DEFAULT_ICON_ID;
  @StorageProp('isDarkMode') isDark: boolean = false;
  @State private ringProgress: number = 0;
  @State private iconOpacity: number = 0;
  @State private iconScale: number = 0.55;
  @State private splashOpacity: number = 1;
  private animStart: number = 0;
  onDone: () => void = (): void => {};

  private easeInOut(t: number): number {
    return t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2;
  }

  /** 直接读用户保存的主题，避免 AppStorage 的 isDarkMode 在闪屏创建时滞后于实际主题 */
  private isDarkTheme(): boolean {
    const mode: string = ThemeManager.getSavedMode();
    if (mode === 'dark') { return true; }
    if (mode === 'light') { return false; }
    return this.isDark; // 跟随系统时用 AppStorage 的当前值
  }

  private stepAnim(): void {
    const t: number = Math.min((Date.now() - this.animStart) / DRAW_DURATION, 1);
    const eased: number = this.easeInOut(t);
    this.ringProgress = eased * 100;
    this.iconOpacity = eased;
    this.iconScale = 0.55 + eased * 0.45;
    if (t < 1) {
      setTimeout((): void => { this.stepAnim(); }, 16);
    }
  }

  aboutToAppear(): void {
    // 圆环绘制、图标放大、文字放大三者严格同步：
    // Progress 组件的内部动画时长与 animateTo 不一致，导致圆环先画完、图标后放大。
    // 因此用同一个时间源逐帧驱动三者，共用一个 eased 值，
    // 图标放大到 1 的那一刻圆环正好画满 100。
    setTimeout((): void => {
      this.animStart = Date.now();
      this.stepAnim();
    }, 120);
    // 闪屏整体淡出，2.3 秒开始，0.4 秒淡完，2.7 秒回调
    setTimeout((): void => {
      animateTo({ duration: 400, curve: Curve.EaseIn }, (): void => {
        this.splashOpacity = 0;
      });
    }, 2300);
    setTimeout((): void => { this.onDone(); }, 2700);
  }

  build() {
    Column() {
      Stack() {
        // 画一圈的环形动画：Progress Ring 从 0 到 100 真正逐段绘制，描边加粗到 10
        Progress({ value: this.ringProgress, total: 100, type: ProgressType.Ring })
          .width(RING_SIZE)
          .height(RING_SIZE)
          .color(this.isDarkTheme() ? '#FFB020' : '#2466E0')
          .backgroundColor(Color.Transparent)
          .style({ strokeWidth: 10 })

        // 图标本体：颜色随用户选择不变，投影 + 顶部高光，与文字同步放大淡入
        Stack() {
          Image(getIconById(this.iconId).res)
            .width(ICON_SIZE)
            .height(ICON_SIZE)
            .borderRadius(34)
            .objectFit(ImageFit.Cover)
          Column()
            .width(ICON_SIZE)
            .height(ICON_SIZE)
            .borderRadius(34)
            .linearGradient({
              angle: 180,
              colors: [['#66FFFFFF', 0], ['#00FFFFFF', 0.55]]
            })
        }
        .width(ICON_SIZE)
        .height(ICON_SIZE)
        .borderRadius(34)
        .opacity(this.iconOpacity)
        .scale({ x: this.iconScale, y: this.iconScale })
        .shadow({ radius: 28, color: '#4D000000', offsetX: 0, offsetY: 14 })
      }
      .width(RING_SIZE)
      .height(RING_SIZE)

      Text('鸿视')
        .fontSize(30)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.isDarkTheme() ? '#FFFFFF' : '#123EA8')
        .margin({ top: 26 })
        .opacity(this.iconOpacity)
        .scale({ x: this.iconScale, y: this.iconScale })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.isDarkTheme() ? '#0E1726' : '#F5F7FB')
    .opacity(this.splashOpacity)
  }
}
