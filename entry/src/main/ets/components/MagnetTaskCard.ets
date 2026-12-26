/**
 * MagnetTaskCard.ets —— 磁力任务卡片子组件（稳定 key = taskId）。
 *
 * 卡片数据放在 @Observed 模型里，子组件用 @ObjectLink 订阅：
 * 父页面轮询刷新时只更新模型字段，组件实例复用不销毁重建，
 * 解决原先 ForEach key 混入速度/进度导致每 500ms 重建整张卡片的问题。
 */
import { MagnetFileItem } from '../api/MagnetEngine';
import { Palette } from '../utils/ThemeManager';

const MAX_COLLAPSED_FILES: number = 6;

@Observed
export class MagnetTaskCardModel {
  taskId: number = 0;
  title: string = '';
  stateText: string = '';
  /** 0=暂停 1=获取元数据 2=已完成 3=下载中 */
  stateTone: number = 0;
  progress: number = 0;
  sizeLine: string = '';
  speedText: string = '';
  metaLine: string = '';
  metaWarn: boolean = false;
  hasMeta: boolean = false;
  paused: boolean = false;
  expanded: boolean = false;
  filesExpandedAll: boolean = false;
  fileHasMeta: boolean = false;
  fileCount: number = 0;
  selectedIndex: number = -1;
  fileItems: MagnetFileItem[] = [];
  filesVersion: number = 0;
  fileSig: string = '';
}

@Component
export struct MagnetTaskCard {
  @ObjectLink model: MagnetTaskCardModel;
  @StorageProp('isDarkMode') isDark: boolean = false;
  onPlay: (id: number) => void = (id: number): void => { if (id < 0) return; };
  onTogglePause: (id: number) => void = (id: number): void => { if (id < 0) return; };
  onRemove: (id: number) => void = (id: number): void => { if (id < 0) return; };
  onToggleExpand: (id: number) => void = (id: number): void => { if (id < 0) return; };
  onSelectFile: (index: number) => void = (index: number): void => { if (index < 0) return; };
  onToggleFilesExpand: () => void = (): void => {};

  private stateColor(): Resource {
    if (this.model.stateTone === 0) return Palette.textSecondary(this.isDark);
    if (this.model.stateTone === 2) return $r('app.color.success');
    return Palette.accent();
  }

  private stateChipBg(): Resource {
    if (this.model.stateTone === 0) return $r('app.color.comp_background_chip');
    return $r('app.color.brand_container');
  }

  private progressColor(): Resource {
    if (this.model.stateTone === 0) return $r('app.color.font_tertiary');
    if (this.model.stateTone === 2) return $r('app.color.success');
    return $r('app.color.brand_fill');
  }

  private formatSize(n: number): string {
    if (n <= 0) return '0 B';
    if (n < 1024) return n + ' B';
    if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
    if (n < 1024 * 1024 * 1024) return (n / 1024 / 1024).toFixed(1) + ' MB';
    return (n / 1024 / 1024 / 1024).toFixed(2) + ' GB';
  }

  private isSelected(index: number): boolean {
    return this.model.selectedIndex === index;
  }

