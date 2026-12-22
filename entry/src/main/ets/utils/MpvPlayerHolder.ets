import { MpvLogLevel, Player, PlayerConfig } from '@mpv-ohos/mpv-arkts';
import { PreferencesUtil } from './PreferencesUtil';

/**
 * mpv 播放器单例：必须在 JVM native 库加载前创建。
 * HarmonyOS 同进程内先加载 JVM 再调用 mpv_create() 会返回 null。
 */
export class MpvPlayerHolder {
  private static instance: Player | null = null;

  /** 读取用户硬解偏好（默认开启 auto-safe），Preferences 未就绪时回退开启 */
  static hwdecEnabled(): boolean {
    try { return PreferencesUtil.getBoolSync('mpv_hwdec', true); } catch (_e) { return true; }
  }

  static ensure(): Player {
    if (MpvPlayerHolder.instance === null) {
      MpvPlayerHolder.instance = new Player(new PlayerConfig({
        hwdec: MpvPlayerHolder.hwdecEnabled(),
        osc: false,
        osd: false,
        logLevel: MpvLogLevel.Warn
      }));
      // 鸿蒙端没有 youtube-dl/yt-dlp：不禁用会让无扩展名的直链（如 /capp1）被 ytdl_hook 当成网页源解析失败
      try {
        MpvPlayerHolder.instance.native.setProperty('options/ytdl', 'no');
      } catch (_e) {}
      // auto-safe 仅在已知安全解码器上启用硬解，异常编码自动落软解
      try {
        MpvPlayerHolder.instance.native.setProperty('hwdec', MpvPlayerHolder.hwdecEnabled() ? 'auto-safe' : 'no');
      } catch (_e) {}
    }
    return MpvPlayerHolder.instance;
  }

  /** 运行期切换硬件解码（auto-safe / no），无需重建 Player */
  static setHwdec(enabled: boolean): void {
    if (MpvPlayerHolder.instance === null) { return; }
    try {
      MpvPlayerHolder.instance.native.setProperty('hwdec', enabled ? 'auto-safe' : 'no');
    } catch (_e) {}
  }

  static stopPlaying(): void {
    if (MpvPlayerHolder.instance === null) { return; }
    try { MpvPlayerHolder.instance.stop(); } catch (_e) {}
  }
}
