/**
 * 代理工具
 * 处理 proxy:// 协议、本地代理 URL 构建
 */
import { util } from '@kit.ArkTS';
import { base64UrlSafeEncode, base64UrlSafeDecode } from './AESUtil';
import { ProxyRule } from '../model/ProxyRule';

const PROXY_PREFIX: string = 'proxy://';
const LOCAL_PROXY_BASE: string = 'http://127.0.0.1:9978/proxy?do=';

/**
 * 把 catvod 的 proxy:// 协议转成通用本地代理地址。
 *   proxy://do=biliys&type=mpd&...  ->  http://127.0.0.1:9979/proxy?do=biliys&type=mpd&...
 * siteKey 用于让代理服务找到该源对应的 jar（对齐 TVBox attachProxySiteKey）。
 */
export function toLocalProxyUrl(url: string, siteKey: string): string {
  let out: string = '';
  if (isProxyUrl(url)) {
    out = 'http://127.0.0.1:9979/proxy?' + url.substring(PROXY_PREFIX.length);
  } else {
    // catvod jar 的 Proxy.getUrl() 会返回 http://127.0.0.1:<它探测到的端口>/proxy?...。
    // 如果 jar 探测失败，端口会是 -1；也可能端口不是我们监听的 9979。统一规范化。
    const m: RegExpExecArray | null = /^http:\/\/127\.0\.0\.1:[-0-9]+\/proxy\?/i.exec(url);
    if (m === null) return url;
    out = 'http://127.0.0.1:9979/proxy?' + url.substring(m[0].length);
  }
  if (siteKey.length > 0 && out.indexOf('siteKey=') < 0) {
    out += '&siteKey=' + encodeURIComponent(siteKey);
  }
  // DASH(mpd) 源改走本地 HLS 桥：AVPlayer 的 DASH demuxer 在 B站 SegmentBase mpd 上 prepare 失败，
  // 所以 /proxy.m3u8?...&hls=main 让本地代理把 mpd 翻成 m3u8（AVPlayer 走成熟的 HLS 栈）
  if (out.indexOf('type=mpd') >= 0) {
    // 注意：AVPlayer 用 URL 里的 ".mpd" 子串判协议（MediaDemuxer: current play type: dash），
    // 所以 query 里的 type=mpd 也必须换掉（BiliYs 的 proxy 只认 bvid/aid/cid/qn/media，不读 type）
    out = out.replace('127.0.0.1:9979/proxy?', '127.0.0.1:9979/proxy.m3u8?').replace('type=mpd', 'type=hls') + '&hls=main';
  } else if (out.indexOf('type=hls') >= 0 && out.indexOf('/proxy?') >= 0) {
    // 韩圈等 jar 直接把 type=hls 传给本地代理：AVPlayer 需要路径里的 .m3u8 才会走 HLS 解复用器
    // （否则报 CONTAINER_ERR-unsupport container format type）
    out = out.replace('127.0.0.1:9979/proxy?', '127.0.0.1:9979/proxy.m3u8?');
  }
  return out;
}

/** 检查 URL 是否为 proxy:// 协议 */
export function isProxyUrl(url: string): boolean {
  return url.startsWith(PROXY_PREFIX);
}

/** 解析 proxy:// URL, 返回真实的请求参数 */
export function parseProxyUrl(proxyUrl: string): Record<string, string> {
  const result: Record<string, string> = {};
  if (!isProxyUrl(proxyUrl)) return result;

  const queryStr: string = proxyUrl.substring(PROXY_PREFIX.length);
  const params: string[] = queryStr.split('&');
  for (const param of params) {
    const eqIdx: number = param.indexOf('=');
    if (eqIdx > 0) {
      const key: string = param.substring(0, eqIdx);
      const value: string = param.substring(eqIdx + 1);
      result[key] = value;
    }
  }
  return result;
}

/** 构建本地代理 URL (用于直播源) */
export function buildLiveProxyUrl(liveUrl: string): string {
  if (liveUrl.startsWith('http://127.0.0.1')) return liveUrl;
  if (liveUrl.startsWith('http')) {
    const encoded: string = base64UrlSafeEncode(new util.TextEncoder().encode(liveUrl));
    return LOCAL_PROXY_BASE + 'live&type=txt&ext=' + encoded;
  }
  return liveUrl;
}

/** 根据代理规则匹配 URL */
export function matchProxyRule(url: string, rules: ProxyRule[]): ProxyRule | null {
  for (const rule of rules) {
    if (url.includes(rule.host)) return rule;
  }
  return null;
}

/** 应用代理规则到 URL */
export function applyProxyRules(url: string, rules: ProxyRule[]): string {
  const rule: ProxyRule | null = matchProxyRule(url, rules);
  if (rule !== null && rule.proxy.length > 0) {
    // 如果代理地址不为空, 通过代理访问
    const proxyUrl: string = rule.proxy;
    if (proxyUrl.startsWith('http')) {
      return proxyUrl + encodeURIComponent(url);
    }
  }
  return url;
}

/** 检查是否需要使用代理 */
export function needsProxy(url: string, rules: ProxyRule[]): boolean {
  return matchProxyRule(url, rules) !== null;
}
