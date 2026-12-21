// CatVod Node NAPI 引导件（entry 模块自编译，MIT 参考 fellow99/ohos-node-bridge 思路）
declare module 'libcatvod_node_napi.so' {
  /** 启动 Node（异步投递），返回空串表示成功，否则返回错误文本 */
  export function startNode(scriptPath: string, cwd: string, logPath: string, jitless: boolean): string;
  /** 是否已投递启动 */
  export function isNodeStarted(): boolean;
  /** 优雅停止 Node（uv_async 触发 uv_stop 并 join 线程） */
  export function stopNode(): boolean;
  /** 最近一次错误 */
  export function lastNodeError(): string;
  /** Node 就绪后恢复 JVM 启动时保存的 SIGSEGV 等信号处理器 */
  export function restoreJvmSignals(): string;
}
