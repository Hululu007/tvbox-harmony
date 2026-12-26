/**
 * MagnetEntryCard.ets —— 设置页「磁力引擎」独立入口卡片。
 *
 * 展示任务数 / 下载中 / 当前速度等实时概览，点击进入磁力下载管理页；
 * 底部提供 Tracker 状态与手动更新入口（每天也会自动更新一次）。
 * 只在磁力引擎已初始化并轮询到任务时更新数字，不主动初始化会话、不影响设置页性能。
 */
import { router, promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { Palette } from '../utils/ThemeManager';
import { MagnetTaskManager } from '../service/MagnetTaskManager';
import { MagnetTaskState } from '../api/MagnetEngine';
import { MagnetTrackerService, MagnetTrackerStatus, MagnetTrackerUpdateResult } from '../service/MagnetTrackerService';
import { TrackerSubscriptionSheet } from './TrackerSubscriptionSheet';

@Component
export struct MagnetEntryCard {
  @Prop isDark: boolean = false;
  @StorageProp('magnetTasksTick') tick: number = 0;
  @StorageProp('magnetTrackerRevision') @Watch('onTrackerRevision') trackerRevision: number = 0;
  @State private trackerCount: number = 0;
  @State private trackerLastSync: number = 0;
  @State private trackerUpdating: boolean = false;
  @State private trackerSourceCount: number = 1;
  @State private showTrackerSheet: boolean = false;
  private manager: MagnetTaskManager = MagnetTaskManager.getInstance();

  aboutToAppear(): void {
    this.refreshTrackerStatus();
    const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    // 进入磁力引擎标签页时恢复持久化任务（均为暂停状态，不会自动下载）
    this.manager.ensureInit(ctx).then((ok: boolean): void => {
      if (ok) this.refreshTrackerStatus();
    }).catch((): void => {});
    MagnetTrackerService.getInstance().maybeAutoUpdate(ctx).then((updated: boolean): void => {
      if (updated) this.refreshTrackerStatus();
    }).catch((): void => {});
  }

  private onTrackerRevision(): void {
    this.refreshTrackerStatus();
  }

  private refreshTrackerStatus(): void {
    const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const st: MagnetTrackerStatus = MagnetTrackerService.getInstance().status(ctx);
    this.trackerCount = st.count;
    this.trackerLastSync = st.lastSyncMs;
    this.trackerUpdating = MagnetTrackerService.getInstance().isUpdating();
    this.trackerSourceCount = MagnetTrackerService.getInstance().getSubscriptionUrls().length;
  }

  private pad2(n: number): string {
    return n < 10 ? '0' + n : '' + n;
  }

  private formatSyncTime(ms: number): string {
    if (ms <= 0) return '尚未同步';
    const d: Date = new Date(ms);
    const now: Date = new Date();
    const hm: string = this.pad2(d.getHours()) + ':' + this.pad2(d.getMinutes());
    if (d.getFullYear() === now.getFullYear() && d.getMonth() === now.getMonth() && d.getDate() === now.getDate()) {
      return '今天 ' + hm;
    }
    return this.pad2(d.getMonth() + 1) + '-' + this.pad2(d.getDate()) + ' ' + hm;
  }

  private trackerStatusText(): string {
    if (this.trackerUpdating) return '正在获取最新活跃 Tracker 列表…';
    if (this.trackerCount <= 0) return '尚未更新，每天自动获取活跃 Tracker';
    return this.trackerCount + ' 个活跃节点 · ' + this.formatSyncTime(this.trackerLastSync) + '更新';
  }

  private async updateTrackers(): Promise<void> {
    if (this.trackerUpdating) return;
    this.trackerUpdating = true;
    const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const res: MagnetTrackerUpdateResult = await MagnetTrackerService.getInstance().updateNow(ctx);
    this.trackerUpdating = false;
    if (res.ok) {
      this.trackerCount = res.count;
      this.trackerLastSync = Date.now();
    }
    promptAction.showToast({ message: res.message });
  }

  private taskList(): MagnetTaskState[] {
    const _t: number = this.tick;
    return this.manager.getTasks() ?? [];
  }

  private activeCount(): number {
    let n: number = 0;
    for (const t of this.taskList()) {
      if (!t.paused) n++;
    }
    return n;
  }

  private totalSpeed(): number {
    let s: number = 0;
    for (const t of this.taskList()) {
      if (!t.paused && t.downRate > 0) s += t.downRate;
    }
    return s;
  }

  private formatSpeed(n: number): string {
    if (n <= 0) return '0 B/s';
    if (n < 1024) return n + ' B/s';
    if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB/s';
    return (n / 1024 / 1024).toFixed(2) + ' MB/s';
  }

  private summaryText(): string {
    const list: MagnetTaskState[] = this.taskList();
    if (list.length === 0) return '本地 BT 下载与边下边播，仅供合法授权内容';
    const active: number = this.activeCount();
    const speed: number = this.totalSpeed();
    let text: string = '共 ' + list.length + ' 个任务 · ' + active + ' 个下载中';
    if (speed > 0) text += ' · ↓' + this.formatSpeed(speed);
    return text;
  }

  build() {
    Stack() {
      Column() {
      Row() {
        // 左侧品牌色下载图标
        Stack() {
          Text('↓')
            .fontSize(24)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.font_on_brand'))
        }
        .width(46)
        .height(46)
        .borderRadius(15)
        .backgroundColor($r('app.color.brand_fill'))
        .shadow({ radius: 10, color: $r('app.color.shadow_soft'), offsetX: 0, offsetY: 4 })

        Column({ space: 4 }) {
          Row({ space: 8 }) {
            Text('磁力引擎')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(Palette.textPrimary(this.isDark))
            if (this.activeCount() > 0) {
              Text(this.activeCount() + ' 个下载中')
                .fontSize(10)
                .fontColor(Palette.accent())
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .borderRadius(8)
                .backgroundColor($r('app.color.brand_container'))
            }
          }
          .alignItems(VerticalAlign.Center)

          Text(this.summaryText())
            .fontSize(12)
            .fontColor(Palette.textSecondary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .margin({ left: 12 })

        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(16)
          .fontColor([Palette.textTertiary(this.isDark)])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .clickEffect({ level: ClickEffectLevel.LIGHT })
      .accessibilityDescription('磁力引擎，' + this.summaryText())
      .accessibilityRole(AccessibilityRoleType.BUTTON)
      .onClick((): void => {
        router.pushUrl({ url: 'pages/MagnetTasksPage' }).catch((): void => {});
      })

      Divider()
        .strokeWidth(0.5)
        .color(Palette.border(this.isDark))
        .margin({ top: 12, bottom: 10 })

      Row() {
        Column({ space: 3 }) {
          Text('Tracker 节点')
            .fontSize(12)
            .fontColor(Palette.textPrimary(this.isDark))
          Text(this.trackerStatusText())
            .fontSize(11)
            .fontColor(Palette.textSecondary(this.isDark))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('订阅源 ' + this.trackerSourceCount + ' 个 · 修改')
            .fontSize(11)
            .fontColor(Palette.accent())
            .padding({ top: 1, bottom: 1 })
            .onClick((): void => { this.showTrackerSheet = true; })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Text(this.trackerUpdating ? '更新中…' : '更新 Tracker')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.trackerUpdating ? Palette.textTertiary(this.isDark) : Palette.accent())
          .padding({ left: 12, right: 12, top: 7, bottom: 7 })
          .borderRadius(14)
          .backgroundColor(this.trackerUpdating ? $r('app.color.comp_background_chip') : $r('app.color.brand_container'))
          .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } })
          .accessibilityDescription('更新 Tracker 列表')
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .onClick((): void => { this.updateTrackers(); })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 14, bottom: 12 })
      .borderRadius(16)
      .backgroundColor(Palette.surface(this.isDark))
      .border({ width: 0.5, color: Palette.border(this.isDark) })

      if (this.showTrackerSheet) {
        TrackerSubscriptionSheet({
          isDark: this.isDark,
          onClose: (): void => { this.showTrackerSheet = false; },
          onChanged: (): void => { this.refreshTrackerStatus(); }
        })
      }
    }
    .width('100%')
  }
}
