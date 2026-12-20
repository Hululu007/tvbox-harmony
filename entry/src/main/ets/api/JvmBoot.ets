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
      const tryStart = (useInterpreter: number): string => {
        try {
          return jvm.jreStart(resfile + '/jre', resfile + '/jre', classPath,
            ctx.bundleCodeDir, useInterpreter, ctx.filesDir);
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
      // 新机型/新系统对 RWX JIT 内存限制更严，JIT 可能直接失败或启动后类加载异常。
      // 先走 -Xint 纯解释模式保证兼容；只有 RWX 探测通过时才允许尝试 JIT 兜底。
      let rwxOk: boolean = false;
      try { rwxOk = String(jvm.probeExecMem()).indexOf('"ok":true') >= 0; } catch (_eRwx) {}
      if (!rwxOk) console.info('[JvmBoot] RWX 不可用，禁用 JIT，仅使用 -Xint');
      let r: string = tryStart(1);
      started = r.indexOf('"ok":true') >= 0;
      if (started) console.info('[JvmBoot] -Xint 纯解释模式启动成功');
      if (!started) {
        console.error('[JvmBoot] -Xint 首次失败，清缓存后重试: ' + r);
        clearJvmLogs();
        r = tryStart(1);
        started = r.indexOf('"ok":true') >= 0;
        if (started) console.info('[JvmBoot] -Xint 清缓存后重试启动成功');
        if (!started && rwxOk) {
          console.error('[JvmBoot] -Xint 启动失败，尝试 JIT: ' + r);
          clearJvmLogs();
          r = tryStart(0);
          started = r.indexOf('"ok":true') >= 0;
          if (started) console.info('[JvmBoot] JIT 启动成功');
          if (!started) {
            console.error('[JvmBoot] JIT 首次失败，清缓存后重试: ' + r);
            clearJvmLogs();
            r = tryStart(0);
            started = r.indexOf('"ok":true') >= 0;
            if (started) console.info('[JvmBoot] JIT 清缓存后重试启动成功');
          }
        } else if (!started) {
          console.error('[JvmBoot] -Xint 启动失败，且 RWX 不可用，跳过 JIT');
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
