/**
 * JvmSpider - 用内嵌 JVM 跑真正的 Java 字节码 catvod spider。
 *
 * 【关键设计】本类不启动 JVM！native 层 g_jvm 是全局单例，由 JvmBoot 首帧后启动。
 *
 * 两条路径（对齐 TVBox 的「内置 jar + 站点自带 jar」）：
 *  1) 内置 classpath（lmw-classes.jar，609 个 spider 类）—— 先试 jvm.call
 *  2) 站点自带 jar（bean.jar）：类不在内置 jar 时，下载 → 解出 classes.dex →
 *     内嵌 dex2jar 转 class jar（jvm.convert）→ child-first URLClassLoader 加载（jvm.callJar）
 *
 * 只接管 api 以 csp_ 开头、且类名符合 Java 命名的源。
 */
import jvm from 'libjvm_napi.so';
import { getCatVodNodeRuntime } from './CatVodNodeRuntime';
import { fileIo } from '@kit.CoreFileKit';
import zlib from '@ohos.zlib';
import { common } from '@kit.AbilityKit';
import { WexDecrypt, WexDecryptResult } from '../utils/WexDecrypt';
import { http } from '@kit.NetworkKit';
import { PlayInfo } from '../model/Movie';
import { SourceBean } from '../model/SourceBean';
import { Spider } from './Spider';
import { formatError, isPublicHttpUrl } from '../utils/HttpUtil';
import { SourceStage } from './SourceStage';
import { toLocalProxyUrl } from '../util/ProxyUtil';
import { registerProxyJar, unregisterProxyJar } from '../util/LocalProxyServer';
import { hilog } from '@kit.PerformanceAnalysisKit';

/** FNV-1a 哈希，把 jar URL 映射成缓存文件名 */
function shortHash(s: string): string {
  let h: number = 0x811c9dc5;
  for (let i = 0; i < s.length; i++) {
    h = h ^ s.charCodeAt(i);
    h = (h * 0x01000193) >>> 0;
  }
  return h.toString(16) + '_' + s.length.toString(16);
}

/**
 * 全模块共享：同一 jar URL 的「下载→解压→dex2jar 转换」任务去重。
 * 12 并发扫描时大量 csp_ 源共享同一个顶层 spider jar，不去重会重复转换 12 次（内存爆）。
 */
const jarTasks: Map<string, Promise<string>> = new Map();

/** dex2jar 包装：记录耗时 + 180s 硬超时，避免 Zero VM 首次转换时界面永久卡住 */
async function convertWithWatchdog(key: string, input: string, output: string): Promise<string> {
  const t0: number = Date.now();
  let timer: number = -1;
  const timeout: Promise<string> = new Promise<string>((resolve): void => {
    timer = setTimeout((): void => {
      resolve('{"ok":false,"error":"dex2jar timeout 180s"}');
    }, 180000);
  });
  try {
    // classes.dex 优先走纯 Go 原生转换（毫秒级）；失败则回退 Java dex2jar 保证可用性
    let nativeConv: Promise<string>;
    if (input.endsWith('classes.dex')) {
      const goResult: string = String(jvm.convertDexToJar(input, output));
      if (goResult.indexOf('"ok":true') >= 0) {
        nativeConv = Promise.resolve(goResult);
      } else {
        console.warn('[JvmSpider] go dex2jar failed, fallback java: ' + goResult.substring(0, 80));
        nativeConv = jvm.convertAsync(input, output);
      }
    } else {
      nativeConv = jvm.convertAsync(input, output);
    }
    const r: string = await Promise.race<string>([nativeConv, timeout]);
    console.info('[JvmSpider] dex2jar key=' + key + ' ms=' + (Date.now() - t0) +
      ' r=' + r.substring(0, 120));
    return r;
  } finally {
    if (timer >= 0) clearTimeout(timer);
  }
}

