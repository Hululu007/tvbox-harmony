/**
 * KeyedMutex — 按 key 串行化异步操作（Promise 链互斥锁）。
 *
 * 同一 QuickJS handle / DrpyEngine / spider 实例可能被多路并发（搜索+详情+播放+检测）
 * 同时调用。native 层虽有 Ctx mutex，但 ArkTS 层「取 handle → 调用 → 异常时 destroy」
 * 的序列仍有竞态：一路 destroy 后另一路还拿着旧 handle。用本锁把同一 key 的操作排队，
 * 跨 key 仍并行。
 *
 * 用法：const unlock = await KeyedMutex.acquire(key); try { ... } finally { unlock(); }
 */
export class KeyedMutex {
  private static tails: Map<string, Promise<void>> = new Map<string, Promise<void>>();

  /** 获取 key 的锁，返回幂等的释放函数 */
  static async acquire(key: string): Promise<() => void> {
    const prev: Promise<void> = KeyedMutex.tails.get(key) ?? Promise.resolve();
    let releaseMe!: () => void;
    const myGate: Promise<void> = new Promise<void>((resolve: () => void): void => {
      releaseMe = resolve;
    });
    // 我的链尾 = 前序完成后再等我的 gate；下一个 acquire 会 await 这个链尾
    const myChain: Promise<void> = prev.catch((): void => {}).then((): Promise<void> => myGate);
    KeyedMutex.tails.set(key, myChain);
    // 等前序完成 = 我获得锁
    await prev.catch((): void => {});
    let released: boolean = false;
    return (): void => {
      if (released) return;
      released = true;
      releaseMe(); // 放行下一个等待者
      if (KeyedMutex.tails.get(key) === myChain) {
        KeyedMutex.tails.delete(key);
      }
    };
  }
}
