import { MpvLogLevel, Player, PlayerConfig } from '@mpv-ohos/mpv-arkts';

/** 记录主画面 surface，PiP 退出后要把 mpv 重新贴回主 surface */
export class MpvPlayer extends Player {
  mainSurfaceId: string = '';
  mainRect: SurfaceRect | null = null;

  onSurfaceCreated(surfaceId: string): void {
    this.mainSurfaceId = surfaceId;
    super.onSurfaceCreated(surfaceId);
  }

  onSurfaceChanged(surfaceId: string, rect: SurfaceRect): void {
    if (surfaceId === this.mainSurfaceId) { this.mainRect = rect; }
    super.onSurfaceChanged(surfaceId, rect);
  }
}

/**
 * mpv 播放器单例：必须在 JVM native 库加载前创建。
 * HarmonyOS 同进程内先加载 JVM 再调用 mpv_create() 会返回 null。
 */
export class MpvPlayerHolder {
  private static instance: MpvPlayer | null = null;
  private static ready: boolean = false;
  private static readyPromise: Promise<void> | null = null;
  private static readyResolve: (() => void) | null = null;

  static ensure(): MpvPlayer {
    if (MpvPlayerHolder.instance === null) {
      MpvPlayerHolder.ready = false;
      MpvPlayerHolder.readyPromise = new Promise<void>((resolve: () => void): void => {
        MpvPlayerHolder.readyResolve = resolve;
      });
      MpvPlayerHolder.instance = new MpvPlayer(new PlayerConfig({
        hwdec: true,
        osc: false,
        osd: false,
        logLevel: MpvLogLevel.Warn,
        onReady: (): void => {
          MpvPlayerHolder.ready = true;
          const resolve: (() => void) | null = MpvPlayerHolder.readyResolve;
          MpvPlayerHolder.readyResolve = null;
          if (resolve !== null) { resolve(); }
        }
      }));
      MpvPlayerHolder.applyCacheBudget(MpvPlayerHolder.instance);
    }
    return MpvPlayerHolder.instance;
  }

  /** 主 surface attach 完成即视为可打开：XComponent 用普通 controller 时库的 onReady 不会回调 */
  static markReady(): void {
    MpvPlayerHolder.ready = true;
    const resolve: (() => void) | null = MpvPlayerHolder.readyResolve;
    MpvPlayerHolder.readyResolve = null;
    if (resolve !== null) { resolve(); }
  }

  /** VablePlayer 做法：surface 未 ready 前不要 open，否则尺寸/黑屏不可控 */
  static waitReady(): Promise<void> {
    if (MpvPlayerHolder.ready) { return Promise.resolve(); }
    const pending: Promise<void> = MpvPlayerHolder.readyPromise ?? Promise.resolve();
    return new Promise<void>((resolve: () => void, reject: (e: Error) => void): void => {
      let settled: boolean = false;
      const timer: number = setTimeout((): void => {
        if (settled) { return; }
        settled = true;
        reject(new Error('mpv surface ready timeout'));
      }, 10000);
      pending.then((): void => {
        if (settled) { return; }
        settled = true;
        clearTimeout(timer);
        resolve();
      }).catch((e: Error): void => {
        if (settled) { return; }
        settled = true;
        clearTimeout(timer);
        reject(e);
      });
    });
  }

  /** 借鉴 VablePlayer：下载缓冲设上限，避免长视频/直播无限吃内存 */
  private static applyCacheBudget(player: MpvPlayer): void {
    try {
      const native = player.native;
      native.setProperty('demuxer-max-bytes', '32MiB');
      native.setProperty('demuxer-max-back-bytes', '8MiB');
      native.setProperty('cache-secs', 20);
      native.setProperty('cache-on-disk', false);
      const maxBytes: number = native.getProperty('demuxer-max-bytes');
      const backBytes: number = native.getProperty('demuxer-max-back-bytes');
      if (Math.abs(maxBytes - 33554432) > 1024 || Math.abs(backBytes - 8388608) > 1024) {
        throw new Error('mpv cache budget readback mismatch');
      }
    } catch (_e) {
      // 读回失败不阻断播放，只放弃预算限制
    }
  }
}
