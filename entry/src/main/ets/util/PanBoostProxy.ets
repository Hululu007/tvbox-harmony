/**
 * PanBoostProxy — 网盘直链 4 路并发 Range 预取代理（独立于 LocalProxyServer）。
 *
 * 背景：夸克/UC 等网盘 CDN 对单连接限速约 1 MB/s（真机实测），而 4K 原画码率约
 * 13 Mbps（1.6 MB/s），单连接播放器（mpv curl）必然周期性卡缓存；4 路并发 Range
 * 可聚合到约 3 MB/s（实测 2.5~3.3x），超过 4 路边际收益递减。
 *
 * 设计要点：
 * - 不依赖 libjvm_napi.so / BiliConfig，可在 :mpv 独立进程安全加载
 *   （MpvPlayerHolder 要求 mpv_create() 前不得加载 JVM native 库）。
 * - 默认端口 9981，仅绑定 127.0.0.1，与 LocalProxyServer(9979) 完全隔离，
 *   不影响 /proxy?、DASH→HLS 桥、B站分片与 /pan?id= 的既有契约。
 * - 按 2MiB 分块、最多 4 路并发 http.get，按序流式写回 TCP；内存上限约 16MiB，
 *   避免整文件 ArrayBuffer 峰值；上游失败且尚未输出任何数据时自动回退单连接。
 */
import { socket } from '@kit.NetworkKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

const TAG: string = 'PanBoostProxy';
const DOMAIN: number = 0x0001;
const HOST: string = '127.0.0.1';
export const BOOST_PORT: number = 9981;

/** 并发路数：实测 4 路为夸克 CDN 最佳点 */
export const BOOST_CONCURRENCY: number = 4;
const BLOCK_SIZE: number = 2 * 1024 * 1024;
/** 允许预取领先发送的块数上限（背压，控制内存 ~16MiB） */
const MAX_PENDING_BLOCKS: number = 8;
const ENTRY_TTL_MS: number = 30 * 60 * 1000;
const CONNECT_TIMEOUT_MS: number = 15000;
const READ_TIMEOUT_MS: number = 30000;

const encoder: util.TextEncoder = new util.TextEncoder();

export interface BoostEntry {
  url: string;
  headers: Map<string, string>;
  total: number;
  expiresAt: number;
}

export interface ParsedRange {
  start: number;
  end: number;
  isRange: boolean;
}

export interface StreamResult {
  /** 探测到的资源总大小，0 表示不支持 Range */
  total: number;
  /** 上游失败且未输出任何数据，调用方可回退单连接透传 */
  fallback: boolean;
  /** 已写出字节数（含响应头） */
  sentBytes: number;
}

function bytesToLatin1(bytes: Uint8Array): string {
  let out: string = '';
  const CHUNK: number = 4096;
  for (let i: number = 0; i < bytes.length; i += CHUNK) {
    const end: number = Math.min(bytes.length, i + CHUNK);
    out += String.fromCharCode(...bytes.subarray(i, end));
  }
  return out;
}

function randomEntryId(): string {
  try {
    const bytes: Uint8Array = cryptoFramework.createRandom().generateRandomSync(16).data;
    let hex: string = '';
    for (const b of bytes) {
      const h: string = b.toString(16);
      hex += h.length === 1 ? '0' + h : h;
    }
    return 'b' + hex;
  } catch (_e) {
    return 'b' + String(Date.now()) + '_' + String(Math.floor(Math.random() * 1e9));
  }
}

function queryParam(url: string, key: string): string {
  const q: number = url.indexOf('?');
  if (q < 0) return '';
  for (const p of url.slice(q + 1).split('&')) {
    const eq: number = p.indexOf('=');
    if (eq <= 0) continue;
    if (p.slice(0, eq) === key) {
      try { return decodeURIComponent(p.slice(eq + 1)); } catch (_e) { return p.slice(eq + 1); }
    }
  }
  return '';
}

