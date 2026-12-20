/**
 * JvmBoot - 在 App 启动时懒启动内嵌 JVM（独立模块，无循环依赖）。
 *
 * 【为什么独立】之前 EntryAbility 直接 import JvmSpider 造成循环依赖
 * (EntryAbility→JvmSpider→Spider→ApiConfig→JvmSpider) → 启动闪退。
 * 本模块只 import libjvm_napi.so，不碰 Spider/ApiConfig，安全。
 *
 * 【启动时机】不在 onCreate 同步启动（启动期 JRE 环境未就绪 + jadx 的 VmAbort→_exit 会闪退），
 * 用 setTimeout 延后到首帧之后，且只启动一次（native 层 g_jvm 全局单例）。
 *
 * 【运行模式】首次运行由首页弹窗让用户选择 JIT / 解释模式；成功启动后才落盘
 * jvm_run_mode，之后启动按已记录模式自动初始化、不再弹窗。
 * 原自动探测代码保留在 bootJvmAutoDetect 中，默认不执行（AUTO_DETECT_ENABLED=false），
 * 以便后续调试启用。
 */
import jvm from 'libjvm_napi.so';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { syncPanCredentialsToJvm } from '../utils/PanCredentialBridge';
import { MpvPlayerHolder } from '../utils/MpvPlayerHolder';
import { getLocalProxyServer } from '../util/LocalProxyServer';
import { PreferencesUtil } from '../utils/PreferencesUtil';

/** 自动检测开关：保留自动探测代码供后续调试，默认不执行（改为用户弹窗选择模式） */
const AUTO_DETECT_ENABLED: boolean = false;

let started: boolean = false;
let bootDone: boolean = false;
let bootOk: boolean = false;
let lastStartError: string = '';
/** native 捕获到 JVM fatal 后同进程禁止再次 JNI_CreateJavaVM（半初始化状态不可重试） */
let jvmFatalNoRetry: boolean = false;
let savedCtx: common.UIAbilityContext | null = null;
const bootWaiters: Array<(ok: boolean) => void> = [];

/** 已记录的运行模式：'jit' / 'interp' / ''（未记录=安装后首次运行，需要用户选择） */
export async function getRecordedJvmMode(): Promise<string> {
  try {
    return await PreferencesUtil.get('jvm_run_mode', '');
  } catch (_e) {
    return '';
  }
}

/** 上次 JIT 启动是否中途进程死亡（标记残留）→ 启动弹窗提示用户选解释模式 */
export async function isLastJitPending(): Promise<boolean> {
  try {
    return (await PreferencesUtil.get('jvm_jit_pending', '')) === '1';
  } catch (_e) {
    return false;
  }
}

/** 最后一次启动失败的错误信息（弹窗显示用） */
export function getLastJvmError(): string {
  return lastStartError;
}

/** JVM 启动流程是否已结束（供启动门判断是否还需等待） */
export function isJvmBootDone(): boolean {
  return bootDone;
}

/** JVM native 层是否已经启动（互斥检测用） */
export function isJvmStarted(): boolean {
  return started;
}

/** 等待 JVM 启动完成（冷启动首屏数据加载要用）。已启动则立即返回。 */
export function waitJvmBoot(): Promise<boolean> {
  if (bootDone) return Promise.resolve(bootOk);
  return new Promise<boolean>((resolve: (ok: boolean) => void): void => {
    bootWaiters.push(resolve);
  });
}

function notifyBootDone(ok: boolean): void {
  bootDone = true;
  bootOk = ok;
  for (const cb of bootWaiters) {
    try { cb(ok); } catch (_e) {}
  }
  bootWaiters.length = 0;
}

function readProbeSync(): string {
  let probeRaw: string = '';
  try { probeRaw = PreferencesUtil.getSync('jvm_probe', ''); } catch (_ePr) { probeRaw = ''; }
  return probeRaw;
}

