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
const PREF_TIME: string = 'bili_cookie_time';
let cookieCache: string | null = null;

export class BiliConfig {
  static async get(): Promise<string> {
    if (cookieCache !== null) return cookieCache;
    cookieCache = await PreferencesUtil.get(PREF_KEY, '');
    return cookieCache;
  }

  static async set(cookie: string): Promise<void> {
    await PreferencesUtil.put(PREF_KEY, cookie);
    await PreferencesUtil.put(PREF_TIME, Date.now().toString());
    cookieCache = cookie;
  }

  static async getTime(): Promise<number> {
    const t: string = await PreferencesUtil.get(PREF_TIME, '0');
    return Number(t) || 0;
  }

  static async clear(): Promise<void> {
    await PreferencesUtil.delete(PREF_KEY);
    await PreferencesUtil.delete(PREF_TIME);
    cookieCache = '';
  }
}
