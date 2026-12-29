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
import { ensureJvmForTvbox, isJvmStarted } from './JvmBoot';
import { fileIo } from '@kit.CoreFileKit';
import zlib from '@ohos.zlib';
import { common } from '@kit.AbilityKit';
import { WexDecrypt, WexDecryptResult } from '../utils/WexDecrypt';
import { PlayInfo } from '../model/Movie';
import { SourceBean } from '../model/SourceBean';
import { Spider } from './Spider';
import { GuardRuleSpider, findGuardRule } from './GuardRuleSpider';
import { GuardRule } from './GuardRule';
import { publicJarForApi, resolveEffectiveJar } from './PublicJarPool';
import { formatError, isPublicHttpUrl, isHostPendingContent, httpGetBytesWithMirrorRace } from '../utils/HttpUtil';
import { SourceStage } from './SourceStage';
import { toLocalProxyUrl } from '../util/ProxyUtil';
import { registerProxyJar, unregisterProxyJar } from '../util/LocalProxyServer';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { pullPanCredentialsFromJvm } from '../utils/PanCredentialBridge';

/** FNV-1a 哈希，把 jar URL 映射成缓存文件名 */
function shortHash(s: string): string {
  let h: number = 0x811c9dc5;
  for (let i = 0; i < s.length; i++) {
    h = h ^ s.charCodeAt(i);
    h = (h * 0x01000193) >>> 0;
  }
  return h.toString(16) + '_' + s.length.toString(16);
}

/** 海阔伪播放 ID：必须由 HikerRule 解析成直链，绝不能当文件/URL 交给播放器（全局唯一判定） */
export function isHikerRulePlayId(s: string): boolean {
  return s.startsWith('@lazyRule=') || s.startsWith('@rule=') ||
    s.startsWith('hiker://') || s.startsWith('.js:') || s.startsWith('js:') ||
    s.startsWith('toast://') || s.startsWith('x5Rule://') || s.startsWith('webRule://');
}

/**
 * 全模块共享：同一 jar URL 的「下载→解压→dex2jar 转换」任务去重。
 * 12 并发扫描时大量 csp_ 源共享同一个顶层 spider jar，不去重会重复转换 12 次（内存爆）。
 */
const jarTasks: Map<string, Promise<string>> = new Map();

/**
 * 【P1-2】guardWarmup single-flight：同一 jarPath 的并发预热共享一个 Promise。
 * 12 并发扫描时多个 Guard 源共享顶层 spider jar，若各自独立 warmup，
 * 会出现"预热未完成就进入 callJar"的竞态（检测一部分源后闪退）。
 */
const warmTasks: Map<string, Promise<string>> = new Map();