async function saveMode(mode: string, probeRaw: string): Promise<boolean> {
  AppStorage.setOrCreate<string>('jvmProbe', probeRaw);
  try {
    const okMode: boolean = await PreferencesUtil.put('jvm_run_mode', mode);
    const okProbe: boolean = await PreferencesUtil.put('jvm_probe', probeRaw);
    if (!okMode || !okProbe) {
      console.error('[JvmBoot] 运行模式落盘失败 mode=' + mode + ' okMode=' + okMode + ' okProbe=' + okProbe);
      return false;
    }
    return true;
  } catch (e) {
    console.error('[JvmBoot] 运行模式落盘异常: ' + String(e));
    return false;
  }
}

async function setJitPending(val: string): Promise<void> {
  try { await PreferencesUtil.put('jvm_jit_pending', val); } catch (_e) {}
}

async function checkSave(saved: boolean): Promise<void> {
  if (!saved) {
    AppStorage.setOrCreate<string>('jvmStartError', '运行模式保存失败，下次启动可能仍会弹出选择框');
  }
}

/** JVM 起来后的收尾：同步网盘凭证 + 启动本地代理服务 */
function afterJvmStarted(): void {
  syncPanCredentialsToJvm().catch((_e: Error): void => {});
  getLocalProxyServer().start().then((ok: boolean): void => {
  }).catch((_e: Error): void => {});
}

/** 构建 JVM 启动用的路径/启动函数（mpv native 必须在 JVM native 前创建） */
interface JvmEnv {
  resfile: string;
  classPath: string;
  tryStart: (variant: string) => string;
  clearJvmLogs: () => void;
}

function buildJvmEnv(ctx: common.UIAbilityContext): JvmEnv {
  try { MpvPlayerHolder.ensure(); } catch (e) { console.error('[JvmBoot] mpv init failed: ' + String(e)); }
  const resfile: string = ctx.resourceDir;
  const host: string = resfile + '/jvm-host';
  const jars: string = host + '/lib/lmw-classes.jar:' + host + '/lib/json.jar:' +
    host + '/lib/gson.jar:' + host + '/lib/okhttp.jar:' + host + '/lib/okio.jar:' +
    host + '/lib/kotlin-stdlib.jar:' +
    // dex2jar 工具链（站点 jar 运行时动态转换：classes.dex → class jar）
    host + '/lib/dex-translator-v2.4.jar:' + host + '/lib/dex-reader-v2.4.jar:' +
    host + '/lib/dex-reader-api-v2.4.jar:' + host + '/lib/dex-ir-v2.4.jar:' +
    host + '/lib/asm-9.5.jar:' + host + '/lib/asm-commons-9.5.jar:' +
    host + '/lib/asm-tree-9.5.jar:' + host + '/lib/asm-util-9.5.jar:' +
    host + '/lib/asm-analysis-9.5.jar';
  const classPath: string = host + ':' + jars;
  const tryStart = (variant: string): string => {
    try {
      // variant: 'zero' = 纯解释（-Xint）；'hotspot' = HotSpot JIT（需可执行内存权限）
      return jvm.jreStart(resfile + '/jre', resfile + '/jre', classPath,
        ctx.bundleCodeDir, variant === 'zero' ? 1 : 0, ctx.filesDir, variant);
    } catch (e) {
      return 'exception: ' + String(e);
    }
  };
  const clearJvmLogs = (): void => {
    const dir: string = ctx.filesDir;
    for (const name of ['jvm_vfprintf.log', 'jvm_boot.log']) {
      try {
        const fp: string = dir + '/' + name;
        if (fileIo.accessSync(fp)) fileIo.unlinkSync(fp);
      } catch (_e) {}
    }
  };
  return { resfile: resfile, classPath: classPath, tryStart: tryStart, clearJvmLogs: clearJvmLogs };
}

/**
 * 按指定模式启动 JVM（核心实现）。
 * persist=true 时仅在启动成功后落盘 jvm_run_mode（失败不落盘，下次仍弹选择框）。
 */