/** 当前是否解释模式（无 JIT，JVM 调用更慢） */
function interpMode(): boolean {
  return (AppStorage.get<string>('jvmRunMode') ?? '').indexOf('解释模式') >= 0;
}

/** 连续 JVM 超时计数，达到阈值清缓存自恢复 */
let jvmTimeoutStreak: number = 0;

/** 配置切换时清掉模块级 JVM 缓存（预热标记/在途转换任务），避免跨配置常驻 */
export function clearJvmCaches(): void {
  guardWarmed.clear();
  jarTasks.clear();
}
/** guard 配置中心远程配置预热只对每个 jar 做一次 */
const guardWarmed: Set<string> = new Set<string>();

/** 读整个文件；不存在返回空 */
function readAllBytes(path: string): Uint8Array {
  try {
    const st = fileIo.statSync(path);
    if (!st || st.size <= 0) return new Uint8Array(0);
    const buf = new ArrayBuffer(st.size);
    const f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    try {
      fileIo.readSync(f.fd, buf);
    } finally {
      fileIo.closeSync(f);
    }
    return new Uint8Array(buf);
  } catch (_e) {
    return new Uint8Array(0);
  }
}

function writeAllBytes(path: string, data: Uint8Array): void {
  const f = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
  try {
    fileIo.writeSync(f.fd, data.buffer as ArrayBuffer);
  } finally {
    fileIo.closeSync(f);
  }
}

/** 清空并重建派生解压目录：zlib.decompressFile / mkdirSync 遇到残留会抛 File exists */
function prepareExtractDir(dir: string): void {
  clearExtractDir(dir);
  try { fileIo.rmdirSync(dir); } catch (_e) {}
  fileIo.mkdirSync(dir, true);
}

/** 递归清空目录内容 */
function clearExtractDir(dir: string): void {
  try {
    if (!fileIo.accessSync(dir)) return;
    const names: string[] = fileIo.listFileSync(dir);
    for (const name of names) {
      const full: string = dir + '/' + name;
      try {
        const st = fileIo.statSync(full);
        if (st.isDirectory()) {
          clearExtractDir(full);
          fileIo.rmdirSync(full);
        } else {
          fileIo.unlinkSync(full);
        }
      } catch (_e) {}
    }
  } catch (_e) {}
}

export class JvmSpider extends Spider {
  private spiderClass: string = '';
  /** csp_XxxGuard 源：payload 里的真实类（去掉 Guard 后缀） */
  private guardClass: string = '';
  private guardMode: boolean = false;
  /** 站点自带 jar 转换后的 class jar 路径（空 = 未准备/失败） */
  private jarPath: string = '';
  private jarTried: boolean = false;
  private jarAttempts: number = 0;

  init(bean: SourceBean): void {
    super.init(bean);
    const api: string = bean.api;
    let name: string = api.startsWith('csp_') ? api.substring(4) : api;
    const semi: number = name.indexOf(';');
    if (semi > 0) name = name.substring(0, semi);
    this.spiderClass = 'com.github.catvod.spider.' + name;
    // csp_XxxGuard：wexguard 加固源。jar 外层只有薄壳类（依赖 native .so 解密 payload），
    // 我们直接 WexDecrypt 解出 payload 里的真实类（去掉 Guard 后缀）用 JVM 跑。
    if (name.endsWith('Guard') && bean.jar.length > 0) {
      this.guardMode = true;
      this.guardClass = 'com.github.catvod.spider.' + name.substring(0, name.length - 5);
    }
  }

  /** 返回 true = 错误是「类/符号找不到」，值得尝试下载站点 jar 再试 */
  private needsJar(r: string): boolean {
    return r.indexOf('ClassNotFoundException') >= 0 || r.indexOf('NoClassDefFoundError') >= 0 ||
      r.indexOf('NoSuchMethodError') >= 0 || r.indexOf('NoSuchFieldError') >= 0 ||
      r.indexOf('IncompatibleClassChangeError') >= 0;
  }

