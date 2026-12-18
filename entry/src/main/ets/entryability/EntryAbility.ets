import { ColorHex } from '../utils/ColorHex';
import { AbilityConstant, UIAbility, Want, ConfigurationConstant, Configuration } from '@kit.AbilityKit';
import { ThemeManager } from '../utils/ThemeManager';
import { PreferencesUtil, setPreferencesContext } from '../utils/PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent } from '@kit.AbilityKit';
import { bootJvmAsync } from '../api/JvmBoot';
import { PlaybackManager } from '../utils/PlaybackManager';
import { showLaunchNotices } from '../utils/LaunchNotice';
import { MaterialPrefs } from '../utils/MaterialPrefs';
import { MpvPlayerHolder } from '../utils/MpvPlayerHolder';
import { PanConfig } from '../utils/PanConfig';
import { BackupService } from '../utils/BackupService';
import { fileIo } from '@kit.CoreFileKit';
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

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'EntryAbility', 'onCreate');
    setPreferencesContext(this.context);
    BackupService.runScheduledIfDue().catch((_e: Object): void => {});
    AppStorage.setOrCreate('currentColorMode', this.context.config.colorMode);
    ThemeManager.refreshIsDark(this.context.config.colorMode ?? ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    // mpv native 必须在 JVM native 加载前创建，否则 mpv_create() 返回 null
    MpvPlayerHolder.ensure();
    // 应用已保存的主题模式（需先初始化 Preferences）
    // 首帧后异步启动 JVM（独立模块 JvmBoot，无循环依赖）；csp_ Java spider 需要它。
    bootJvmAsync(this.context, 1500);
    this.initCaBundle();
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

  onDestroy(): void {
    hilog.info(DOMAIN, 'EntryAbility', 'onDestroy');
    // 原来这里是空的：后台延时定时器不取消、静态回调不释放、
    // mainWindow 不清，进程退出前一直持有已销毁的页面引用。
    if (this.suspendTimer !== -1) {
      clearTimeout(this.suspendTimer);
      this.suspendTimer = -1;
    }
    try { PlaybackManager.setCallbacks(null, null); } catch (_eCb) {}
    BackupService.backupOnExitIfEnabled().catch((_e: Object): void => {});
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
    windowStage.loadContent('pages/HomePage', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'EntryAbility', 'Failed to load content. %{public}s', JSON.stringify(err) ?? '');
        return;
      }
      hilog.info(DOMAIN, 'EntryAbility', 'Succeeded in loading content.');
      this.enableImmersive(windowStage);
      // 应用可能恢复到非首页（如设置页），提示必须在 Ability 层触发，不能依赖 HomePage.aboutToAppear
      showLaunchNotices(windowStage.getMainWindowSync().getUIContext());
    });
  }

  private mainWindow: window.Window | null = null;
  /** 后台延时取消 suspendDelay 的定时器 id（onDestroy 要能清） */
  private suspendTimer: number = -1;

  private enableImmersive(windowStage: window.WindowStage): void {
    try {
      this.mainWindow = windowStage.getMainWindowSync();
      AppStorage.setOrCreate<window.Window>('mainWindow', this.mainWindow);
      // 开启全屏沉浸式布局：内容延伸到状态栏/导航条区域
      this.mainWindow.setWindowLayoutFullScreen(true).catch((e: Object) => {
        hilog.error(DOMAIN, 'EntryAbility', 'setWindowLayoutFullScreen failed: %{public}s', JSON.stringify(e) ?? '');
      });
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
  }

  onForeground(): void {
    hilog.info(DOMAIN, 'EntryAbility', 'onForeground');
    // MpvPlayerAbility 会覆盖注入 context，回到主 Ability 时纠正回来
    setPreferencesContext(this.context);
    BackupService.resetExitBackupHandled();
    AppStorage.setOrCreate<boolean>('floatPipActive', false);
    this.restoreFromPiP();
    PlaybackManager.resumeFromBackground();
    this.context.eventHub.emit('app-foreground');
    this.stopBackgroundRunning();
    BackupService.runScheduledIfDue().catch((_e: Object): void => {});
  }

  private restoreFromPiP(): void {
    if (AppStorage.get<boolean>('pipActiveGlobal') !== true) return;
    AppStorage.setOrCreate<boolean>('pipActiveGlobal', false);
    const page: string = AppStorage.get<string>('pipRestorePage') ?? '';
    const main: window.Window | undefined = AppStorage.get<window.Window>('mainWindow');
    if (main === undefined || page.length === 0) return;
    try {
      if (page === 'pages/PlayerPage') {
        const p: PipFullParams = {
          vodId: AppStorage.get<string>('pipVodId') ?? '',
          sourceKey: AppStorage.get<string>('pipSourceKey') ?? '',
          name: AppStorage.get<string>('pipName') ?? '',
          flag: AppStorage.get<string>('pipFlag') ?? '',
          epIndex: AppStorage.get<number>('pipEpIndex') ?? 0,
          epName: AppStorage.get<string>('pipEpName') ?? '',
          epUrl: AppStorage.get<string>('pipEpUrl') ?? ''
        };
        main.getUIContext().getRouter().replaceUrl({ url: page, params: p }).catch((_e: Object): void => {});
      } else if (page === 'pages/MpvPlayerPage') {
        const p: PipMpvParams = {
          url: AppStorage.get<string>('pipUrl') ?? '',
          title: AppStorage.get<string>('pipTitle') ?? '',
          vodId: AppStorage.get<string>('pipVodId') ?? '',
          sourceKey: AppStorage.get<string>('pipSourceKey') ?? '',
          flag: AppStorage.get<string>('pipFlag') ?? '',
          name: AppStorage.get<string>('pipName') ?? '',
          pic: AppStorage.get<string>('pipPic') ?? '',
          resolved: true
        };
        main.getUIContext().getRouter().replaceUrl({ url: page, params: p }).catch((_e: Object): void => {});
      }
    } catch (e) {
      hilog.error(DOMAIN, 'EntryAbility', 'restore pip failed: %{public}s', String(e));
    }
  }

  onBackground(): void {
    hilog.info(DOMAIN, 'EntryAbility', 'onBackground');
    // 退出备份必须用主 Ability 的 context；mpv Ability 的 context 此时已失效
    setPreferencesContext(this.context);
    AppStorage.setOrCreate<boolean>('floatPipActive', true);
    // 请求短时任务延迟挂起，确保 setVolume(0)/pause() 有时间生效
    try {
      const delayInfo: backgroundTaskManager.DelaySuspendInfo = backgroundTaskManager.requestSuspendDelay('PausePlayback', () => {
        hilog.info(DOMAIN, 'EntryAbility', 'Suspend delay expired');
      });
      const pipEnabled: boolean = PreferencesUtil.getBoolSync('float_play_enabled', true);
      if (!pipEnabled) {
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
      hilog.error(DOMAIN, 'EntryAbility', 'startBackgroundRunning failed: %{public}s', (e as Error).message);
    }
  }

  private async stopBackgroundRunning(): Promise<void> {
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.context);
      hilog.info(DOMAIN, 'EntryAbility', 'stopBackgroundRunning ok');
    } catch (_e) {}
  }
}
