/**
 * JvmBridge - 延迟加载 libjvm_napi.so 的隔离模块。
 *
 * 关键：libjvm_napi.so 有 DT_NEEDED:libjvm.so（18MB JVM），
 * App 启动期加载会连带 dlopen 整个 JVM → 启动早期环境未就绪 → 闪退。
 * 本模块只在首次真正用到 csp_ Java spider 时被动态 import（await import('./JvmBridge')），
 * 那时 App 已完全启动，等效诊断页点按钮的时机。
 */
import jvm from 'libjvm_napi.so';

/** 显式类型（ArkTS 不允许对象字面量/utility types 作类型，用 class） */
export class JvmApi {
  jreStart(jreHome: string, jreDataHome: string, classPath: string,
    bundleCodeDir: string, useInterpreter: number, filesDir: string): string {
    return jvm.jreStart(jreHome, jreDataHome, classPath, bundleCodeDir, useInterpreter, filesDir);
  }
  call(spiderClass: string, method: string, ext: string, arg1: string, arg2: string): string {
    return jvm.call(spiderClass, method, ext, arg1, arg2);
  }
}

let api: JvmApi | null = null;
export function getJvmApi(): JvmApi {
  if (api === null) api = new JvmApi();
  return api;
}
