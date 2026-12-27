/**
 * 线路切换半模态面板（设置页「线路切换」菜单的独立复用版）。
 * 首页点击左上角 APP 图标直接原地弹出，不跳转设置页；支持按类型 TAB / 搜索过滤、
 * 点击线路直接切换（TVBox / 猫源重新加载配置，海阔激活独立规则）、编辑名称与删除。
 */
import { promptAction } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { getApiConfig } from '../api/ApiConfig';
import { clearPlaybackTokenCache } from '../utils/PlaybackUrlResolver';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { formatError } from '../utils/HttpUtil';
import { DS } from '../utils/DesignSystem';
import { BP_KEY, BP_SM, Breakpoint } from '../utils/ScreenAdapter';
import { Palette } from '../utils/ThemeManager';
import {
  ConfigLine, LineScanRecord, loadConfigLines, saveConfigLines, createConfigLine, defaultLineName,
  getActiveHikerKey, getActiveLineKind, lineKindLabel, setActiveLine,
  LINE_KIND_CATVOD, LINE_KIND_HIKER, LINE_KIND_TVBOX,
  loadLineScanRecords, getLineScanRecord, deleteLineScanRecord, formatScanTime, formatScanAge
} from '../utils/ConfigLineStore';
import {
  HikerIndexEntry, deleteHikerRule, loadSupportedHikerEntries, isHikerRuleKeySupported
} from '../utils/HikerRuleStore';
import { LineScanService, askLineRescanDecision } from '../service/LineScanService';
import { BottomSheet } from './BottomSheet';

interface LineSwitchTabItem {
  key: string;
  label: string;
  count: number;
}

interface LineSwitchGroup {
  key: string;
  title: string;
  lines: ConfigLine[];
  /** 列表版本签名：线路增删改名后变化，驱动外层 ForEach 重建分组内容 */
  sig: string;
}

const PREF_KEY_CONFIG_URL: string = 'config_url';

@Component
export struct LineSwitchSheet {
  /** 关闭面板（不切换） */
  onClose: () => void = (): void => {};
  /** 切换开始：宿主页可立即清空旧数据进入 loading 态 */
  onSwitchStart: () => void = (): void => {};
  /** 切换已应用（成功或失败后恢复）：宿主页关闭面板并按当前线路重新加载 */
  onSwitched: () => void = (): void => {};
  @StorageProp('isDarkMode') isDark: boolean = false;
  @StorageProp(BP_KEY) bp: Breakpoint = BP_SM;

  @State private configLines: ConfigLine[] = [];
  @State private hikerLines: ConfigLine[] = [];
  @State private lineRecordMap: Record<string, LineScanRecord> = {};
  @State private lineSwitchTab: string = LINE_KIND_TVBOX;
  @State private lineSwitchKeyword: string = '';
  @State private lineSwitchGroups: LineSwitchGroup[] = [];
  @State private lineSwitchTabs: LineSwitchTabItem[] = [];
  @State private showEditLineDialog: boolean = false;
  @State private editLineName: string = '';
  @State private switching: boolean = false;
  private editingLineIndex: number = -1;
  private lineSwitchRev: number = 0;
  private activeLineKind: string = LINE_KIND_TVBOX;
  private activeHikerKey: string = '';
  private configUrl: string = '';

  aboutToAppear(): void {
    this.activeLineKind = getActiveLineKind();
    this.activeHikerKey = getActiveHikerKey();
    this.configUrl = PreferencesUtil.getSync(PREF_KEY_CONFIG_URL, '');
    this.reloadLines();
    this.lineRecordMap = loadLineScanRecords();
    // 默认落在当前激活线路所属类型 TAB
    this.lineSwitchTab = this.activeLineKind === LINE_KIND_HIKER ? LINE_KIND_HIKER
      : (this.activeLineKind === LINE_KIND_CATVOD ? LINE_KIND_CATVOD : LINE_KIND_TVBOX);
    this.lineSwitchKeyword = '';
    this.refreshLineSwitchList();
  }

