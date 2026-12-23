/**
 * LocalProxyServer — 通用本地代理服务（对齐 TVBox 的 RemoteServer /proxy）。
 *
 * catvod 的 spider（尤其 Guard/JVM 源，如 biliys）playerContent 返回的 url 是
 *   proxy://do=xxx&type=mpd&...
 * 这种「本地代理协议」不能直接喂给 AVPlayer。TVBox 会把它换成
 *   http://127.0.0.1:<port>/proxy?do=xxx&...
 * 由本地 HTTP 服务调用 jar 里的 com.github.catvod.spider.ProxyOrigin.proxy(Map)
 * 拿到真实数据（mpd/m3u8/ts/重定向）再转发给播放器。
 *
 * 本模块用 @ohos.net.socket TCPSocketServer 实现最小 HTTP/1.1，
 * 端口 9979（仅 127.0.0.1，避免局域网暴露），二进制用 ArrayBuffer 收发。
 */
import { socket } from '@kit.NetworkKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import jvm from 'libjvm_napi.so';
import { BiliConfig } from '../utils/BiliConfig';
import { streamPanRange, StreamResult } from './PanBoostProxy';

const TAG = 'LocalProxyServer';
const DOMAIN = 0x0001;
const PORT = 9979;
const HOST = '127.0.0.1';

/** 对外暴露的本地代理基址，供 proxy:// → http:// 转换 */
export const LOCAL_PROXY_BASE: string = 'http://' + HOST + ':' + PORT + '/proxy?';

/** siteKey -> jarPath 注册（jar 由 JvmSpider 初始化时登记） */
const siteJars: Map<string, string> = new Map();

/** 注册源的 jar 路径，供 proxy 找到正确的 ProxyOrigin */
export function registerProxyJar(siteKey: string, jarPath: string): void {
  if (siteKey.length > 0 && jarPath.length > 0) siteJars.set(siteKey, jarPath);
}

/** 配置切换/Spider 销毁时移除对应 jar 注册，避免旧 jar 路径常驻 */
export function unregisterProxyJar(siteKey: string): void {
  if (siteKey.length > 0) siteJars.delete(siteKey);
}

interface PanProxyEntry {
  url: string;
  headers: Map<string, string>;
  total: number;
  expiresAt: number;
}

const panProxyEntries: Map<string, PanProxyEntry> = new Map<string, PanProxyEntry>();
let panProxySeq: number = 0;
const PAN_PROXY_TTL_MS: number = 30 * 60 * 1000;

/** 生成不可预测的 128-bit 随机凭据索引，避免 /pan?id= 被枚举 */
function randomPanProxyId(): string {
  try {
    const rand = cryptoFramework.createRandom();
    const bytes: Uint8Array = rand.generateRandomSync(16).data;
    let hex: string = '';
    for (const b of bytes) {
      const h: string = b.toString(16);
      hex += h.length === 1 ? '0' + h : h;
    }
    return 'p' + hex;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'randomPanProxyId fallback: %{public}s', String(e));
    panProxySeq++;
    return 'p' + String(Date.now()) + '_' + String(panProxySeq) + '_' + String(Math.floor(Math.random() * 1e9));
  }
}

/** 注册一个网盘直链代理任务，返回只含随机 id 的本地 URL（不把 Cookie 放进 URL） */
export function registerPanProxy(url: string, headers: Map<string, string>): string {
  const id: string = randomPanProxyId();
  panProxyEntries.set(id, { url: url, headers: headers, total: 0, expiresAt: Date.now() + PAN_PROXY_TTL_MS });
  return 'http://' + HOST + ':' + PORT + '/pan?id=' + id;
}

/** 拒绝浏览器跨域页面借助 /pan?id= 注入网盘 Cookie；原生播放器请求不带 Origin/Sec-Fetch-Site */
function isPanProxyOriginAllowed(raw: string): boolean {
  let origin: string = '';
  let fetchSite: string = '';
  for (const line of raw.split('\r\n')) {
    const ci: number = line.indexOf(':');
    if (ci <= 0) continue;
    const key: string = line.substring(0, ci).toLowerCase();
    const val: string = line.substring(ci + 1).trim().toLowerCase();
    if (key === 'origin') origin = val;
    if (key === 'sec-fetch-site') fetchSite = val;
  }
  if (fetchSite === 'cross-site' || fetchSite === 'same-site') return false;
  if (origin.length > 0 && origin !== 'http://' + HOST + ':' + PORT && origin !== 'http://localhost:' + PORT) {
    return false;
  }
  return true;
}