  @Builder
  FileRow(f: MagnetFileItem) {
    Row({ space: 8 }) {
      Text(f.path)
        .fontSize(12)
        .fontColor(this.isSelected(f.index) ? Palette.accent() : Palette.textPrimary(this.isDark))
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.formatSize(f.size))
        .fontSize(11)
        .fontColor(Palette.textSecondary(this.isDark))
      if (this.isSelected(f.index)) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(14)
          .fontColor([Palette.accent()])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
    }
    .width('100%')
    .padding({ left: 8, right: 8, top: 8, bottom: 8 })
    .borderRadius(8)
    .backgroundColor(this.isSelected(f.index) ? $r('app.color.brand_container') : Color.Transparent)
    .onClick((): void => { this.onSelectFile(f.index); })
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        Text(this.model.title)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.textPrimary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        if (!this.model.hasMeta && !this.model.paused) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color(Palette.accent())
        }
        Text(this.model.stateText)
          .fontSize(11)
          .fontColor(this.stateColor())
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .borderRadius(9)
          .backgroundColor(this.stateChipBg())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width('100%')
          .height(5)
          .borderRadius(2.5)
          .backgroundColor($r('app.color.border_divider'))
        Row()
          .width(this.model.progress + '%')
          .height(5)
          .borderRadius(2.5)
          .backgroundColor(this.progressColor())
      }
      .width('100%')
      .height(5)
      .margin({ top: 10 })

      Row() {
        Text(this.model.sizeLine)
          .fontSize(11)
          .fontColor(Palette.textSecondary(this.isDark))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.model.speedText.length > 0) {
          Text(this.model.speedText)
            .fontSize(11)
            .fontColor(Palette.accent())
            .margin({ left: 8 })
        }
      }
      .width('100%')
      .margin({ top: 6 })

      Text(this.model.metaLine)
        .fontSize(11)
        .fontColor(this.model.metaWarn ? $r('app.color.warning') : Palette.textTertiary(this.isDark))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .margin({ top: 4 })

      Row({ space: 8 }) {
        Button('播放')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.font_on_brand'))
          .backgroundColor(Palette.accentFill())
          .height(34)
          .layoutWeight(1)
          .padding(0)
          .borderRadius(17)
          .enabled(this.model.hasMeta)
          .opacity(this.model.hasMeta ? 1 : 0.45)
          .onClick((): void => { this.onPlay(this.model.taskId); })
        Button(this.model.paused ? '开始' : '暂停')
          .fontSize(13)
          .fontColor(Palette.textPrimary(this.isDark))
          .backgroundColor($r('app.color.comp_background_chip'))
          .height(34)
          .layoutWeight(1)
          .padding(0)
          .borderRadius(17)
          .onClick((): void => { this.onTogglePause(this.model.taskId); })
        Button('删除')
          .fontSize(13)
          .fontColor($r('app.color.danger'))
          .backgroundColor($r('app.color.comp_background_chip'))
          .height(34)
          .layoutWeight(1)
          .padding(0)
          .borderRadius(17)
          .onClick((): void => { this.onRemove(this.model.taskId); })
        if (this.model.hasMeta) {
          Button(this.model.expanded ? '收起' : '文件')
            .fontSize(13)
            .fontColor(Palette.textPrimary(this.isDark))
            .backgroundColor($r('app.color.comp_background_chip'))
            .height(34)
            .layoutWeight(1)
            .padding(0)
            .borderRadius(17)
            .onClick((): void => { this.onToggleExpand(this.model.taskId); })
        }
      }
      .width('100%')
      .margin({ top: 10 })

      if (this.model.expanded) {
        Divider()
          .strokeWidth(0.5)
          .color(Palette.border(this.isDark))
          .margin({ top: 10, bottom: 8 })
        Row() {
          Text('文件列表（' + this.model.fileCount + '）')
            .fontSize(12)
            .fontColor(Palette.textSecondary(this.isDark))
          Blank()
          Text('点击文件可指定播放')
            .fontSize(11)
            .fontColor(Palette.textTertiary(this.isDark))
        }
        .width('100%')

        if (this.model.fileHasMeta) {
          ForEach(this.model.fileItems, (f: MagnetFileItem): void => {
            this.FileRow(f)
          }, (f: MagnetFileItem): string =>
            String(this.model.filesVersion) + '_' + f.index + '_' + (this.isSelected(f.index) ? 1 : 0))

          if (this.model.fileCount > MAX_COLLAPSED_FILES) {
            Row() {
              Text(this.model.filesExpandedAll
                ? '收起文件列表'
                : ('展开全部 ' + this.model.fileCount + ' 个文件'))
                .fontSize(12)
                .fontColor(Palette.accent())
            }
            .width('100%')
            .justifyContent(FlexAlign.Center)
            .padding({ top: 8, bottom: 4 })
            .onClick((): void => { this.onToggleFilesExpand(); })
          }
        } else {
          Row({ space: 8 }) {
            LoadingProgress()
              .width(14)
              .height(14)
              .color(Palette.accent())
            Text('正在读取文件列表…')
              .fontSize(12)
              .fontColor(Palette.textSecondary(this.isDark))
          }
          .width('100%')
          .padding({ top: 8, bottom: 4 })
        }
      }
    }
    .width('100%')
    .padding(14)
    .backgroundColor(Palette.surface(this.isDark))
    .borderRadius(16)
    .border({ width: 0.5, color: Palette.border(this.isDark) })
    .margin({ bottom: 10 })
  }
}