  /** 读取已保存线路并合并已导入的海阔规则为独立线路 */
  private reloadLines(): void {
    this.configLines = this.mergeHikerLines(loadConfigLines());
    this.hikerLines = this.configLines.filter((l: ConfigLine): boolean => l.kind === LINE_KIND_HIKER);
  }

  private mergeHikerLines(lines: ConfigLine[]): ConfigLine[] {
    const out: ConfigLine[] = lines.filter((l: ConfigLine): boolean => l.kind !== LINE_KIND_HIKER);
    const entries: HikerIndexEntry[] = loadSupportedHikerEntries();
    for (const e of entries) {
      if (!e.enabled) continue;
      const old: ConfigLine | undefined = lines.find(
        (l: ConfigLine): boolean => l.url === e.key && l.kind === LINE_KIND_HIKER);
      out.push(createConfigLine(e.key,
        old !== undefined && old.name.length > 0 ? old.name : e.name, LINE_KIND_HIKER));
    }
    return out;
  }

  private lineKindGroupKey(kind: string): string {
    if (kind === LINE_KIND_CATVOD || kind === LINE_KIND_HIKER) return kind;
    return LINE_KIND_TVBOX;
  }

  /** 按类型 TAB 与关键字刷新分组列表，「全部」下当前激活类型排最前 */
  private refreshLineSwitchList(): void {
    const counts: Record<string, number> = {};
    counts[LINE_KIND_TVBOX] = 0;
    counts[LINE_KIND_CATVOD] = 0;
    counts[LINE_KIND_HIKER] = 0;
    for (const l of this.configLines) {
      const k: string = this.lineKindGroupKey(l.kind);
      counts[k] = (counts[k] ?? 0) + 1;
    }
    this.lineSwitchTabs = [
      { key: 'all', label: '全部', count: this.configLines.length },
      { key: LINE_KIND_TVBOX, label: 'TVBox', count: counts[LINE_KIND_TVBOX] },
      { key: LINE_KIND_CATVOD, label: '猫源', count: counts[LINE_KIND_CATVOD] },
      { key: LINE_KIND_HIKER, label: '海阔', count: counts[LINE_KIND_HIKER] }
    ];

    let keys: string[] = [LINE_KIND_TVBOX, LINE_KIND_CATVOD, LINE_KIND_HIKER];
    if (this.lineSwitchTab === 'all') {
      const activeKind: string = this.lineKindGroupKey(this.activeLineKind);
      keys = [activeKind].concat(keys.filter((k: string): boolean => k !== activeKind));
    } else if (keys.indexOf(this.lineSwitchTab) >= 0) {
      keys = [this.lineSwitchTab];
    }
    const titles: Record<string, string> = {};
    titles[LINE_KIND_TVBOX] = 'TVBox 配置线路';
    titles[LINE_KIND_CATVOD] = '猫源配置线路';
    titles[LINE_KIND_HIKER] = '海阔独立线路（仅显示该规则源，不与其他线路混合）';

    const kw: string = this.lineSwitchKeyword.trim().toLowerCase();
    const groups: LineSwitchGroup[] = [];
    for (const k of keys) {
      const lines: ConfigLine[] = [];
      for (const l of this.configLines) {
        if (this.lineKindGroupKey(l.kind) !== k) continue;
        if (kw.length > 0 && l.name.toLowerCase().indexOf(kw) < 0
          && l.url.toLowerCase().indexOf(kw) < 0
          && lineKindLabel(l.kind).toLowerCase().indexOf(kw) < 0) continue;
        lines.push(l);
      }
      if (lines.length > 0) groups.push({ key: k, title: titles[k], lines: lines, sig: '' });
    }
    this.lineSwitchRev++;
    const sig: string = String(this.lineSwitchRev);
    for (const g of groups) g.sig = sig;
    this.lineSwitchGroups = groups;
  }

  private isLineActive(item: ConfigLine): boolean {
    if (item.kind === LINE_KIND_HIKER) {
      return this.activeLineKind === LINE_KIND_HIKER && this.activeHikerKey === item.url;
    }
    return this.activeLineKind !== LINE_KIND_HIKER && item.url === this.configUrl;
  }

