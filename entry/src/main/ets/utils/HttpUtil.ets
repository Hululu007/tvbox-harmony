/**
 * HTTP 网络请求工具
 * 基于 @ohos.net.http (HarmonyOS NEXT)
 */
import { http } from '@kit.NetworkKit';
import { url } from '@kit.ArkTS';
import { PreferencesUtil } from './PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DEFAULT_TIMEOUT = 20000;
const DEFAULT_RETRY = 2;
const DEFAULT_UA = 'okhttp/3.15';

const DOMAIN: number = 0x0001;
const TAG: string = 'HttpUtil';

// GitHub 镜像加速：代理开关打开时，GitHub 系下载优先经用户配置的代理/镜像，
// 镜像全部失败后再回落直连。只对 GitHub 系域名生效（raw.githubusercontent.com /
// github.com / gist / codeload / release 等），避免普通源站经代理反而变慢。
const MIRROR_ENABLED_KEY: string = 'mirror_enabled';
const MIRROR_SITES_KEY: string = 'mirror_sites';
const DEFAULT_MIRROR_SITES: string = 'https://gh-proxy.com/\nhttps://gitproxy.click/';
const GITHUB_HOSTS: string[] = [
  'raw.githubusercontent.com', 'github.com', 'gist.githubusercontent.com',
  'codeload.github.com', 'objects.githubusercontent.com',
  'githubusercontent.com', 'github.io'
];

/** 是否为 GitHub 系域名（含子域） */
export function isGithubUrl(raw: string): boolean {
  try {
    const u: url.URL = url.URL.parseURL(raw.trim());
    const h: string = u.hostname.toLowerCase();
    for (const host of GITHUB_HOSTS) {
      if (h === host || h.endsWith('.' + host)) return true;
    }
    return false;
  } catch (_e) {
    return false;
  }
}

/** 读取用户配置的镜像站点（一行一个），已开启时返回；未开启或空返回 [] */
export function getMirrorSites(): string[] {
  try {
    if (!PreferencesUtil.getBoolSync(MIRROR_ENABLED_KEY, true)) return [];
    const raw: string = PreferencesUtil.getSync(MIRROR_SITES_KEY, DEFAULT_MIRROR_SITES);
    const out: string[] = [];
    for (const line of raw.split(/[\r\n]+/)) {
      let s: string = line.trim();
      if (s.length === 0) continue;
      if (!s.startsWith('http://') && !s.startsWith('https://')) s = 'https://' + s;
      if (!s.endsWith('/')) s += '/';
      if (out.indexOf(s) < 0) out.push(s);
    }
    return out;
  } catch (_e) {
    return [];
  }
}

/** 把原始 URL 套上镜像前缀：https://gh-proxy.com/ + 原始完整 URL */
function withMirror(raw: string, mirrorBase: string): string {
  return mirrorBase + raw;
}

/** 为 GitHub URL 生成镜像地址（开关关闭时为空数组） */
function mirrorCandidates(raw: string): string[] {
  if (!isGithubUrl(raw)) return [];
  return getMirrorSites().map((base: string): string => withMirror(raw, base));
}

/**
 * 生成下载候选地址列表（唯一入口，供 HttpUtil 与 JvmSpider 共用）。
 * 开关打开且是 GitHub URL：镜像在前、直连兜底（先代理，失败回落直连）；
 * 开关关闭或非 GitHub URL：仅直连。
 */
export function downloadCandidates(raw: string): string[] {
  const mirrors: string[] = mirrorCandidates(raw);
  if (mirrors.length === 0) return [raw];
  return [...mirrors, raw];
}

/**
 * 把任意异常转为可读的错误信息。
 * HarmonyOS 的 http 接口抛出的是 BusinessError（含 code/message/data），
 * 它不是 Error 实例，对于系统异常 String(err) 会返回 "[object Object]"。
 */
export function formatError(err: Object): string {
  if (err instanceof Error) {
    return err.message;
  }
  if (err !== null && typeof err === 'object') {
    const be = err as Record<string, Object>;
    const code = be['code'];
    const msg = be['message'];
    const msgStr = msg !== undefined ? String(msg) : '';
    if (code !== undefined) {
      return '[' + String(code) + '] ' + msgStr;
    }
    if (msgStr.length > 0) {
      return msgStr;
    }
    try {
      return JSON.stringify(err);
    } catch (_e) {
      return String(err);
    }
  }
  return String(err);
}