/** 清理过期代理任务 */
function cleanupPanProxy(): void {
  const now: number = Date.now();
  const expired: string[] = [];
  panProxyEntries.forEach((_v: PanProxyEntry, k: string): void => {
    const e: PanProxyEntry | undefined = panProxyEntries.get(k);
    if (e !== undefined && e.expiresAt < now) expired.push(k);
  });
  for (const k of expired) panProxyEntries.delete(k);
}

/** 字节数组按块转字符串，避免大包展开 String.fromCharCode(...arr) 触发参数过多/栈溢出 */
function bytesToLatin1(bytes: Uint8Array): string {
  let out: string = '';
  const CHUNK: number = 4096;
  for (let i: number = 0; i < bytes.length; i += CHUNK) {
    const end: number = Math.min(bytes.length, i + CHUNK);
    out += String.fromCharCode(...bytes.subarray(i, end));
  }
  return out;
}

function queryParam(url: string, key: string): string {
  const q: number = url.indexOf('?');
  if (q < 0) return '';
  const pairs: string[] = url.slice(q + 1).split('&');
  for (const p of pairs) {
    const eq: number = p.indexOf('=');
    if (eq < 0) continue;
    if (p.slice(0, eq) === key) {
      try { return decodeURIComponent(p.slice(eq + 1)); } catch (_) { return p.slice(eq + 1); }
    }
  }
  return '';
}

function httpHeader(status: number, contentType: string, len: number, location: string, contentRange: string, allowCors: boolean = true): string {
  const reason: string = status === 200 ? 'OK'
    : (status === 206 ? 'Partial Content'
      : (status === 302 ? 'Found'
        : (status === 404 ? 'Not Found'
          : (status === 416 ? 'Range Not Satisfiable' : 'Error'))));
  let h: string = 'HTTP/1.1 ' + status + ' ' + reason + '\r\n';
  h += 'Content-Type: ' + contentType + '\r\n';
  h += 'Content-Length: ' + len + '\r\n';
  if (location.length > 0) h += 'Location: ' + location + '\r\n';
  if (contentRange.length > 0) h += 'Content-Range: ' + contentRange + '\r\n';
  h += 'Accept-Ranges: bytes\r\n';
  if (allowCors) h += 'Access-Control-Allow-Origin: *\r\n';
  h += 'Cache-Control: no-cache\r\n';
  h += 'Connection: close\r\n\r\n';
  return h;
}

// ===== DASH(mpd) → HLS(m3u8) 桥 =====
// AVPlayer 的 DASH demuxer 在 B站 SegmentBase(on-demand) mpd 上 prepare 失败
// （hilog: FfmpegDemuxerPlugin hasVid=0 / StreamDemuxer Seek to 0 fail / Parse meta failed -7），
// 而 HLS 栈成熟。这里把 mpd（单 m4s + sidx 索引）翻译成 EXT-X-BYTERANGE 的 HLS：
//   主 m3u8（video + audio 轨组）→ 媒体 m3u8（EXT-X-MAP init + BYTERANGE 每段）
// 分片仍走 /proxy?url= 带 B站 header/Range 转发。

interface SidxRef { size: number; dur: number; }
interface SidxInfo { timescale: number; firstOffset: number; boxSize: number; refs: SidxRef[]; }
interface HlsRep {
  mime: string; codecs: string; bandwidth: number; width: number; height: number;
  baseUrl: string; initStart: number; initEnd: number; indexStart: number; indexEnd: number;
}
interface HlsEntry {
  video: HlsRep | null; audio: HlsRep | null;
  videoSidx: SidxInfo | null; audioSidx: SidxInfo | null;
  at?: number;
}
const hlsCache: Map<string, HlsEntry> = new Map();
const HLS_TTL_MS: number = 30 * 60 * 1000;
// 复用编解码器实例，避免每个代理分片都分配（Base64Helper/TextEncoder 无状态可共享）
const sharedEncoder: util.TextEncoder = new util.TextEncoder();
const sharedDecoder: util.TextDecoder = new util.TextDecoder();
const sharedBase64: util.Base64Helper = new util.Base64Helper();
const HLS_CACHE_MAX: number = 12;
const xmlAttrRegex: Map<string, RegExp> = new Map();

function readU32(b: Uint8Array, o: number): number {
  return ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) >>> 0;
}

function readU16(b: Uint8Array, o: number): number {
  return (b[o] << 8) | b[o + 1];
}

function fourCC(b: Uint8Array, o: number): string {
  return String.fromCharCode(b[o], b[o + 1], b[o + 2], b[o + 3]);
}

