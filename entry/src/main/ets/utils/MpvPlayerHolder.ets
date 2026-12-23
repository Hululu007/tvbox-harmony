import { MpvLogLevel, Player, PlayerConfig } from '@mpv-ohos/mpv-arkts';
import { PreferencesUtil } from './PreferencesUtil';

/**
 * mpv 播放器单例：必须在 JVM native 库加载前创建。
 * HarmonyOS 同进程内先加载 JVM 再调用 mpv_create() 会返回 null。
 *
 * 硬解必须使用鸿蒙原生 OHCodec（ohcodec）：mpv-arkts 的 PlayerConfig 默认即为
 * hwdec=ohcodec + hwdec-codecs=h264,hevc,...，与系统 AVPlayer 共用同一套解码器。
 * 若改成 auto-safe/auto，会落到 Android 遗留的 mediacodec 或纯软解，
 * MP4（H.264/HEVC）会出现首帧慢、卡顿、黑屏等稳定性问题。
 */
export class MpvPlayerHolder {
  private static instance: Player | null = null;
  private static readonly HWDEC_OHOS: string = 'ohcodec';

  /** 读取用户硬解偏好：仅尊重用户在设置页手动关闭的选择，避免旧版自动回落永久禁用硬解 */
  static hwdecEnabled(): boolean {
    try {
      if (!PreferencesUtil.getBoolSync('mpv_hwdec_manual', false)) {
        return true;
      }
      return PreferencesUtil.getBoolSync('mpv_hwdec', true);
    } catch (_e) { return true; }
  }

  /** 当前生效的 hwdec 模式，供日志与诊断使用 */
  static hwdecMode(): string {
    return MpvPlayerHolder.hwdecEnabled() ? MpvPlayerHolder.HWDEC_OHOS : 'no';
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
      // 显式固定为鸿蒙 OHCodec 零拷贝硬解，异常时由 mpv 自动回落软解
      try {
        MpvPlayerHolder.instance.native.setProperty('hwdec', MpvPlayerHolder.hwdecMode());
      } catch (_e) {}
    }
    return MpvPlayerHolder.instance;
  }

  /** 运行期切换硬件解码（ohcodec / no），无需重建 Player */
  static setHwdec(enabled: boolean): void {
    if (MpvPlayerHolder.instance === null) { return; }
    try {
      MpvPlayerHolder.instance.native.setProperty('hwdec', enabled ? MpvPlayerHolder.HWDEC_OHOS : 'no');
    } catch (_e) {}
  }

  static stopPlaying(): void {
    if (MpvPlayerHolder.instance === null) { return; }
    try { MpvPlayerHolder.instance.stop(); } catch (_e) {}
  }
}
