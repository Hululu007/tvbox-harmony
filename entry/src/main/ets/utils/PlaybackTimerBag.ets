/**
 * 播放器页面共用的定时器收纳器。
 * 页面销毁时统一清理，避免 setTimeout 在页面销毁后继续回调。
 */
export class PlaybackTimerBag {
  private timers: Set<number> = new Set<number>();
  private disposed: boolean = false;

  reset(): void {
    this.disposed = false;
  }

  schedule(fn: () => void, delay: number): number {
    const id: number = setTimeout((): void => {
      this.timers.delete(id);
      if (!this.disposed) { fn(); }
    }, delay);
    this.timers.add(id);
    return id;
  }

  clear(): void {
    this.timers.forEach((id: number): void => { clearTimeout(id); });
    this.timers.clear();
  }

  dispose(): void {
    this.disposed = true;
    this.clear();
  }
}
