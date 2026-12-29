/**
 * PanCookieSync - 所有 PanHttp 客户端的 Set-Cookie 统一落盘入口。
 *
 * 为什么需要它：PanHttp.ets 早已解析出 PanHttpResponse.setCookies，
 * 但此前没有任何业务代码消费，导致 App 直链解析路径的 Cookie 永远不会刷新。
 *
 * 规则：
 * 1. 仅在响应包含 Set-Cookie 且合并后 Cookie 头确实变化时写 PanConfig；
 * 2. 写盘后 resetPanCredentialSync() + syncPanCredentialsToJvm()
 *    强制把新值推到 JVM Wex_* 并按需重写文件凭证；
 * 3. 日志只允许长度/变化标记，禁止输出 Cookie / Set-Cookie 明文。
 */
import { PanConfig, PanCredential } from '../../utils/PanConfig';
import { PanHttpResponse } from './PanHttp';
import { mergeCookieHeader } from '../../util/CookieUtil';
import { resetPanCredentialSync, syncPanCredentialsToJvm } from '../../utils/PanCredentialBridge';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 把一个 HTTP 响应的 Set-Cookie 合并进 cred.cookie 并持久化。
 * 返回是否发生变化；失败不影响主解析流程。
 */
export async function applySetCookies(
  cred: PanCredential,
  resp: PanHttpResponse
): Promise<boolean> {
  const list: string[] = resp.setCookies;
  if (list === undefined || list.length === 0) return false;
  const current: string = cred.cookie;
  const merged: string = mergeCookieHeader(current, list);
  if (merged === current) return false;
  cred.cookie = merged;
  if (!(await PanConfig.set(cred))) {
    // 写入失败时不保留内存中的新值，避免后续请求与持久化不一致
    cred.cookie = current;
    return false;
  }
  resetPanCredentialSync();
  await syncPanCredentialsToJvm();
  hilog.info(0x0001, 'YSC', 'PanCookieSync %{public}s set-cookie changed len=%{public}d',
    cred.kind, merged.length);
  return true;
}
