import { UIContext, promptAction, ComponentContent } from '@kit.ArkUI';

/**
 * 自定义说明弹窗参数。
 * 用 ComponentContent + wrapBuilder 从 Ability / 工具函数创建，不依赖页面内 CustomDialogController。
 */
export class NoticeDialogParams {
  title: string = '';
  subtitle: string = '';
  lines: string[] = [];
  raw: boolean = false;
  rawText: string = '';
  controller: promptAction.DialogController;
  onDone: () => void;

  constructor(title: string, subtitle: string, lines: string[],
    controller: promptAction.DialogController, onDone?: () => void, raw: boolean = false, rawText: string = '') {
    this.title = title;
    this.subtitle = subtitle;
    this.lines = lines;
    this.raw = raw;
    this.rawText = rawText;
    this.controller = controller;
    this.onDone = onDone ?? ((): void => {});
  }
}

/** 通用说明弹窗内容：正文左对齐 + 自动编号 */
@Builder
export function NoticeDialogContent(params: NoticeDialogParams): void {
  Column({ space: 12 }) {
    Text(params.title)
      .fontSize(20)
      .fontWeight(FontWeight.Bold)
      .fontColor($r('app.color.font_primary'))
      .textAlign(TextAlign.Start)
      .width('100%')

    if (params.subtitle.length > 0) {
      Text(params.subtitle)
        .fontSize(14)
        .fontColor($r('app.color.font_secondary'))
        .textAlign(TextAlign.Start)
        .width('100%')
    }

    Scroll() {
      if (params.raw) {
        Text(params.rawText)
          .fontSize(14)
          .fontColor($r('app.color.font_primary'))
          .textAlign(TextAlign.Start)
          .lineHeight(22)
          .width('100%')
      } else {
        Column({ space: 10 }) {
          ForEach(params.lines, (line: string, index: number) => {
            Row({ space: 8 }) {
              Text((index + 1) + '.')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.brand'))
                .width(22)
                .textAlign(TextAlign.Start)
              Text(line)
                .fontSize(14)
                .fontColor($r('app.color.font_primary'))
                .textAlign(TextAlign.Start)
                .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Top)
          }, (line: string, index: number): string => index + '_' + line)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ right: 2 })
      }
    }
    .width('100%')
    .constraintSize({ maxHeight: 420 })
    .align(Alignment.TopStart)

    Row() {
      Blank()
      Text('知道了')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.font_on_brand'))
        .backgroundColor($r('app.color.brand'))
        .borderRadius(16)
        .padding({ left: 20, right: 20, top: 10, bottom: 10 })
        .height(44)
        .onClick(() => {
          // 先关闭当前弹窗，再打开下一个；先 onDone 会在旧弹窗未关闭时叠加新弹窗，部分机型会闪退
          params.controller.close();
          params.onDone();
        })
    }
    .width('100%')
  }
  .width('100%')
  .padding(20)
  .backgroundColor($r('app.color.comp_background_card'))
  .borderRadius(20)
  .alignItems(HorizontalAlign.Start)
}

export interface NoticeLineResult {
  subtitle: string;
  lines: string[];
}

/** 把正文按行拆开并去掉项目符号，便于统一编号；标题行和版本抬头不编号 */
export function noticeLines(body: string, title: string): NoticeLineResult {
  const lines: string[] = [];
  const raw: string[] = body.split('\n');
  for (let i = 0; i < raw.length; i++) {
    const original: string = raw[i].trim();
    if (original.length === 0 || original === title) continue;
    if (/^\d+\.\d+\.\d+\s*更新内容/.test(original)) {
      // 版本抬头作为副标题单独展示，不参与编号
      continue;
    }
    const cleaned: string = original.replace(/^[·•*\-]\s*/, '').replace(/^\d+[.、)]\s*/, '');
    if (cleaned.length > 0) lines.push(cleaned);
  }
  const result: NoticeLineResult = { subtitle: '', lines: lines };
  return result;
}

/** 显示自定义说明弹窗；onDone 在关闭时触发，用于串联「版权声明 → 版本更新」 */
export function openNoticeDialog(uiContext: UIContext, title: string, body: string,
  onDone?: () => void, raw: boolean = false): void {
  try {
    const subtitle: string = /^\d+\.\d+\.\d+\s*更新内容/m.test(body)
      ? (body.split('\n').find((l: string): boolean => /更新内容/.test(l)) ?? '').trim()
      : '';
    const parsed = noticeLines(body, title);
    const controller: promptAction.DialogController = new promptAction.DialogController();
    const params: NoticeDialogParams =
      new NoticeDialogParams(title, subtitle, parsed.lines, controller, onDone, raw, body);
    const content: ComponentContent<NoticeDialogParams> =
      new ComponentContent<NoticeDialogParams>(uiContext, wrapBuilder(NoticeDialogContent), params);
    const options: promptAction.BaseDialogOptions = { autoCancel: false };
    uiContext.getPromptAction().openCustomDialogWithController(content, controller, options)
      .catch((_e: Error): void => {});
  } catch (_e) {
    if (onDone) onDone();
  }
}