/** dex2jar 包装：记录耗时 + 180s 硬超时，避免 Zero VM 首次转换时界面永久卡住 */
async function convertWithWatchdog(key: string, input: string, output: string): Promise<string> {
  const t0: number = Date.now();
  let timer: number = -1;
  const timeout: Promise<string> = new Promise<string>((resolve): void => {
    timer = setTimeout((): void => {
      // 超时后 native 转换仍可能在后台写 output；延迟清理残留 .tmp，避免被后续误判为已转换
      setTimeout((): void => {
        try { fileIo.unlinkSync(output); } catch (_e) {}
      }, 5000);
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
    // 修复 dex2jar FailureRecover 偶发的 class 常量池 UTF8 错位（如 ctyl.jar 的 js/ۢۦۣۦ）
    if (r.indexOf('"ok":true') >= 0) {
      try {
        const fx: string = String(jvm.fixJarUtf8(output));
        if (fx.indexOf('"fixed":0') < 0) {
          console.info('[JvmSpider] fixJarUtf8 key=' + key + ' ' + fx.substring(0, 120));
        }
      } catch (_e) {}
    }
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

/**
 * JVM 调用成功后的凭证回读：300ms 防抖 + 单飞，
 * 避免一次搜索并发 10 个 JVM 调用就发 10 次 getPanCredentials。
 * pull 失败绝不影响 spider 返回。
 */
let pullPanTimer: number = -1;
let pullPanInFlight: boolean = false;
function schedulePullPanCredentials(): void {
  if (pullPanTimer >= 0) clearTimeout(pullPanTimer);
  pullPanTimer = setTimeout((): void => {
    pullPanTimer = -1;
    if (pullPanInFlight) return;
    pullPanInFlight = true;
    pullPanCredentialsFromJvm()
      .catch((): number => 0)
      .then((): void => { pullPanInFlight = false; });
  }, 300);
}

/** FishGuard 加固 jar 未获准入时的统一错误文案（不是可用内容） */
const HOST_PENDING_ERR: string = '加固爬虫组件未就绪（hostAdmission pending）';

/** 配置切换时清掉模块级 JVM 缓存；keepWarmed=true 时保留磁盘仍存在的 jar 预热标记 */
export function clearJvmCaches(keepWarmed: boolean = false): void {
  if (keepWarmed) {
    // guardWarmed 按 jarPath（含 URL 指纹）键控，同 jar 跨配置复用，
    // 避免每次切配置重复 15~30s guardWarmup；仅清理已不存在的 jarPath。
    for (const p of Array.from(guardWarmed)) {
      try {
        if (!fileIo.accessSync(p)) guardWarmed.delete(p);
      } catch (_e) {
        guardWarmed.delete(p);
      }
    }
  } else {
    guardWarmed.clear();
  }
  jarTasks.clear();
  warmTasks.clear();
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
  const buf: ArrayBuffer = new ArrayBuffer(data.byteLength);
  new Uint8Array(buf).set(data);
  const f = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
  try {
    fileIo.writeSync(f.fd, buf);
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
  private poolTried: boolean = false;
  /** JVM 确认缺类且 ext 是干净站点根时，自动切换到通用 MacCMS 规则引擎 */
  private classMissing: boolean = false;
  private fallbackSpider: GuardRuleSpider | null = null;

  /** 仅在 JVM 明确报类缺失时启用站点兜底，避免掩盖真实超时/解析错误 */
  private fallback(): GuardRuleSpider | null {
    if (!this.classMissing) return null;
    if (this.fallbackSpider !== null) return this.fallbackSpider;
    const bean: SourceBean | null = this.sourceBean;
    if (bean === null) return null;
    // 先精确匹配内置/运行时/用户导入的 Guard 规则，再回落到站点根通用 MacCMS 模板
    const rule: GuardRule | null = findGuardRule(bean);
    if (rule === null) return null;
    const fb: GuardRuleSpider = new GuardRuleSpider();
    fb.init(bean);
    this.fallbackSpider = fb;
    hilog.info(0x0001, 'YSC', 'JvmSpider guard fallback enabled: api=%{public}s class=%{public}s rule=%{public}s site=%{public}s',
      bean.api, this.spiderClass, rule.key, rule.site);
    return fb;
  }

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
  private async ensureJar(jarOverride: string = ''): Promise<void> {
    if (jarOverride.length === 0 && this.jarTried) return;
    const bean: SourceBean | null = this.sourceBean;
    if (bean === null) { this.jarTried = true; return; }
    // 站点自带 jar 优先；未配置时仅在内置 classpath 缺类后按类名回落到公共共享 jar 池
    const jarRaw: string = jarOverride.length > 0 ? jarOverride : resolveEffectiveJar(bean.jar, bean.api);
    if (jarRaw.length === 0) { this.jarTried = true; return; }
    if (this.jarAttempts >= 3) { this.jarTried = true; return; }
    this.jarAttempts++;
    try {
      let filesDir: string = '';
      try {
        filesDir = (getContext() as common.UIAbilityContext).filesDir;
      } catch (_e) {
        return;
      }
      // v3: NativeAmns 改为 HAP 内置 so 直载 shim，需重新转换旧缓存 jar
      const key: string = 'jvmjar3_' + shortHash(jarRaw);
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
        task = this.convertJar(key, jarRaw, filesDir, outJar);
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
    // GitHub 系 jar：镜像与直连竞速，谁先返回谁生效；非 GitHub 单次短超时不重试。
    try {
      const bytes: Uint8Array = await httpGetBytesWithMirrorRace(url, undefined, 45000);
      let file: fileIo.File | null = null;
      try {
        file = fileIo.openSync(dest,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.READ_WRITE);
        const buf: ArrayBuffer = new ArrayBuffer(bytes.byteLength);
        new Uint8Array(buf).set(bytes);
        fileIo.writeSync(file.fd, buf);
      } finally {
        if (file) { try { fileIo.closeSync(file); } catch (_e) {} }
      }
      return true;
    } catch (e) {
      console.error('[JvmSpider] 下载 jar 异常: ' + formatError(e as Object));
      return false;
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
      const r: string = await Promise.race<string>([p, timeoutP]);
      // 成功即清零连续超时计数，避免偶发超时累积误触发清缓存
      jvmTimeoutStreak = 0;
      // Guard spider 可能在本次调用中刷新了 Wex_* 凭证，异步回读持久化（不影响返回值）
      schedulePullPanCredentials();
      return r;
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
      // 冷启动/重进应用时 JVM 可能仍在启动：等待就绪后再调用，避免首轮请求直接报“JVM 未启动”
      if (!isJvmStarted()) {
        const ok: boolean = await ensureJvmForTvbox();
        if (!ok) {
          throw new Error('JVM 运行环境尚未就绪，请稍候重试');
        }
      }
      let ext: string = this.sourceBean !== null ? this.sourceBean.ext : '';
      // 用户关闭「隐藏非视频分类」时，透传 hideNonVideo=0 给宿主 HikerRule
      if (this.spiderClass === 'com.github.catvod.spider.HikerRule'
        && !PreferencesUtil.getBoolSync('filter_nonvideo_categories', true)
        && ext.indexOf('hideNonVideo=') < 0) {
        ext = ext.length > 0 ? ext + ';hideNonVideo=0' : 'hideNonVideo=0';
      }
      if (this.guardMode) {
        if (this.jarPath.length === 0) await this.ensureGuardJar();
        if (this.jarPath.length > 0) {
          // 【修复】预热不能因为 Node 运行时仍在而跳过：
          // 历史上配置切换时 clearJvmCaches() 会清空 guardWarmed，而 Node 从未停止
          // (stopCatVodNodeRuntime 无调用点)，导致 nodeBusy 恒为 true，
          // 于是"先 Node 再切 TVBox"永远跳过 warmup，冷启动直接 callJar 触发 JIT 崩溃。
          // 现在换配置调用 clearJvmCaches(true) 保留仍存在的 jar 预热标记；
          // 对未预热的新 jar，仍允许在 Node 活跃时执行 JVM 侧 warmup。
          const nodeBusy: boolean = getCatVodNodeRuntime().isStarted();
          // 【B1】先查 warmTasks 并 await，再置 warmed 标记：
          // 旧实现先 guardWarmed.add() 再查 warmTasks，并发源 B 看到 warmed=true 会直接跳过等待。
          let wt: Promise<string> | undefined = warmTasks.get(this.jarPath);
          if (wt === undefined) {
            hilog.info(0x0001, 'YSC', 'JvmSpider guardWarmup jar=%{public}s nodeBusy=%{public}s',
              this.jarPath, String(nodeBusy));
            guardWarmed.add(this.jarPath);
            // 【P1-2】single-flight：并发源共享同一个预热 Promise。
            const warmP: Promise<string> = jvm.guardWarmupAsync(this.jarPath, interpMode() ? '30000' : '15000')
              .then((warm: string): string => {
                warmTasks.delete(this.jarPath);
                // 预热失败要允许下次重试，别永久钉死在 warmed 集合里
                if (warm !== 'ready' && warm !== 'cached') guardWarmed.delete(this.jarPath);
                return warm;
              }, (): string => {
                warmTasks.delete(this.jarPath);
                guardWarmed.delete(this.jarPath);
                return '';
              });
            wt = warmP;
            warmTasks.set(this.jarPath, warmP);
          }
          const waitWarm: Promise<string> = wt as Promise<string>;
          try {
            await waitWarm;
          } catch (_e) {
            guardWarmed.delete(this.jarPath);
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
          // FishGuard 加固 jar 未获准入时返回占位 JSON（__host_pending__），不是可用内容：
          // 优先回退到内置 classpath 的同名类（lmw-classes，站点 jar 优先语义不变）；
          // 内置类也缺失/不可用则抛明确错误，绝不把占位响应当成功返回。
          if (isHostPendingContent(r)) {
            hilog.warn(0x0001, 'YSC', 'JvmSpider host pending, fallback builtin class=%{public}s method=%{public}s',
              this.spiderClass, method);
            const fb: string = await this.jvmCall(jvm.callAsync(this.spiderClass, method, ext, arg1, arg2, arg3), method);
            if (isHostPendingContent(fb)) {
              throw new Error(HOST_PENDING_ERR);
            }
            if (fb.indexOf('"ok":false') >= 0 && this.needsJar(fb)) {
              throw new Error(HOST_PENDING_ERR + '，内置类不可用');
            }
            // 内置类正常返回（或返回可诊断的真实错误），交给下面统一处理
            r = fb;
          } else if (r.indexOf('"ok":false') >= 0 && this.needsJar(r)) {
            // 站点 jar 内没有该类（仅在内置 classpath 里）时再回退系统加载器
            r = await this.jvmCall(jvm.callAsync(this.spiderClass, method, ext, arg1, arg2, arg3), method);
            // 站点 jar 与内置类都没有该类时，最后一次按类名尝试公共共享 jar 池
            if (!this.poolTried && this.needsJar(r) && this.sourceBean !== null) {
              const poolJar: string = publicJarForApi(this.sourceBean.api);
              if (poolJar.length > 0 && poolJar !== this.sourceBean.jar) {
                this.poolTried = true;
                await this.ensureJar(poolJar);
                if (this.jarPath.length > 0) {
                  r = await this.jvmCall(jvm.callJarAsync(this.jarPath, this.spiderClass, method, ext, arg1, arg2, arg3), method);
                }
              }
            }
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
          if (isHostPendingContent(r)) {
            throw new Error(HOST_PENDING_ERR);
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
      // 内置 classpath / 站点 jar / 公共 jar 池都缺类时（含 jar 已加载但类不在其中），
      // 标记给 Guard 规则 + 站点根通用兜底接管
      if (r.indexOf('ClassNotFoundException') >= 0 || r.indexOf('NoClassDefFoundError') >= 0) {
        this.classMissing = true;
      }
      console.error('[JvmSpider] call exception: ' + formatError(e as Object) + ' r=' + r.substring(0, 300));
      // 不再吞成空 JSON：抛给 SourceViewModel 的 catch，recordFail 才能记录真实错误原因
      throw new Error(formatError(e as Object));
    }
  }

  // filter 必须透传到 SpiderRunner：homeContent(boolean filter) 只有 filter=true 时
  // 才会请求站点 ext 中的筛选配置并返回 filters（如豆瓣 csp_NewDouBanGuard）。
  // 之前写死 call('home') 导致 arg1 恒为空、宿主侧固定 invoke(spider,false)，筛选入口消失。
  async homeContent(filter: boolean): Promise<string> {
    try { return await this.call('home', filter ? '1' : '0'); }
    catch (e) {
      const fb: GuardRuleSpider | null = this.fallback();
      if (fb !== null) return await fb.homeContent(filter);
      throw new Error(formatError(e as Object));
    }
  }
  async homeVideoContent(): Promise<string> { return await this.call('homeVideo'); }
  async categoryContent(tid: string, pg: number, extend: Map<string, string>): Promise<string> {
    try {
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
    } catch (e) {
      const fb: GuardRuleSpider | null = this.fallback();
      if (fb !== null) return await fb.categoryContent(tid, pg, extend);
      throw new Error(formatError(e as Object));
    }
  }
  async detailContent(ids: string[]): Promise<string> {
    try { return await this.call('detail', ids.length > 0 ? ids[0] : ''); }
    catch (e) {
      const fb: GuardRuleSpider | null = this.fallback();
      if (fb !== null) return await fb.detailContent(ids);
      throw new Error(formatError(e as Object));
    }
  }
  async searchContent(key: string, quick: boolean, pg?: number): Promise<string> {
    try { return await this.call('search', key, String(pg ?? 1)); }
    catch (e) {
      const fb: GuardRuleSpider | null = this.fallback();
      if (fb !== null) return await fb.searchContent(key, quick, pg);
      throw new Error(formatError(e as Object));
    }
  }
  async playerContent(flag: string, id: string): Promise<PlayInfo | null> {
    const fb: GuardRuleSpider | null = this.classMissing ? this.fallback() : null;
    if (fb !== null) return await fb.playerContent(flag, id);
    const r: string = await this.call('play', flag, id);
    if (r.length === 0) throw new Error('播放解析返回空');
    try {
      const parsed: Record<string, Object> = JSON.parse(r) as Record<string, Object>;
      // JVM 侧（尤其海阔 HikerRule）可能用 {"ok":false,"url":"","error":"..."} 表达解析失败，
      // 必须把真实错误抛给上层，不能静默回退 super.playerContent 把原始 @lazyRule 交给播放器。
      const errObj: Object | undefined = parsed['error'];
      const errMsg: string = errObj !== undefined && errObj !== null ? String(errObj) : '';
      if (errMsg.length > 0 && errMsg !== 'null') {
        throw new Error(errMsg);
      }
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
      if (url.length === 0) {
        if (isHikerRulePlayId(id)) throw new Error('播放规则未解析出直链');
        return super.playerContent(flag, id);
      }
      if (isHikerRulePlayId(url)) {
        throw new Error('播放规则未解析出直链：' + url.substring(0, 80));
      }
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
      // 工具型规则（如磁力搜索）以 copy=true 标记可直接复制的链接/口令，
      // 不做本地代理转换，也不应被当作媒体直链交给播放器。
      const isCopyPayload: boolean = parsed['copy'] === true
        || /^(magnet:|thunder:|ed2k:)/i.test(url);
      const playableUrl: string = isCopyPayload ? url : toLocalProxyUrl(url, this.siteKey);
      return { url: playableUrl, header: headers, parse: parse, jx: jx, copy: isCopyPayload };
    } catch (e) {
      if (isHikerRulePlayId(id)) throw new Error(formatError(e as Object));
      return super.playerContent(flag, id);
    }
  }
  destroy(): void {
    unregisterProxyJar(this.siteKey);
    super.destroy();
  }

}
