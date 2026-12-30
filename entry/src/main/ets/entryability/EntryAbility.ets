import { ColorHex } from '../utils/ColorHex';
import { AbilityConstant, UIAbility, Want, ConfigurationConstant, Configuration } from '@kit.AbilityKit';
import { ThemeManager } from '../utils/ThemeManager';
import { PreferencesUtil, setPreferencesContext } from '../utils/PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window, KeyboardAvoidMode, uiObserver } from '@kit.ArkUI';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent } from '@kit.AbilityKit';
import { bootJvmAsync, isJvmBootDone } from '../api/JvmBoot';
import { PlaybackManager } from '../utils/PlaybackManager';
import { showLaunchNotices } from '../utils/LaunchNotice';
import { MemoryPressureInfo, runMemoryGuardCheck, shouldWarnMemory, closeMemoryGate, openMemoryGate } from '../utils/MemoryGuard';
import { MaterialPrefs } from '../utils/MaterialPrefs';
import { PanConfig } from '../utils/PanConfig';
import { BackupService } from '../utils/BackupService';
import { fileIo } from '@kit.CoreFileKit';
import { BP_WIDTH, BP_HEIGHT, BP_KEY, BP_IS_LAND, BP_ASPECT, getBreakpointByVp, getVerticalBreakpointByVp } from '../utils/ScreenAdapter';
import { DataCache } from '../utils/DataCache';
import { AudioFloatOverlay } from '../components/AudioFloatOverlay';
import { AudioSessionHolder } from '../playback/AudioSession';
import { isListenVideoEnabled } from '../utils/ListenVideoMode';
import { OrientationManager } from '../utils/OrientationManager';
import { PlayerSystemBars } from '../utils/PlayerSystemBars';
import { MagnetTaskManager } from '../service/MagnetTaskManager';
import qjs from 'libqjs_napi.so';

interface PipFullParams {
  vodId: string;
  sourceKey: string;
  name: string;
  flag: string;
  epIndex: number;
  epName: string;
  epUrl: string;
}

interface PipMpvParams {
  url: string;
  title: string;
  vodId: string;
  sourceKey: string;
  flag: string;
  name: string;
  pic: string;
  resolved: boolean;
}

const DOMAIN: number = 0x0001;

/** mpv 播放失败页点击「用系统内核播放」时带回主进程的 PlayerPage 参数 */
interface SystemPlayerRouteParams {
  forceSystemEngine: boolean;
  vodId: string;
  sourceKey: string;
  name: string;
  flag: string;
  epIndex: number;
  epName: string;
  epUrl: string;
  pic: string;
  resumeMs: number;
  directUrl: string;
  directTitle: string;
  directHeaders: Record<string, string>;
  speed: number;
}

