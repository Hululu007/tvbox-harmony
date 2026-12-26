/**
 * MagnetPlayerLauncher.ets —— 将本地 HTTP Range 流交给系统 AVPlayer 起播。
 *
 * 只接受 http://127.0.0.1:<port>/s/<token>/... 的本机回环地址（绝不传 file:// 或裸路径），
 * 支持 timeUpdate/seekDone → setSeekWindow、bufferingUpdate 提示与错误回调。
 */
import { media } from '@kit.MediaKit';

export interface MagnetPlayerCallbacks {
  onState?: (state: string) => void;
  onBuffering?: (buffering: boolean) => void;
  onTimeUpdate?: (timeMs: number, durationMs: number) => void;
  onError?: (message: string) => void;
}

export class MagnetPlayerLauncher {
  private player: media.AVPlayer | null = null;
  private callbacks: MagnetPlayerCallbacks = {};
  private surfaceId: string = '';
  private prepared: boolean = false;
  private preparing: boolean = false;
  private started: boolean = false;
  private released: boolean = false;
  private pendingSeekMs: number = 0;
  private seekDoneCallback?: (ms: number) => void;

  isReady(): boolean {
    return this.player !== null && this.prepared && !this.released;
  }

  /** 仅在 AVPlayer 真正进入可播放状态后起播，避免在 initialized 状态调用 play() 报状态错误 */
  private tryStartPlayback(p: media.AVPlayer, seekMs: number): void {
    if (this.released || this.started) return;
    try {
      const st: string = p.state;
      if (st !== 'prepared' && st !== 'paused' && st !== 'completed') return;
    } catch (_e) {
      return;
    }
    this.started = true;
    if (seekMs > 0) {
      try { p.seek(seekMs); } catch (_e) {}
    }
    p.play().catch((e: Error): void => {
      this.started = false;
      this.callbacks.onError?.('播放失败：' + e.message);
    });
  }

  async start(url: string, surfaceId: string, callbacks: MagnetPlayerCallbacks,
    seekMs: number = 0): Promise<boolean> {
    if (!url.startsWith('http://127.0.0.1:')) {
      callbacks.onError?.('仅支持本机磁力流地址');
      return false;
    }
    await this.release();
    this.released = false;
    this.callbacks = callbacks;
    this.surfaceId = surfaceId;
    this.prepared = false;
    this.preparing = false;
    this.started = false;
    try {
      const p: media.AVPlayer = await media.createAVPlayer();
      if (this.released) {
        await p.release();
        return false;
      }
      this.player = p;
      p.on('stateChange', (state: string): void => {
        this.callbacks.onState?.(state);
        if (state === 'initialized' && !this.preparing) {
          this.preparing = true;
          if (this.surfaceId.length > 0) {
            try { p.surfaceId = this.surfaceId; } catch (_e) {}
          }
          // AVPlayer 不会自动进入 prepared，必须显式 prepare()
          p.prepare().then((): void => {
            this.preparing = false;
            if (this.released) return;
            this.prepared = true;
            this.tryStartPlayback(p, seekMs);
          }).catch((e: Error): void => {
            this.preparing = false;
            this.callbacks.onError?.('准备播放失败：' + e.message);
          });
        } else if (state === 'prepared') {
          this.preparing = false;
          this.prepared = true;
          if (!this.released) this.tryStartPlayback(p, seekMs);
        }
      });
      p.on('bufferingUpdate', (infoType: media.BufferingInfoType, value: number): void => {
        if (infoType === media.BufferingInfoType.BUFFERING_START) this.callbacks.onBuffering?.(true);
        else if (infoType === media.BufferingInfoType.BUFFERING_END) this.callbacks.onBuffering?.(false);
      });
      p.on('timeUpdate', (timeMs: number): void => {
        this.callbacks.onTimeUpdate?.(timeMs, p.duration);
      });
      p.on('seekDone', (): void => {
        const cb: ((ms: number) => void) | undefined = this.seekDoneCallback;
        this.seekDoneCallback = undefined;
        cb?.(this.pendingSeekMs);
      });
      p.on('error', (err: Error): void => {
        this.callbacks.onBuffering?.(false);
        this.callbacks.onError?.('播放错误：' + err.message);
      });
      p.url = url;
      return true;
    } catch (e) {
      this.callbacks.onError?.('播放器初始化失败：' + (e as Error).message);
      return false;
    }
  }

  seek(timeMs: number, onSeekDone?: (ms: number) => void): void {
    const p: media.AVPlayer | null = this.player;
    if (p === null || !this.prepared) return;
    try {
      this.pendingSeekMs = timeMs;
      this.seekDoneCallback = onSeekDone;
      p.seek(timeMs);
    } catch (_e) {
      this.seekDoneCallback = undefined;
    }
  }

  pause(): void {
    try { this.player?.pause(); } catch (_e) {}
  }

  play(): void {
    try { this.player?.play(); } catch (_e) {}
  }

  async release(): Promise<void> {
    this.released = true;
    this.prepared = false;
    this.preparing = false;
    this.started = false;
    const p: media.AVPlayer | null = this.player;
    this.player = null;
    if (p !== null) {
      try { await p.release(); } catch (_e) {}
    }
  }
}
