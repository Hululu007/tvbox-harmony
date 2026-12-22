/**
 * 空状态/错误状态组件
 */
import { Palette } from '../utils/ThemeManager';

@Component
export struct EmptyState {
  text: string = '暂无数据';
  /** 补充说明（可选） */
  hint: string = '';
  onRetry: () => void = () => {};
  /** 第二操作按钮文案，为空时不显示 */
  secondaryText: string = '';
  onSecondary: () => void = () => {};

  build() {
    Column() {
      Text(this.text)
        .fontSize(16)
        .fontColor($r('app.color.font_secondary'))
        .margin({ bottom: this.hint.length > 0 ? 8 : 16 })
        .textAlign(TextAlign.Center)
        .padding({ left: 24, right: 24 })
      if (this.hint.length > 0) {
        Text(this.hint)
          .fontSize(13)
          .fontColor($r('app.color.font_tertiary'))
          .margin({ bottom: 16 })
          .textAlign(TextAlign.Center)
          .padding({ left: 24, right: 24 })
      }
      Row({ space: 12 }) {
        Button('重试')
          .fontSize(14)
          .fontColor(Palette.accent())
          .backgroundColor($r('app.color.comp_background_chip'))
          .borderRadius(8)
          .padding({ left: 24, right: 24, top: 8, bottom: 8 })
          .onClick(() => this.onRetry())
        if (this.secondaryText.length > 0) {
          Button(this.secondaryText)
            .fontSize(14)
            .fontColor($r('app.color.font_on_brand'))
            .backgroundColor(Palette.accent())
            .borderRadius(8)
            .padding({ left: 24, right: 24, top: 8, bottom: 8 })
            .onClick(() => this.onSecondary())
        }
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }
}