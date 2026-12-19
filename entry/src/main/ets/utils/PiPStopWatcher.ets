/**
 * PiP 停止请求轮询器：统一监听 AppStorage 中的 pipStopRequest / pipActiveGlobal。
 * 由页面 start() 启动，aboutToDisappear 必须 stop()，避免 400ms 定时器泄漏。
 */
export class PiPStopWatcher {
  private timerId: number = -1;
  private lastRequest: number = 0;
  private lastGlobalActive: boolean = false;

  start(onStopRequested: () => void): void {
    if (this.timerId >= 0) { return; }
    this.lastRequest = Date.now();
    AppStorage.setOrCreate<number>('pipStopRequest', this.lastRequest);
    this.timerId = setInterval((): void => {
      const req: number = AppStorage.get<number>('pipStopRequest') ?? 0;
      if (req > this.lastRequest) {
        this.lastRequest = req;
        onStopRequested();
      }
      const globalActive: boolean = AppStorage.get<boolean>('pipActiveGlobal') === true;
      if (this.lastGlobalActive && !globalActive) {
        onStopRequested();
      }
      this.lastGlobalActive = globalActive;
    }, 400);
  }

  stop(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }
}
