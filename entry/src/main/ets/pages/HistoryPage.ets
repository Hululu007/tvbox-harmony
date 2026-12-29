/**
 * 历史记录页
 * 展示观看历史，点击进入详情页，支持删除单条/清空
 */
import { router, promptAction } from '@kit.ArkUI';
import { openMpvPlayer } from '../utils/MpvLaunchHelper';
import { HistoryRecord, HistoryRepository } from '../data/Database';
import { CoverRepairService } from '../services/CoverRepairService';
import { NetworkImage } from '../components/NetworkImage';
import { VB_LG, VB_MD, VB_SM, getGridColumns, VerticalBreakpoint, getTopSafeAreaVp, getTopSafeAreaSync, getBottomSafeAreaVp, getLeftSafeAreaVp, getRightSafeAreaVp, getBreakpoint, Breakpoint, BP_SM, isWide } from '../utils/ScreenAdapter';
import { ResponsiveWindowObserver } from '../utils/ResponsiveWindowObserver';
import { DS } from '../utils/DesignSystem';
import { Palette } from '../utils/ThemeManager';
import { GlassScene, blurStyleFor, blurOptions, tintFor, materialFor } from '../utils/MaterialSpec';
import { display } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { PageNav } from '../components/PageNav';
import { FloatingTabBar } from '../components/FloatingTabBar';

interface ToastOptions {
  message: string;
  duration?: number;
}

interface MpHistoryEpisode {
  name: string;
  url: string;
}

@Entry
@Component
struct HistoryPage {
  @State records: HistoryRecord[] = [];
  /** 长按选中的记录 key（sourceKey|vodId）：选中后卡片右上角弹出删除按钮 */
  @State private selectedKey: string = '';
  /** 点删除按钮时短暂屏蔽卡片点击，防止事件穿透误进播放 */
  private suppressNavUntil: number = 0;
  @State scrollY: number = 0;
  @State private navTouching: boolean = false;
  @State loading: boolean = true;
  @State topSafe: number = AppStorage.get<number>('SAFE_TOP') ?? 0;
  @State bottomSafe: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State leftSafe: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightSafe: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  @State bp: Breakpoint = BP_SM;
  @State isLand: boolean = false;
  @State vbp: VerticalBreakpoint = VB_LG;
  private responsiveObserver = new ResponsiveWindowObserver((bp: Breakpoint, isLand: boolean, vbp: VerticalBreakpoint): void => {
    this.bp = bp;
    this.isLand = isLand;
    this.vbp = vbp;
});

  @StorageProp('isDarkMode') isDark: boolean = true;
    private foldListener: (s: display.FoldStatus) => void = (_s: display.FoldStatus): void => { this.displayListener(0); };
  private displayListener: (id: number) => void = (_id: number): void => {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    getLeftSafeAreaVp(ctx).then((v: number): void => { this.leftSafe = v + DS.cornerInset(this.bp); });
    getRightSafeAreaVp(ctx).then((v: number): void => { this.rightSafe = v + DS.cornerInset(this.bp); });
  };
  /** avoidAreaChange 回调引用：匿名回调无法 off，会导致监听随进出页面累积并钉住整个页面实例 */
  private avoidCb: ((data: window.AvoidAreaOptions) => void) | null = null;
  /** 注册监听时用的窗口实例，供 aboutToDisappear 里 off 用 */
  private avoidWin: window.Window | null = null;


  aboutToAppear(): void {
    try { this.responsiveObserver.attach(this.getUIContext().getHostContext() as common.UIAbilityContext); } catch (_eResp) {}
    this.loadRecords();
    this.initSafeArea();
  }

  onPageShow(): void {
    this.loadRecords();
  }

  aboutToDisappear(): void {
    this.responsiveObserver.detach();
    if (this.avoidWin && this.avoidCb) {
      try { this.avoidWin.off('avoidAreaChange', this.avoidCb); } catch (_eOff) {}
      this.avoidCb = null;
      this.avoidWin = null;
    }

    try { display.off('change', this.displayListener); display.off('foldStatusChange', this.foldListener); } catch (e) {}
  }