async function startJvmCore(ctx: common.UIAbilityContext, mode: string, persist: boolean): Promise<boolean> {
  if (started) return true;
  if (jvmFatalNoRetry) {
    lastStartError = 'JVM 发生致命错误，请重新打开应用后选择解释模式';
    return false;
  }
  try {
    const env: JvmEnv = buildJvmEnv(ctx);
    const probeRaw: string = readProbeSync();
    AppStorage.setOrCreate<string>('jvmProbe', probeRaw);
    let ok: boolean = false;
    let r: string = '';
    if (mode === 'jit') {
      console.info('[JvmBoot] 启动 JIT 模式');
      await setJitPending('1');
      r = env.tryStart('hotspot');
      ok = r.indexOf('"ok":true') >= 0;
      if (ok) {
        AppStorage.setOrCreate<string>('jvmRunMode', 'JIT（HotSpot，-Xshare:off）');
        await setJitPending('');
        if (persist) await checkSave(await saveMode('jit', probeRaw));
        console.info('[JvmBoot] JIT 启动成功' + (persist ? '，已落盘运行模式' : ''));
      } else {
        console.error('[JvmBoot] JIT 启动失败: ' + r);
        await setJitPending('');
      }
    } else {
      console.info('[JvmBoot] 启动解释模式');
      r = env.tryStart('zero');
      ok = r.indexOf('"ok":true') >= 0;
      if (!ok) {
        console.error('[JvmBoot] 解释模式首次失败，清缓存后重试: ' + r);
        env.clearJvmLogs();
        r = env.tryStart('zero');
        ok = r.indexOf('"ok":true') >= 0;
      }
      if (ok) {
        AppStorage.setOrCreate<string>('jvmRunMode', '解释模式（-Xint）');
        if (persist) await checkSave(await saveMode('interp', probeRaw));
        console.info('[JvmBoot] 解释模式启动成功' + (persist ? '，已落盘运行模式' : ''));
      } else {
        console.error('[JvmBoot] 解释模式启动失败: ' + r);
      }
    }
    // native fatal（钩子/signal 被守卫回收）后同进程不可重试：HotSpot 处于半初始化状态
    if (!ok && (r.indexOf('fatal=') >= 0 || r.indexOf(' sig=') >= 0)) {
      jvmFatalNoRetry = true;
      AppStorage.setOrCreate<string>('jvmStartError', 'JVM 启动发生致命错误，请重新打开应用后选择解释模式');
      console.error('[JvmBoot] JVM fatal，已禁止本进程内再次启动 JVM');
    }
    started = ok;
    if (!ok) {
      lastStartError = r.length > 200 ? r.substring(0, 200) : r;
      AppStorage.setOrCreate<string>('jvmRunMode', '未启动');
      console.error('[JvmBoot] JVM 启动失败: ' + r);
    } else {
      lastStartError = '';
    }
    return ok;
  } catch (e) {
    lastStartError = String(e);
    console.error('[JvmBoot] exception: ' + String(e) + ' stack=' + (e instanceof Error ? e.stack : ''));
    return false;
  }
}

/**
 * 首次运行弹窗选择模式：按用户选择启动，成功才落盘 jvm_run_mode。
 * choice: 'jit' | 'interp'
 */
export async function startJvmWithChoice(ctx: common.UIAbilityContext, choice: string): Promise<boolean> {
  savedCtx = ctx;
  if (started) return true;
  const mode: string = choice === 'jit' ? 'jit' : 'interp';
  console.info('[JvmBoot] 用户选择运行模式: ' + mode);
  const ok: boolean = await startJvmCore(ctx, mode, true);
  notifyBootDone(ok);
  if (ok) afterJvmStarted();
  return ok;
}

/** 在首帧后异步启动 JVM（幂等）。ctx 由 EntryAbility 传入。 */
export function bootJvmAsync(ctx: common.UIAbilityContext, delayMs: number = 1500): void {
  savedCtx = ctx;
  if (started) return;
  setTimeout((): void => {
    if (started) return;
    bootJvmInner(ctx).catch((e: Error): void => {
      notifyBootDone(false);
      console.error('[JvmBoot] exception: ' + String(e) + ' stack=' + (e instanceof Error ? e.stack : ''));
    });
  }, delayMs);
}

