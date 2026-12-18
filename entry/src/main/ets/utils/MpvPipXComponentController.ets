/**
 * PiP 窗口的 XComponent 控制器。
 * mpv 不能把 surface 切到 PiP（会破坏正在读写的 TCP 流），所以 PiP 用独立 AVPlayer 播放；
 * 这里只负责在 PiP surface 尺寸生效后把 surfaceId 交给 AVPlayer。
 */
export class AvPipXComponentController extends XComponentController {
  private onReady: ((surfaceId: string) => void) | null = null;
  private lastSurfaceId: string = '';

  setReadyCallback(cb: ((surfaceId: string) => void) | null): void {
    this.onReady = cb;
  }

  onSurfaceCreated(surfaceId: string): void {
    super.onSurfaceCreated(surfaceId);
    this.lastSurfaceId = surfaceId;
  }

  onSurfaceChanged(surfaceId: string, rect: SurfaceRect): void {
    super.onSurfaceChanged(surfaceId, rect);
    // 页面里有一个 1x1 占位 XComponent 让 PiP 能 swap；只有真正 PiP 窗口的大 surface 才交给 AVPlayer
    if (rect.surfaceWidth > 80 && rect.surfaceHeight > 80) {
      const cb: ((surfaceId: string) => void) | null = this.onReady;
      if (cb !== null) { cb(surfaceId); }
    }
  }
}
