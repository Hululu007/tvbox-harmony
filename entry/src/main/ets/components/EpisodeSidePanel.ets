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
          .fontColor('#FFFFFFFF')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text('×')
          .fontSize(24)
          .fontColor('#CCFFFFFF')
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
          .fontColor('#B3FFFFFF')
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
                .fontColor(index === this.selectedIndex ? '#FFFFAA33' : '#FFFFFFFF')
                .width('100%')
                .height(52)
                .textAlign(TextAlign.Center)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .backgroundColor('#33FFFFFF')
                .borderRadius(16)
                .border({
                  width: index === this.selectedIndex ? 1.5 : 0,
                  color: index === this.selectedIndex ? '#FFFFAA33' : '#00000000'
                })

              if (index >= 5) {
                Text('VIP')
                  .fontSize(10)
                  .fontWeight(FontWeight.Bold)
                  .fontColor('#FF2A1A00')
                  .backgroundColor('#FFE8D6B0')
                  .borderRadius(8)
                  .padding({ left: 4, right: 4, top: 1, bottom: 1 })
                  .margin({ top: 5, right: 5 })
              }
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
    .width('38%')
    .height('100%')
    .padding({ left: 12, right: 16, top: 16, bottom: 16 })
    .linearGradient({
      angle: 90,
      colors: [['#00000000', 0.0], ['#99000000', 0.45], ['#E6000000', 0.85], ['#F2000000', 1.0]]
    })
    .hitTestBehavior(HitTestMode.Block)
  }
}
