/**
 * BridgeRegistry - NAPI 原生函数桥的统一注册入口
 * QuickJsEngine 与 DrpyEngine 共用，保证 C++ 侧 g_bridgeRef 只注册一次。
 */
import qjs from 'libqjs_napi.so';
import * as JsBridge from './JsBridge';

let registered: boolean = false;
const localStore: Map<string, string> = new Map();

export function ensureBridgeRegistered(): void {
  if (registered) return;
  const bridge: Record<string, Object> = {
    'joinUrl': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      return JsBridge.nativeJoinUrl(a[0], a[1]);
    },
    'pdfh': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      return JsBridge.nativePdfh(a[0], a[1]);
    },
    'pd': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      return JsBridge.nativePd(a[0], a[1], a[2]);
    },
    'pdfa': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      return JsBridge.nativePdfa(a[0], a[1]);
    },
    'pdfla': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      return JsBridge.nativePdfla(a[0], a[1], a[2], a[3], a[4]);
    },
    'aesX': (argsJson: string): string => {
      const a: Object[] = JSON.parse(argsJson) as Object[];
      return JsBridge.nativeAesX(String(a[0]), a[1] as boolean, String(a[2]),
        a[3] as boolean, String(a[4]), String(a[5]), a[6] as boolean);
    },
    'base64Encode': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      return JsBridge.nativeBase64Encode(a[0]);
    },
    'base64Decode': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      return JsBridge.nativeBase64Decode(a[0]);
    },
    'md5': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      return JsBridge.nativeMd5(a[0]);
    },
    'sha1': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      return JsBridge.nativeSha1(a[0]);
    },
    'sha256': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      return JsBridge.nativeSha256(a[0]);
    },
    'gbkDecode': (argsJson: string): string => {
      return JsBridge.nativeGbkDecode(argsJson);
    },
    // drpy 的 local 存储（存 cookie 等）。进程内有效；重启后由站点重新获取。
    'localSet': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      // 容量上限：脚本若用动态 key（带时间戳/随机串）长期会无限涨，超过淘汰最旧项
      if (localStore.size >= 500 && !localStore.has(a[0] + '|' + a[1])) {
        const first: string | undefined = localStore.keys().next().value;
        if (first !== undefined) localStore.delete(first);
      }
      localStore.set(a[0] + '|' + a[1], a[2]);
      return '';
    },
    'localGet': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      const v: string | undefined = localStore.get(a[0] + '|' + a[1]);
      return v === undefined ? '' : v;
    },
    'localDel': (argsJson: string): string => {
      const a: string[] = JSON.parse(argsJson) as string[];
      localStore.delete(a[0] + '|' + a[1]);
      return '';
    }
  };
  qjs.registerBridge(bridge);
  registered = true;
}