async function bootJvmInner(ctx: common.UIAbilityContext): Promise<void> {
  try {
    // Node 猫源与 JVM 互斥：当前订阅是 .js.md5 时不启动 JVM，
    // 避免两套 native 运行时同时占用进程（符号/信号冲突会闪退）。
    let cfgUrl: string = '';
    try { cfgUrl = await PreferencesUtil.get('config_url', ''); } catch (_eCfg) { cfgUrl = ''; }
    if (/\.js\.md5(\?.*)?$/i.test(cfgUrl.trim())) {
      console.info('[JvmBoot] 当前配置为 Node 猫源，跳过 JVM 启动');
      notifyBootDone(true);
      return;
    }
    // 自动检测开关（默认关闭）：保留原自动探测实现，仅不执行
    if (AUTO_DETECT_ENABLED) {
      await bootJvmAutoDetect(ctx);
      return;
    }
    let recorded: string = '';
    try { recorded = await PreferencesUtil.get('jvm_run_mode', ''); } catch (_eRec) { recorded = ''; }
    if (recorded !== 'jit' && recorded !== 'interp') {
      // 运行模式尚未落盘：不自动启动，由首页启动对话框让用户选择
      console.info('[JvmBoot] 无已记录运行模式，等待用户选择');
      return;
    }
    const probeRaw: string = readProbeSync();
    // 上次 JIT 启动中途进程死亡（标记残留）→ 视为 JIT 不可用，改用解释模式并更新记录
    let jitPending: string = '';
    try { jitPending = await PreferencesUtil.get('jvm_jit_pending', ''); } catch (_ePend) { jitPending = ''; }
    if (jitPending === '1') {
      console.error('[JvmBoot] 上次 JIT 启动未正常完成(进程曾退出)，改用解释模式');
      recorded = 'interp';
      await saveMode('interp', probeRaw);
      await setJitPending('');
    }
    console.info('[JvmBoot] 使用已记录模式: ' + recorded);
    const ok: boolean = await startJvmCore(ctx, recorded, false);
    if (!ok && recorded === 'jit') {
      // 已落盘 jit 但本次启动失败：改记 interp 并（非 fatal 时）同进程回落解释模式
      // fatal 后同进程状态不可信，只能改记录、提示用户重新打开应用（P1-1/P1-2）
      await saveMode('interp', probeRaw);
      const errTxt: string = getLastJvmError();
      const fatal: boolean = errTxt.indexOf('fatal=') >= 0 || errTxt.indexOf(' sig=') >= 0;
      if (!fatal) {
        console.error('[JvmBoot] 已记录 JIT 启动失败，回落解释模式');
        const okInterp: boolean = await startJvmCore(ctx, 'interp', false);
        notifyBootDone(okInterp);
        if (okInterp) afterJvmStarted();
        return;
      }
      AppStorage.setOrCreate<string>('jvmStartError', 'JIT 启动失败，已切换解释模式，请重新打开应用');
      console.error('[JvmBoot] 已记录 JIT fatal，改记 interp，请重新打开应用');
    }
    notifyBootDone(ok);
    if (ok) afterJvmStarted();
  } catch (e) {
    notifyBootDone(false);
    console.error('[JvmBoot] exception: ' + String(e) + ' stack=' + (e instanceof Error ? e.stack : ''));
  }
}

/**
 * 原自动检测实现（保留不删除，默认不执行，供后续调试）：
 * 1) probeExecMem() 真申请 RWX 可执行内存；
 * 2) 通过则先尝试 JIT，失败由 native 返回错误后回落 -Xint；
 * 3) 探测不通过直接 -Xint 解释模式。
 */
/** 切到 Node 猫源时销毁 JVM；两个 native 运行时不能同时驻留 */
export async function stopJvmForNode(): Promise<boolean> {
  if (!started) { return true; }
  let ok: boolean = false;
  try {
    ok = await jvm.jreStopAsync();
  } catch (e) {
    console.error('[JvmBoot] jreStop exception: ' + String(e));
  }
  started = false;
  bootDone = false;
  bootOk = false;
  notifyBootDone(false);
  console.info('[JvmBoot] JVM stopped for Node runtime, ok=' + ok);
  return ok;
}

