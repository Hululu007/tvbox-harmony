import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window, KeyboardAvoidMode } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PreferencesUtil, setPreferencesContext } from '../utils/PreferencesUtil';
import { ColorHex } from '../utils/ColorHex';
import { MpvPlayerHolder } from '../utils/MpvPlayerHolder';
import { isListenVideoEnabled } from '../utils/ListenVideoMode';
import { PlayerSystemBars } from '../utils/PlayerSystemBars';

const DOMAIN: number = 0x0001;
const TAG: string = 'MpvPlayerAbility';

/**
 * mpv 播放 Ability：在 PC/2in1 与 Tablet 上通过 process=":mpv" 独立进程隔离 JVM/QuickJS native；
 * 手机端系统不支持三方应用静态多进程，回落同进程，此时由 JvmBoot 保证 mpv 先于 JVM 初始化。
 */
export default class MpvPlayerAbility extends UIAbility {
  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
    setPreferencesContext(this.context);
    AppStorage.setOrCreate('mpvPlayerParams', want.parameters ?? {});
  }

  onNewWant(want: Want): void {
    hilog.info(DOMAIN, TAG, 'onNewWant');
    const params: Record<string, Object> | undefined = want.parameters as Record<string, Object> | undefined;
    const hasUrl: boolean = params !== undefined && params !== null
      && typeof params['url'] === 'string' && (params['url'] as string).length > 0;
    // 从实况窗/媒体卡片点击回到本 Ability 时 Want 没有播放参数，不能把空参数当新任务覆盖当前播放
    if (!hasUrl) {
      hilog.info(DOMAIN, TAG, 'onNewWant without url, keep current playback');
      return;
    }
    // Ability 复用时不会重新 onCreate/loadContent：更新参数并通知页面重新加载
    AppStorage.setOrCreate('mpvPlayerParams', params);
    try {
      this.context.eventHub.emit('mpv-new-params');
    } catch (_e) {}
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, 'onWindowStageCreate');
    const win: window.Window = windowStage.getMainWindowSync();
    // 必须在 loadContent 之前设全屏与系统栏颜色，否则手势区会保留系统白底
    try {
      win.setWindowLayoutFullScreen(true).catch((): void => {});
      const barProps: window.SystemBarProperties = {
        statusBarColor: ColorHex.black,
        navigationBarColor: ColorHex.black,
        statusBarContentColor: ColorHex.white,
        navigationBarContentColor: ColorHex.white
      };
      win.setWindowSystemBarProperties(barProps).catch((): void => {});
    } catch (_e) {}
    windowStage.loadContent('pages/MpvPlayerPage', (err: Error): void => {
      if (err) { return; }
      try { win.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE); } catch (_e) {}
      // 页面加载后再设一次，部分机型首次 set 会被 loadContent 重置
      try {
        win.setWindowLayoutFullScreen(true).catch((): void => {});
        const barProps: window.SystemBarProperties = {
          statusBarColor: ColorHex.black,
          navigationBarColor: ColorHex.black,
          statusBarContentColor: ColorHex.white,
          navigationBarContentColor: ColorHex.white
        };
        win.setWindowSystemBarProperties(barProps).catch((): void => {});
      } catch (_e) {}
    });
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'onDestroy');
    MpvPlayerHolder.stopPlaying();
  }

  /**
   * PlayGuard 兜底：独立进程 :mpv 收不到主进程 EntryAbility 的 app-background 事件，
   * 这里在用户关闭「悬浮/小窗播放」时补一层后台停播，避免 HLS/直播切后台仍出声。
   * 默认 float_play_enabled=true（允许画中画/后台播放），此时保持原行为不变。
   */
  onBackground(): void {
    hilog.info(DOMAIN, TAG, 'onBackground');
    try {
      // 先通知页面：页面同步置 listenVideoBgActive 并进入听视频模式，再由下面判断是否兜底暂停
      try { this.context.eventHub.emit('mpv-app-background'); } catch (_e1) {}
      const listenVideo: boolean = isListenVideoEnabled()
        || AppStorage.get<boolean>('listenVideoBgActive') === true;
      if (!listenVideo && !PreferencesUtil.getBoolSync('float_play_enabled', true)
        && AppStorage.get<boolean>('pipActiveGlobal') !== true) {
        MpvPlayerHolder.pauseForBackground();
      }
    } catch (_e) {}
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, 'onForeground');
    try { this.context.eventHub.emit('mpv-app-foreground'); } catch (_e1) {}
    // 独立 :mpv 进程画中画返回全屏后系统可能重开状态栏，延时复刷隐藏
    PlayerSystemBars.hideStatusAfterRestore(this.context);
    MpvPlayerHolder.resumeFromBackground();
  }
}
