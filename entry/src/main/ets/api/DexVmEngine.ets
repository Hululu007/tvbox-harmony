/**
 * DexVmEngine - 通过 NAPI 调用 native dexvm（Rust，Apache-2.0）
 *
 * 用途：在不需要 ART/JVM 的情况下加载并执行 TVBox csp_ 源的 classes.dex。
 * 目前只打通 loadDex / call / destroy 链路；TVBox host shim 注册留待下一步。
 */
import dexvm from 'libdexvm_napi.so';

export interface DexVmCallResult {
  ok: boolean;
  value?: Object | null;
  error?: string;
}

export class DexVmEngine {
  private handle: bigint = 0n;

  /** 载入 DEX/APK 字节；返回是否成功 */
  load(dexBytes: Uint8Array): boolean {
    this.destroy();
    this.handle = dexvm.loadDex(dexBytes.buffer.slice(0) as ArrayBuffer);
    return this.handle !== 0n;
  }

  /** 异步载入 DEX/APK 字节（native worker 线程解析，不阻塞主线程） */
  async loadAsync(dexBytes: Uint8Array): Promise<boolean> {
    this.destroy();
    const h: bigint = await dexvm.loadDexAsync(dexBytes.buffer.slice(0) as ArrayBuffer);
    this.handle = h;
    return Number(this.handle) !== 0;
  }

  /** 异步调用，native worker 线程执行 dex 字节码 */
  async callAsync(classDesc: string, method: string, args: (Object | null)[] = []): Promise<DexVmCallResult> {
    if (this.handle === 0n || Number(this.handle) === 0) {
      return { ok: false, error: 'dex 未加载' };
    }
    const raw: string = await dexvm.callAsync(this.handle, classDesc, method, JSON.stringify(args));
    try {
      return JSON.parse(raw) as DexVmCallResult;
    } catch (e) {
      return { ok: false, error: '结果解析失败: ' + String(e) };
    }
  }

  /** 调用静态方法/实例方法，参数用 JSON 数组传递 */
  call(classDesc: string, method: string, args: (Object | null)[] = []): DexVmCallResult {
    if (this.handle === 0n) {
      return { ok: false, error: 'dex 未加载' };
    }
    const raw: string = dexvm.call(this.handle, classDesc, method, JSON.stringify(args));
    try {
      return JSON.parse(raw) as DexVmCallResult;
    } catch (e) {
      return { ok: false, error: '结果解析失败: ' + String(e) };
    }
  }

  destroy(): void {
    if (this.handle !== 0n) {
      dexvm.destroy(this.handle);
      this.handle = 0n;
    }
  }

  version(): string {
    return dexvm.version();
  }

  /** 预留：注册 TVBox host shim */
  registerNative(): number {
    return dexvm.registerNative();
  }
}
