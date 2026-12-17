/**
 * 设置 - 备份还原页（兼容外部跳转入口）
 * 实际内容由 BackupRestorePanel 提供，设置页「备份还原」Tab 直接复用同一面板。
 */
import { router } from '@kit.ArkUI';
import { BackupRestorePanel } from '../components/BackupRestorePanel';
import { Palette } from '../utils/ThemeManager';

@Entry
@Component
struct BackupRestorePage {
  @StorageProp('isDarkMode') isDark: boolean = true;

  build() {
    Column() {
      Row() {
        Text('‹').fontSize(28).fontColor(Palette.textPrimary(this.isDark)).width(40)
          .onClick(() => { router.back(); })
        Text('备份还原').fontSize(18).fontWeight(FontWeight.Bold).fontColor(Palette.textPrimary(this.isDark)).layoutWeight(1)
      }
      .width('100%').height(52).padding({ left: 12, right: 16 })
      .backgroundColor(Palette.surface(this.isDark))

      Scroll() {
        BackupRestorePanel()
      }
      .layoutWeight(1)
    }
    .width('100%').height('100%')
    .backgroundColor(Palette.surface(this.isDark))
  }
}
