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
import jvm from 'libjvm_napi.so';
import { BiliConfig } from '../utils/BiliConfig';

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

function httpHeader(status: number, contentType: string, len: number, location: string, contentRange: string): string {
  const reason: string = status === 200 ? 'OK' : status === 302 ? 'Found' : status === 404 ? 'Not Found' : 'Error';
  let h: string = 'HTTP/1.1 ' + status + ' ' + reason + '\r\n';
  h += 'Content-Type: ' + contentType + '\r\n';
  h += 'Content-Length: ' + len + '\r\n';
  if (location.length > 0) h += 'Location: ' + location + '\r\n';
  if (contentRange.length > 0) h += 'Content-Range: ' + contentRange + '\r\n';
  h += 'Accept-Ranges: bytes\r\n';
  h += 'Access-Control-Allow-Origin: *\r\n';
  h += 'Cache-Control: no-cache\r\n';
  h += 'Connection: close\r\n\r\n';
  return h;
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
            try { raw = String.fromCharCode(...new Uint8Array(info.message as ArrayBuffer)); } catch (_) { raw = ''; }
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
      if (!path.startsWith('/proxy')) {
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
      // 解析播放器请求头里的 Range（DASH 分片必须转发，否则 B站返回整个 52MB 文件导致失败）
      let reqRange: string = '';
      for (const line of raw.split('\r\n')) {
        const ci: number = line.indexOf(':');
        if (ci > 0 && line.substring(0, ci).toLowerCase() === 'range') {
          reqRange = line.substring(ci + 1).trim();
        }
      }
      // 分片转发：MPD 里的 BaseURL 被改写成 /proxy?url=<encoded>，
      // 这里带 B站 Referer/UA/Cookie 请求真实分片（AVPlayer 自己请求 m4s 会 403）
      const segUrl: string = params['url'] ?? '';
      if (segUrl.length > 0) {
        await this.forwardSegment(conn, segUrl, reqRange, params['ct'] ?? '');
        return;
      }
      const siteKey: string = params['siteKey'] ?? '';
      const jarPath: string = siteJars.get(siteKey) ?? '';
      const paramsJson: string = JSON.stringify(params);
      let ret: string = '';
      try {
        ret = jvm.callProxy(jarPath, paramsJson);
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
      let body: Uint8Array = b64.length > 0 ? new util.Base64Helper().decodeSync(b64) : new Uint8Array(0);
      // DASH MPD：把分片直链改写成走本地代理，由代理带 header 转发，避免 AVPlayer 拉 m4s 403
      if (body.length > 0 && (contentType.indexOf('dash+xml') >= 0 || contentType.indexOf('mpd') >= 0)) {
        try {
          let mpd: string = new util.TextDecoder().decodeToString(body);
          // B站 MPD 的 AdaptationSet 只有 <ContentComponent contentType="video"/> 子元素，
          // 没有 contentType/mimeType 属性；AVPlayer DASH 解析器认不出视频轨（hasVid=0 → CONTAINER_ERR）
          mpd = mpd.replace(/<AdaptationSet>\s*<ContentComponent contentType="(video|audio)"\s*\/>/g,
            (m: string, kind: string): string =>
              '<AdaptationSet contentType="' + kind + '" mimeType="' + kind + '/mp4">' +
              '<ContentComponent contentType="' + kind + '"/>');
          // B站 MPD 把 3 档音频各拆成一个独立 AdaptationSet（每套只 1 个 Representation），
          // 规范做法是 1 个 AdaptationSet 放 3 个 Representation；多余音频 AdaptationSet 会让
          // AVPlayer DASH 解析器轨识别混乱（hasVid=0）。这里先只保留第一个音频 AdaptationSet。
          let audioSeen: boolean = false;
          mpd = mpd.replace(/<AdaptationSet contentType="audio"[\s\S]*?<\/AdaptationSet>/g,
            (m: string): string => {
              if (!audioSeen) { audioSeen = true; return m; }
              return '';
            });
          const localBase: string = 'http://127.0.0.1:' + PORT + '/proxy?url=';
          // 按 Representation 分组改写 BaseURL，并把 mimeType 作为 &ct= 带给分片代理
          // （B站分片返回 application/octet-stream，AVPlayer 据此无法识别容器 → CONTAINER_ERR）
          mpd = mpd.replace(/<Representation\b[^>]*>[\s\S]*?<\/Representation>/g,
            (rep: string): string => {
              const mm: RegExpExecArray | null = /mimeType="([^"]+)"/.exec(rep);
              const mime: string = mm !== null ? mm[1] : 'video/mp4';
              return rep.replace(/<BaseURL>([\s\S]*?)<\/BaseURL>/g,
                (_m: string, raw: string): string => {
                  const real: string = raw.replace(/&amp;/g, '&');
                  return '<BaseURL>' + localBase + encodeURIComponent(real) + '&amp;ct=' + encodeURIComponent(mime) + '</BaseURL>';
                });
            });
          body = new util.TextEncoder().encodeInto(mpd);
          hilog.info(DOMAIN, TAG, 'mpd BaseURL rewritten to local proxy');
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'mpd rewrite failed: %{public}s', String(e));
        }
      }
      hilog.info(DOMAIN, TAG, 'proxy do=%{public}s status=%{public}d ct=%{public}s len=%{public}d',
        params['do'] ?? '', status, contentType, body.length);
      const head: string = httpHeader(status, contentType, body.length, location, '');
      if (body.length === 0) {
        await this.sendText(conn, head);
      } else {
        // 头 + 二进制 body 拼到一个 ArrayBuffer 一次发出，避免多次 send 乱序
        const headBytes: Uint8Array = new util.TextEncoder().encode(head);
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

  /** 带 B站 header 请求真实分片（m4s），二进制透传给 AVPlayer */
  private async forwardSegment(conn: socket.TCPSocketConnection, targetUrl: string, reqRange: string, ctHint: string): Promise<void> {
    try {
      const cookie: string = await BiliConfig.get();
      const header: Record<string, string> = {
        'Referer': 'https://www.bilibili.com',
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'
      };
      if (cookie.length > 0) header['Cookie'] = cookie;
      if (reqRange.length > 0) header['Range'] = reqRange;
      const client = http.createHttp();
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
      hilog.info(DOMAIN, TAG, 'segment %{public}d ct=%{public}s len=%{public}d req=[%{public}s] cr=[%{public}s]',
        resp.responseCode, ct, body.length, reqRange, cr);
      const head: string = httpHeader(resp.responseCode === 200 ? 200 : resp.responseCode, ct, body.length, '', cr);
      const headBytes: Uint8Array = new util.TextEncoder().encode(head);
      const buf: Uint8Array = new Uint8Array(headBytes.length + body.length);
      buf.set(headBytes, 0);
      buf.set(body, headBytes.length);
      try { await conn.send({ data: buf.buffer as ArrayBuffer } as socket.TCPSendOptions); }
      catch (e) { hilog.warn(DOMAIN, TAG, 'segment send failed: %{public}s', String(e)); }
      try { conn.close(); } catch (_) {}
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'segment forward failed url=%{public}s err=%{public}s', targetUrl.substring(0, Math.min(120, targetUrl.length)), JSON.stringify(e));
      await this.sendText(conn, httpHeader(502, 'text/plain', 2, '', '') + 'SEG');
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
