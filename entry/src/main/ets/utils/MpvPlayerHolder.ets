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
    }
    return MpvPlayerHolder.instance;
  }
}