  private refreshActiveState(): void {
    this.activeLineKind = getActiveLineKind();
    this.activeHikerKey = getActiveHikerKey();
    this.configUrl = PreferencesUtil.getSync(PREF_KEY_CONFIG_URL, '');
  }

  /** 点击线路：与设置页切换行为一致（海阔激活规则；TVBox/猫源询问是否重新检测后再加载并检测/回放） */
  private async selectLine(item: ConfigLine): Promise<void> {
    if (this.switching) return;
    if (this.isLineActive(item)) {
      promptAction.showToast({ message: '已是当前线路' });
      this.onClose();
      return;
    }
    if (item.kind === LINE_KIND_HIKER) {
      if (!isHikerRuleKeySupported(item.url)) {
        promptAction.showToast({ message: '非视频类线路不支持' });
        return;
      }
      this.switching = true;
      AppStorage.setOrCreate<boolean>('hiker_line_switching', true);
      try {
        this.onSwitchStart();
        const ok: boolean = await getApiConfig().loadHikerLine(item.url);
        if (!ok) {
          promptAction.showToast({ message: '海阔规则不可用，请重新导入' });
          this.onSwitched();
          return;
        }
        await setActiveLine(LINE_KIND_HIKER, item.url);
        this.refreshActiveState();
        AppStorage.setOrCreate<number>('runtime_version', Date.now());
        hilog.info(0x0001, 'HomePage', 'switch line to hiker key=%{public}s name=%{public}s',
          item.url, item.name);
        this.onSwitched();
      } catch (e) {
        promptAction.showToast({ message: '线路切换失败：' + formatError(e as Object) });
        this.onSwitched();
      } finally {
        AppStorage.setOrCreate<boolean>('hiker_line_switching', false);
        this.switching = false;
      }
      return;
    }
    // 与设置页 selectHistoryUrl 相同：按历史检测记录弹「是否重新检测该线路」
    const decision: 'rescan' | 'replay' | 'cancel' = await askLineRescanDecision(item.url);
    if (decision === 'cancel') return;
    const replayRecord: LineScanRecord | null = decision === 'replay'
      ? getLineScanRecord(item.url) : null;
    this.switching = true;
    try {
      this.onSwitchStart();
      promptAction.showToast({ message: '正在切换线路…' });
      clearPlaybackTokenCache();
      const cfg = getApiConfig();
      cfg.markUserConfigLoadStart();
      cfg.beginConfigSwitch();
      let errMsg: string = '';
      try {
        try { await cfg.drainAllSpiderOps(); } catch (_e) { /* 忽略等待失败，继续切换 */ }
        const ok: boolean = await cfg.loadConfig(item.url, item.kind);
        if (!ok) errMsg = '配置加载失败';
      } catch (e) {
        errMsg = formatError(e as Object);
      } finally {
        cfg.endConfigSwitch();
        cfg.markUserConfigLoadEnd();
      }
      if (errMsg.length > 0) {
        hilog.warn(0x0001, 'HomePage', 'switch line failed kind=%{public}s url=%{public}s err=%{public}s',
          item.kind, item.url, errMsg);
        promptAction.showToast({ message: '线路切换失败：' + errMsg, duration: 3500 });
        this.onSwitched();
        return;
      }
      const activeKind: string = item.kind === LINE_KIND_CATVOD ? LINE_KIND_CATVOD : LINE_KIND_TVBOX;
      await setActiveLine(activeKind, '');
      this.refreshActiveState();
      AppStorage.setOrCreate<number>('runtime_version', Date.now());
      const scanSvc: LineScanService = LineScanService.getInstance();
      scanSvc.configUrl = item.url;
      scanSvc.pendingLineUrl = item.url;
      scanSvc.currentSourceKey = cfg.getHomeSourceKey();
      hilog.info(0x0001, 'HomePage', 'switch line done kind=%{public}s name=%{public}s autoScan=%{public}s',
        item.kind, item.name, decision);
      this.onSwitched();
      // 与设置页一致：配置加载完成后执行全源检测，或回放历史检测结果
      setTimeout((): void => {
        if (decision === 'rescan') {
          promptAction.showToast({ message: '配置加载成功，正在检测可用源' });
          scanSvc.scanAllSources(false).catch((_e: Object): void => {});
        } else if (replayRecord !== null) {
          promptAction.showToast({ message: '已加载配置，显示上次检测结果' });
          scanSvc.replayLineScanRecord(replayRecord).catch((_e: Object): void => {});
        }
      }, 16);
    } catch (e) {
      promptAction.showToast({ message: '线路切换失败：' + formatError(e as Object) });
      this.onSwitched();
    } finally {
      this.switching = false;
    }
  }

