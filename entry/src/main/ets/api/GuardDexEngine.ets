/**
 * GuardDexEngine —— csp_*Guard 源的通用 dexvm 真执行引擎
 *
 * 与规则路线（GuardRuleSpider）互补：
 *   · 规则路线：14 条内置规则，静态可解的源，快；
 *   · dexvm 路线：无规则的源（域名在 ext/混淆，静态无解），真执行 payload 里的 spider。
 *
 * 数据来源：GuardAutoRule 解密链路产出的 workDir/payload/classes.dex（约 2MB / 1206 类），
 * 里面直接包含全部真实 spider 类（AiNewHuaJuan / AiNewLibvio …），无需 ART/native so。
 *
 * 引擎：DexVmEngine(NAPI) → libdexvm_napi.so → libdexvm_bridge.so（Rust dexvm，Apache-2.0）。
 * bridge 已注册 jsoup/android/okhttp/gson/jdk shim + Collections/TimeUnit 静态字段补丁。
 *
 * 跨源复用：同一份 payload dex 被所有 Guard 源共用，按 jar URL 指纹缓存一个 VM handle。
 * 每个 spider 类是 VM 里的一个实例，类名从 bean.key / bean.ext 推断。
 */
import fs from '@ohos.file.fs';
import { SourceBean } from '../model/SourceBean';
import { DexVmEngine, DexVmCallResult } from './DexVmEngine';
import { PlayInfo } from '../model/Movie';

/** 引擎初始化/调用结果 */
export interface GuardDexResult {
  ok: boolean;
  value: string;
  error: string;
}

/** VM 实例缓存：jar 指纹 → engine */
const vmCache: Map<string, DexVmEngine> = new Map();

/** 读文件字节，失败返回空 */
function readBytes(path: string): Uint8Array {
  try {
    const st: fs.Stat = fs.statSync(path);
    if (!st || st.size <= 0) return new Uint8Array(0);
    const buf: ArrayBuffer = new ArrayBuffer(st.size);
    const f = fs.openSync(path, fs.OpenMode.READ_ONLY);
    fs.readSync(f.fd, buf);
    fs.closeSync(f.fd);
    return new Uint8Array(buf);
  } catch (_e) {
    return new Uint8Array(0);
  }
}

/** 短哈希（URL 指纹，与项目其它缓存同口径） */
function shortHash(s: string): string {
  let h: number = 0;
  for (let i: number = 0; i < s.length; i++) {
    h = (h * 31 + s.charCodeAt(i)) | 0;
  }
  return (h >>> 0).toString(36);
}

export class GuardDexEngine {
  private engine: DexVmEngine | null = null;
  private cls: string = '';
  private bean: SourceBean | null = null;

  /** 从解密产物定位 dex 并加载；workDir 为 GuardAutoRule 用的工作目录 */
  static open(bean: SourceBean, workDir: string, spiderClass: string): GuardDexResult {
    const eng: GuardDexEngine = new GuardDexEngine();
    const dex: Uint8Array = readBytes(workDir + '/payload/classes.dex');
    if (dex.length === 0) {
      return { ok: false, value: '', error: '未找到解密产物 classes.dex（先跑 GuardAutoRule.prepare）' };
    }
    // VM 按 jar 指纹复用：同一 payload 只 load 一次
    const key: string = shortHash(bean.jar) + ':' + workDir;
    let vm: DexVmEngine | undefined = vmCache.get(key);
    if (vm === undefined) {
      vm = new DexVmEngine();
      if (!vm.load(dex)) {
        vm.destroy();
        return { ok: false, value: '', error: 'dexvm 加载 classes.dex 失败' };
      }
      vmCache.set(key, vm);
    }
    eng.engine = vm;
    eng.cls = spiderClass;
    eng.bean = bean;
    // init(Context, String)：Context 用 null 占位（host shim 已覆盖），ext 传源配置
    const ext: string = bean.ext.length > 0 ? bean.ext : '{}';
    const r: DexVmCallResult = vm.call(spiderClass, 'init', [null, ext]);
    if (!r.ok) {
      return { ok: false, value: '', error: 'spider init 失败: ' + (r.error ?? 'unknown') };
    }
    return { ok: true, value: '', error: '' };
  }

  /** 调 TVBox 协议四方法之一，返回值 JSON 字符串 */
  call(method: 'homeContent' | 'categoryContent' | 'searchContent' | 'detailContent' | 'playerContent',
    args: (Object | null)[]): GuardDexResult {
    if (this.engine === null) {
      return { ok: false, value: '', error: '引擎未初始化' };
    }
    const r: DexVmCallResult = this.engine.call(this.cls, method, args);
    if (!r.ok) {
      return { ok: false, value: '', error: method + ' 失败: ' + (r.error ?? 'unknown') };
    }
    const v: Object | null | undefined = r.value;
    return { ok: true, value: typeof v === 'string' ? v : JSON.stringify(v ?? ''), error: '' };
  }

  /** 亲和源：从 bean.key 推断 spider 类名（key 通常就是类短名） */
  static spiderClassOf(bean: SourceBean): string {
    let key: string = bean.key.trim();
    if (key.length === 0) return '';
    // key 可能带 csp_ 前缀或 Guard 后缀，剥掉
    if (key.startsWith('csp_')) key = key.substring(4);
    if (key.endsWith('Guard')) key = key.substring(0, key.length - 5);
    // 首字母大写（L 前缀 + 类描述符）
    const cap: string = key.charAt(0).toUpperCase() + key.slice(1);
    return 'Lcom/github/catvod/spider/' + cap + ';';
  }

  /** 清空 VM 缓存（配置切换/卸载时调用，避免旧 dex 常驻内存） */
  static clearCache(): void {
    vmCache.forEach((v: DexVmEngine): void => { v.destroy(); });
    vmCache.clear();
  }
}
