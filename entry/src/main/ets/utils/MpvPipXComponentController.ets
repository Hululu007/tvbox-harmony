/**
 * PiP 窗口的 XComponent 控制器。
 * mpv 不能把 surface 切到 PiP（会破坏正在读写的 TCP 流），所以 PiP 用独立 AVPlayer 播放，
 * 这里只负责在 PiP surface 就绪后把 surfaceId 交给 AVPlayer。
 */
export class AvPipXComponentController extends XComponentController {
  private onReady: ((surfaceId: string) => void) | null = null;

  setReadyCallback(cb: ((surfaceId: string) => void) | null): void {
    this.onReady = cb;
  }

  onSurfaceCreated(surfaceId: string): void {
    super.onSurfaceCreated(surfaceId);
    const cb: ((surfaceId: string) => void) | null = this.onReady;
    if (cb !== null) { cb(surfaceId); }
  }
}