  /** 下载站点 jar → 解 classes.dex → 内嵌 dex2jar 转 class jar（结果缓存到 filesDir） */
  private async ensureJar(): Promise<void> {
    if (this.jarTried) return;
    const bean: SourceBean | null = this.sourceBean;
    if (bean === null || bean.jar.length === 0) { this.jarTried = true; return; }
    if (this.jarAttempts >= 2) { this.jarTried = true; return; }
    this.jarAttempts++;
    try {
      let filesDir: string = '';
      try {
        filesDir = (getContext() as common.UIAbilityContext).filesDir;
      } catch (_e) {
        return;
      }
      // v3: NativeAmns 改为 HAP 内置 so 直载 shim，需重新转换旧缓存 jar
      const key: string = 'jvmjar3_' + shortHash(bean.jar);
      const outJar: string = filesDir + '/' + key + '.jar';
      // 已转换过 → 直接用
      try {
        const st = fileIo.statSync(outJar);
        if (st && st.size > 0) {
          this.jarPath = outJar;
          this.jarTried = true;
          return;
        }
      } catch (_e) {}
      // 同 jar URL 的转换任务去重（并发扫描时共享同一个 Promise）
      let task: Promise<string> | undefined = jarTasks.get(key);
      if (task === undefined) {
        task = this.convertJar(key, bean.jar, filesDir, outJar);
        // 转换失败要允许下次重试：不能把失败的 Promise 永久钉在 jarTasks 里
        task = task.then((path: string): string => {
          if (path.length === 0) jarTasks.delete(key);
          return path;
        }, (): string => { jarTasks.delete(key); return ''; });
        jarTasks.set(key, task);
      }
      const path: string = await task;
      if (path.length > 0) {
        this.jarPath = path;
        this.jarTried = true;
      }
    } catch (e) {
      console.error('[JvmSpider] ensureJar exception: ' + formatError(e as Object));
    }
  }

  /** 真正的转换流程：拿 jar → dex2jar → outJar。返回 outJar 路径或 '' */
  private async convertJar(key: string, jarRaw: string, filesDir: string, outJar: string): Promise<string> {
    try {
      // 1) 拿到 jar 文件（http 下载 或 本地路径）
      const jarUrl: string = jarRaw.split(';')[0].trim();
      const zipPath: string = filesDir + '/' + key + '.zip';
      SourceStage.set(this.siteKey, '下载 jar…');
      if (jarUrl.startsWith('http://') || jarUrl.startsWith('https://')) {
        if (!isPublicHttpUrl(jarUrl)) {
          console.error('[JvmSpider] jar 地址非法或内网: ' + jarUrl);
          return '';
        }
        if (!await this.downloadFile(jarUrl, zipPath)) return '';
      } else {
        // 本地 jar 路径：直接复制后使用
        try {
          fileIo.accessSync(jarUrl);
          fileIo.copyFileSync(jarUrl, zipPath);
        } catch (_e) {
          console.error('[JvmSpider] 本地 jar 不存在: ' + jarUrl);
          return '';
        }
      }
      // 2) dex2jar 转换：Dex2jar.from(File) 可直接吃含 classes.dex 的 jar（不必先解压）
      // 写 .tmp 成功后再 rename —— 失败/OOM 留半成品 jar 会被当「已转换」永久坏掉
      SourceStage.set(this.siteKey, 'Go 原生转换 jar…');
      const tmpJar: string = outJar + '.tmp';
      try { fileIo.unlinkSync(tmpJar); } catch (_e) {}
      const r: string = await convertWithWatchdog(key, zipPath, tmpJar);
      if (r.indexOf('"ok":true') >= 0) {
        try { fileIo.unlinkSync(outJar); } catch (_e) {}
        fileIo.renameSync(tmpJar, outJar);
        return outJar;
      }
      console.error('[JvmSpider] convert failed: ' + r);
      try { fileIo.unlinkSync(tmpJar); } catch (_e) {}
      return '';
    } catch (e) {
      console.error('[JvmSpider] convertJar exception: ' + formatError(e as Object));
      return '';
    }
  }

