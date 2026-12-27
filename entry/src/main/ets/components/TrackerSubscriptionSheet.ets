/**
 * TrackerSubscriptionSheet.ets —— 磁力 Tracker 订阅源编辑面板。
 *
 * 用户可填写一个或多个返回纯文本 tracker 列表的订阅地址（每行一个），
 * 保存后立即拉取并合并更新；留空则恢复默认 adysec 订阅源。
 */
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { Palette } from '../utils/ThemeManager';
import { BottomSheet } from './BottomSheet';
import {
  MagnetTrackerService, TrackerSubscriptionParse, MagnetTrackerUpdateResult,
  TRACKER_SOURCE_URL, TRACKER_DEFAULT_SOURCES
} from '../service/MagnetTrackerService';

@Component
export struct TrackerSubscriptionSheet {
  @Prop isDark: boolean = false;
  @State private urlsText: string = '';
  @State private busy: boolean = false;
  @State private errorText: string = '';
  onClose: () => void = (): void => {};
  onChanged: () => void = (): void => {};

  aboutToAppear(): void {
    this.urlsText = MagnetTrackerService.getInstance().getSubscriptionUrls().join('\n');
  }

  private async saveAndUpdate(reset: boolean): Promise<void> {
    if (this.busy) return;
    const service: MagnetTrackerService = MagnetTrackerService.getInstance();
    let urls: string[] = [];
    if (reset) {
      urls = [];
      this.urlsText = TRACKER_DEFAULT_SOURCES.join('\n');
    } else {
      const parsed: TrackerSubscriptionParse = service.parseSubscriptionInput(this.urlsText);
      if (parsed.invalid.length > 0) {
        this.errorText = '有 ' + parsed.invalid.length + ' 行地址格式不正确，请填写 http:// 或 https:// 开头的订阅地址';
        return;
      }
      urls = parsed.urls;
      this.errorText = '';
    }
    this.busy = true;
    let saved: boolean = false;
    try {
      saved = await service.setSubscriptionUrls(urls);
    } catch (_e) {
      saved = false;
    }
    if (!saved) {
      this.busy = false;
      this.errorText = '订阅地址保存失败，请重试';
      return;
    }
    let res: MagnetTrackerUpdateResult = { ok: false, count: 0, message: 'Tracker 更新失败' };
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      res = await service.updateNow(ctx);
    } catch (_e) {
      res = { ok: false, count: 0, message: 'Tracker 更新失败' };
    }
    this.busy = false;
    this.onChanged();
    promptAction.showToast({ message: res.message });
    if (res.ok) this.onClose();
  }

  build() {
    BottomSheet({
      show: true,
      title: 'Tracker 订阅源',
      sheetHeight: 0,
      onClose: (): void => { if (!this.busy) this.onClose(); }
    }) {
      Column() {
        Text('填写返回纯文本 Tracker 列表的订阅地址（每行一个，支持 http/https）。更新时会依次拉取、合并去重后用于磁力下载；留空使用默认订阅源。')
          .fontSize(12)
          .fontColor(Palette.textSecondary(this.isDark))
          .width('100%')
          .lineHeight(18)

        TextArea({
          text: this.urlsText,
          placeholder: TRACKER_SOURCE_URL + '\n每行一个订阅地址'
        })
          .width('100%')
          .height(120)
          .fontSize(13)
          .fontColor(Palette.textPrimary(this.isDark))
          .placeholderColor(Palette.textTertiary(this.isDark))
          .backgroundColor($r('app.color.comp_background_chip'))
          .borderRadius(10)
          .padding({ left: 12, right: 12, top: 10, bottom: 10 })
          .copyOption(CopyOptions.LocalDevice)
          .margin({ top: 12 })
          .onChange((val: string): void => {
            this.urlsText = val;
            if (this.errorText.length > 0) this.errorText = '';
          })

        if (this.errorText.length > 0) {
          Text(this.errorText)
            .fontSize(12)
            .fontColor($r('app.color.warning'))
            .width('100%')
            .margin({ top: 8 })
        }

        Text('默认订阅源（多镜像并发，任一可访问即可更新）：\n' + TRACKER_DEFAULT_SOURCES.join('\n'))
          .fontSize(11)
          .fontColor(Palette.textTertiary(this.isDark))
          .width('100%')
          .lineHeight(16)
          .margin({ top: 8 })

        Row({ space: 8 }) {
          Button('取消')
            .fontSize(13)
            .fontColor(Palette.textPrimary(this.isDark))
            .backgroundColor($r('app.color.comp_background_chip'))
            .height(40)
            .layoutWeight(1)
            .padding(0)
            .borderRadius(10)
            .enabled(!this.busy)
            .onClick((): void => { this.onClose(); })
          Button('恢复默认')
            .fontSize(13)
            .fontColor(Palette.textPrimary(this.isDark))
            .backgroundColor($r('app.color.comp_background_chip'))
            .height(40)
            .layoutWeight(1)
            .padding(0)
            .borderRadius(10)
            .enabled(!this.busy)
            .opacity(this.busy ? 0.45 : 1)
            .onClick((): void => { this.saveAndUpdate(true); })
          Button(this.busy ? '更新中…' : '保存并更新')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.font_on_brand'))
            .backgroundColor(Palette.accentFill())
            .height(40)
            .layoutWeight(1)
            .padding(0)
            .borderRadius(10)
            .enabled(!this.busy)
            .opacity(this.busy ? 0.6 : 1)
            .onClick((): void => { this.saveAndUpdate(false); })
        }
        .width('100%')
        .margin({ top: 16 })
      }
      .width('100%')
    }
  }
}