  private async initSafeArea(): Promise<void> {
    try { display.on('change', this.displayListener); display.on('foldStatusChange', this.foldListener); } catch (e) {}
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.topSafe = await getTopSafeAreaVp(ctx);
    this.bottomSafe = await getBottomSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    this.leftSafe = await getLeftSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    this.rightSafe = await getRightSafeAreaVp(ctx) + DS.cornerInset(this.bp);
    try {
      const win: window.Window = await window.getLastWindow(ctx);
      this.avoidWin = win;
      this.avoidCb = (data): void => {
        if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          const h: number = data.area.bottomRect.height;
          if (h > 0) { this.bottomSafe = px2vp(h) + DS.cornerInset(this.bp); }
        } else if (data.type === window.AvoidAreaType.TYPE_SYSTEM || data.type === window.AvoidAreaType.TYPE_CUTOUT) {
          const th: number = getTopSafeAreaSync(win);
          if (th > 0) { this.topSafe = th; }
        }
      };
      win.on('avoidAreaChange', this.avoidCb);
    } catch (e) {
    }
  }

  private async loadRecords(): Promise<void> {
    this.loading = true;
    this.selectedKey = '';
    try {
      this.records = await HistoryRepository.getAll(100);
      this.repairCovers().catch((): void => {});
    } catch (e) {
      this.records = [];
    } finally {
      this.loading = false;
    }
  }

  private async repairCovers(): Promise<void> {
    const targets: HistoryRecord[] = this.records.filter((r: HistoryRecord): boolean => CoverRepairService.needsRepair(r.pic));
    if (targets.length === 0) return;
    await CoverRepairService.repairHistory(targets, (rec: HistoryRecord): void => {
      const idx: number = this.records.findIndex((r: HistoryRecord): boolean => r.vodId === rec.vodId && r.sourceKey === rec.sourceKey);
      if (idx >= 0) {
        this.records[idx].pic = rec.pic;
        this.records = [...this.records];
      }
    });
  }

  /** 清空前二次确认，避免误触清空全部观看历史 */
  private confirmClearAll(): void {
    if (this.records.length === 0) return;
    promptAction.showDialog({
      title: '清空观看历史',
      message: '确定清空全部 ' + this.records.length + ' 条观看记录吗？此操作不可撤销。',
      buttons: [
        { text: '取消', color: $r('app.color.dialog_action_secondary') },
        { text: '清空', color: $r('app.color.dialog_action_primary') }
      ]
    }).then((r): void => {
      if (r.index === 1) { this.clearAll(); }
    }).catch((): void => {});
  }

  private async clearAll(): Promise<void> {
    try {
      await HistoryRepository.clearAll();
      this.records = [];
      this.selectedKey = '';
      promptAction.showToast({ message: '已清空观看历史' } as ToastOptions);
    } catch (e) {
    }
  }

  private recordKey(rec: HistoryRecord): string {
    return rec.sourceKey + '|' + rec.vodId;
  }

  private async deleteOne(rec: HistoryRecord): Promise<void> {
    try {
      await HistoryRepository.delete(rec.vodId, rec.sourceKey);
      this.records = this.records.filter((r: HistoryRecord): boolean => !(r.vodId === rec.vodId && r.sourceKey === rec.sourceKey));
      if (this.selectedKey === this.recordKey(rec)) { this.selectedKey = ''; }
      promptAction.showToast({ message: '已删除观看记录' } as ToastOptions);
    } catch (e) {
    }
  }

  private async openDetail(rec: HistoryRecord): Promise<void> {
    const engine: string = await PreferencesUtil.get('player_engine', 'mpv 内核');
    const epUrl: string = rec.epUrl ?? '';
    // 听书记录（AudioSession 落盘 playerEngine='音频播放'，或选集是听书页/音频直链）续播走独立 AVPlayer
    if (epUrl.length > 0 && this.isAudioHistory(rec, epUrl)) {
      let episodes: MpHistoryEpisode[] = [];
      try { episodes = JSON.parse(rec.episodes ?? '[]') as MpHistoryEpisode[]; } catch (_e) { episodes = []; }
      if (episodes.length === 0) {
        episodes = [{ name: rec.epName.length > 0 ? rec.epName : '第1集', url: epUrl }];
      }
      router.pushUrl({
        url: 'pages/AudioPlayerPage',
        params: {
          vodId: rec.vodId,
          sourceKey: rec.sourceKey,
          name: rec.name,
          flag: rec.flag,
          epIndex: rec.epIndex,
          epName: rec.epName,
          epUrl: epUrl,
          pic: rec.pic,
          resumeMs: rec.position,
          episodes: episodes
        }
      }).catch((_e: Object): void => {
        promptAction.showToast({ message: '打开听书播放器失败，请重试' });
      });
      return;
    }
    if (engine === 'mpv 内核' && epUrl.length > 0) {
      let episodes: MpHistoryEpisode[] = [];
      try { episodes = JSON.parse(rec.episodes ?? '[]') as MpHistoryEpisode[]; } catch (_e) { episodes = []; }
      try {
        const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
        openMpvPlayer(this.getUIContext().getRouter(), ctx, {
          bundleName: 'com.wyf.tvbox',
          abilityName: 'MpvPlayerAbility',
          parameters: {
            returnToApp: true,
            url: epUrl,
            title: rec.name + (rec.epName.length > 0 ? ' · ' + rec.epName : ''),
            headers: {},
            resumeMs: rec.position,
            epIndex: rec.epIndex,
            episodes: episodes,
            sourceKey: rec.sourceKey,
            flag: rec.flag,
            vodId: rec.vodId,
            name: rec.name,
            pic: rec.pic,
            speed: Number(PreferencesUtil.getSync('default_play_speed', '1')) || 1
          }
        }).then((ok: boolean): void => {
          if (!ok) { promptAction.showToast({ message: '续播失败，请重试' }); }
        });
      } catch (e) {
        promptAction.showToast({ message: '续播失败，请重试' });
      }
      return;
    }
    // 系统内核：直接进播放器，PlayerPage 会按 vodId/sourceKey 恢复对应集数和进度
    router.pushUrl({
      url: 'pages/PlayerPage',
      params: {
        vodId: rec.vodId,
        sourceKey: rec.sourceKey,
        name: rec.name,
        pic: rec.pic,
        flag: rec.flag,
        epIndex: rec.epIndex,
        epName: rec.epName,
        epUrl: epUrl
      }
    });
  }

  /** 是否听书记录：优先用落盘的 playerEngine，其次按详情/选集 URL 特征判断（isMusic=true、page/aplay、音频后缀） */
  private isAudioHistory(rec: HistoryRecord, epUrl: string): boolean {
    if (rec.playerEngine === '音频播放') return true;
    const text: string = `${rec.vodId} ${epUrl}`.toLowerCase();
    if (text.indexOf('isvideo=true') >= 0) return false;
    if (text.indexOf('ismusic=true') >= 0 || text.indexOf('ignorevideo=true') >= 0) return true;
    if (text.indexOf('hiker://page/aplay') >= 0 || text.indexOf('hiker://page/audio') >= 0) return true;
    return /\.(mp3|m4a|m4b|aac|flac|wav|ogg|opus)(\?|#|$)/i.test(epUrl);
  }

  private formatProgress(position: number, duration: number): string {    if (duration <= 0 || position <= 0) { return ''; }
    const p: number = Math.min(1, position / duration);
    const m: number = Math.floor(position / 60000);
    const s: number = Math.floor((position % 60000) / 1000);
    return (m < 10 ? '0' : '') + m + ':' + (s < 10 ? '0' : '') + s + ' / ' + Math.round(p * 100) + '%';
  }

  // 统一页面转场：淡入淡出替代系统默认滑动，消除大屏切换跳切感
  pageTransition() {
    PageTransitionEnter({ type: RouteType.None, duration: 150, curve: Curve.EaseOut })
      .opacity(0)
    PageTransitionExit({ type: RouteType.None, duration: 120, curve: Curve.EaseIn })
      .opacity(0)
  }

  build() {
    Stack() {
      PageNav({ title: '观看历史', topInset: this.topSafe, isDark: this.isDark, actionText: '清空', onAction: () => { this.confirmClearAll(); } , autoHideTopBar: true, scrollY: this.scrollY }) {
        Column() {
          if (this.records.length > 0) {
            Scroll() {
              Row() {
              GridRow({
              columns: { xs: 2, sm: 3, md: this.vbp === VB_MD ? 3 : 4, lg: this.vbp === VB_SM ? 6 : 5, xl: 6 },
              breakpoints: { value: ['320vp', '600vp', '840vp', '1440vp'], reference: BreakpointsReference.WindowSize },
              gutter: { x: 10, y: 12 }
            }) {
              ForEach(this.records, (rec: HistoryRecord, index: number) => {
                GridCol({ span: 1 }) {
                  Stack({ alignContent: Alignment.TopEnd }) {
                    Column() {
                      Stack({ alignContent: Alignment.BottomStart }) {
                        if (rec.pic.length > 0) {
                          NetworkImage({ imageUrl: rec.pic, radius: 4, imageFit: ImageFit.Cover })
                        } else {
                          Column()
                            .width('100%')
                            .height('100%')
                            .backgroundColor(Palette.surface(this.isDark))
                            .borderRadius(4)
                        }
                        if (rec.epName.length > 0) {
                          Text(rec.epName)
                            .fontSize(12)
                            .fontColor(Palette.textPrimary(this.isDark))
                            .backgroundColor($r('app.color.media_gradient_start'))
                            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                            .borderRadius(4)
                            .margin({ left: 4, bottom: 4 })
                            .maxLines(1)
                            .textOverflow({ overflow: TextOverflow.Ellipsis })
                        }
                      }
                      .width('100%')
                      .aspectRatio(0.72)

                      Text(rec.name)
                        .fontSize(14)
                        .fontColor(Palette.textPrimary(this.isDark))
                        .maxLines(1)
                        .textAlign(TextAlign.Center)
                        .textOverflow({ overflow: TextOverflow.MARQUEE })
                        .width('100%')
                        .margin({ top: 4 })

                      if (this.formatProgress(rec.position, rec.duration).length > 0) {
                        Text(this.formatProgress(rec.position, rec.duration))
                          .fontSize(12)
                          .fontColor(Palette.textSecondary(this.isDark))
                          .maxLines(1)
                          .margin({ top: 2 })
                      }
                    }
                    .width('100%')
                    .alignItems(HorizontalAlign.Center)
                    .border({
                      width: this.selectedKey === this.recordKey(rec) ? 2 : 0,
                      color: Palette.accent(),
                      radius: 8
                    })
                    .clickEffect({ level: ClickEffectLevel.MIDDLE, scale: 0.96 })
                    .onClick(() => {
                      if (Date.now() < this.suppressNavUntil) return;
                      // 有选中项时点击卡片先取消选中，不误进播放
                      if (this.selectedKey.length > 0) { this.selectedKey = ''; return; }
                      this.openDetail(rec);
                    })
                    .gesture(
                      GestureGroup(GestureMode.Exclusive,
                        // 长按或图片向左滑动：选中该记录并弹出删除按钮
                        LongPressGesture({ repeat: false, duration: 500 })
                          .onAction((): void => { this.selectedKey = this.recordKey(rec); }),
                        // 用 PanGesture 而不是 SwipeGesture：SwipeGesture 受 speed 阈值限制，慢速拖动不触发
                        PanGesture({ fingers: 1, direction: PanDirection.Left, distance: 24 })
                          .onActionEnd((event: GestureEvent): void => {
                            if (event.offsetX <= -24) {
                              this.selectedKey = this.recordKey(rec);
                            }
                          })
                      )
                    )
                    // 长按选中后卡片右上角弹出删除按钮
                    if (this.selectedKey === this.recordKey(rec)) {
                      Text('删除')
                        .fontSize(12)
                        .fontColor($r('app.color.font_on_brand'))
                        .backgroundColor($r('app.color.danger'))
                        .borderRadius(12)
                        .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                        .margin({ top: 6, right: 6 })
                        .stateStyles({
                          pressed: { opacity: 0.6 },
                          disabled: { opacity: 0.4 }
                        })
                        .accessibilityDescription('删除选中的观看记录')
                        .onClick(() => {
                          this.suppressNavUntil = Date.now() + 400;
                          this.deleteOne(rec);
                        })
                    }
                  }
                  .width('100%')
                }
              }, (rec: HistoryRecord, index: number): string => index + '_' + rec.vodId + '_' + rec.sourceKey + '_' + (this.selectedKey === this.recordKey(rec) ? '1' : '0'))
              }
              .padding({ left: 12, right: 12, top: 12, bottom: 12 + this.bottomSafe })
              .width('100%')
              .constraintSize({ maxWidth: 1280 })
              }
              .padding({ top: this.topSafe + 56 })
              .width('100%')
              .justifyContent(FlexAlign.Center)
            }
            .layoutWeight(1)
            .width('100%')
            .scrollBar(BarState.Off)
            .edgeEffect(EdgeEffect.Spring)
            .align(Alignment.TopStart)
            .onDidScroll((_x: number, y: number): void => { if (this.navTouching) { this.scrollY = y; } })
            .onTouch((event: TouchEvent): void => { this.navTouching = event.type === TouchType.Down || event.type === TouchType.Move; })
          } else {
            Column() {
              Text(this.loading ? '加载中...' : '暂无观看历史')
                .fontSize(16)
                .fontColor(Palette.textSecondary(this.isDark))
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          }
        }
        .width('100%')
        .height('100%')
        .padding({ left: this.leftSafe, right: this.rightSafe })
        .backgroundColor(Palette.bg(this.isDark))
      }
      FloatingTabBar({
        active: 'history',
        isLand: this.isLand,
        isDark: this.isDark,
        rightInset: this.rightSafe,
        bottomInset: this.bottomSafe,
        show: true
      })
    }
    .width('100%')
    .height('100%')
  }
}