/**
 * 识别 FishGuard 加固爬虫组件的「准入未放行」占位响应。
 * 典型返回：{"hostAdmission":"pending","list":[{"vod_id":"__host_pending__",...}]}
 * 这类响应是合法 JSON 且带 1 条视频，但分类为空、搜索无结果，
 * 不能当作「解析成功」。
 */
export function isHostPendingContent(content: string): boolean {
  if (!content || content.length === 0) return false;
  if (content.indexOf('__host_pending__') >= 0) return true;
  if (content.indexOf('"hostAdmission"') >= 0 && content.indexOf('pending') >= 0) return true;
  return false;
}

/**
 * Punycode 编码常量 (RFC 3492)
 */
const PC_BASE = 36;
const PC_TMIN = 1;
const PC_TMAX = 26;
const PC_SKEW = 38;
const PC_DAMP = 700;
const PC_INITIAL_BIAS = 72;
const PC_INITIAL_N = 128;
const PC_DELIMITER = '-';

function pcAdapt(delta: number, numPoints: number, firstTime: boolean): number {
  let d = delta;
  d = firstTime ? Math.floor(d / PC_DAMP) : (d >> 1);
  d += Math.floor(d / numPoints);
  let k = 0;
  while (d > ((PC_BASE - PC_TMIN) * PC_TMAX) >> 1) {
    d = Math.floor(d / (PC_BASE - PC_TMIN));
    k += PC_BASE;
  }
  return k + Math.floor((PC_BASE - PC_TMIN + 1) * d / (d + PC_SKEW));
}

function pcDigitToBasic(digit: number, flag: boolean): number {
  return digit + 22 + 75 * (digit < 26 ? 1 : 0) - (flag ? 32 : 0);
}

/**
 * 把单个域名标签（如 "肥猫"）转为 Punycode（如 "z7x900a"）。
 * 仅含 ASCII 的标签原样返回。
 */
function punycodeEncodeLabel(label: string): string {
  const codePoints: number[] = [];
  for (let i = 0; i < label.length; i++) {
    const cp: number = label.codePointAt(i) ?? 0;
    codePoints.push(cp);
    if (cp > 0xFFFF) i++;
  }

  const output: string[] = [];
  const basicCPs: number[] = [];
  for (const cp of codePoints) {
    if (cp < 128) basicCPs.push(cp);
  }
  const basicLength = basicCPs.length;
  let handledCPCount = basicLength;

  for (const cp of basicCPs) {
    output.push(String.fromCharCode(cp));
  }

  let n = PC_INITIAL_N;
  let delta = 0;
  let bias = PC_INITIAL_BIAS;

  while (handledCPCount < codePoints.length) {
    let m = Infinity;
    for (const cp of codePoints) {
      if (cp >= n && cp < m) m = cp;
    }
    delta += (m - n) * (handledCPCount + 1);
    n = m;
    for (const cp of codePoints) {
      if (cp < n) delta++;
      if (cp === n) {
        let q = delta;
        let k = PC_BASE;
        while (true) {
          const t = k <= bias ? PC_TMIN : (k >= bias + PC_TMAX ? PC_TMAX : k - bias);
          if (q < t) break;
          const digit = t + (q - t) % (PC_BASE - t);
          output.push(String.fromCharCode(pcDigitToBasic(digit, false)));
          q = Math.floor((q - t) / (PC_BASE - t));
          k += PC_BASE;
        }
        output.push(String.fromCharCode(pcDigitToBasic(q, false)));
        bias = pcAdapt(delta, handledCPCount + 1, handledCPCount === basicLength);
        delta = 0;
        handledCPCount++;
      }
    }
    delta++;
    n++;
  }

  if (basicLength > 0) {
    const basicPart = output.slice(0, basicLength).join('');
    const extendedPart = output.slice(basicLength).join('');
    if (extendedPart.length > 0) {
      return basicPart + PC_DELIMITER + extendedPart;
    }
    return basicPart;
  }
  return output.join('');
}

/**
 * 对 URL 进行规范化：
 * 1. 把含非 ASCII 字符的域名标签转为 Punycode（如 肥猫 -> xn--z7x900a）
 * 2. 对路径中的非 ASCII 字符做百分号编码
 * 例如 http://肥猫.net/tv -> http://xn--z7x900a.net/tv
 */
/**
 * 对 path/query 编码：编码中文及 [ ] 等不安全字符，但保留已有的 %XX 转义，避免二次编码。
 */