  /** csp_*Guard：guard jar → WexDecrypt payload → dex2jar → class jar（结果缓存） */
  private async ensureGuardJar(): Promise<void> {
    if (this.jarTried) return;
    const bean: SourceBean | null = this.sourceBean;
    if (bean === null || bean.jar.length === 0) { this.jarTried = true; return; }
    if (this.jarAttempts >= 2) { this.jarTried = true; return; }
    this.jarAttempts++;
    try {
      let filesDir: string = '';
      try {
        filesDir = (getContext() as common.UIAbilityContext).filesDir;
      } catch (_e) {
        return;
      }
      const key: string = 'godex_' + shortHash(bean.jar);
      const outJar: string = filesDir + '/' + key + '.jar';
      try {
        const st = fileIo.statSync(outJar);
        if (st && st.size > 0) {
          this.jarPath = outJar;
          this.jarTried = true;
          return;
        }
      } catch (_e) {}
      let task: Promise<string> | undefined = jarTasks.get(key);
      if (task === undefined) {
        task = this.convertGuardJar(key, bean.jar, filesDir, outJar);
        // 转换失败要允许下次重试：不能把失败的 Promise 永久钉在 jarTasks 里
        task = task.then((path: string): string => {
          if (path.length === 0) jarTasks.delete(key);
          return path;
        }, (): string => { jarTasks.delete(key); return ''; });
        jarTasks.set(key, task);
      }
      const path: string = await task;
      if (path.length > 0) {
        this.jarPath = path;
        this.jarTried = true;
      }
    } catch (e) {
      console.error('[JvmSpider] ensureGuardJar exception: ' + formatError(e as Object));
    }
  }

  /** guard jar → assets/wexshinidie.guard → WexDecrypt → payload zip → classes.dex → dex2jar */
  private async convertGuardJar(key: string, jarRaw: string, filesDir: string, outJar: string): Promise<string> {
    try {
      const jarUrl: string = jarRaw.split(';')[0].trim();
      const zipPath: string = filesDir + '/' + key + '.zip';
      SourceStage.set(this.siteKey, '下载 jar…');
      if (jarUrl.startsWith('http://') || jarUrl.startsWith('https://')) {
        if (!isPublicHttpUrl(jarUrl)) {
          console.error('[JvmSpider] guard jar 地址非法或内网: ' + jarUrl);
          return '';
        }
        if (!await this.downloadFile(jarUrl, zipPath)) return '';
      } else {
        try {
          fileIo.accessSync(jarUrl);
          fileIo.copyFileSync(jarUrl, zipPath);
        } catch (_e) {
          console.error('[JvmSpider] 本地 guard jar 不存在: ' + jarUrl);
          return '';
        }
      }
      // 1) 解开 guard jar，取 wexshinidie.guard
      SourceStage.set(this.siteKey, '解密 payload…');
      const jarOut: string = filesDir + '/' + key + '_x';
      prepareExtractDir(jarOut);
      await zlib.decompressFile(zipPath, jarOut);
      let guard: Uint8Array = readAllBytes(jarOut + '/assets/wexshinidie.guard');
      if (guard.length === 0) guard = readAllBytes(jarOut + '/wexshinidie.guard');
      if (guard.length === 0) {
        console.error('[JvmSpider] guard jar 内无 wexshinidie.guard: ' + jarUrl);
        return '';
      }
      // 2) WexDecrypt 单字节 S-box 解密 → payload zip
      const dec: WexDecryptResult = WexDecrypt.decryptAndCheck(guard);
      if (!dec.ok) {
        console.error('[JvmSpider] wexguard 解密失败: ' + dec.error);
        return '';
      }
      const payloadZip: string = filesDir + '/' + key + '_payload.zip';
      writeAllBytes(payloadZip, dec.data);
      const payloadOut: string = filesDir + '/' + key + '_payload';
      prepareExtractDir(payloadOut);
      await zlib.decompressFile(payloadZip, payloadOut);
      const dexPath: string = payloadOut + '/classes.dex';
      fileIo.accessSync(dexPath);
      // 3) dex2jar → class jar（.tmp → rename 原子落盘）
      SourceStage.set(this.siteKey, 'Go 原生转换 jar…');
      const tmpJar: string = outJar + '.tmp';
      try { fileIo.unlinkSync(tmpJar); } catch (_e) {}
      const r: string = await convertWithWatchdog(key, dexPath, tmpJar);
      if (r.indexOf('"ok":true') >= 0) {
        try { fileIo.unlinkSync(outJar); } catch (_e) {}
        fileIo.renameSync(tmpJar, outJar);
        return outJar;
      }
      console.error('[JvmSpider] guard convert failed: ' + r);
      try { fileIo.unlinkSync(tmpJar); } catch (_e) {}
      return '';
    } catch (e) {
      console.error('[JvmSpider] convertGuardJar exception: ' + formatError(e as Object));
      return '';
    }
  }

