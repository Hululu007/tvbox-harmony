import { MpvLogLevel, Player, PlayerConfig } from '@mpv-ohos/mpv-arkts';

/**
 * mpv 播放器单例：必须在 JVM native 库加载前创建。
 * HarmonyOS 同进程内先加载 JVM 再调用 mpv_create() 会返回 null。
 */
export class MpvPlayerHolder {
  private static instance: Player | null = null;

  static ensure(): Player {
    if (MpvPlayerHolder.instance === null) {
      MpvPlayerHolder.instance = new Player(new PlayerConfig({
        hwdec: true,
        osc: false,
        osd: false,
        logLevel: MpvLogLevel.Warn
      }));
      // 鸿蒙端没有 youtube-dl/yt-dlp：不禁用会让无扩展名的直链（如 /capp1）被 ytdl_hook 当成网页源解析失败
      try {
        MpvPlayerHolder.instance.native.setProperty('options/ytdl', 'no');
      } catch (_e) {}
    }
    return MpvPlayerHolder.instance;
  }

  static stopPlaying(): void {
    if (MpvPlayerHolder.instance === null) { return; }
    try { MpvPlayerHolder.instance.stop(); } catch (_e) {}
  }
}
