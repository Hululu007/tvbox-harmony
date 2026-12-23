/**
 * 视频卡片 —— 影音娱乐类主流海报卡
 * 2:3 竖版封面 + 右上集数角标 + 底部渐变 + 标题单行跑马灯（与历史记录一致）
 */
import { VodItem } from '../model/Movie';
import { NetworkImage } from './NetworkImage';
import { Breakpoint, BP_SM } from '../utils/ScreenAdapter';
import { DS } from '../utils/DesignSystem';
import { Palette } from '../utils/ThemeManager';

@Component
export struct VodCard {
  // 普通字段不参与深拷贝：@Prop 整个 VodItem 会在每次父级重建时逐字段拷贝；
  // 展示字段用轻量 @Prop，完整 item 仅用于点击回调传递。
  item: VodItem = {
    id: '', tid: 0, name: '', type: '', pic: '', lang: '',
    area: '', year: 0, state: '', note: '', actor: '',
    director: '', des: '', sourceKey: '', tag: '', action: '', last: ''
  };
  @Prop pic: string = '';
  @Prop note: string = '';
  @Prop title: string = '';
  focused: boolean = false;
  bp: Breakpoint = BP_SM;
  @StorageProp('isDarkMode') isDark: boolean = true;
  onItemClick: (item: VodItem) => void = () => {};

  build() {
    Column() {
      Stack({ alignContent: Alignment.TopEnd }) {
        if (this.pic.length > 0) {
          NetworkImage({ imageUrl: this.pic, radius: DS.cardRadius(this.bp), imageFit: ImageFit.Cover })
        } else {
          Column()
            .width('100%')
            .height('100%')
            .backgroundColor($r('app.color.comp_background_elevated'))
            .borderRadius(DS.cardRadius(this.bp))
        }

        // 右上角集数/状态角标：黑半透明底 + 白字（影视 App 通用）
        if (this.note.length > 0) {
          Text(this.note)
            .fontSize(DS.cardBadgeFont(this.bp))
            .fontColor($r('app.color.media_text'))
            .backgroundColor($r('app.color.scrim'))
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(4)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: '85%' })
            .margin({ top: 6, right: 6 })
        }
      }
      .width('100%')
      .aspectRatio(DS.posterRatio)
      .borderRadius(DS.cardRadius(this.bp))
      .border({ width: this.focused ? 2 : 0, color: Palette.accent(), radius: DS.cardRadius(this.bp) })
      .clip(true)

      // 标题：单行不换行，过长时按历史记录的方式滚动显示
      Text(this.title)
        .fontSize(DS.cardTitleFont(this.bp))
        .fontColor(Palette.textPrimary(this.isDark))
        .fontWeight(FontWeight.Medium)
        .maxLines(1)
        .textAlign(TextAlign.Center)
        .textOverflow({ overflow: TextOverflow.MARQUEE })
        .width('100%')
        .margin({ top: 8 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .clickEffect({ level: ClickEffectLevel.MIDDLE, scale: 0.96 })
    .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
    .accessibilityDescription('查看详情：' + this.title)
    .onClick(() => this.onItemClick(this.item))
  }
}
