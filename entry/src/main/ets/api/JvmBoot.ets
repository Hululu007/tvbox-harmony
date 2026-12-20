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
import { deviceInfo } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { syncPanCredentialsToJvm } from '../utils/PanCredentialBridge';
import { MpvPlayerHolder } from '../utils/MpvPlayerHolder';
import { getLocalProxyServer } from '../util/LocalProxyServer';


/**
 * JIT 机型策略。
 * - ALLOW_WRITABLE_CODE_MEMORY 是受限 ACL 权限，新机型普遍拿不到可执行内存；
 *   HotSpot JIT 一旦尝试失败会直接 SIGSEGV 带崩 App，所以默认走 Zero VM 解释模式。
 * - 只有明确验证过能拿到 JIT 权限的机型才进白名单（可为空 = 全部解释模式）。
 */
const JIT_ALLOW_MODELS: string[] = [];
/**
 * HotSpot libjvm.so 是否随包。绝对路径 dlopen 双 JVM 方案在真机上会 signal 崩溃
 * （musl 不给绝对路径 dlopen 的库分配 shortname，libjava.so 的 DT_NEEDED:libjvm.so 解析失败），
 * 因此目前只随包 Zero VM；机型命中白名单也只记录日志，不真正切 HotSpot。
 */
const HOTSPOT_BUNDLED: boolean = false;
/** 已知拿不到 JIT 权限的机型/系统关键字，命中直接解释模式，连 RWX 探测都不做 */
const JIT_BLOCK_KEYWORDS: string[] = ['Pura X Max'];

function decideJit(): JitDecision {
  let model: string = '';
  let os: string = '';
  try { model = deviceInfo.productModel; } catch (_e1) {}
  try { model = model + ' ' + deviceInfo.marketName; } catch (_e1b) {}
  try { os = deviceInfo.osFullName; } catch (_e2) {}
  for (const k of JIT_BLOCK_KEYWORDS) {
    if (model.indexOf(k) >= 0 || os.indexOf(k) >= 0) {
      return { wantJit: false, reason: 'blocklist:' + k, model: model, os: os };
    }
  }
  for (const k of JIT_ALLOW_MODELS) {
    if (model.indexOf(k) >= 0) {
      return { wantJit: true, reason: 'allowlist:' + k, model: model, os: os };
    }
  }
  return { wantJit: false, reason: 'not-in-allowlist', model: model, os: os };
}

class JitDecision {
  wantJit: boolean = false;
  reason: string = '';
  model: string = '';
  os: string = '';
}

let started: boolean = false;
let bootDone: boolean = false;
let bootOk: boolean = false;
const bootWaiters: Array<(ok: boolean) => void> = [];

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
      // 机型决策优先：只有白名单机型才允许尝试 JIT，其余一律 Zero VM 解释模式。
      const dec: JitDecision = decideJit();
      console.info('[JvmBoot] model=' + dec.model + ' os=' + dec.os +
        ' wantJit=' + dec.wantJit + ' reason=' + dec.reason);
      let rwxOk: boolean = false;
      if (dec.wantJit) {
        try {
          const probeRaw: string = String(jvm.probeExecMem());
          console.info('[JvmBoot] execmem probe: ' + probeRaw);
          rwxOk = probeRaw.indexOf('"ok":true') >= 0;
        } catch (_eRwx) {
          console.error('[JvmBoot] probe exception: ' + String(_eRwx));
        }
      }
      let r: string = '';
      if (dec.wantJit && rwxOk && HOTSPOT_BUNDLED) {
        console.info('[JvmBoot] 尝试 HotSpot JIT');
        r = tryStart('hotspot');
        started = r.indexOf('"ok":true') >= 0;
        if (started) console.info('[JvmBoot] HotSpot JIT 启动成功');
        if (!started) {
          console.error('[JvmBoot] JIT 失败，回落 Zero VM: ' + r);
          clearJvmLogs();
        }
      }
      if (dec.wantJit && !HOTSPOT_BUNDLED) {
        console.info('[JvmBoot] 机型允许 JIT，但 HotSpot 未随包，仍用 Zero VM 解释模式');
      }
      if (!started) {
        r = tryStart('zero');
        started = r.indexOf('"ok":true') >= 0;
        if (started) console.info('[JvmBoot] Zero VM 解释模式启动成功');
        if (!started) {
          console.error('[JvmBoot] Zero VM 首次失败，清缓存后重试: ' + r);
          clearJvmLogs();
          r = tryStart('zero');
          started = r.indexOf('"ok":true') >= 0;
          if (started) console.info('[JvmBoot] Zero VM 清缓存后重试启动成功');
        }
      }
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
  }, delayMs);
}