function headerValue(raw: string, name: string): string {
  const lower: string = name.toLowerCase();
  for (const line of raw.split('\r\n')) {
    const ci: number = line.indexOf(':');
    if (ci <= 0) continue;
    if (line.substring(0, ci).trim().toLowerCase() === lower) {
      return line.substring(ci + 1).trim();
    }
  }
  return '';
}

/** 拒绝浏览器跨域页面借助本地代理注入网盘 Cookie */
export function isBoostOriginAllowed(raw: string): boolean {
  const origin: string = headerValue(raw, 'origin');
  const fetchSite: string = headerValue(raw, 'sec-fetch-site').toLowerCase();
  if (fetchSite === 'cross-site' || fetchSite === 'same-site') return false;
  if (origin.length > 0 && origin !== 'http://' + HOST + ':' + BOOST_PORT
    && origin !== 'http://localhost:' + BOOST_PORT) {
    return false;
  }
  return true;
}

function hostOf(url: string): string {
  const m: RegExpExecArray | null = /^https?:\/\/([^/?#]+)/i.exec(url);
  if (m === null) return '';
  const authority: string = m[1];
  const at: number = authority.lastIndexOf('@');
  const hostPort: string = at >= 0 ? authority.substring(at + 1) : authority;
  const colon: number = hostPort.indexOf(':');
  return (colon >= 0 ? hostPort.substring(0, colon) : hostPort).toLowerCase();
}

/** 判断是否为适合并发预取的网盘 CDN 直链（排除 HLS/DASH 小分片） */
export function isBoostablePanUrl(url: string): boolean {
  if (!url.startsWith('https://') && !url.startsWith('http://')) return false;
  const lower: string = url.toLowerCase();
  if (lower.indexOf('.m3u8') >= 0 || lower.indexOf('.mpd') >= 0
    || lower.indexOf('.m3u') >= 0 || lower.indexOf('.ts?') >= 0) return false;
  const host: string = hostOf(url);
  if (host.length === 0) return false;
  return host.indexOf('quark.cn') >= 0 || host.indexOf('uc.cn') >= 0
    || host.indexOf('aliyuncs.com') >= 0 || host.indexOf('baidu.com') >= 0
    || host.indexOf('115.com') >= 0 || host.indexOf('guangya') >= 0
    || host.indexOf('wopan') >= 0;
}

export function parseHttpRange(range: string, total: number): ParsedRange {
  if (range.length === 0 || total <= 0) return { start: 0, end: total - 1, isRange: false };
  const m: RegExpExecArray | null = /^bytes=(\d*)-(\d*)$/.exec(range.trim());
  if (m === null) return { start: 0, end: total - 1, isRange: false };
  const s: string = m[1];
  const e: string = m[2];
  if (s.length === 0) {
    const suffix: number = Number(e);
    if (!Number.isFinite(suffix) || suffix <= 0) return { start: 0, end: total - 1, isRange: false };
    return { start: Math.max(0, total - suffix), end: total - 1, isRange: true };
  }
  const start: number = Number(s);
  const end: number = e.length > 0 ? Math.min(Number(e), total - 1) : total - 1;
  if (!Number.isFinite(start) || !Number.isFinite(end) || start < 0 || end < start) {
    return { start: 0, end: total - 1, isRange: false };
  }
  return { start: start, end: end, isRange: true };
}

function buildHeader(status: number, contentType: string, len: number,
  contentRange: string, allowCors: boolean): string {
  const reason: string = status === 200 ? 'OK' : (status === 206 ? 'Partial Content' : 'Error');
  let h: string = 'HTTP/1.1 ' + String(status) + ' ' + reason + '\r\n';
  h += 'Content-Type: ' + contentType + '\r\n';
  h += 'Content-Length: ' + String(len) + '\r\n';
  if (contentRange.length > 0) h += 'Content-Range: ' + contentRange + '\r\n';
  h += 'Accept-Ranges: bytes\r\n';
  if (allowCors) h += 'Access-Control-Allow-Origin: *\r\n';
  h += 'Cache-Control: no-cache\r\n';
  h += 'Connection: close\r\n\r\n';
  return h;
}

function toHeaderRecord(headers: Map<string, string>): Record<string, string> {
  const m: Record<string, string> = {};
  headers.forEach((v: string, k: string): void => { if (k.length > 0) m[k] = v; });
  return m;
}

/** 用 bytes=0-0 探测资源总大小；上游不支持 Range 时返回 0 */
export async function probePanTotal(url: string, headers: Map<string, string>): Promise<number> {
  const h: Record<string, string> = toHeaderRecord(headers);
  h['Range'] = 'bytes=0-0';
  const client: http.HttpRequest = http.createHttp();
  try {
    const resp: http.HttpResponse = await client.request(url, {
      method: http.RequestMethod.GET,
      header: h,
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      usingCache: false,
      connectTimeout: CONNECT_TIMEOUT_MS,
      readTimeout: READ_TIMEOUT_MS
    });
    if (resp.responseCode !== 206) return 0;
    const cr: string = String(resp.header['content-range'] ?? resp.header['Content-Range'] ?? '');
    const slash: number = cr.lastIndexOf('/');
    if (slash < 0) return 0;
    const total: number = Number(cr.substring(slash + 1));
    return Number.isFinite(total) && total > 0 ? total : 0;
  } catch (_e) {
    return 0;
  } finally {
    try { client.destroy(); } catch (_e2) {}
  }
}

async function fetchBlock(url: string, headers: Map<string, string>,
  start: number, end: number): Promise<Uint8Array> {
  const h: Record<string, string> = toHeaderRecord(headers);
  h['Range'] = 'bytes=' + String(start) + '-' + String(end);
  const client: http.HttpRequest = http.createHttp();
  try {
    const resp: http.HttpResponse = await client.request(url, {
      method: http.RequestMethod.GET,
      header: h,
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      usingCache: false,
      connectTimeout: CONNECT_TIMEOUT_MS,
      readTimeout: READ_TIMEOUT_MS
    });
    if (resp.responseCode < 200 || resp.responseCode >= 300) {
      throw new Error('upstream HTTP ' + String(resp.responseCode));
    }
    return new Uint8Array(resp.result as ArrayBuffer);
  } finally {
    try { client.destroy(); } catch (_e) {}
  }
}

async function sendStatus(conn: socket.TCPSocketConnection, status: string): Promise<void> {
  const data: string = 'HTTP/1.1 ' + status + '\r\nContent-Length: 0\r\nConnection: close\r\n\r\n';
  await conn.send({ data: data } as socket.TCPSendOptions);
}

async function sendHeadAndBody(conn: socket.TCPSocketConnection,
  head: string, body: Uint8Array): Promise<void> {
  const headBytes: Uint8Array = encoder.encode(head);
  const buf: Uint8Array = new Uint8Array(headBytes.length + body.length);
  buf.set(headBytes, 0);
  buf.set(body, headBytes.length);
  await conn.send({ data: buf.buffer as ArrayBuffer } as socket.TCPSendOptions);
}

/**
 * 4 路并发 Range 流式输出：把 [start, end] 拆成 2MiB 块并发拉取、按序写回。
 * 首块（idx=0）就绪后才发响应头，避免头发出后上游失败导致客户端误判。
 */
export async function streamPanRange(
  conn: socket.TCPSocketConnection,
  targetUrl: string,
  headers: Map<string, string>,
  reqRange: string,
  total: number,
  allowCors: boolean
): Promise<StreamResult> {
  let resolvedTotal: number = total;
  if (resolvedTotal <= 0) {
    resolvedTotal = await probePanTotal(targetUrl, headers);
    if (resolvedTotal <= 0) return { total: 0, fallback: true, sentBytes: 0 };
  }
  const parsed: ParsedRange = parseHttpRange(reqRange, resolvedTotal);
  const start: number = parsed.start;
  const end: number = parsed.end;
  const length: number = end - start + 1;
  const isRange: boolean = parsed.isRange || start > 0 || end < resolvedTotal - 1;
  const ct: string = 'application/octet-stream';
  const cr: string = isRange
    ? 'bytes ' + String(start) + '-' + String(end) + '/' + String(resolvedTotal) : '';
  const head: string = buildHeader(isRange ? 206 : 200, ct, length, cr, allowCors);
  const blockCount: number = Math.ceil(length / BLOCK_SIZE);

  const ready: Map<number, Uint8Array> = new Map<number, Uint8Array>();
  let nextFetch: number = 0;
  let nextSend: number = 0;
  let aborted: boolean = false;
  let upstreamFailed: boolean = false;
  let sending: boolean = false;
  let sentBytes: number = 0;

  const drain = async (): Promise<void> => {
    if (sending) return;
    sending = true;
    try {
      while (!aborted && ready.has(nextSend)) {
        const data: Uint8Array = ready.get(nextSend) as Uint8Array;
        ready.delete(nextSend);
        try {
          if (nextSend === 0) {
            await sendHeadAndBody(conn, head, data);
            sentBytes += head.length + data.length;
          } else {
            await conn.send({ data: data.buffer as ArrayBuffer } as socket.TCPSendOptions);
            sentBytes += data.length;
          }
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'send failed at block %{public}d: %{public}s',
            nextSend, String(e));
          aborted = true;
          break;
        }
        nextSend++;
      }
    } finally {
      sending = false;
    }
  };

  const worker = async (): Promise<void> => {
    while (!aborted && !upstreamFailed) {
      while (!aborted && nextFetch - nextSend >= MAX_PENDING_BLOCKS) {
        await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 20); });
      }
      if (aborted || upstreamFailed) break;
      const idx: number = nextFetch++;
      if (idx >= blockCount) break;
      const s: number = start + idx * BLOCK_SIZE;
      const e: number = Math.min(end, s + BLOCK_SIZE - 1);
      try {
        const bytes: Uint8Array = await fetchBlock(targetUrl, headers, s, e);
        if (bytes.length === 0) { upstreamFailed = true; break; }
        ready.set(idx, bytes);
        await drain();
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'fetch block %{public}d failed: %{public}s', idx, String(e));
        upstreamFailed = true;
        break;
      }
    }
  };

  const workers: Promise<void>[] = [];
  for (let i: number = 0; i < BOOST_CONCURRENCY; i++) workers.push(worker());
  await Promise.all(workers);
  await drain();
  hilog.info(DOMAIN, TAG,
    'stream range=%{public}s-%{public}s/%{public}d blocks=%{public}d sent=%{public}d fallback=%{public}s',
    String(start), String(end), resolvedTotal, blockCount, sentBytes,
    String(upstreamFailed && sentBytes === 0));
  return {
    total: resolvedTotal,
    fallback: upstreamFailed && sentBytes === 0,
    sentBytes: sentBytes
  };
}