function encodePreservingEscapes(part: string): string {
  let out: string = '';
  for (let i = 0; i < part.length; i++) {
    const ch: string = part.charAt(i);
    // 已经是 %XX 转义序列，原样保留
    if (ch === '%' && i + 2 < part.length) {
      const h1: string = part.charAt(i + 1);
      const h2: string = part.charAt(i + 2);
      const isHex: boolean = /[0-9A-Fa-f]/.test(h1) && /[0-9A-Fa-f]/.test(h2);
      if (isHex) {
        out += ch + h1 + h2;
        i += 2;
        continue;
      }
    }
    const code: number = part.charCodeAt(i);
    // 保留 URL 结构与安全字符
    if (code < 128 && !/[\s\[\]<>"'{}|\\^`]/.test(ch)) {
      out += ch;
    } else {
      out += encodeURI(ch);
    }
  }
  return out;
}

const UNSAFE_URL_CHAR: RegExp = /[\s\[\]<>"'{}|\\^`]/;

function encodeUrl(rawUrl: string): string {
  try {
    if (rawUrl.length === 0) return rawUrl;
    const idx = rawUrl.indexOf('://');
    if (idx < 0) return rawUrl;
    // 快速路径：全 ASCII 且无不安全字符时直接返回，省去逐字符扫描与 split/map 分配
    let needsEncode: boolean = false;
    for (let i = 0; i < rawUrl.length; i++) {
      const c: number = rawUrl.charCodeAt(i);
      if (c > 127 || UNSAFE_URL_CHAR.test(rawUrl.charAt(i))) {
        needsEncode = true;
        break;
      }
    }
    if (!needsEncode) return rawUrl;
    const scheme = rawUrl.substring(0, idx + 3);
    const rest = rawUrl.substring(idx + 3);
    const slash = rest.indexOf('/');
    let host: string;
    let pathPart: string;
    if (slash < 0) {
      host = rest;
      pathPart = '';
    } else {
      host = rest.substring(0, slash);
      pathPart = rest.substring(slash);
    }
    const encodedHost = host.split('.').map((label: string): string => {
      if (label.length === 0) return label;
      let hasNonAscii = false;
      for (let i = 0; i < label.length; i++) {
        if (label.charCodeAt(i) > 127) { hasNonAscii = true; break; }
      }
      if (!hasNonAscii) return label;
      return 'xn--' + punycodeEncodeLabel(label);
    }).join('.');
    let encodedPath = pathPart;
    let hasNonAsciiPath = false;
    for (let i = 0; i < pathPart.length; i++) {
      if (pathPart.charCodeAt(i) > 127) { hasNonAsciiPath = true; break; }
    }
    if (hasNonAsciiPath) encodedPath = encodePreservingEscapes(pathPart);
    return scheme + encodedHost + encodedPath;
  } catch (_e) {
    return rawUrl;
  }
}


/**
 * 公网 HTTP(S) URL 校验：配置或第三方 jar 里抽出的地址必须先过这一关。
 * 只放行 http/https，并挡掉回环 / 私网 / 链路本地 / 云元数据地址 ——
 * 否则一个恶意订阅配置就能让 App 去打 127.0.0.1 或内网的路由器管理页。
 * 返回 true 表示可安全请求。
 */
export function isPublicHttpUrl(raw: string): boolean {
  const target: string = raw.trim();
  if (!target.startsWith('http://') && !target.startsWith('https://')) return false;
  let u: url.URL;
  try {
    u = url.URL.parseURL(target);
  } catch (_e) {
    return false;
  }
  const h: string = u.hostname.toLowerCase();
  if (h.length === 0 || h === 'localhost' || h.endsWith('.localhost')) return false;
  if (h === '127.0.0.1' || h.startsWith('127.')) return false;
  if (h === '::1' || h.startsWith('[')) return false;       // IPv6 字面量一律挡掉
  if (h.endsWith('.local') || h.endsWith('.internal')) return false;
  if (h === '169.254.169.254' || h.startsWith('169.254.')) return false;  // 云元数据
  // IPv4 私网段
  const parts: string[] = h.split('.');
  if (parts.length === 4) {
    const a: number = parseInt(parts[0], 10);
    const b: number = parseInt(parts[1], 10);
    if (Number.isNaN(a) || Number.isNaN(b)) return false;
    if (a === 10) return false;
    if (a === 172 && b >= 16 && b <= 31) return false;
    if (a === 192 && b === 168) return false;
    if (a === 0) return false;
    if (a >= 224) return false;                 // 组播 / 保留
  }
  return true;
}

/**
 * GET 请求
 */
export async function httpGet(url: string, headers?: Map<string, string>,
  timeoutMs: number = DEFAULT_TIMEOUT, retries: number = DEFAULT_RETRY,
  dnsOverHttps?: string): Promise<string> {
  return await httpRequest(encodeUrl(url), http.RequestMethod.GET, '', headers, timeoutMs, retries, dnsOverHttps);
}

/**
 * POST 请求
 */
export async function httpPost(url: string, body?: string, headers?: Map<string, string>,
  timeoutMs: number = DEFAULT_TIMEOUT, retries: number = DEFAULT_RETRY,
  dnsOverHttps?: string): Promise<string> {
  return await httpRequest(encodeUrl(url), http.RequestMethod.POST, body ?? '', headers, timeoutMs, retries, dnsOverHttps);
}

/** PUT 请求（CatVod 配置/凭证写入接口） */
export async function httpPut(url: string, body?: string, headers?: Map<string, string>,
  timeoutMs: number = DEFAULT_TIMEOUT, retries: number = DEFAULT_RETRY,
  dnsOverHttps?: string): Promise<string> {
  return await httpRequest(encodeUrl(url), http.RequestMethod.PUT, body ?? '', headers, timeoutMs, retries, dnsOverHttps);
}

/**
 * 多源并发请求：任一域名先返回成功即 resolve，并立刻 destroy 其余请求。
 * 用于镜像域名/备用接口竞速，避免串行等待造成网络抖动时详情页长时间卡顿。
 */
export async function httpRaceGet(urls: string[], headers?: Map<string, string>,
  timeoutMs: number = 6000, dnsOverHttps?: string): Promise<string> {
  return await httpRace(urls, http.RequestMethod.GET, '', headers, timeoutMs, dnsOverHttps);
}

export async function httpRacePost(urls: string[], body: string, headers?: Map<string, string>,
  timeoutMs: number = 6000, dnsOverHttps?: string): Promise<string> {
  return await httpRace(urls, http.RequestMethod.POST, body, headers, timeoutMs, dnsOverHttps);
}

/**
 * 脚本/引擎拉取专用：GitHub URL 且启用镜像时走竞速（镜像与直连谁先返回谁生效），
 * 取代「镜像1→镜像2→直连」串行回退，避免单个慢镜像把脚本下载拖到几十秒；
 * 非 GitHub URL 走单次短超时不重试，避免外网抖动时打满 20s×3。
 */
export async function httpGetWithMirrorRace(url: string, headers?: Map<string, string>,
  timeoutMs: number = 12000): Promise<string> {
  if (isGithubUrl(url) && getMirrorSites().length > 0) {
    return await httpRaceGet([url], headers, timeoutMs);
  }
  return await httpGet(url, headers, timeoutMs, 0);
}

async function httpRace(urls: string[], method: http.RequestMethod, body: string,
  headers?: Map<string, string>, timeoutMs: number = 6000, dnsOverHttps?: string): Promise<string> {
  if (urls.length === 0) throw new Error('httpRace: empty urls');
  // GitHub URL 代理开关打开时，把镜像候选也加入竞速（并发谁先返回谁生效，与"代理优先"一致）
  const allUrls: string[] = [];
  for (const u of urls) {
    for (const m of mirrorCandidates(u)) allUrls.push(m);
    allUrls.push(u);
  }
  const headerObj: Record<string, string> = {
    'User-Agent': DEFAULT_UA,
    'Accept': '*/*',
    'Connection': 'keep-alive'
  };
  if (headers) {
    headers.forEach((v: string, k: string): void => { headerObj[k] = v; });
  }
  const options: http.HttpRequestOptions = {
    method: method,
    header: headerObj,
    extraData: body,
    expectDataType: http.HttpDataType.STRING,
    connectTimeout: timeoutMs,
    readTimeout: timeoutMs,
    usingCache: false,
    priority: 0
  };
  if (dnsOverHttps !== undefined && dnsOverHttps.length > 0) options.dnsOverHttps = dnsOverHttps;
  const requests: http.HttpRequest[] = [];
  return new Promise<string>((resolve: (value: string) => void, reject: (reason: Object) => void): void => {
    let settled: boolean = false;
    let failed: number = 0;
    let lastErr: string = '';
    const destroyAll = (except: http.HttpRequest | null): void => {
      for (const req of requests) {
        if (req === except) continue;
        try { req.destroy(); } catch (_e) {}
      }
    };
    const onFail = (err: string, req: http.HttpRequest): void => {
      failed++;
      lastErr = err;
      try { req.destroy(); } catch (_e) {}
      if (failed >= allUrls.length && !settled) {
        settled = true;
        reject(new Error(lastErr));
      }
    };
    for (const raw of allUrls) {
      const req: http.HttpRequest = http.createHttp();
      requests.push(req);
      req.request(encodeUrl(raw), options).then((response: http.HttpResponse): void => {
        if (settled) {
          try { req.destroy(); } catch (_e) {}
          return;
        }
        const code: number = response.responseCode;
        if (code === 200 || code === 206) {
          settled = true;
          destroyAll(req);
          resolve(response.result as string);
        } else {
          onFail('HTTP ' + code + ': ' + raw, req);
        }
      }).catch((err: Object): void => {
        onFail(formatError(err), req);
      });
    }
  });
}

/**
 * 底层请求封装
 */
async function httpRequest(
  url: string,
  method: http.RequestMethod,
  body: string,
  headers?: Map<string, string>,
  timeoutMs: number = DEFAULT_TIMEOUT,
  retries: number = DEFAULT_RETRY,
  dnsOverHttps?: string
): Promise<string> {
  const headerObj: Record<string, string> = {
    'User-Agent': DEFAULT_UA,
    'Accept': '*/*',
    'Connection': 'keep-alive'
  };

  if (headers) {
    headers.forEach((v: string, k: string) => {
      headerObj[k] = v;
    });
  }

  const options: http.HttpRequestOptions = {
    method: method,
    header: headerObj,
    extraData: body,
    expectDataType: http.HttpDataType.STRING,
    connectTimeout: timeoutMs,
    readTimeout: timeoutMs,
    usingCache: false,
    priority: 0
  };
  if (dnsOverHttps !== undefined && dnsOverHttps.length > 0) options.dnsOverHttps = dnsOverHttps;

  // 代理开关打开且 GitHub URL：镜像在前、直连兜底；否则仅直连。
  // 候选顺序：镜像1 → 镜像2… → 原 URL（直连）
  const candidates: string[] = downloadCandidates(url);
  let lastErr: string = '';
  for (let ci = 0; ci < candidates.length; ci++) {
    const target: string = candidates[ci];
    const isDirect: boolean = target === url;
    if (!isDirect) {
      hilog.info(DOMAIN, TAG, 'proxy try#%{public}d %{public}s', ci, target.substring(0, 120));
    }
    for (let attempt = 0; attempt <= retries; attempt++) {
      const httpReq = http.createHttp();
      let fatal: boolean = false;
      try {
        const response = await httpReq.request(target, options);
        const code: number = response.responseCode;
        httpReq.destroy();
        if (code === 200 || code === 206) {
          if (!isDirect) hilog.info(DOMAIN, TAG, 'proxy OK try#%{public}d', ci);
          return response.result as string;
        }
        // 5xx/429 等服务端瞬时错误：重试；4xx(除429) 直接失败
        lastErr = 'HTTP ' + code + ': ' + target;
        if (!(code >= 500 || code === 429)) {
          // 注意：这里不能直接 throw —— throw 会被下面同一个 try 的 catch 捕获，
          // 于是 4xx 反而继续重试，注释说的"4xx 直接失败"从不生效，每个 404 打满 3 次。
          fatal = true;
        }
      } catch (err) {
        httpReq.destroy();
        lastErr = formatError(err);
      }
      if (fatal || attempt === retries) {
        break; // 该候选失败，切换到下一个候选（镜像）
      }
      // 退避后重试
      await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 300 + attempt * 400); });
    }
  }
  throw new Error(lastErr);
}