/** 解析 m4s 的 sidx box（ISO 14496-12 8.16.3）：version/timescale/first_offset/每段 (size,dur) */
function parseSidx(b: Uint8Array): SidxInfo | null {
  let pos: number = 0;
  while (pos + 8 <= b.length) {
    const size: number = readU32(b, pos);
    const type: string = fourCC(b, pos + 4);
    if (type === 'sidx') {
      let o: number = pos + 8;
      const version: number = b[o];
      o += 4; // version + flags
      o += 4; // reference_id
      const timescale: number = readU32(b, o); o += 4;
      let firstOffset: number = 0;
      if (version === 0) {
        o += 4; // earliest_presentation_time (32)
        firstOffset = readU32(b, o); o += 4;
      } else {
        o += 8; // earliest_presentation_time (64)
        firstOffset = readU32(b, o + 4); o += 8;
      }
      o += 2; // reserved
      const count: number = readU16(b, o); o += 2;
      const refs: SidxRef[] = [];
      for (let i = 0; i < count; i++) {
        if (o + 12 > b.length) break;
        const w1: number = readU32(b, o);
        const dur: number = readU32(b, o + 4);
        o += 12;
        refs.push({ size: w1 & 0x7fffffff, dur: dur });
      }
      return { timescale: timescale, firstOffset: firstOffset, boxSize: size, refs: refs };
    }
    if (size < 8) break;
    pos += size;
  }
  return null;
}

function xmlAttr(s: string, name: string): string {
  // 前面必须空白/开头：否则 width 会命中 bandwidth="..."
  let re: RegExp | undefined = xmlAttrRegex.get(name);
  if (!re) {
    re = new RegExp('(?:^|\\s)' + name + '="([^"]*)"');
    xmlAttrRegex.set(name, re);
  }
  const m: RegExpExecArray | null = re.exec(s);
  return m !== null ? m[1] : '';
}

/** 从 B站 mpd 里取各 Representation（video 取最高码率 / audio 取最高码率）+ BaseURL/init/indexRange */
function parseHlsReps(mpd: string): HlsEntry {
  let video: HlsRep | null = null;
  let audio: HlsRep | null = null;
  const re: RegExp = /<Representation\b[^>]*>[\s\S]*?<\/Representation>/g;
  let m: RegExpExecArray | null = re.exec(mpd);
  while (m !== null) {
    const whole: string = m[0];
    const gt: number = whole.indexOf('>');
    const head: string = gt > 0 ? whole.substring(0, gt) : '';
    const repBody: string = whole.substring(gt + 1);
    const mime: string = xmlAttr(head, 'mimeType');
    const bu: RegExpExecArray | null = /<BaseURL>([\s\S]*?)<\/BaseURL>/.exec(repBody);
    const sb: RegExpExecArray | null = /indexRange="(\d+)-(\d+)"/.exec(repBody);
    const inz: RegExpExecArray | null = /<Initialization[^>]*range="(\d+)-(\d+)"/.exec(repBody);
    if (bu !== null) {
      const r: HlsRep = {
        mime: mime.length > 0 ? mime : 'video/mp4',
        codecs: xmlAttr(head, 'codecs'),
        bandwidth: Number(xmlAttr(head, 'bandwidth')),
        width: Number(xmlAttr(head, 'width')),
        height: Number(xmlAttr(head, 'height')),
        baseUrl: bu[1].replace(/&amp;/g, '&').trim(),
        initStart: inz !== null ? Number(inz[1]) : 0,
        initEnd: inz !== null ? Number(inz[2]) : -1,
        indexStart: sb !== null ? Number(sb[1]) : -1,
        indexEnd: sb !== null ? Number(sb[2]) : -1
      };
      if (mime.indexOf('video/') === 0) {
        if (video === null || r.bandwidth > video.bandwidth) video = r;
      } else if (mime.indexOf('audio/') === 0) {
        if (audio === null || r.bandwidth > audio.bandwidth) audio = r;
      }
    }
    m = re.exec(mpd);
  }
  return { video: video, audio: audio, videoSidx: null, audioSidx: null };
}

export class LocalProxyServer {
  private server: socket.TCPSocketServer | null = null;
  private running: boolean = false;

  isRunning(): boolean { return this.running; }

