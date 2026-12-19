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
  @Prop sheetHeight: number = 480;
  @Prop showClose: boolean = true;
  @StorageProp('isDarkMode') isDark: boolean = false;
  @State sheetVisible: boolean = false;
  onClose: () => void = (): void => {};
  @BuilderParam content: () => void;

  aboutToAppear(): void {
    this.sheetVisible = this.show;
  }

  onShowChange(): void {
    this.sheetVisible = this.show;
  }

  @Builder
  sheetTitle() {
    Column() {
      Text(this.title)
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(Palette.textPrimary(this.isDark))
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      if (this.subtitle.length > 0) {
        Text(this.subtitle)
          .fontSize(12)
          .fontColor(Palette.textSecondary(this.isDark))
          .width('100%')
          .margin({ top: 2 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 16, right: 48, top: 8, bottom: 6 })
  }

  @Builder
  sheetContent() {
    Scroll() {
      Column() {
        this.content()
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  build() {
    Column() {
    }
    .width('100%')
    .height(0)
    .bindSheet($$this.sheetVisible, this.sheetContent(), {
      height: this.sheetHeight,
      dragBar: true,
      showClose: this.showClose,
      title: this.title.length > 0 ? this.sheetTitle : undefined,
      preferType: SheetType.BOTTOM,
      backgroundColor: Palette.surface(this.isDark),
      onDisappear: () => { this.onClose(); }
    })
  }
}
