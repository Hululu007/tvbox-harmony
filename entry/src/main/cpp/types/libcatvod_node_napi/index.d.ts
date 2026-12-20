// CatVod Node NAPI 引导件（entry 模块自编译，MIT 参考 fellow99/ohos-node-bridge 思路）
declare module 'libcatvod_node_napi.so' {
  /** 启动 Node（异步投递），返回空串表示成功，否则返回错误文本 */
  export function startNode(scriptPath: string, cwd: string, logPath: string, jitless: boolean): string;
  /** 关停 Node 事件循环，切回 TVBox/JVM 源前调用 */
  export function stopNode(): boolean;
  /** 是否已投递启动 */
  export function isNodeStarted(): boolean;
  /** 最近一次错误 */
  export function lastNodeError(): string;
}
