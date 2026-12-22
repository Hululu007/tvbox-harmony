/**
 * OrientationToggle - 播放器横竖屏/自适应切换按钮
 *
 * 两个播放器内核共用，保持 HarmonyOS Symbol 映射、无障碍描述与命中行为一致：
 * - system：screen_rotation_1（自动旋转）
 * - portrait：rectangle_portrait
 * - landscape：rectangle_portrait 旋转 90°（系统符号库无横屏专用矩形）
 */
@Component
export struct OrientationToggle {
  @Prop mode: string = 'system';
  @Prop marginLeft: boolean = false;
  onToggle: () => void = (): void => {};

  private description(): string {
    if (this.mode === 'portrait') {
      return '当前强制竖屏，点击切换强制横屏';
    }
    if (this.mode === 'landscape') {
      return '当前强制横屏，点击切换自适应';
    }
    return '当前自适应横竖屏，点击切换强制竖屏';
  }

  build() {
    Stack() {
      SymbolGlyph(this.mode === 'system'
        ? $r('sys.symbol.screen_rotation_1')
        : $r('sys.symbol.rectangle_portrait'))
        .fontSize(20)
        .fontColor([$r('app.color.media_text')])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .rotate({ angle: this.mode === 'landscape' ? 90 : 0 })
    }
    .width(32)
    .height(32)
    .borderRadius(16)
    .alignContent(Alignment.Center)
    .accessibilityDescription(this.description())
    .hitTestBehavior(HitTestMode.Block)
    .onClick(() => { this.onToggle(); })
    .margin(this.marginLeft ? { left: 8 } : { right: 8 })
  }
}
