/**
 * 系统半模态面板（bindSheet）统一外壳。
 * 条件挂载用法：if (show) { BottomSheet({ show: true, title: '...', onClose: () => { this.show = false; } }) { ... } }
 * 遮罩、圆角、拖拽条、关闭按钮、安全区与系统材质由框架负责。
 */
import { Palette } from '../utils/ThemeManager';

@Component
export struct BottomSheet {
  @Prop @Watch('onShowChange') show: boolean = false;
  @Prop title: string = '';
  @Prop subtitle: string = '';
  @Prop sheetHeight: number = 0;
  @Prop mediaStyle: boolean = false;
  @Prop sidePanel: boolean = false;
  @Prop panelWidth: number = 320;
  @Prop showClose: boolean = true;
  /** 半模态形态：手机用底部弹窗，宽屏用居中弹窗，跟随 HarmonyOS 响应式弹窗规范 */
  @Prop preferType: SheetType = SheetType.BOTTOM;
  /** 为 false 时隐藏关闭按钮、禁用拖拽手势，并拦截系统 dismiss（用于检测中不可中断的场景） */
  @Prop cancelable: boolean = true;
  @StorageProp('isDarkMode') isDark: boolean = false;
  @State sheetVisible: boolean = false;
  onClose: () => void = (): void => {};
  @BuilderParam content: () => void;

  private showTimer: number = -1;

  aboutToAppear(): void {
    if (this.sidePanel) {
      return;
    }
    // 延后一帧再弹出，确保 bindSheet 走系统弹出动画
    this.showTimer = setTimeout(() => {
      this.showTimer = -1;
      if (this.show) {
        this.sheetVisible = true;
      }
    }, 16);
  }

  aboutToDisappear(): void {
    if (this.showTimer !== -1) {
      clearTimeout(this.showTimer);
      this.showTimer = -1;
    }
  }

  onShowChange(): void {
    this.sheetVisible = this.show;
  }

  @Builder
  mediaHeader() {
    Row() {
      Column() {
        Text(this.title)
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.media_text'))
          .width('100%')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.subtitle.length > 0) {
          Text(this.subtitle)
            .fontSize(12)
            .fontColor($r('app.color.media_text_secondary'))
            .width('100%')
            .maxLines(2)
            .margin({ top: 2 })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Text('×')
        .fontSize(24)
        .fontColor($r('app.color.media_text'))
        .width(44)
        .height(44)
        .textAlign(TextAlign.Center)
        .stateStyles({ pressed: { opacity: 0.6 } })
        .onClick(() => { this.onClose(); })
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .margin({ bottom: 4 })
  }

  @Builder
  contentColumn() {
    Column() {
      if (this.mediaStyle && this.title.length > 0) {
        this.mediaHeader()
      }
      this.content()
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 24 })
  }

  @Builder
  sheetContent() {
    if (this.sheetHeight > 0) {
      Scroll() {
        this.contentColumn()
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    } else {
      this.contentColumn()
    }
  }

  build() {
    if (this.sidePanel) {
      Row() {
        Row()
          .layoutWeight(1)
          .height('100%')
          .enabled(this.show)
          .hitTestBehavior(this.show ? HitTestMode.Default : HitTestMode.None)
          .onClick(() => { this.onClose(); })
        Column() {
          Row() {
            Column() {
              if (this.title.length > 0) {
                Text(this.title)
                  .fontSize(18)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(this.mediaStyle ? $r('app.color.media_text') : Palette.textPrimary(this.isDark))
                  .width('100%')
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              if (this.subtitle.length > 0) {
                Text(this.subtitle)
                  .fontSize(12)
                  .fontColor(this.mediaStyle ? $r('app.color.media_text_secondary') : Palette.textSecondary(this.isDark))
                  .width('100%')
                  .maxLines(2)
                  .margin({ top: 2 })
              }
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            Text('×')
              .fontSize(24)
              .fontColor(this.mediaStyle ? $r('app.color.media_text') : Palette.textPrimary(this.isDark))
              .width(44)
              .height(44)
              .textAlign(TextAlign.Center)
              .stateStyles({ pressed: { opacity: 0.6 } })
              .onClick(() => { this.onClose(); })
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)

          Scroll() {
            Column() {
              this.content()
            }
            .width('100%')
            .padding({ left: 4, right: 4, top: 6, bottom: 16 })
          }
          .layoutWeight(1)
          .width('100%')
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
        }
        .width(this.panelWidth)
        .height('100%')
        .padding({ left: 12, right: 12, top: 12, bottom: 8 })
        .backgroundColor(this.mediaStyle ? $r('app.color.media_panel') : Palette.surface(this.isDark))
        .linearGradient({
          angle: 90,
          colors: [[$r('app.color.transparent'), 0.0], [$r('app.color.media_gradient_start'), 0.45], [$r('app.color.media_side_scrim_2'), 0.85], [$r('app.color.media_side_scrim_3'), 1.0]]
        })
        .focusable(this.show)
        .hitTestBehavior(HitTestMode.Default)
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.End)
      .translate({ x: this.show ? 0 : this.panelWidth + 40 })
      .opacity(this.show ? 1 : 0)
      .animation({ duration: 220, curve: Curve.EaseInOut })
      // Default：弹窗打开时自身与遮罩层接管命中测试（子组件仍可点击），阻断底层进度条/手势穿透
      .hitTestBehavior(this.show ? HitTestMode.Default : HitTestMode.None)
      .zIndex(60)
    } else {
      Column() {
      }
      .width('100%')
      .height(0)
      .bindSheet($$this.sheetVisible, this.sheetContent(), {
        height: this.sheetHeight > 0 ? this.sheetHeight : SheetSize.FIT_CONTENT,
        dragBar: this.cancelable,
        title: this.title.length > 0 && !this.mediaStyle ? { title: this.title, subtitle: this.subtitle } : undefined,
        showClose: this.cancelable ? (this.mediaStyle ? false : this.showClose) : false,
        preferType: this.preferType,
        backgroundColor: this.mediaStyle ? $r('app.color.media_panel') : Palette.surface(this.isDark),
        // 检测进行中（cancelable=false）拦截下拉、返回键、点击遮罩等所有系统关闭路径；
        // 只有 cancelable=true 时才真正执行 dismiss，避免 onDisappear 反向触发 onClose。
        onWillDismiss: (action: DismissSheetAction): void => {
          if (this.cancelable) {
            action.dismiss();
          }
        },
        onDisappear: () => { this.onClose(); }
      })
    }
  }
}