  /** 编辑线路名称 */
  private openEditLineDialog(index: number): void {
    if (index < 0 || index >= this.configLines.length) return;
    this.editingLineIndex = index;
    this.editLineName = this.configLines[index].name;
    this.showEditLineDialog = true;
  }

  private async commitEditLine(): Promise<void> {
    const idx: number = this.editingLineIndex;
    if (idx < 0 || idx >= this.configLines.length) {
      this.showEditLineDialog = false;
      return;
    }
    const out: ConfigLine[] = this.configLines.slice();
    const old: ConfigLine = out[idx];
    out[idx] = createConfigLine(old.url,
      this.editLineName.trim().length > 0 ? this.editLineName.trim() : defaultLineName(old.url), old.kind);
    this.configLines = out;
    await saveConfigLines(out);
    this.refreshActiveState();
    this.showEditLineDialog = false;
    this.refreshLineSwitchList();
    promptAction.showToast({ message: '线路名称已保存' });
  }

  /** 删除线路（同设置页行为：海阔线路同时删除规则；激活线路被删除时回到未指定状态） */
  private async removeLine(line: string): Promise<void> {
    const found: ConfigLine | undefined = this.configLines.find((l: ConfigLine): boolean => l.url === line);
    const removeActive: boolean = found !== undefined && this.isLineActive(found);
    if (found !== undefined && found.kind === LINE_KIND_HIKER) {
      deleteHikerRule(line);
      if (this.activeHikerKey === line) {
        await setActiveLine(LINE_KIND_TVBOX, '');
      }
    }
    this.configLines = this.configLines.filter((l: ConfigLine): boolean => l.url !== line);
    this.hikerLines = this.configLines.filter((l: ConfigLine): boolean => l.kind === LINE_KIND_HIKER);
    await deleteLineScanRecord(line);
    await saveConfigLines(this.configLines);
    this.lineRecordMap = loadLineScanRecords();
    this.refreshActiveState();
    this.refreshLineSwitchList();
    if (removeActive) {
      promptAction.showToast({ message: '已删除当前线路，请选择或导入其他线路' });
    } else {
      promptAction.showToast({ message: '已删除线路' });
    }
  }

  @Builder
  LineScanSummary(rec: LineScanRecord | undefined) {
    if (rec !== undefined && rec.scannedAt > 0) {
      Column() {
        Text('上次检测：' + formatScanTime(rec.scannedAt) + '（' + formatScanAge(rec.scannedAt) + '）')
          .fontSize(11)
          .fontColor(Palette.textSecondary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 4 })
        Text('共 ' + rec.total + ' 源 · 成功 ' + rec.ok + ' · 失败 ' + rec.fail)
          .fontSize(11)
          .fontColor(rec.ok > 0 ? $r('app.color.success') : Palette.textTertiary(this.isDark))
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
    } else {
      Text('点击切换线路（可按需重新检测或回放上次结果）')
        .fontSize(11)
        .fontColor(Palette.textTertiary(this.isDark))
        .margin({ top: 4 })
    }
  }

