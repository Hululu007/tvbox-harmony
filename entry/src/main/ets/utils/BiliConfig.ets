/**
 * BiliCookie - 哔哩哔哩 Cookie 存储（供 catvod BiliYs / ProxyOrigin 的 Wex_bili_cookie 使用）。
 *
 * BiliYs.proxy() 重新请求 B 站 x/player/playurl?fnval=4048 拿 DASH 流，
 * 无 Cookie 时 B 站对 UGC 视频不返回 dash → "BiliYs dash empty" → 500。
 * 这里用 Preferences 落盘（跟网盘凭证同一套），并由 PanCredentialBridge
 * 同步到内嵌 JVM 的 Wex_bili_cookie，供 jar 里的 BiliYs.init() 读取。
 */
import { PreferencesUtil } from './PreferencesUtil';

const PREF_KEY: string = 'bili_cookie';

export class BiliConfig {
  static async get(): Promise<string> {
    return await PreferencesUtil.get(PREF_KEY, '');
  }

  static async set(cookie: string): Promise<void> {
    await PreferencesUtil.put(PREF_KEY, cookie);
  }

  static async clear(): Promise<void> {
    await PreferencesUtil.delete(PREF_KEY);
  }
}
