@Component
export struct EpisodeSidePanel {
  @Prop title: string = '';
  @Prop subtitle: string = '';
  @Prop names: string[] = [];
  @Prop selectedIndex: number = 0;
  onSelect: (index: number) => void = (_index: number): void => {};
  onClose: () => void = (): void => {};

  private shortName(name: string): string {
    const m: RegExpMatchArray | null = name.match(/第?\s*(\d+)\s*[集话期]?/);
    if (m !== null && m.length > 1) {
      return m[1];
    }
    return name;
  }

  build() {
    Column() {
      Row() {
        Text(this.title.length > 0 ? this.title : '选集')
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.media_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text('×')
          .fontSize(24)
          .fontColor($r('app.color.media_text_tertiary'))
          .width(44)
          .height(44)
          .textAlign(TextAlign.Center)
          .stateStyles({ pressed: { opacity: 0.6 } })
          .onClick(() => { this.onClose(); })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.subtitle.length > 0) {
        Text(this.subtitle)
          .fontSize(12)
          .fontColor($r('app.color.media_text_muted'))
          .width('100%')
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ top: 2, bottom: 10 })
      } else {
        Row().height(10)
      }

      Grid() {
        ForEach(this.names, (name: string, index: number) => {
          GridItem() {
            Stack({ alignContent: Alignment.TopEnd }) {
              Text(this.shortName(name))
                .fontSize(16)
                .fontWeight(index === this.selectedIndex ? FontWeight.Bold : FontWeight.Medium)
                .fontColor(index === this.selectedIndex ? $r('app.color.media_selected') : $r('app.color.media_text'))
                .width('100%')
                .height(52)
                .textAlign(TextAlign.Center)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .backgroundColor($r('app.color.media_overlay'))
                .borderRadius(16)
                .border({
                  width: index === this.selectedIndex ? 1.5 : 0,
                  color: index === this.selectedIndex ? $r('app.color.media_selected') : $r('app.color.transparent')
                })

            }
            .width('100%')
            .height(52)
            .stateStyles({ pressed: { opacity: 0.6 } })
            .onClick(() => { this.onSelect(index); })
          }
        }, (name: string, index: number): string => name + '_' + index)
      }
      .columnsTemplate('1fr 1fr 1fr 1fr 1fr')
      .columnsGap(8)
      .rowsGap(8)
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('33%')
    .height('100%')
    .padding({ left: 12, right: 16, top: 16, bottom: 16 })
    .backgroundColor($r('app.color.media_panel'))
    .linearGradient({
      angle: 90,
      colors: [[$r('app.color.transparent'), 0.0], [$r('app.color.media_gradient_start'), 0.45], [$r('app.color.media_side_scrim_2'), 0.85], [$r('app.color.media_side_scrim_3'), 1.0]]
    })
    .hitTestBehavior(HitTestMode.Default)
    .focusable(true)
  }
}
