/**
 * PanCredentialBridge - 把「设置 > Cookie 配置」里的凭证写进内嵌 JVM。
 *
 * Guard spider 是这样读凭证的：
 *   newwex 的 merge.y0.e.I("Wex_quark_cookie", "")
 *   → SharedPreferences("NewWexFnw_preferences")
 * 我们内嵌 JVM 的 SharedPreferences 是内存桩，之前从没被写入，
 * 所以设置页保存的 Cookie/token 对 jar 里的 spider 完全不可见，
 * 网盘类资源解析/播放自然失败。这里在每次 spider 调用前把凭证灌进去。
 */
import jvm from 'libjvm_napi.so';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PanConfig, PanKind } from './PanConfig';
import { BiliConfig } from './BiliConfig';

/** App 网盘类型 -> 新字节目 jar 使用的 SharedPreferences 键 */
const JVM_PREF_KEYS: Record<PanKind, string> = {
  'ali': 'Wex_ali_token',
  'quark': 'Wex_quark_cookie',
  'uc': 'Wex_ucpan_cookie',
  's115': 'Wex_pan115_cookie',
  'baidu': 'Wex_baidu_cookie',
  'guangya': 'Wex_guangya_cookie',
  'wopan': 'Wex_wopan_cookie'
};

let lastSynced: string = '';
let lastChecked: number = 0;

/** 把当前所有已配置凭证同步到 JVM；JVM 未启动时静默跳过，下次调用再补。 */
export async function syncPanCredentialsToJvm(): Promise<void> {
  // 每次 getHomeContent/getCategory 都会调到这里；凭证未变且最近检查过就直接短路
  const now: number = Date.now();
  if (lastSynced.length > 0 && now - lastChecked < 5000) return;
  lastChecked = now;
  const obj: Record<string, string> = {};
  for (const kind of PanConfig.kinds()) {
    let cred = PanConfig.getSync(kind); // 启动时 PanConfig.loadAll() 已预热内存缓存
    // 缓存未预热完成时回退异步读取，避免把空 Cookie 同步到 JVM 覆盖已有凭证
    if (cred.token.length === 0 && cred.cookie.length === 0) cred = await PanConfig.get(kind);
    const value: string = kind === 'ali' ? cred.token : cred.cookie;
    // 空串也要写：用户在设置页清空凭证后，必须把 JVM 里的旧 Cookie 抹掉
    obj[JVM_PREF_KEYS[kind]] = value;
  }
  // B站 DASH 代理：BiliYs.init() 从 Wex_bili_cookie 读 Cookie，
  // 没有它 B站 playurl API 不返回 dash → proxy 返回 "BiliYs dash empty"。
  const biliCookie: string = await BiliConfig.get();
  obj['Wex_bili_cookie'] = biliCookie;
  // 内嵌 JVM 没有 Go 多线程运行时，强制走 Java 多线程，
  // 否则夸克网盘解析报 "Go多线程启动失败: Go 多线程未在启动阶段初始化完成"
  obj['pan.thread_proxy_mode'] = 'java';
  const json: string = JSON.stringify(obj);
  if (json === lastSynced) return;
  try {
    const ret: string = await jvm.setPanCredentialsAsync(json);
    // JVM 未启动时 ret 是 ok:false —— 不能标记已同步，否则 JVM 启动后再也不重试
    if (ret.indexOf('\"ok\":true') < 0) return;
    lastSynced = json;
    hilog.info(0x0001, 'YSC', 'PanCredentialBridge -> JVM %{public}s quarkCookieLen=%{public}d', ret,
      (obj['Wex_quark_cookie'] ?? '').length);
  } catch (e) {
    // JVM 还没启动：不报错，等下次 spider 调用时再同步
  }
}

/** 凭证变更后强制重新同步（设置页保存后调用） */
export function resetPanCredentialSync(): void {
  lastSynced = '';
  lastChecked = 0;
}
