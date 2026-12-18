import { MpvPlayer } from './MpvPlayerHolder';

/**
 * PiP 窗口里的 XComponent 控制器：把 mpv 的 surface 从主画面切到小窗，
 * 小窗销毁后再切回主画面，否则 PiP 只有黑屏/无画面。
 */
export class MpvPipXComponentController extends XComponentController {
  private player: MpvPlayer | null = null;

  bindPlayer(player: MpvPlayer): void {
    this.player = player;
  }

  onSurfaceCreated(surfaceId: string): void {
    super.onSurfaceCreated(surfaceId);
    const player: MpvPlayer | null = this.player;
    if (player === null) { return; }
    try { player.native.detachSurface(); } catch (_e) {}
    try { player.onSurfaceCreated(surfaceId); } catch (_e) {}
  }

  onSurfaceChanged(surfaceId: string, rect: SurfaceRect): void {
    super.onSurfaceChanged(surfaceId, rect);
    const player: MpvPlayer | null = this.player;
    if (player !== null) {
      try { player.onSurfaceChanged(surfaceId, rect); } catch (_e) {}
    }
  }

  onSurfaceDestroyed(surfaceId: string): void {
    super.onSurfaceDestroyed(surfaceId);
    this.restoreMain();
  }

  restoreMain(): void {
    const player: MpvPlayer | null = this.player;
    if (player === null) { return; }
    const mainId: string = player.mainSurfaceId;
    if (mainId.length === 0) { return; }
    try { player.native.detachSurface(); } catch (_e) {}
    try { player.onSurfaceCreated(mainId); } catch (_e) {}
    if (player.mainRect !== null) {
      try { player.onSurfaceChanged(mainId, player.mainRect); } catch (_e) {}
    }
  }
}