/**
 * 下载二进制内容（jar / 图片 / payload）。
 * 字符串版会把二进制当 UTF-8 解码，jar 这类必须走这里。
 */
export async function httpGetBytes(url: string, headers?: Map<string, string>,
  timeoutMs: number = DEFAULT_TIMEOUT): Promise<Uint8Array> {
  const headerObj: Record<string, string> = {
    'User-Agent': DEFAULT_UA,
    'Accept': '*/*'
  };
  if (headers) {
    headers.forEach((v: string, k: string) => {
      headerObj[k] = v;
    });
  }
  const options: http.HttpRequestOptions = {
    method: http.RequestMethod.GET,
    header: headerObj,
    expectDataType: http.HttpDataType.ARRAY_BUFFER,
    connectTimeout: timeoutMs,
    readTimeout: timeoutMs,
    usingCache: false,
    priority: 0
  };
  const targets: string[] = downloadCandidates(url);
  let lastErr: string = '';
  for (let ci = 0; ci < targets.length; ci++) {
    const target: string = targets[ci];
    const isDirect: boolean = target === url;
    if (!isDirect) hilog.info(DOMAIN, TAG, 'bytes proxy try#%{public}d %{public}s', ci, target.substring(0, 120));
    const req = http.createHttp();
    try {
      const resp = await req.request(encodeUrl(target), options);
      if (resp.responseCode !== 200) {
        lastErr = 'HTTP ' + resp.responseCode + ' ' + target;
        continue;
      }
      const data = resp.result;
      if (data instanceof ArrayBuffer) {
        if (!isDirect) hilog.info(DOMAIN, TAG, 'bytes proxy OK try#%{public}d', ci);
        return new Uint8Array(data);
      }
      lastErr = '响应不是二进制: ' + target;
    } catch (err) {
      lastErr = formatError(err);
    } finally {
      req.destroy();
    }
  }
  throw new Error(lastErr);
}