  @Builder
  LineSwitchTabBar() {
    Row() {
      ForEach(this.lineSwitchTabs, (tab: LineSwitchTabItem) => {
        Column() {
          Text(tab.label + ' (' + tab.count + ')')
            .fontSize(DS.smallFont(this.bp))
            .fontColor(tab.key === this.lineSwitchTab ? Palette.accent() : Palette.textSecondary(this.isDark))
            .fontWeight(tab.key === this.lineSwitchTab ? FontWeight.Medium : FontWeight.Normal)
            .maxLines(1)
          Row()
            .width(tab.key === this.lineSwitchTab ? DS.indicatorWidth : 0)
            .height(DS.indicatorHeight)
            .borderRadius(DS.indicatorHeight / 2)
            .backgroundColor(Palette.accentFill())
            .margin({ top: 4 })
        }
        .layoutWeight(1)
        .padding({ top: 4, bottom: 4 })
        .accessibilityDescription(tab.label)
        .stateStyles({ pressed: { opacity: 0.6 } })
        .onClick(() => {
          this.lineSwitchTab = tab.key;
          this.refreshLineSwitchList();
        })
      }, (tab: LineSwitchTabItem): string => 'lstab_' + tab.key + '_' + tab.count)
    }
    .width('100%')
    .border({ width: { bottom: 0.5 }, color: Palette.glassBorder(this.isDark) })
    .margin({ bottom: 8 })
  }

  @Builder
  LineSwitchRow(item: ConfigLine) {
    Row() {
      Column() {
        Row({ space: 6 }) {
          Text('[' + lineKindLabel(item.kind) + ']')
            .fontSize(11)
            .fontColor(Palette.textSecondary(this.isDark))
            .padding({ left: 5, right: 5, top: 2, bottom: 2 })
            .borderRadius(4)
            .backgroundColor($r('app.color.comp_background_chip'))
          Text((this.isLineActive(item) ? '● ' : '○ ') + item.name)
            .fontSize(14)
            .fontColor(this.isLineActive(item) ? Palette.accent() : Palette.textPrimary(this.isDark))
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        Text(item.url.length > 64 ? item.url.substring(0, 64) + '…' : item.url)
          .fontSize(12)
          .fontColor(Palette.textTertiary(this.isDark))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 2 })
        if (item.kind === LINE_KIND_HIKER) {
          Text('独立规则线路 · 点击切换后仅显示该规则源')
            .fontSize(11)
            .fontColor(Palette.textSecondary(this.isDark))
            .margin({ top: 4 })
        } else {
          this.LineScanSummary(this.lineRecordMap[item.url])
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .padding({ left: 4, right: 8, top: 2, bottom: 2 })
      .onClick(() => {
        this.selectLine(item);
      })

      Column({ space: 8 }) {
        Text('编辑')
          .fontSize(12)
          .fontColor(Palette.accent())
          .padding({ left: 6, right: 6, top: 4, bottom: 4 })
          .onClick(() => {
            const idx: number = this.configLines.findIndex((l: ConfigLine): boolean => l.url === item.url);
            this.openEditLineDialog(idx);
          })
        Text('删除')
          .fontSize(12)
          .fontColor($r('app.color.warning'))
          .padding({ left: 6, right: 6, top: 4, bottom: 4 })
          .onClick(() => {
            this.removeLine(item.url);
          })
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ left: 8, right: 8, top: 8, bottom: 8 })
    .margin({ bottom: 6 })
    .borderRadius(8)
    .backgroundColor($r('app.color.comp_background_chip'))
  }

  /** 线路切换主面板 */
  @Builder
  MainSheet() {
    BottomSheet({
      show: true,
      title: '线路切换',
      sheetHeight: 560,
      preferType: (this.bp === BP_SM) ? SheetType.BOTTOM : SheetType.CENTER,
      onClose: (): void => { this.onClose(); }
    }) {
      Column() {
        TextInput({ text: this.lineSwitchKeyword, placeholder: '搜索线路名称或地址（当前 TAB 内过滤）' })
          .type(InputType.Normal)
          .width('100%')
          .height(40)
          .fontSize(13)
          .fontColor(Palette.textPrimary(this.isDark))
          .backgroundColor($r('app.color.comp_background_chip'))
          .borderRadius(8)
          .padding({ left: 10, right: 10 })
          .onChange((val: string): void => {
            this.lineSwitchKeyword = val;
            this.refreshLineSwitchList();
          })

        this.LineSwitchTabBar()

        if (this.lineSwitchGroups.length > 0) {
          Scroll() {
            Column() {
              ForEach(this.lineSwitchGroups, (grp: LineSwitchGroup) => {
                Column({ space: 6 }) {
                  Text(grp.title + ' · ' + grp.lines.length + ' 条')
                    .fontSize(12)
                    .fontColor(grp.key === LINE_KIND_HIKER ? Palette.accent() : Palette.textSecondary(this.isDark))
                    .width('100%')
                    .margin({ top: 4, bottom: 2 })
                  ForEach(grp.lines, (item: ConfigLine) => {
                    this.LineSwitchRow(item)
                  }, (item: ConfigLine): string => 'lsw_' + grp.sig + '_' + item.kind + '_' + item.url + '_' + item.name)
                }
                .width('100%')
              }, (grp: LineSwitchGroup): string => 'lswgrp_' + grp.key + '_' + grp.sig)
            }
            .width('100%')
          }
          .height(320)
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring)
          .margin({ bottom: 8 })
        } else {
          Column() {
            Text(this.lineSwitchKeyword.length > 0 ? '当前类型下没有匹配的线路' : '该类型暂无线路')
              .fontSize(13)
              .fontColor(Palette.textTertiary(this.isDark))
          }
          .width('100%')
          .height(220)
          .justifyContent(FlexAlign.Center)
        }

        Text('共 ' + this.configLines.length + ' 条线路（海阔独立线路 ' + this.hikerLines.length
          + ' 条），点击线路切换并按需检测；可编辑或删除')
          .fontSize(11)
          .fontColor(Palette.textTertiary(this.isDark))
          .width('100%')
          .margin({ bottom: 6 })

        Button(this.switching ? '正在切换…' : '关闭')
          .width('100%')
          .height(40)
          .fontSize(14)
          .fontColor(Palette.textPrimary(this.isDark))
          .backgroundColor($r('app.color.comp_background_chip'))
          .enabled(!this.switching)
          .onClick(() => { this.onClose(); })
      }
      .width('100%')
    }
  }