/** :mpv 进程专用的并发预取代理（端口 9981，与 9979 完全隔离） */
export class PanBoostProxy {
  private server: socket.TCPSocketServer | null = null;
  private running: boolean = false;
  private entries: Map<string, BoostEntry> = new Map<string, BoostEntry>();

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
            try { raw = bytesToLatin1(new Uint8Array(info.message as ArrayBuffer)); }
            catch (_e) { raw = ''; }
          }
          this.handleRequest(conn, raw).catch((e: Error): void => {
            hilog.warn(DOMAIN, TAG, 'handle failed: %{public}s', e.message);
            try { conn.close(); } catch (_e2) {}
          });
        });
        conn.on('error', () => { try { conn.close(); } catch (_e) {} });
      });
      await this.server.listen({ address: HOST, port: BOOST_PORT });
      this.running = true;
      hilog.info(DOMAIN, TAG, 'boost proxy listening on %{public}s:%{public}d', HOST, BOOST_PORT);
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'start failed: %{public}s', String(e));
      this.server = null;
      return false;
    }
  }

  async stop(): Promise<void> {
    try { if (this.server !== null) await this.server.close(); } catch (_e) {}
    this.server = null;
    this.running = false;
    this.entries.clear();
  }

  /** 注册网盘直链，返回仅含随机 id 的本地 URL */
  register(url: string, headers: Map<string, string>): string {
    this.cleanup();
    const id: string = randomEntryId();
    this.entries.set(id, {
      url: url,
      headers: headers,
      total: 0,
      expiresAt: Date.now() + ENTRY_TTL_MS
    });
    return 'http://' + HOST + ':' + BOOST_PORT + '/boost?id=' + id;
  }

  private cleanup(): void {
    const now: number = Date.now();
    const expired: string[] = [];
    this.entries.forEach((_v: BoostEntry, k: string): void => {
      const e: BoostEntry | undefined = this.entries.get(k);
      if (e !== undefined && e.expiresAt < now) expired.push(k);
    });
    for (const k of expired) this.entries.delete(k);
  }

  private async handleRequest(conn: socket.TCPSocketConnection, raw: string): Promise<void> {
    try {
      const line: string = raw.split('\r\n')[0];
      const parts: string[] = line.split(' ');
      const path: string = parts.length >= 2 ? parts[1] : '/';
      if (!path.startsWith('/boost')) {
        await sendStatus(conn, '404 Not Found');
        return;
      }
      if (!isBoostOriginAllowed(raw)) {
        await sendStatus(conn, '403 Forbidden');
        return;
      }
      const id: string = queryParam(path, 'id');
      this.cleanup();
      const entry: BoostEntry | undefined = this.entries.get(id);
      if (entry === undefined) {
        await sendStatus(conn, '404 Not Found');
        return;
      }
      const reqRange: string = headerValue(raw, 'range');
      const res: StreamResult = await streamPanRange(conn, entry.url, entry.headers,
        reqRange, entry.total, false);
      if (res.total > 0) entry.total = res.total;
      if (res.fallback && res.sentBytes === 0) {
        // 并发预取在首块前失败：回退单连接顺序透传
        const h: Record<string, string> = toHeaderRecord(entry.headers);
        if (reqRange.length > 0) h['Range'] = reqRange;
        const client: http.HttpRequest = http.createHttp();
        try {
          const resp: http.HttpResponse = await client.request(entry.url, {
            method: http.RequestMethod.GET,
            header: h,
            expectDataType: http.HttpDataType.ARRAY_BUFFER,
            usingCache: false,
            connectTimeout: CONNECT_TIMEOUT_MS,
            readTimeout: READ_TIMEOUT_MS
          });
          if (resp.responseCode < 200 || resp.responseCode >= 300) {
            throw new Error('upstream ' + String(resp.responseCode));
          }
          const ct: string = String(resp.header['content-type'] ?? resp.header['Content-Type']
            ?? 'application/octet-stream');
          const cr: string = String(resp.header['content-range'] ?? resp.header['Content-Range'] ?? '');
          const body: Uint8Array = new Uint8Array(resp.result as ArrayBuffer);
          const head: string = buildHeader(resp.responseCode === 206 ? 206 : 200,
            ct, body.length, cr, false);
          await sendHeadAndBody(conn, head, body);
        } finally {
          try { client.destroy(); } catch (_e2) {}
        }
      }
    } finally {
      try { conn.close(); } catch (_e) {}
    }
  }
}

let instance: PanBoostProxy | null = null;
export function getPanBoostProxy(): PanBoostProxy {
  if (instance === null) instance = new PanBoostProxy();
  return instance;
}