/**
 * 二进制多源并发竞速：镜像与直连谁先返回 200 二进制谁生效，立刻 destroy 其余请求。
 * 与 httpGetBytes 的串行镜像回退相比，避免慢镜像把 jar/引擎包下载拖到几十秒。
 */
export async function httpGetBytesRace(urls: string[], headers?: Map<string, string>,
  timeoutMs: number = 30000): Promise<Uint8Array> {
  if (urls.length === 0) throw new Error('httpGetBytesRace: empty urls');
  const allUrls: string[] = [];
  for (const u of urls) {
    for (const m of mirrorCandidates(u)) allUrls.push(m);
    allUrls.push(u);
  }
  const headerObj: Record<string, string> = {
    'User-Agent': DEFAULT_UA,
    'Accept': '*/*'
  };
  if (headers) {
    headers.forEach((v: string, k: string): void => { headerObj[k] = v; });
  }
  const options: http.HttpRequestOptions = {
    method: http.RequestMethod.GET,
    header: headerObj,
    expectDataType: http.HttpDataType.ARRAY_BUFFER,
    connectTimeout: timeoutMs,
    readTimeout: timeoutMs,
    usingCache: false,
    priority: 0
  };
  const requests: http.HttpRequest[] = [];
  return new Promise<Uint8Array>((resolve: (value: Uint8Array) => void,
    reject: (reason: Object) => void): void => {
    let settled: boolean = false;
    let failed: number = 0;
    let lastErr: string = '';
    const destroyAll = (except: http.HttpRequest | null): void => {
      for (const req of requests) {
        if (req === except) continue;
        try { req.destroy(); } catch (_e) {}
      }
    };
    const onFail = (err: string, req: http.HttpRequest): void => {
      failed++;
      lastErr = err;
      try { req.destroy(); } catch (_e) {}
      if (failed >= allUrls.length && !settled) {
        settled = true;
        reject(new Error(lastErr));
      }
    };
    for (const raw of allUrls) {
      const req: http.HttpRequest = http.createHttp();
      requests.push(req);
      req.request(encodeUrl(raw), options).then((response: http.HttpResponse): void => {
        if (settled) {
          try { req.destroy(); } catch (_e) {}
          return;
        }
        if (response.responseCode !== 200 && response.responseCode !== 206) {
          onFail('HTTP ' + response.responseCode + ': ' + raw, req);
          return;
        }
        const data: Object = response.result;
        if (!(data instanceof ArrayBuffer)) {
          onFail('响应不是二进制: ' + raw, req);
          return;
        }
        settled = true;
        destroyAll(req);
        resolve(new Uint8Array(data));
      }).catch((err: Object): void => {
        onFail(formatError(err), req);
      });
    }
  });
}

/** 二进制脚本/引擎包拉取专用：GitHub 走镜像竞速，非 GitHub 单次短超时不重试 */
export async function httpGetBytesWithMirrorRace(url: string, headers?: Map<string, string>,
  timeoutMs: number = 30000): Promise<Uint8Array> {
  if (isGithubUrl(url) && getMirrorSites().length > 0) {
    return await httpGetBytesRace([url], headers, timeoutMs);
  }
  return await httpGetBytes(url, headers, timeoutMs);
}