  async start(): Promise<boolean> {
    if (this.running) return true;
    try {
      this.server = socket.constructTCPSocketServerInstance();
      this.server.on('connect', (conn: socket.TCPSocketConnection) => {
        conn.on('message', (info: socket.SocketMessageInfo) => {
          let raw: string = '';
          if (typeof info.message === 'string') raw = info.message as string;
          else if (info.message instanceof ArrayBuffer) {
            try { raw = bytesToLatin1(new Uint8Array(info.message as ArrayBuffer)); } catch (_) { raw = ''; }
          }
          this.handleRequest(conn, raw);
        });
        conn.on('error', () => { try { conn.close(); } catch (_) {} });
      });
      await this.server.listen({ address: HOST, port: PORT });
      this.running = true;
      hilog.info(DOMAIN, TAG, 'listening on %{public}s:%{public}d', HOST, PORT);
      return true;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'start failed: %{public}s', JSON.stringify(e));
      this.server = null;
      return false;
    }
  }

  async stop(): Promise<void> {
    try { if (this.server) await this.server.close(); } catch (_) {}
    this.server = null;
    this.running = false;
  }

  private async handleRequest(conn: socket.TCPSocketConnection, raw: string): Promise<void> {
    try {
      const line: string = raw.split('\r\n')[0];
      const parts: string[] = line.split(' ');
      const path: string = parts.length >= 2 ? parts[1] : '/';
      const isPanProxy: boolean = path.startsWith('/pan');
      if (!path.startsWith('/proxy') && !isPanProxy) {
        await this.sendText(conn, httpHeader(404, 'text/plain', 2, '', '') + 'NO');
        try { conn.close(); } catch (_) {}
        return;
      }
      // 拼出要给 JVM 的 params JSON：把 query 的所有键值原样透传
      const q: number = path.indexOf('?');
      const params: Record<string, string> = {};
      if (q >= 0) {
        const pairs: string[] = path.slice(q + 1).split('&');
        for (const p of pairs) {
          const eq: number = p.indexOf('=');
          if (eq <= 0) continue;
          try { params[p.slice(0, eq)] = decodeURIComponent(p.slice(eq + 1)); }
          catch (_) { params[p.slice(0, eq)] = p.slice(eq + 1); }
        }
      }
      // catvod Proxy.a() 启动探测：GET /proxy?do=ck 期待响应体 "ok"。
      // 必须在进 JVM 前直接返回，否则此时 siteJars 还没有匹配项，会回 502 导致端口探测失败（-1）。
      if ((params['do'] ?? '') === 'ck') {
        const probeBody: string = 'ok';
        await this.sendText(conn,
          httpHeader(200, 'text/plain; charset=utf-8', probeBody.length, '', '') + probeBody);
        try { conn.close(); } catch (_) {}
        return;
      }
      // 解析播放器请求头里的 Range（DASH 分片必须转发，否则 B站返回整个 52MB 文件导致失败）
      let reqRange: string = '';
      for (const line of raw.split('\r\n')) {
        const ci: number = line.indexOf(':');
        if (ci > 0 && line.substring(0, ci).toLowerCase() === 'range') {
          reqRange = line.substring(ci + 1).trim();
        }
      }
      // 网盘 header 注入代理：/pan?id=xxx，支持 Range 透传
      if (isPanProxy) {
        if (!isPanProxyOriginAllowed(raw)) {
          hilog.warn(DOMAIN, TAG, 'reject /pan request from untrusted origin');
          await this.sendText(conn, httpHeader(403, 'text/plain', 9, '', '', false) + 'FORBIDDEN');
          try { conn.close(); } catch (_) {}
          return;
        }
        await this.handlePan(conn, params['id'] ?? '', reqRange);
        return;
      }
      // HLS 桥：/proxy.m3u8?...&hls=main|video|audio
      const hlsMode: string = params['hls'] ?? '';
      if (hlsMode.length > 0) {
        await this.handleHls(conn, params, hlsMode);
        return;
      }
      // 分片转发：m3u8 里每段/init 指向 /proxy?url=<encoded>&ct=<mime>[&r=<start>-<end>]，
      // 带 B站 Referer/UA/Cookie 请求真实 m4s 分片（AVPlayer 自己请求会 403）
      // 注意：源代理请求也可能带 url= 参数（如 Hxq: /proxy?do=hxq&type=hls&url=<base64>），
      // 有 do= 时必须进 JVM 的 Proxy.proxy，不能被当作分片直连转发。
      const segUrl: string = params['url'] ?? '';
      const doParam: string = params['do'] ?? '';
      if (segUrl.length > 0 && doParam.length === 0) {
        let rng: string = reqRange;
        const pinned: string = params['r'] ?? '';
        const whole: boolean = pinned.length > 0;
        if (whole) rng = 'bytes=' + pinned; // EXT-X-MAP init 固定区间，忽略播放器自带的 Range
        await this.forwardSegment(conn, segUrl, rng, params['ct'] ?? '', whole);
        return;
      }
      const siteKey: string = params['siteKey'] ?? '';
      const jarPath: string = siteJars.get(siteKey) ?? '';
      const paramsJson: string = JSON.stringify(params);
      let ret: string = '';
      try {
        ret = await jvm.callProxyAsync(jarPath, paramsJson);
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'jvm.callProxy threw: %{public}s', String(e));
        await this.sendText(conn, httpHeader(500, 'text/plain', 2, '', '') + 'ERR');
        try { conn.close(); } catch (_) {}
        return;
      }
      let obj: Record<string, Object>;
      try { obj = JSON.parse(ret) as Record<string, Object>; }
      catch (_) {
        await this.sendText(conn, httpHeader(502, 'text/plain', 2, '', '') + 'JSON');
        try { conn.close(); } catch (_) {}
        return;
      }
      const ok: boolean = obj['ok'] === true;
      if (!ok) {
        const msg: string = String(obj['error'] ?? 'proxy failed');
        hilog.error(DOMAIN, TAG, 'proxy failed: %{public}s', msg);
        await this.sendText(conn, httpHeader(502, 'text/plain', msg.length, '', '') + msg);
        try { conn.close(); } catch (_) {}
        return;
      }
      const status: number = Number(obj['status'] ?? 200);
      const contentType: string = String(obj['contentType'] ?? 'application/octet-stream');
      const location: string = String(obj['location'] ?? '');
      const b64: string = String(obj['bodyBase64'] ?? '');
      let body: Uint8Array = b64.length > 0 ? sharedBase64.decodeSync(b64) : new Uint8Array(0);
      hilog.info(DOMAIN, TAG, 'proxy do=%{public}s status=%{public}d ct=%{public}s len=%{public}d',
        params['do'] ?? '', status, contentType, body.length);
      const head: string = httpHeader(status, contentType, body.length, location, '');
      if (body.length === 0) {
        await this.sendText(conn, head);
      } else {
        // 头 + 二进制 body 拼到一个 ArrayBuffer 一次发出，避免多次 send 乱序
        const headBytes: Uint8Array = sharedEncoder.encode(head);
        const buf: Uint8Array = new Uint8Array(headBytes.length + body.length);
        buf.set(headBytes, 0);
        buf.set(body, headBytes.length);
        try { await conn.send({ data: buf.buffer as ArrayBuffer } as socket.TCPSendOptions); }
        catch (e) { hilog.warn(DOMAIN, TAG, 'send bin failed: %{public}s', String(e)); }
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'handle: %{public}s', String(e));
    }
    try { conn.close(); } catch (_) {}
  }

  /** 网盘直链代理：注入 Cookie/Referer/UA，支持 Range 透传 */
  private async handlePan(conn: socket.TCPSocketConnection, id: string, reqRange: string): Promise<void> {
    cleanupPanProxy();
    const entry: PanProxyEntry | undefined = panProxyEntries.get(id);
    if (entry === undefined) {
      await this.sendText(conn, httpHeader(404, 'text/plain', 2, '', '', false) + 'NO');
      try { conn.close(); } catch (_e) {}
      return;
    }
    let client: http.HttpRequest | null = null;
    try {
      // 优先 4 路并发 Range 预取：夸克等 CDN 单连接限速约 1MB/s，4 路实测可达 ~3MB/s；
      // 首块前失败才回退原单连接透传，已写出数据时不可重复发响应头。
      const boosted: StreamResult = await streamPanRange(conn, entry.url, entry.headers,
        reqRange, entry.total, false);
      if (boosted.total > 0) entry.total = boosted.total;
      if (!boosted.fallback || boosted.sentBytes > 0) return;
      hilog.info(DOMAIN, TAG, 'pan boost fallback to single connection id=%{public}s', id);
      const header: Record<string, string> = {};
      entry.headers.forEach((v: string, k: string): void => { header[k] = v; });
      if (reqRange.length > 0) header['Range'] = reqRange;
      client = http.createHttp();
      const resp: http.HttpResponse = await client.request(entry.url, {
        method: http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        usingCache: false,
        connectTimeout: 15000,
        readTimeout: 60000
      });
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        const msg: string = 'PAN HTTP ' + String(resp.responseCode);
        hilog.error(DOMAIN, TAG, 'pan proxy status=%{public}d', resp.responseCode);
        await this.sendText(conn, httpHeader(resp.responseCode, 'text/plain', msg.length, '', '', false) + msg);
        return;
      }
      const ct: string = String(resp.header['content-type'] ?? resp.header['Content-Type'] ?? 'application/octet-stream');
      const cr: string = String(resp.header['content-range'] ?? resp.header['Content-Range'] ?? '');
      const body: Uint8Array = new Uint8Array(resp.result as ArrayBuffer);
      const head: string = httpHeader(resp.responseCode === 206 ? 206 : 200, ct, body.length, '', cr, false);
      await this.sendBinary(conn, head, body);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'pan proxy failed: %{public}s', String(e));
      await this.sendText(conn, httpHeader(502, 'text/plain', 3, '', '', false) + 'ERR');
    } finally {
      if (client !== null) { try { client.destroy(); } catch (_e) {} }
    }
  }

  /** 带 B站 header 请求真实分片（m4s），二进制透传给 AVPlayer。
   *  whole=true: EXT-X-MAP init 小文件 —— 上游仍按 Range 拿，但回 200 + 小 Content-Length、
   *  不带 Content-Range。否则 HiStreamer 的 MAP 下载器按 Content-Range 的总大小等“全部”，
   *  永远等不完 → isHeaderReady_ 不置位 → ishlsfmp4: 0 → demuxer 走错路 CONTAINER_ERR */
  private async forwardSegment(conn: socket.TCPSocketConnection, targetUrl: string, reqRange: string, ctHint: string, whole: boolean): Promise<void> {
    let client: http.HttpRequest | null = null;
    try {
      const cookie: string = await BiliConfig.get();
      const header: Record<string, string> = {
        'Referer': 'https://www.bilibili.com',
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'
      };
      if (cookie.length > 0) header['Cookie'] = cookie;
      if (reqRange.length > 0) header['Range'] = reqRange;
      client = http.createHttp();
      const resp: http.HttpResponse = await client.request(targetUrl, {
        method: http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        usingCache: false,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        hilog.error(DOMAIN, TAG, 'segment http code=%{public}d url=%{public}s', resp.responseCode, targetUrl.substring(0, Math.min(120, targetUrl.length)));
        await this.sendText(conn, httpHeader(502, 'text/plain', 2, '', '') + 'SEG');
        return;
      }
      let ct: string = String(resp.header['content-type'] ?? resp.header['Content-Type'] ?? 'video/mp4');
      // B站 m4s 返回 application/octet-stream，AVPlayer 认不出容器；用 MPD 里的 mimeType 覆盖
      if (ctHint.length > 0) ct = ctHint;
      const cr: string = String(resp.header['content-range'] ?? resp.header['Content-Range'] ?? '');
      const res: ArrayBuffer = resp.result as ArrayBuffer;
      const body: Uint8Array = new Uint8Array(res);
      hilog.info(DOMAIN, TAG, 'segment %{public}d ct=%{public}s len=%{public}d req=[%{public}s] whole=%{public}s',
        resp.responseCode, ct, body.length, reqRange, whole ? '1' : '0');
      const head: string = whole
        ? httpHeader(200, ct, body.length, '', '')
        : httpHeader(resp.responseCode === 200 ? 200 : resp.responseCode, ct, body.length, '', cr);
      const headBytes: Uint8Array = sharedEncoder.encode(head);
      const buf: Uint8Array = new Uint8Array(headBytes.length + body.length);
      buf.set(headBytes, 0);
      buf.set(body, headBytes.length);
      try { await conn.send({ data: buf.buffer as ArrayBuffer } as socket.TCPSendOptions); }
      catch (e) { hilog.warn(DOMAIN, TAG, 'segment send failed: %{public}s', String(e)); }
      try { conn.close(); } catch (_) {}
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'segment forward failed url=%{public}s err=%{public}s', targetUrl.substring(0, Math.min(120, targetUrl.length)), JSON.stringify(e));
      await this.sendText(conn, httpHeader(502, 'text/plain', 2, '', '') + 'SEG');
    } finally {
      // 每个分片请求必须释放 native HttpRequest 句柄，否则长视频播放持续泄漏内存
      if (client !== null) { try { client.destroy(); } catch (_e) {} }
    }
  }

  /** 带 B站 header 拉取字节（sidx 索引用） */
  private async hlsGetBytes(url: string, range: string): Promise<Uint8Array | null> {
    let client: http.HttpRequest | null = null;
    try {
      const cookie: string = await BiliConfig.get();
      const header: Record<string, string> = {
        'Referer': 'https://www.bilibili.com',
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'
      };
      if (cookie.length > 0) header['Cookie'] = cookie;
      if (range.length > 0) header['Range'] = range;
      client = http.createHttp();
      const resp: http.HttpResponse = await client.request(url, {
        method: http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        usingCache: false,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        hilog.error(DOMAIN, TAG, 'hlsGetBytes http=%{public}d', resp.responseCode);
        return null;
      }
      return new Uint8Array(resp.result as ArrayBuffer);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'hlsGetBytes failed: %{public}s', String(e));
      return null;
    } finally {
      if (client !== null) { try { client.destroy(); } catch (_e) {} }
    }
  }

  private async hlsError(conn: socket.TCPSocketConnection, status: number, msg: string): Promise<void> {
    hilog.error(DOMAIN, TAG, 'hls error %{public}d: %{public}s', status, msg);
    await this.sendText(conn, httpHeader(status, 'text/plain', msg.length, '', '') + msg);
  }

  private async sendBinary(conn: socket.TCPSocketConnection, head: string, body: Uint8Array): Promise<void> {
    const headBytes: Uint8Array = sharedEncoder.encode(head);
    const buf: Uint8Array = new Uint8Array(headBytes.length + body.length);
    buf.set(headBytes, 0);
    buf.set(body, headBytes.length);
    try { await conn.send({ data: buf.buffer as ArrayBuffer } as socket.TCPSendOptions); }
    catch (e) { hilog.warn(DOMAIN, TAG, 'send bin failed: %{public}s', String(e)); }
  }

  /** 原始 query（去掉 hls/url/r/ct）重新拼成子 playlist 的 query */
  private hlsQuery(params: Record<string, string>): string {
    const pairs: string[] = [];
    for (const k of Object.keys(params)) {
      if (k === 'hls' || k === 'url' || k === 'r' || k === 'ct') continue;
      pairs.push(k + '=' + encodeURIComponent(params[k]));
    }
    return pairs.join('&');
  }

  private buildHlsMaster(params: Record<string, string>, entry: HlsEntry): string {
    const q: string = this.hlsQuery(params);
    const base: string = 'http://127.0.0.1:' + PORT + '/proxy.m3u8?' + q;
    const v: HlsRep = entry.video as HlsRep;
    let out: string = '#EXTM3U\n#EXT-X-VERSION:7\n';
    let bw: number = v.bandwidth;
    let codecs: string = v.codecs;
    if (entry.audio !== null) {
      const a: HlsRep = entry.audio;
      out += '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Audio",DEFAULT=YES,AUTOSELECT=YES,URI="' + base + '&hls=audio"\n';
      bw += a.bandwidth;
      if (a.codecs.length > 0) codecs = codecs.length > 0 ? codecs + ',' + a.codecs : a.codecs;
    }
    out += '#EXT-X-STREAM-INF:BANDWIDTH=' + bw;
    if (v.width > 0 && v.height > 0) out += ',RESOLUTION=' + v.width + 'x' + v.height;
    if (codecs.length > 0) out += ',CODECS="' + codecs + '"';
    if (entry.audio !== null) out += ',AUDIO="aud"';
    out += '\n' + base + '&hls=video\n';
    hilog.info(DOMAIN, TAG, 'hls master: bw=%{public}d %{public}dx%{public}d codecs=%{public}s audio=%{public}s',
      bw, v.width, v.height, codecs, entry.audio !== null ? 'yes' : 'no');
    return out;
  }

  private buildHlsMedia(rep: HlsRep, sidx: SidxInfo): string {
    const segBase: string = 'http://127.0.0.1:' + PORT + '/proxy?url=' + encodeURIComponent(rep.baseUrl) +
      '&ct=' + encodeURIComponent(rep.mime);
    const mapUrl: string = segBase + '&r=' + rep.initStart + '-' + rep.initEnd;
    const lines: string[] = [];
    const off0: number = rep.indexStart + sidx.boxSize + sidx.firstOffset;
    let off: number = off0;
    let maxDur: number = 0;
    for (const rf of sidx.refs) {
      const d: number = rf.dur / sidx.timescale;
      if (d > maxDur) maxDur = d;
      lines.push('#EXTINF:' + d.toFixed(3) + ',');
      lines.push('#EXT-X-BYTERANGE:' + rf.size + '@' + off);
      lines.push(segBase);
      off += rf.size;
    }
    let out: string = '#EXTM3U\n#EXT-X-VERSION:7\n';
    out += '#EXT-X-TARGETDURATION:' + Math.ceil(maxDur) + '\n';
    out += '#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n';
    out += '#EXT-X-MAP:URI="' + mapUrl + '"\n';
    out += lines.join('\n') + '\n';
    out += '#EXT-X-ENDLIST\n';
    hilog.info(DOMAIN, TAG, 'hls media %{public}s: segs=%{public}d ts=%{public}d off0=%{public}d end=%{public}d maxdur=%{public}s',
      rep.mime, sidx.refs.length, sidx.timescale, off0, off - 1, maxDur.toFixed(3));
    return out;
  }

  /** /proxy.m3u8?...&hls=main|video|audio → DASH mpd 翻译成 HLS 播放列表 */
  private async handleHls(conn: socket.TCPSocketConnection, params: Record<string, string>, mode: string): Promise<void> {
    try {
      const jvmParams: Record<string, string> = {};
      for (const k of Object.keys(params)) {
        if (k !== 'hls') jvmParams[k] = params[k];
      }
      const key: string = JSON.stringify(jvmParams);
      let entry: HlsEntry | null = hlsCache.get(key) ?? null;
      if (entry !== null && entry.at !== undefined && Date.now() - entry.at > HLS_TTL_MS) {
        hlsCache.delete(key);
        entry = null;
      }
      if (entry !== null) {
        // LRU：命中后移到队尾
        hlsCache.delete(key);
        hlsCache.set(key, entry);
      }
      if (entry === null) {
        const jarPath: string = siteJars.get(params['siteKey'] ?? '') ?? '';
        const ret: string = await jvm.callProxyAsync(jarPath, JSON.stringify(jvmParams));
        let obj: Record<string, Object>;
        try {
          obj = JSON.parse(ret) as Record<string, Object>;
        } catch (_) {
          await this.hlsError(conn, 502, 'hls: bad json from jvm');
          return;
        }
        if (obj['ok'] !== true) {
          const em: string = String(obj['error'] ?? 'proxy failed');
          await this.hlsError(conn, 502, 'hls: ' + em);
          return;
        }
        const b64: string = String(obj['bodyBase64'] ?? '');
        const mpdBuf: Uint8Array = b64.length > 0 ? sharedBase64.decodeSync(b64) : new Uint8Array(0);
        if (mpdBuf.length === 0) {
          await this.hlsError(conn, 502, 'hls: empty mpd');
          return;
        }
        const mpdText: string = sharedDecoder.decodeToString(mpdBuf);
        entry = parseHlsReps(mpdText);
        if (entry.video === null) {
          await this.hlsError(conn, 502, 'hls: mpd has no video representation');
          return;
        }
        hilog.info(DOMAIN, TAG, 'hls mpd parsed: video bw=%{public}d %{public}dx%{public}d codecs=%{public}s audio=%{public}s',
          entry.video.bandwidth, entry.video.width, entry.video.height, entry.video.codecs,
          entry.audio !== null ? 'yes' : 'no');
        // 按 TTL 清理过期项，再按 LRU 淘汰最老项（不再整表 clear 误伤刚用到的条目）
        const now: number = Date.now();
        for (const hk of Array.from(hlsCache.keys())) {
          const hv: HlsEntry | undefined = hlsCache.get(hk);
          if (hv !== undefined && hv.at !== undefined && now - hv.at > HLS_TTL_MS) hlsCache.delete(hk);
        }
        if (hlsCache.size >= HLS_CACHE_MAX) {
          const oldest: string | undefined = hlsCache.keys().next().value as string | undefined;
          if (oldest !== undefined) hlsCache.delete(oldest);
        }
        entry.at = now;
        hlsCache.set(key, entry);
      }
      let text: string = '';
      if (mode === 'main') {
        text = this.buildHlsMaster(params, entry);
      } else if (mode === 'video' || mode === 'audio') {
        const isAudio: boolean = mode === 'audio';
        const rep: HlsRep | null = isAudio ? entry.audio : entry.video;
        if (rep === null) {
          await this.hlsError(conn, 404, 'hls: no ' + mode + ' track');
          return;
        }
        let sidx: SidxInfo | null = isAudio ? entry.audioSidx : entry.videoSidx;
        if (sidx === null) {
          if (rep.indexStart < 0 || rep.indexEnd < rep.indexStart) {
            await this.hlsError(conn, 502, 'hls: no indexRange for ' + mode);
            return;
          }
          const sbytes: Uint8Array | null = await this.hlsGetBytes(rep.baseUrl,
            'bytes=' + rep.indexStart + '-' + rep.indexEnd);
          if (sbytes === null) {
            await this.hlsError(conn, 502, 'hls: sidx fetch failed for ' + mode);
            return;
          }
          sidx = parseSidx(sbytes);
          if (sidx === null || sidx.refs.length === 0) {
            await this.hlsError(conn, 502, 'hls: sidx parse failed for ' + mode);
            return;
          }
          if (isAudio) entry.audioSidx = sidx; else entry.videoSidx = sidx;
        }
        text = this.buildHlsMedia(rep, sidx);
      } else {
        await this.hlsError(conn, 404, 'hls: unknown mode=' + mode);
        return;
      }
      const body: Uint8Array = sharedEncoder.encodeInto(text);
      await this.sendBinary(conn, httpHeader(200, 'application/vnd.apple.mpegurl', body.length, '', ''), body);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'handleHls failed: %{public}s', JSON.stringify(e));
      try { await this.hlsError(conn, 500, 'hls: exception'); } catch (_) {}
    }
  }

  private async sendText(conn: socket.TCPSocketConnection, data: string): Promise<void> {
    try { await conn.send({ data: data } as socket.TCPSendOptions); }
    catch (e) { hilog.warn(DOMAIN, TAG, 'send text failed: %{public}s', String(e)); }
  }
}

/** 单例 */
let instance: LocalProxyServer | null = null;
export function getLocalProxyServer(): LocalProxyServer {
  if (instance === null) instance = new LocalProxyServer();
  return instance;
}