  /** 编辑线路名称面板 */
  @Builder
  EditSheet() {
    BottomSheet({
      show: true,
      title: '编辑线路名称',
      sheetHeight: 220,
      preferType: (this.bp === BP_SM) ? SheetType.BOTTOM : SheetType.CENTER,
      onClose: (): void => { this.showEditLineDialog = false; }
    }) {
      Column({ space: 10 }) {
        Text('名称（默认取地址最后的文件名，不含后缀）')
          .fontSize(12)
          .fontColor(Palette.textSecondary(this.isDark))
          .width('100%')
        TextInput({ text: this.editLineName, placeholder: '请输入线路名称' })
          .type(InputType.Normal)
          .width('100%')
          .height(44)
          .fontSize(14)
          .fontColor(Palette.textPrimary(this.isDark))
          .backgroundColor($r('app.color.comp_background_chip'))
          .borderRadius(8)
          .padding({ left: 12, right: 12 })
          .onChange((val: string): void => { this.editLineName = val; })

        Row({ space: 8 }) {
          Button('取消')
            .layoutWeight(1)
            .height(40)
            .fontSize(14)
            .fontColor(Palette.textPrimary(this.isDark))
            .backgroundColor($r('app.color.comp_background_chip'))
            .onClick(() => { this.showEditLineDialog = false; })
          Button('保存')
            .layoutWeight(1)
            .height(40)
            .fontSize(14)
            .fontColor(Palette.textPrimary(this.isDark))
            .backgroundColor($r('app.color.comp_background_chip'))
            .onClick(() => { this.commitEditLine(); })
        }
        .width('100%')
      }
      .width('100%')
    }
  }

  build() {
    Stack() {
      this.MainSheet()
      if (this.showEditLineDialog) {
        this.EditSheet()
      }
    }
    .width('100%')
    .height('100%')
  }
}