/** 从 Node 猫源切回 TVBox/JVM 源时调用；Node 必须先 stop。 */
export async function ensureJvmForTvbox(): Promise<boolean> {
  if (started) { return true; }
  if (savedCtx === null) {
    console.error('[JvmBoot] 无法启动 JVM：应用上下文未初始化');
    return false;
  }
  let mode: string = await getRecordedJvmMode();
  if (mode !== 'jit' && mode !== 'interp') { mode = 'interp'; }
  console.info('[JvmBoot] ensureJvmForTvbox mode=' + mode);
  const ok: boolean = await startJvmCore(savedCtx, mode, true);
  notifyBootDone(ok);
  if (ok) { afterJvmStarted(); }
  return ok;
}

async function bootJvmAutoDetect(ctx: common.UIAbilityContext): Promise<void> {
  try {
      // mpv native 必须在 JVM native 加载前创建，否则 mpv_create() 返回 null
      try { MpvPlayerHolder.ensure(); } catch (e) { console.error('[JvmBoot] mpv init failed: ' + String(e)); }
      const resfile: string = ctx.resourceDir;
      const host: string = resfile + '/jvm-host';
      const jars: string = host + '/lib/lmw-classes.jar:' + host + '/lib/json.jar:' +
        host + '/lib/gson.jar:' + host + '/lib/okhttp.jar:' + host + '/lib/okio.jar:' +
        host + '/lib/kotlin-stdlib.jar:' +
        // dex2jar 工具链（站点 jar 运行时动态转换：classes.dex → class jar）
        host + '/lib/dex-translator-v2.4.jar:' + host + '/lib/dex-reader-v2.4.jar:' +
        host + '/lib/dex-reader-api-v2.4.jar:' + host + '/lib/dex-ir-v2.4.jar:' +
        host + '/lib/asm-9.5.jar:' + host + '/lib/asm-commons-9.5.jar:' +
        host + '/lib/asm-tree-9.5.jar:' + host + '/lib/asm-util-9.5.jar:' +
        host + '/lib/asm-analysis-9.5.jar';
      const classPath: string = host + ':' + jars;
      // 当前签名 profile 带 ALLOW_WRITABLE_CODE_MEMORY ACL，默认走 JIT（-Xshare:off）。
      // 若换回无 ACL 的 profile，把下面 useInterpreter 参数改为 1 使用 -Xint 纯解释模式。
      const tryStart = (variant: string): string => {
        try {
          // variant: 'zero' = Zero VM 纯解释；'hotspot' = HotSpot（需 JIT 权限）
          return jvm.jreStart(resfile + '/jre', resfile + '/jre', classPath,
            ctx.bundleCodeDir, variant === 'zero' ? 1 : 0, ctx.filesDir, variant);
        } catch (e) {
          return 'exception: ' + String(e);
        }
      };
      const clearJvmLogs = (): void => {
        const dir: string = ctx.filesDir;
        for (const name of ['jvm_vfprintf.log', 'jvm_boot.log']) {
          try {
            const fp: string = dir + '/' + name;
            if (fileIo.accessSync(fp)) fileIo.unlinkSync(fp);
          } catch (_e) {}
        }
      };
      // 安装后首次运行才做探测并记录结果；之后按记录的模式直接启动，不再每次检测。
      let recorded: string = '';
      try { recorded = await PreferencesUtil.get('jvm_run_mode', ''); } catch (_eRec) { recorded = ''; }
      let probeRaw: string = '';
      try { probeRaw = PreferencesUtil.getSync('jvm_probe', ''); } catch (_ePr) { probeRaw = ''; }
      let r: string = '';
      if (recorded === 'jit') {
        console.info('[JvmBoot] 使用已记录模式: JIT');
        AppStorage.setOrCreate<string>('jvmProbe', probeRaw);
        PreferencesUtil.put('jvm_jit_pending', '1').catch((_eP: Error): void => {});
        r = tryStart('hotspot');
        started = r.indexOf('"ok":true') >= 0;
        if (started) {
          AppStorage.setOrCreate<string>('jvmRunMode', 'JIT（HotSpot，-Xshare:off）');
          PreferencesUtil.put('jvm_jit_pending', '').catch((_eP: Error): void => {});
          console.info('[JvmBoot] JIT 启动成功（已记录模式）');
        }
        if (!started) {
          console.error('[JvmBoot] 记录模式 JIT 启动失败，回落解释模式: ' + r);
          saveMode('interp', probeRaw).catch((_e: Error): void => {});
          PreferencesUtil.put('jvm_jit_pending', '').catch((_eP: Error): void => {});
          clearJvmLogs();
        }
      } else if (recorded === 'interp') {
        console.info('[JvmBoot] 使用已记录模式: 解释模式');
        AppStorage.setOrCreate<string>('jvmProbe', probeRaw);
      } else {
        // 安装后首次运行：运行时探测可执行内存能力，能则 JIT，不能则解释
        let rwxOk: boolean = false;
        try {
          probeRaw = String(jvm.probeExecMem());
          console.info('[JvmBoot] execmem probe: ' + probeRaw);
          AppStorage.setOrCreate<string>('jvmProbe', probeRaw);
          rwxOk = probeRaw.indexOf('"ok":true') >= 0;
        } catch (_eRwx) {
          console.error('[JvmBoot] probe exception: ' + String(_eRwx));
        }
        if (rwxOk) {
          console.info('[JvmBoot] RWX 可用，先尝试 JIT');
          PreferencesUtil.put('jvm_jit_pending', '1').catch((_eP: Error): void => {});
          r = tryStart('hotspot');
          started = r.indexOf('"ok":true') >= 0;
          if (started) {
            AppStorage.setOrCreate<string>('jvmRunMode', 'JIT（HotSpot，-Xshare:off）');
            saveMode('jit', probeRaw).catch((_e: Error): void => {});
            PreferencesUtil.put('jvm_jit_pending', '').catch((_eP: Error): void => {});
            console.info('[JvmBoot] JIT 启动成功，已记录运行模式');
          }
          if (!started) {
            console.error('[JvmBoot] JIT 启动失败，回落解释模式: ' + r);
            saveMode('interp', probeRaw).catch((_e: Error): void => {});
            PreferencesUtil.put('jvm_jit_pending', '').catch((_eP: Error): void => {});
            clearJvmLogs();
          }
        } else {
          console.info('[JvmBoot] RWX 不可用，直接解释模式');
        }
      }
      if (!started) {
        r = tryStart('zero');
        started = r.indexOf('"ok":true') >= 0;
        if (started) {
          AppStorage.setOrCreate<string>('jvmRunMode', '解释模式（-Xint）');
          saveMode('interp', probeRaw).catch((_e: Error): void => {});
          console.info('[JvmBoot] 解释模式启动成功，已记录运行模式');
        }
        if (!started) {
          console.error('[JvmBoot] 解释模式首次失败，清缓存后重试: ' + r);
          clearJvmLogs();
          r = tryStart('zero');
          started = r.indexOf('"ok":true') >= 0;
          if (started) {
            AppStorage.setOrCreate<string>('jvmRunMode', '解释模式（-Xint，清缓存重试）');
            saveMode('interp', probeRaw).catch((_e: Error): void => {});
            console.info('[JvmBoot] 解释模式清缓存后重试启动成功');
          }
        }
      }
      if (!started) AppStorage.setOrCreate<string>('jvmRunMode', '未启动');
      if (!started) console.error('[JvmBoot] JVM 启动最终失败: ' + r);
      notifyBootDone(started);
      if (started) afterJvmStarted();
  } catch (e) {
    notifyBootDone(false);
    console.error('[JvmBoot] exception: ' + String(e) + ' stack=' + (e instanceof Error ? e.stack : ''));
  }
}
