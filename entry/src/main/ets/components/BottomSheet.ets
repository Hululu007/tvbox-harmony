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
  @Prop showClose: boolean = true;
  @StorageProp('isDarkMode') isDark: boolean = false;
  @State sheetVisible: boolean = false;
  onClose: () => void = (): void => {};
  @BuilderParam content: () => void;

  private showTimer: number = -1;

  aboutToAppear(): void {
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
  contentColumn() {
    Column() {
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
    Column() {
    }
    .width('100%')
    .height(0)
    .bindSheet($$this.sheetVisible, this.sheetContent(), {
      height: this.sheetHeight > 0 ? this.sheetHeight : SheetSize.FIT_CONTENT,
      dragBar: true,
      showClose: this.showClose,
      title: this.title.length > 0 ? { title: this.title, subtitle: this.subtitle } : undefined,
      preferType: SheetType.BOTTOM,
      backgroundColor: this.mediaStyle ? $r('app.color.media_panel') : Palette.surface(this.isDark),
      onDisappear: () => { this.onClose(); }
    })
  }
}