  private async downloadFile(url: string, dest: string): Promise<boolean> {
    let req: http.HttpRequest | null = null;
    try {
      req = http.createHttp();
      const resp: http.HttpResponse = await req.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 15000,
        readTimeout: 60000
      });
      if (resp.responseCode !== 200 || typeof resp.result === 'string') {
        console.error('[JvmSpider] 下载 jar 失败 code=' + resp.responseCode);
        return false;
      }
      let file: fileIo.File | null = null;
      try {
        file = fileIo.openSync(dest,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.READ_WRITE);
        fileIo.writeSync(file.fd, resp.result as ArrayBuffer);
      } finally {
        if (file) { try { fileIo.closeSync(file); } catch (_e) {} }
      }
      return true;
    } catch (e) {
      console.error('[JvmSpider] 下载 jar 异常: ' + formatError(e as Object));
      return false;
    } finally {
      if (req) { try { req.destroy(); } catch (_e) {} }
    }
  }

  /** JVM 调用硬超时：卡死的第三方 jar 不能无限占住 ArkTS worker。
   *  解释模式（无 JIT）下单次调用明显更慢，超时放宽 2 倍，避免误判为死站。 */
  private async jvmCall(p: Promise<string>, method: string): Promise<string> {
    const interp: boolean = (AppStorage.get<string>('jvmRunMode') ?? '').indexOf('解释模式') >= 0;
    const scale: number = interp ? 2 : 1;
    const ms: number = (method === 'play' ? 25000 : (method === 'search' ? 16000 : 22000)) * scale;
    let timer: number = -1;
    const timeoutP: Promise<string> = new Promise<string>((_resolve, reject): void => {
      timer = setTimeout((): void => { reject(new Error('JVM 调用超时(' + ms / 1000 + 's)')); }, ms);
    });
    try {
      return await Promise.race<string>([p, timeoutP]);
    } catch (e) {
      jvmTimeoutStreak++;
      if (jvmTimeoutStreak >= 12) {
        jvmTimeoutStreak = 0;
        clearJvmCaches();
        hilog.warn(0x0001, 'YSC', 'JVM 连续超时过多，已清理 jar 转换缓存以便自恢复');
      }
      throw new Error('JVM 调用失败: ' + String(e));
    } finally {
      if (timer >= 0) clearTimeout(timer);
    }
  }

  /** 调用 JVM spider 方法：先走内置 classpath，类缺失时转站点 jar 再试 */
  private async call(method: string, arg1: string = '', arg2: string = '', arg3: string = ''): Promise<string> {
    let r: string = '';
    try {
      const ext: string = this.sourceBean !== null ? this.sourceBean.ext : '';
      if (this.guardMode) {
        if (this.jarPath.length === 0) await this.ensureGuardJar();
        if (this.jarPath.length > 0) {
          const nodeBusy: boolean = getCatVodNodeRuntime().isStarted();
          if (!guardWarmed.has(this.jarPath) && !nodeBusy) {
            guardWarmed.add(this.jarPath);
            try {
              const warm: string = await jvm.guardWarmupAsync(this.jarPath, interpMode() ? '30000' : '15000');
              // 预热失败要允许下次重试，别永久钉死在 warmed 集合里
              if (warm !== 'ready' && warm !== 'cached') guardWarmed.delete(this.jarPath);
            } catch (_e) {}
          }
          SourceStage.set(this.siteKey, '加载+测试…');
          r = await this.jvmCall(jvm.callJarAsync(this.jarPath, this.guardClass, method, ext, arg1, arg2, arg3), method);
        } else {
          SourceStage.set(this.siteKey, '加载+测试…');
          r = await this.jvmCall(jvm.callAsync(this.spiderClass, method, ext, arg1, arg2, arg3), method);
        }
      } else {
        // TVBox 语义：配置里的站点 jar 优先于内置 classpath（lmw-classes 里是旧版类，
        // 会遮蔽站点 jar 同名类导致 Bili 等源行为不对/失败），未下载 jar 时先准备 jar。
        if (this.sourceBean !== null && this.sourceBean.jar.length > 0) {
          await this.ensureJar();
        }
        if (this.jarPath.length > 0) {
          SourceStage.set(this.siteKey, '加载+测试…');
          r = await this.jvmCall(jvm.callJarAsync(this.jarPath, this.spiderClass, method, ext, arg1, arg2, arg3), method);
          // 站点 jar 内没有该类（仅在内置 classpath 里）时再回退系统加载器
          if (r.indexOf('"ok":false') >= 0 && this.needsJar(r)) {
            r = await this.jvmCall(jvm.callAsync(this.spiderClass, method, ext, arg1, arg2, arg3), method);
          }
        } else {
          SourceStage.set(this.siteKey, '加载+测试…');
          r = await this.jvmCall(jvm.callAsync(this.spiderClass, method, ext, arg1, arg2, arg3), method);
          if (this.needsJar(r)) {
            await this.ensureJar();
            if (this.jarPath.length > 0) {
              r = await this.jvmCall(jvm.callJarAsync(this.jarPath, this.spiderClass, method, ext, arg1, arg2, arg3), method);
            }
          }
        }
      }
      if (r.indexOf('"ok":false') >= 0) {
        // 把 JVM 的真实错误抛给上层（SourceViewModel 会 recordFail 带消息），
        // 不再吞成空 JSON —— 否则界面只显示「空源」看不出是类缺失/超时/异常。
        let msg: string = r;
        const em: RegExpMatchArray | null = r.match(/"error"\s*:\s*"([^"]{0,300})/);
        if (em !== null) { msg = em[1]; }
        throw new Error(msg);
      }
      if (r.length === 0 || r.indexOf('JVM not started') >= 0) {
        throw new Error(r.length === 0 ? 'JVM 返回空' : 'JVM 未启动');
      }
      return r;
    } catch (e) {
      console.error('[JvmSpider] call exception: ' + formatError(e as Object) + ' r=' + r.substring(0, 300));
      // 不再吞成空 JSON：抛给 SourceViewModel 的 catch，recordFail 才能记录真实错误原因
      throw new Error(formatError(e as Object));
    }
  }

  async homeContent(filter: boolean): Promise<string> { return await this.call('home'); }
  async homeVideoContent(): Promise<string> { return await this.call('homeVideo'); }
  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    // 关键：很多 catvod spider 的 categoryContent 读的是 extend.get("cateId")，不是 tid。
    // 之前只传 tid/pg，筛选与分类参数全部丢失，导致切分类仍是首页推荐或串到默认分类。
    const extObj: Record<string, string> = {};
    extend.forEach((v: string, k: string): void => { extObj[k] = v; });
    // Amns 系 spider 的 categoryContent 只读 extend["cateId"]，忽略 tid；
    // TVBox 由外部 filterSelect 传入，这里对 Amns 源补上，避免分类永远共用一个空列表。
    if (this.sourceBean !== null && this.sourceBean.api.indexOf('Amns') >= 0 && extObj['cateId'] === undefined) {
      extObj['cateId'] = tid;
    }
    return await this.call('category', tid, String(pg), JSON.stringify(extObj));
  }
  async detailContent(ids: string[]): Promise<string> {
    return await this.call('detail', ids.length > 0 ? ids[0] : '');
  }
  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    return await this.call('search', key, String(pg ?? 1));
  }
  async playerContent(flag: string, id: string): Promise<PlayInfo | null> {
    const r: string = await this.call('play', flag, id);
    if (r.length === 0 || r.indexOf('"ok":false') >= 0) return super.playerContent(flag, id);
    try {
      const parsed: Record<string, Object> = JSON.parse(r) as Record<string, Object>;
      // catvod 的 url 字段可能是字符串，也可能是 ["线路名","url",...] 数组（多清晰度）。
      // 之前 String(parsed['url']) 把数组强转成 "名,url,名,url" 拼接串，
      // 喂给 AVPlayer 就是非法 URL → 401 / mediaserver died。取第一条真实 url。
      let url: string = '';
      const rawUrl: Object | undefined = parsed['url'];
      if (rawUrl !== undefined && rawUrl !== null) {
        if (typeof rawUrl === 'string') {
          url = rawUrl as string;
        } else if (Array.isArray(rawUrl)) {
          const arr: Object[] = rawUrl as Object[];
          // 交替格式 [name1,url1,name2,url2,...]：取下标 1；纯 url 数组取下标 0
          const first: string = arr.length > 0 ? String(arr[0]) : '';
          if (first.startsWith('http') || first.startsWith('proxy://') || first.startsWith('fd://')) {
            url = first;
          } else if (arr.length > 1) {
            url = String(arr[1]);
          }
        }
      }
      if (url.length === 0) return super.playerContent(flag, id);
      const headers: Map<string, string> = new Map();
      const h = parsed['header'];
      if (h !== undefined && h !== null) {
        // JVM 源的 header 是 JSON 字符串（如 "{\"User-Agent\":\"...\",\"Referer\":\"...\"}"），
        // 不是对象。直接 Object.keys(string) 会得到 ["0","1",...] 字符索引，
        // 生成 176 个畸形 header → AVPlayer 的 mediaserver native 崩溃 "Service Died"。
        let hr: Record<string, Object>;
        if (typeof h === 'string') {
          try { hr = JSON.parse(h as string) as Record<string, Object>; }
          catch (_) { hr = {}; }
        } else {
          hr = h as Record<string, Object>;
        }
        for (const k of Object.keys(hr)) headers.set(k, String(hr[k]));
      }
      const parse: number = parsed['parse'] !== undefined ? Number(parsed['parse']) : 0;
      const jx: number = parsed['jx'] !== undefined ? Number(parsed['jx']) : 0;
      // 注册本源 jar，供本地代理服务找到 ProxyOrigin；并转换 proxy:// → http://
      if (this.jarPath.length > 0) registerProxyJar(this.siteKey, this.jarPath);
      const playableUrl: string = toLocalProxyUrl(url, this.siteKey);
      return { url: playableUrl, header: headers, parse: parse, jx: jx };
    } catch (_e) {
      return super.playerContent(flag, id);
    }
  }
  destroy(): void {
    unregisterProxyJar(this.siteKey);
    super.destroy();
  }

}
