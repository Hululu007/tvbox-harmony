/**
 * JvmBoot - 在 App 启动时懒启动内嵌 JVM（独立模块，无循环依赖）。
 *
 * 【为什么独立】之前 EntryAbility 直接 import JvmSpider 造成循环依赖
 * (EntryAbility→JvmSpider→Spider→ApiConfig→JvmSpider) → 启动闪退。
 * 本模块只 import libjvm_napi.so，不碰 Spider/ApiConfig，安全。
 *
 * 【启动时机】不在 onCreate 同步启动（启动期 JRE 环境未就绪 + jadx 的 VmAbort→_exit 会闪退），
 * 用 setTimeout 延后到首帧之后，且只启动一次（native 层 g_jvm 全局单例）。
 */
import jvm from 'libjvm_napi.so';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { syncPanCredentialsToJvm } from '../utils/PanCredentialBridge';
import { MpvPlayerHolder } from '../utils/MpvPlayerHolder';
import { getLocalProxyServer } from '../util/LocalProxyServer';
import { PreferencesUtil } from '../utils/PreferencesUtil';


/**
 * JIT 策略：不写机型黑名单，运行时实测。
 * 1) probeExecMem() 真申请 RWX 可执行内存；
 * 2) 通过则先用 JIT 模式启动 JVM，失败/崩溃由 native 返回错误后回落 -Xint；
 * 3) 探测不通过直接 -Xint 解释模式。
 */
let started: boolean = false;
let bootDone: boolean = false;
let bootOk: boolean = false;
const bootWaiters: Array<(ok: boolean) => void> = [];

/** 已记录的运行模式：'jit' / 'interp' / ''（未记录=安装后首次运行，需要检测） */
export async function getRecordedJvmMode(): Promise<string> {
  try {
    return await PreferencesUtil.get('jvm_run_mode', '');
  } catch (_e) {
    return '';
  }
}

/** JVM 启动流程是否已结束（供启动门判断是否还需等待） */
export function isJvmBootDone(): boolean {
  return bootDone;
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

/** 在首帧后异步启动 JVM（幂等）。ctx 由 EntryAbility 传入。 */
export function bootJvmAsync(ctx: common.UIAbilityContext, delayMs: number = 1500): void {
  if (started) return;
  setTimeout((): void => {
    if (started) return;
    bootJvmInner(ctx).catch((e: Error): void => {
      notifyBootDone(false);
      console.error('[JvmBoot] exception: ' + JSON.stringify(e));
    });
  }, delayMs);
}

async function bootJvmInner(ctx: common.UIAbilityContext): Promise<void> {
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
      const saveMode = (mode: string, probeRaw: string): void => {
        AppStorage.setOrCreate<string>('jvmProbe', probeRaw);
        PreferencesUtil.put('jvm_run_mode', mode).catch((_e: Error): void => {});
        PreferencesUtil.put('jvm_probe', probeRaw).catch((_e: Error): void => {});
      };
      let probeRaw: string = '';
      try { probeRaw = PreferencesUtil.getSync('jvm_probe', ''); } catch (_ePr) { probeRaw = ''; }
      // 上次 JIT 启动中途进程死亡（未正常收尾）→ 视为 JIT 不可用，本次直接用解释模式并把记录改回 interp
      let jitPending: string = '';
      try { jitPending = await PreferencesUtil.get('jvm_jit_pending', ''); } catch (_ePend) { jitPending = ''; }
      if (jitPending === '1') {
        console.error('[JvmBoot] 上次 JIT 启动未正常完成(进程曾退出)，改用解释模式');
        recorded = 'interp';
        saveMode('interp', probeRaw);
        PreferencesUtil.put('jvm_jit_pending', '').catch((_eP: Error): void => {});
      }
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
          saveMode('interp', probeRaw);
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
            saveMode('jit', probeRaw);
            PreferencesUtil.put('jvm_jit_pending', '').catch((_eP: Error): void => {});
            console.info('[JvmBoot] JIT 启动成功，已记录运行模式');
          }
          if (!started) {
            console.error('[JvmBoot] JIT 启动失败，回落解释模式: ' + r);
            saveMode('interp', probeRaw);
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
          saveMode('interp', probeRaw);
          console.info('[JvmBoot] 解释模式启动成功，已记录运行模式');
        }
        if (!started) {
          console.error('[JvmBoot] 解释模式首次失败，清缓存后重试: ' + r);
          clearJvmLogs();
          r = tryStart('zero');
          started = r.indexOf('"ok":true') >= 0;
          if (started) {
            AppStorage.setOrCreate<string>('jvmRunMode', '解释模式（-Xint，清缓存重试）');
            saveMode('interp', probeRaw);
            console.info('[JvmBoot] 解释模式清缓存后重试启动成功');
          }
        }
      }
      if (!started) AppStorage.setOrCreate<string>('jvmRunMode', '未启动');
      if (!started) console.error('[JvmBoot] JVM 启动最终失败: ' + r);
      notifyBootDone(started);
      // JVM 起来后立刻同步网盘凭证：首帧那次调用发生在 JVM 启动前，必须是 ok:true 才算同步
      if (started) {
        syncPanCredentialsToJvm().catch((_e: Error): void => {});
        // 启动通用本地代理服务（proxy:// → http://127.0.0.1:9979/proxy?），
        // 供 Guard/JVM 源的 DASH/代理播放链路使用（对齐 TVBox RemoteServer /proxy）。
        getLocalProxyServer().start().then((ok: boolean): void => {
        }).catch((_e: Error): void => {});
      }
    } catch (e) {
      notifyBootDone(false);
      console.error('[JvmBoot] exception: ' + JSON.stringify(e));
    }
}