export default class EntryAbility extends UIAbility {
  /** 启动参数（用于自动化测试入口，如 --ps poc python 直达 PythonTestPage） */
  private mPocWant?: Want;
  /** mpv 播放失败页点击「搜索」时带来的关键词（冷启动暂存，页面就绪后再跳转） */
  private pendingSearchKeyword: string = '';
  /** mpv 播放失败页点击「用系统内核播放」时带来的播放参数（冷启动暂存） */
  private pendingPlayerParams: SystemPlayerRouteParams | null = null;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'EntryAbility', 'onCreate');
    this.mPocWant = want;
    const searchKw: string = String(want.parameters?.['searchKeyword'] ?? '').trim();
    if (searchKw.length > 0) { this.pendingSearchKeyword = searchKw; }
    const rawPlayer: Object | undefined = want.parameters?.['playerParams'];
    if (rawPlayer !== undefined && rawPlayer !== null) {
      this.pendingPlayerParams = rawPlayer as SystemPlayerRouteParams;
    }
    setPreferencesContext(this.context);
    BackupService.runScheduledIfDue().catch((_e: Object): void => {});
    AppStorage.setOrCreate('currentColorMode', this.context.config.colorMode);
    AppStorage.setOrCreate<boolean>('appForeground', true);
    ThemeManager.refreshIsDark(this.context.config.colorMode ?? ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    // 应用已保存的主题模式（需先初始化 Preferences）
    // 没有本地配置（首次安装）时不要启动 mpv/JVM 原生库：
    // 个别机型上 JVM/mpv 原生初始化会直接 _exit/段错误，导致首次启动闪退。
    this.bootstrapNativeAfterConfig();
    this.initCaBundle();
  }

  /** 仅当存在本地配置时才启动原生 mpv/JVM，避免首次安装空配置时原生库崩溃 */
  private async bootstrapNativeAfterConfig(): Promise<void> {
    try {
      // 启动早期内存压力检查（R5）：必须先于 JVM 与 mpv 原生加载完成。
      // 低内存下 HotSpot 初始化可能 mprotect 失败直接 exit(1) 闪退，来不及提示；
      // 检查期间关闭内存门，JvmBoot 的任何启动入口都会 waitMemoryGate() 等待，
      // 只有检查通过（或告警弹窗被用户确认）后才放行 JVM/mpv 加载。
      closeMemoryGate();
      let memWarn: boolean = false;
      try {
        const info: MemoryPressureInfo = await runMemoryGuardCheck();
        if (shouldWarnMemory(info)) {
          memWarn = true;
          // 由 HomePage 在启动门/首帧前串行展示提示，关闭后再启动 JVM（避免并发弹窗闪退）
          AppStorage.setOrCreate<MemoryPressureInfo>('memPressureInfo', info);
          AppStorage.setOrCreate<boolean>('memPressureWarnPending', true);
          hilog.warn(DOMAIN, 'EntryAbility',
            'memory pressure high (avail=%{public}dMB), defer JVM/mpv load until user ack', info.memAvailableMb);
        } else {
          // 无需告警：检查已结束，放行后续 JVM/mpv 加载
          openMemoryGate();
        }
      } catch (_eMem) {
        // fail-open（R6）：检查异常不拦启动
        openMemoryGate();
      }
      const cfg: string = await PreferencesUtil.get('config_json', '');
      if (cfg.length === 0) {
        hilog.info(DOMAIN, 'EntryAbility', 'no local config, skip native bootstrap');
        return;
      }
      if (memWarn) {
        // 提示展示并关闭后由 HomePage 调 bootJvmAsync(ctx, 0)
        return;
      }
      // 首帧后异步启动 JVM（内部会先确保 mpv 在 JVM 之前创建）
      bootJvmAsync(this.context, 1500);
    } catch (e) {
      openMemoryGate();
      hilog.error(DOMAIN, 'EntryAbility', 'bootstrapNativeAfterConfig failed: %{public}s', String(e));
    }
  }

  /**
   * QuickJS 原生 HTTP（mbedtls）默认找 /etc/ssl/cert.pem 等系统路径，
   * HarmonyOS 上应用读不到（全部 ENOENT），HTTPS 会 fail-closed。
   * 把打包进 rawfile 的 CA bundle 复制到 filesDir 再告诉原生层路径。
   */
  private initCaBundle(): void {
    try {
      const data: Uint8Array = this.context.resourceManager.getRawFileContentSync('ca-bundle.pem');
      const path: string = this.context.filesDir + '/ca-bundle.pem';
      const f = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.READ_WRITE);
      fileIo.writeSync(f.fd, data.buffer);
      fileIo.closeSync(f);
      qjs.setCaFile(path);
      hilog.info(DOMAIN, 'EntryAbility', 'CA bundle ready: %{public}s (%{public}d bytes)', path, data.length);
    } catch (e) {
      hilog.error(DOMAIN, 'EntryAbility', 'initCaBundle failed: %{public}s', JSON.stringify(e) ?? '');
    }
  }

  private async applySavedTheme(): Promise<void> {
    try {
      // 触发 Preferences 加载
      await PreferencesUtil.get('__warmup__', '');
      const mode = ThemeManager.getSavedMode();
      this.context.getApplicationContext().setColorMode(ThemeManager.modeToColorMode(mode));
    } catch (e) {
      hilog.error(DOMAIN, 'EntryAbility', 'applySavedTheme failed: %{public}s', JSON.stringify(e) ?? '');
    }
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    AppStorage.setOrCreate('currentColorMode', newConfig.colorMode);
    ThemeManager.refreshIsDark(newConfig.colorMode ?? ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    this.updateSystemBarContentColor(AppStorage.get<boolean>('isDarkMode') ?? true);
  }

  /** 已在前台/后台复用实例时接收 mpv 播放页的搜索 / 系统内核回退请求 */
  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    const rawPlayer: Object | undefined = want.parameters?.['playerParams'];
    if (rawPlayer !== undefined && rawPlayer !== null) {
      this.openPlayerPage(rawPlayer as SystemPlayerRouteParams);
      return;
    }
    const searchKw: string = String(want.parameters?.['searchKeyword'] ?? '').trim();
    if (searchKw.length === 0) { return; }
    this.openSearchPage(searchKw);
  }

  /** 在主进程路由栈打开系统内核播放器（强制系统内核，避免再次被默认 mpv 拉起） */
  private openPlayerPage(params: SystemPlayerRouteParams): void {
    try {
      const win: window.Window | null = this.mainWindow;
      if (win === null) {
        this.pendingPlayerParams = params;
        return;
      }
      win.getUIContext().getRouter().pushUrl({ url: 'pages/PlayerPage', params: params as Object })
        .catch((e: Object): void => {
          hilog.warn(DOMAIN, 'EntryAbility', 'openPlayerPage failed: %{public}s', JSON.stringify(e) ?? '');
        });
    } catch (e) {
      hilog.warn(DOMAIN, 'EntryAbility', 'openPlayerPage error: %{public}s', JSON.stringify(e) ?? '');
    }
  }

  /** 在主进程路由栈打开搜索页并按关键词自动搜索 */
  private openSearchPage(keyword: string): void {
    try {
      const win: window.Window | null = this.mainWindow;
      if (win === null) {
        this.pendingSearchKeyword = keyword;
        return;
      }
      win.getUIContext().getRouter().pushUrl({ url: 'pages/SearchPage', params: { keyword: keyword } })
        .catch((e: Object): void => {
          hilog.warn(DOMAIN, 'EntryAbility', 'openSearchPage failed: %{public}s', JSON.stringify(e) ?? '');
        });
    } catch (e) {
      hilog.warn(DOMAIN, 'EntryAbility', 'openSearchPage error: %{public}s', JSON.stringify(e) ?? '');
    }
  }

  onDestroy(): void {
    hilog.info(DOMAIN, 'EntryAbility', 'onDestroy');
    // 原来这里是空的：后台延时定时器不取消、静态回调不释放、
    // mainWindow 不清，进程退出前一直持有已销毁的页面引用。
    if (this.suspendTimer !== -1) {
      clearTimeout(this.suspendTimer);
      this.suspendTimer = -1;
    }
    try { PlaybackManager.setCallbacks(null, null); } catch (_eCb) {}
    try { MagnetTaskManager.getInstance().saveAllResume(); } catch (_eMagnet) {}
    BackupService.backupOnExitIfEnabled().catch((_e: Object): void => {});
    try {
      uiObserver.off('routerPageUpdate', this.context, this.onRouterPageUpdate);
    } catch (_eObserver) {}
    try {
      if (this.mainWindow) {
        this.mainWindow.off('windowSizeChange', this.windowSizeCallback);
        this.mainWindow.off('systemDensityChange', this.densityCallback);
      }
    } catch (_eWin) {}
    this.mainWindow = null;
  }

  async onWindowStageCreate(windowStage: window.WindowStage): Promise<void> {
    hilog.info(DOMAIN, 'EntryAbility', 'onWindowStageCreate');
    // 必须先 await 主题再 loadContent：原来是并行跑，深色用户冷启动会先看到浅色首帧再跳变
    try {
      await this.applySavedTheme();
    } catch (_eTheme) {
      // 主题读失败不能拦住启动
    }
    // 预热网盘凭证到内存：AssetStoreKit 只有异步 API，getSync 依赖这个缓存
    try { await PanConfig.loadAll(); } catch (_ePan) {}
    // 材质用户配置必须在首帧前读入 AppStorage，否则 materialFor 走默认值
    try { await MaterialPrefs.load(this.context); } catch (_eMat) {}
    // 断点/窗口尺寸必须在 loadContent 前写入 AppStorage，避免首帧按回退值渲染
    this.enableImmersive(windowStage);
    // 用户保存的应用默认方向在冷启动时生效（设置-通用「横竖屏设置」）
    try { await OrientationManager.applyWindowMode(this.context, OrientationManager.getSavedMode()); } catch (_eOrient) {}
    const pocTarget: string = String(this.mPocWant?.parameters?.['poc'] ?? '');
    // 自动化测试入口：--ps poc python/settings/ghproxy/scan 直接作为入口页加载（真机无 input 命令，无法模拟点击）。
    // 注意：不能在此用 router.pushUrl 跳转——loadContent 回调里 router 尚未就绪，跳转不生效。
    const entryPage: string = pocTarget === 'python' ? 'pages/PythonTestPage'
      : (pocTarget === 'settings' || pocTarget === 'ghproxy' || pocTarget === 'scan' ? 'pages/SettingsPage' : 'pages/HomePage');
    if (pocTarget === 'ghproxy') AppStorage.setOrCreate('poc_auto_ghproxy', true);
    if (pocTarget === 'scan') AppStorage.setOrCreate('poc_auto_scan', true);
    windowStage.loadContent(entryPage, (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'EntryAbility', 'Failed to load content. %{public}s', JSON.stringify(err) ?? '');
        return;
      }
      hilog.info(DOMAIN, 'EntryAbility', 'Succeeded in loading content.');
      // 非播放页面统一按「设置-通用」保存的全局方向恢复；播放页方向仅作用于播放页自身
      try {
        uiObserver.on('routerPageUpdate', this.context, this.onRouterPageUpdate);
      } catch (_eObserver) {}
      // 冷启动由 mpv 播放页的「搜索」拉起：首帧后再路由到搜索页，loadContent 回调里 router 尚未就绪
      if (this.pendingSearchKeyword.length > 0) {
        const kw: string = this.pendingSearchKeyword;
        this.pendingSearchKeyword = '';
        setTimeout((): void => { this.openSearchPage(kw); }, 300);
      }
      // 冷启动由 mpv 播放失败页的「用系统内核播放」拉起：首帧后再路由到播放页
      let openedFromMpvFallback: boolean = false;
      if (this.pendingPlayerParams !== null) {
        const pp: SystemPlayerRouteParams = this.pendingPlayerParams;
        this.pendingPlayerParams = null;
        openedFromMpvFallback = true;
        setTimeout((): void => { this.openPlayerPage(pp); }, 300);
      }
      if (pocTarget === 'python' || pocTarget === 'settings' || openedFromMpvFallback) {
        return;
      }
      // 应用可能恢复到非首页（如设置页），提示必须在 Ability 层触发，不能依赖 HomePage.aboutToAppear
      try {
        if (!isJvmBootDone()) {
          // 冷启动由首页启动门（运行模式检测）结束后再弹版权/更新提示，避免两个弹窗抢焦点
          return;
        }
        showLaunchNotices(windowStage.getMainWindowSync().getUIContext()).catch((e: Object): void => {
          hilog.error(DOMAIN, 'EntryAbility', 'showLaunchNotices failed: %{public}s', String(e));
        });
      } catch (e) {
        hilog.error(DOMAIN, 'EntryAbility', 'showLaunchNotices sync failed: %{public}s', String(e));
      }
    });
    // 顶部听书控制窗：必须在 loadContent 发起之后再取 getMainWindow()，
    // 提前取会早于 UIContent 创建，getUIContext() 抛 Uicontent is nullptr。
    this.attachAudioFloatWithRetry(windowStage, 0);
  }

  private attachAudioFloatWithRetry(windowStage: window.WindowStage, attempt: number): void {
    windowStage.getMainWindow().then((win: window.Window): void => {
      try {
        AudioFloatOverlay.attach(win.getUIContext());
      } catch (e) {
        this.retryAudioFloatAttach(windowStage, attempt, String(e));
      }
    }).catch((e: Object): void => {
      this.retryAudioFloatAttach(windowStage, attempt, String(e));
    });
  }

  private retryAudioFloatAttach(windowStage: window.WindowStage, attempt: number, reason: string): void {
    if (attempt >= 8) {
      hilog.error(DOMAIN, 'EntryAbility', 'AudioFloatOverlay attach gave up: %{public}s', reason);
      return;
    }
    setTimeout((): void => {
      this.attachAudioFloatWithRetry(windowStage, attempt + 1);
    }, 500);
  }

  private mainWindow: window.Window | null = null;
  /** 主窗口当前可见页面，用于画中画回前台时判断是否需重新隐藏状态栏 */
  private currentRoute: string = '';
  private readonly onRouterPageUpdate: (info: uiObserver.RouterPageInfo) => void =
    (info: uiObserver.RouterPageInfo): void => {
      if (info.state !== uiObserver.RouterPageState.ON_PAGE_SHOW) return;
      const target: string = (info.path && info.path.length > 0) ? info.path : info.name;
      this.currentRoute = target;
      // 播放页（含 mpv / 系统 / 悬浮 / 听书 / 直播）方向由页面按钮局部控制，不恢复全局
      if (target.indexOf('PlayerPage') >= 0 || target.indexOf('LivePlayPage') >= 0) return;
      OrientationManager.applySavedMode(this.context).catch((_e: Object): void => {});
    };
  private densityCallback: (density: number) => void = (_density: number): void => {
    try {
      const win: window.Window | null = this.mainWindow;
      if (win) {
        const rect: window.Rect = win.getWindowProperties().windowRect;
        this.windowSizeCallback({ width: rect.width, height: rect.height });
      }
    } catch (_e) {}
  };
  private windowSizeCallback: (size: window.Size) => void = (size: window.Size): void => {
    const wVp: number = px2vp(size.width);
    const hVp: number = px2vp(size.height);
    if (wVp > 0 && wVp !== AppStorage.get<number>(BP_WIDTH)) {
      AppStorage.setOrCreate<number>(BP_WIDTH, wVp);
    }
    if (hVp > 0 && hVp !== AppStorage.get<number>(BP_HEIGHT)) {
      AppStorage.setOrCreate<number>(BP_HEIGHT, hVp);
    }
    if (wVp > 0) {
      AppStorage.setOrCreate<string>(BP_KEY, getBreakpointByVp(wVp));
      AppStorage.setOrCreate<boolean>(BP_IS_LAND, hVp > 0 && wVp > hVp);
      AppStorage.setOrCreate<string>(BP_ASPECT, getVerticalBreakpointByVp(wVp, hVp));
    }
  };
  /** 后台延时取消 suspendDelay 的定时器 id（onDestroy 要能清） */
  private suspendTimer: number = -1;

  private enableImmersive(windowStage: window.WindowStage): void {
    try {
      this.mainWindow = windowStage.getMainWindowSync();
      AppStorage.setOrCreate<window.Window>('mainWindow', this.mainWindow);
      // 全局窗口尺寸广播：断点/横竖屏统一按应用窗口，而非物理屏幕
      try {
        const size: window.Size = this.mainWindow.getWindowProperties().windowRect;
        const wVp: number = px2vp(size.width);
        const hVp: number = px2vp(size.height);
        AppStorage.setOrCreate<number>(BP_WIDTH, wVp);
        AppStorage.setOrCreate<number>(BP_HEIGHT, hVp);
        AppStorage.setOrCreate<string>(BP_KEY, getBreakpointByVp(wVp));
        AppStorage.setOrCreate<boolean>(BP_IS_LAND, wVp > hVp);
        AppStorage.setOrCreate<string>(BP_ASPECT, getVerticalBreakpointByVp(wVp, hVp));
        this.mainWindow.on('windowSizeChange', this.windowSizeCallback);
        this.mainWindow.on('systemDensityChange', this.densityCallback);
      } catch (_eSize) {}
      // 首帧前预置安全区，避免页面 @State 初始为 0 时短暂压住状态栏/导航条
      try {
        const sys = this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
        const cutout = this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
        const nav = this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
        AppStorage.setOrCreate<number>('SAFE_TOP', px2vp(Math.max(sys.topRect.height, cutout.topRect.height)));
        AppStorage.setOrCreate<number>('SAFE_BOTTOM', px2vp(Math.max(nav.bottomRect.height, sys.bottomRect.height)));
        AppStorage.setOrCreate<number>('SAFE_LEFT', px2vp(Math.max(sys.leftRect.width, cutout.leftRect.width)));
        AppStorage.setOrCreate<number>('SAFE_RIGHT', px2vp(Math.max(sys.rightRect.width, cutout.rightRect.width)));
      } catch (_eSafe) {}
      // 开启全屏沉浸式布局：内容延伸到状态栏/导航条区域
      this.mainWindow.setWindowLayoutFullScreen(true).catch((e: Object) => {
        hilog.error(DOMAIN, 'EntryAbility', 'setWindowLayoutFullScreen failed: %{public}s', JSON.stringify(e) ?? '');
      });
      // 键盘避让：全屏布局下显式 RESIZE，避免输入框被软键盘遮挡
      try { this.mainWindow.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE); } catch (_eKb) {}
      // 状态栏/导航栏透明，图标颜色根据深浅色模式自适应
      this.updateSystemBarContentColor(AppStorage.get<boolean>('isDarkMode') ?? true);
    } catch (e) {
      hilog.error(DOMAIN, 'EntryAbility', 'enableImmersive error: %{public}s', JSON.stringify(e) ?? '');
    }
  }

  private updateSystemBarContentColor(isDark: boolean): void {
    if (!this.mainWindow) return;
    const barProps: window.SystemBarProperties = {
      statusBarColor: ColorHex.transparent,
      navigationBarColor: ColorHex.transparent,
      statusBarContentColor: isDark ? ColorHex.white : ColorHex.black,
      navigationBarContentColor: isDark ? ColorHex.white : ColorHex.black
    };
    this.mainWindow.setWindowSystemBarProperties(barProps).catch((e: Object) => {
      hilog.error(DOMAIN, 'EntryAbility', 'setWindowSystemBarProperties failed: %{public}s', JSON.stringify(e) ?? '');
    });
  }
  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, 'EntryAbility', 'onWindowStageDestroy');
    try {
      if (this.mainWindow) {
        this.mainWindow.off('windowSizeChange', this.windowSizeCallback);
      }
    } catch (_eSize) {}
    this.mainWindow = null;
  }

  onForeground(): void {
    hilog.info(DOMAIN, 'EntryAbility', 'onForeground');
    // MpvPlayerAbility 会覆盖注入 context，回到主 Ability 时纠正回来
    setPreferencesContext(this.context);
    BackupService.resetExitBackupHandled();
    AppStorage.setOrCreate<boolean>('floatPipActive', false);
    this.restoreFromPiP();
    // 画中画还原回前台时系统可能在 onPageShow 之后才恢复状态栏，
    // 仅在沉浸式全屏播放页再次延时复刷隐藏，避免影响普通页
    if (this.currentRoute.indexOf('PlayerPage') >= 0 && this.currentRoute.indexOf('FloatPlayerPage') < 0) {
      PlayerSystemBars.hideStatusAfterRestore(this.context);
    }
    PlaybackManager.resumeFromBackground();
    AppStorage.setOrCreate<boolean>('appForeground', true);
    this.context.eventHub.emit('app-foreground');
    // 听书会话自己持有长时任务与 AVSession，回前台不能停掉它的后台保活
    if (!AudioSessionHolder.has()) {
      this.stopBackgroundRunning();
    }
    BackupService.runScheduledIfDue().catch((_e: Object): void => {});
  }

  private restoreFromPiP(): void {
    // 官方说明：Router 管理页面时，PiP 启动后不要做页面切换，否则还原异常/重新加载。
    // 这里只清标记，由播放页自己的 watcher 停止 PiP；返回应用时原播放页仍在栈中。
    if (AppStorage.get<boolean>('pipActiveGlobal') === true) {
      AppStorage.setOrCreate<boolean>('pipActiveGlobal', false);
    }
  }

  onBackground(): void {
    hilog.info(DOMAIN, 'EntryAbility', 'onBackground');
    // 退出备份必须用主 Ability 的 context；mpv Ability 的 context 此时已失效
    setPreferencesContext(this.context);
    DataCache.flush();
    // 切后台时请求磁力任务落盘 fastresume（非阻塞），避免进程被回收丢失最新进度
    try { MagnetTaskManager.getInstance().saveAllResume(); } catch (_eMagnet) {}
    AppStorage.setOrCreate<boolean>('floatPipActive', true);
    AppStorage.setOrCreate<boolean>('appForeground', false);
    // 请求短时任务延迟挂起，确保 setVolume(0)/pause() 有时间生效
    try {
      const delayInfo: backgroundTaskManager.DelaySuspendInfo = backgroundTaskManager.requestSuspendDelay('PausePlayback', () => {
        hilog.info(DOMAIN, 'EntryAbility', 'Suspend delay expired');
      });
      const pipEnabled: boolean = PreferencesUtil.getBoolSync('float_play_enabled', true);
      const listenVideo: boolean = isListenVideoEnabled();
      if (!pipEnabled && !listenVideo) {
        PlaybackManager.pauseForBackground();
      }
      this.context.eventHub.emit('app-background');
      if (this.suspendTimer !== -1) {
        clearTimeout(this.suspendTimer);
      }
      this.suspendTimer = setTimeout(() => {
        this.suspendTimer = -1;
        try { backgroundTaskManager.cancelSuspendDelay(delayInfo.requestId); } catch (_eCancel) {}
      }, 3000);
    } catch (_e) {}
    // 退出应用通常只走 onBackground（进程保留），不能只在 onDestroy 里备份
    BackupService.backupOnExitIfEnabled().catch((_e: Object): void => {});
    // 听书长时任务由 AudioMediaSessionBridge 自己持有；这里重复申请会报 9800005（已申请连续任务）
    if (AppStorage.get<boolean>('isCasting') === true) {
      this.startBackgroundRunning();
    }
  }

  private async startBackgroundRunning(): Promise<void> {
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [{
          bundleName: this.context.abilityInfo.bundleName,
          abilityName: this.context.abilityInfo.name
        }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent = await wantAgent.getWantAgent(info);
      await backgroundTaskManager.startBackgroundRunning(this.context, backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK, agent);
      hilog.info(DOMAIN, 'EntryAbility', 'startBackgroundRunning ok');
    } catch (e) {
      const msg: string = (e as Error).message ?? String(e);
      if (msg.indexOf('9800005') < 0) {
        hilog.error(DOMAIN, 'EntryAbility', 'startBackgroundRunning failed: %{public}s', msg);
      }
    }
  }

  private async stopBackgroundRunning(): Promise<void> {
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.context);
      hilog.info(DOMAIN, 'EntryAbility', 'stopBackgroundRunning ok');
    } catch (_e) {}
  }
}
