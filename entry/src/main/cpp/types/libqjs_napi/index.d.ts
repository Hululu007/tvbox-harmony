// QuickJS NAPI 桥声明（libqjs_napi.so，MIT / quickjs-ng）
declare module 'libqjs_napi.so' {
  export function create(): number;
  export function eval(handle: number, code: string): string;
  export function call(handle: number, name: string, argsJson: string): string;
  export function destroy(handle: number): void;
  export function version(): string;
  /** 注册包含原生函数的 ArkTS 桥对象 */
  export function registerBridge(bridge: Object): void;
  /** QuickJS 内部调用桥函数（name + argsJson） */
  export function bridgeCall(name: string, argsJson: string): string;
  /** 同步 HTTP（http/https，https 走 mbedtls），返回响应 body */
  export function httpSync(url: string, optionsJson: string): string;
  export function setCaFile(path: string): void;
}
