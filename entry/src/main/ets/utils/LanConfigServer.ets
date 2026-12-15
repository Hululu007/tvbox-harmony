/**
 * LanConfigServer — 局域网配置推送服务
 * 借鉴 FusionTV-KitKat 的 :9978 网页配置方案：
 * 电视开一个本地 TCP server，手机同网段扫码/打开网页填接口地址，推送到电视输入框。
 *
 * 零第三方依赖：用 @ohos.net.socket TCPSocketServer 实现最小 HTTP/1.1 响应。
 */
import { socket } from '@kit.NetworkKit';
import { connection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = 'LanConfigServer';
const DOMAIN = 0x0001;
const PORT = 9978;

/** 配置推送回调 */
export type ConfigPushHandler = (url: string) => void;

/** 本机局域网 IP（取 wifi 连接的第一个 IPv4） */
export async function getLanIp(): Promise<string> {
  try {
    const netHandle: connection.NetHandle = connection.getDefaultNetSync();
    const props: connection.ConnectionProperties = connection.getConnectionPropertiesSync(netHandle);
    if (props && props.linkAddresses) {
      for (const link of props.linkAddresses) {
        const addr: string = link.address.address;
        if (addr && addr.indexOf('.') > 0 && addr.indexOf(':') < 0) {
          return addr;
        }
      }
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'getLanIp failed: %{public}s', JSON.stringify(e));
  }
  return '';
}

/** HTML 配置页（手机浏览器打开） */
function configPage(): string {
  return `<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>鸿视·配置</title>
<style>
body{font-family:system-ui,-apple-system,sans-serif;background:#0f1420;color:#e8ecf4;margin:0;padding:24px}
h1{font-size:20px;color:#4fc3f7}label{display:block;margin:18px 0 6px;font-size:14px;color:#9fb3c8}
input{width:100%;box-sizing:border-box;padding:12px;border-radius:8px;border:1px solid #2a3852;background:#1a2233;color:#fff;font-size:15px}
button{width:100%;margin-top:20px;padding:13px;border:0;border-radius:8px;background:#1976d2;color:#fff;font-size:16px}
.tip{margin-top:14px;font-size:12px;color:#6b7f99;line-height:1.6}
#msg{margin-top:12px;font-size:14px;color:#66bb6a;min-height:20px}
</style></head><body>
<h1>鸿视 · 接口配置</h1>
<label>名称（可选）</label><input id="name" placeholder="例如：我的订阅">
<label>完整接口地址</label><input id="url" placeholder="https://.../config.json">
<button onclick="push()">推送到电视</button>
<div id="msg"></div>
<div class="tip">填好后点"推送到电视"，电视上的输入框会自动填入地址，再在电视上点确定即可。<br>本网页只在电视本地运行，地址不会外传。</div>
<script>
function push(){
  var u=document.getElementById('url').value.trim();
  if(!u){document.getElementById('msg').textContent='请先填写接口地址';return;}
  fetch('/push?url='+encodeURIComponent(u))
    .then(function(r){return r.text()})
    .then(function(t){document.getElementById('msg').textContent='已推送，请在电视上确认';})
    .catch(function(e){document.getElementById('msg').textContent='推送失败: '+e.message;});
}
</script></body></html>`;
}

/** 简易 HTTP 响应 */
function httpResponse(status: number, contentType: string, body: string): string {
  const reason: string = status === 200 ? 'OK' : status === 404 ? 'Not Found' : 'Bad Request';
  return `HTTP/1.1 ${status} ${reason}\r\nContent-Type: ${contentType}; charset=utf-8\r\nContent-Length: ${byteLen(body)}\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\n\r\n${body}`;
}
function byteLen(s: string): number {
  let n: number = 0;
  for (let i: number = 0; i < s.length; i++) {
    const c: number = s.charCodeAt(i);
    n += c < 0x80 ? 1 : c < 0x800 ? 2 : c < 0xd800 || c > 0xdfff ? 3 : 4;
  }
  return n;
}
/** 手写 query 参数解析（ArkTS 无 URLSearchParams） */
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

export class LanConfigServer {
  private server: socket.TCPSocketServer | null = null;
  private clients: Map<number, socket.TCPSocketConnection> = new Map();
  private nextId: number = 1;
  private handler: ConfigPushHandler;
  private running: boolean = false;

  constructor(handler: ConfigPushHandler) {
    this.handler = handler;
  }

  isRunning(): boolean { return this.running; }

  /** 启动 :9978 监听 0.0.0.0 */
  async start(): Promise<boolean> {
    if (this.running) return true;
    try {
      this.server = socket.constructTCPSocketServerInstance();
      this.server.on('connect', (conn: socket.TCPSocketConnection) => {
        const id: number = this.nextId++;
        this.clients.set(id, conn);
        conn.on('message', (info: socket.SocketMessageInfo) => {
          let raw: string = '';
          if (typeof info.message === 'string') raw = info.message as string;
          else if (info.message instanceof ArrayBuffer) {
            try { raw = String.fromCharCode(...new Uint8Array(info.message as ArrayBuffer)); } catch (_) { raw = ''; }
          }
          this.handleRequest(id, conn, raw);
        });
        conn.on('close', () => { this.clients.delete(id); });
        conn.on('error', () => { this.clients.delete(id); });
      });
      await this.server.listen({ address: '0.0.0.0', port: PORT });
      this.running = true;
      hilog.info(DOMAIN, TAG, 'listening on 0.0.0.0:%{public}d', PORT);
      return true;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'start failed: %{public}s', JSON.stringify(e));
      this.server = null;
      return false;
    }
  }

  /** 停止并释放 */
  async stop(): Promise<void> {
    if (!this.running) return;
    this.clients.forEach((c: socket.TCPSocketConnection) => { try { c.close(); } catch (_) {} });
    this.clients.clear();
    try { if (this.server) await this.server.close(); } catch (_) {}
    this.server = null;
    this.running = false;
  }

  private async handleRequest(id: number, conn: socket.TCPSocketConnection, raw: string): Promise<void> {
    try {
      const line: string = raw.split('\r\n')[0];
      const parts: string[] = line.split(' ');
      const path: string = parts.length >= 2 ? parts[1] : '/';
      if (path.startsWith('/push?')) {
        const url: string = queryParam(path, 'url');
        if (url.length > 0) {
          this.handler(url);
          await this.send(conn, httpResponse(200, 'text/plain', 'OK'));
        } else {
          await this.send(conn, httpResponse(400, 'text/plain', 'missing url'));
        }
      } else if (path === '/' || path.startsWith('/?')) {
        await this.send(conn, httpResponse(200, 'text/html', configPage()));
      } else {
        await this.send(conn, httpResponse(404, 'text/plain', 'Not Found'));
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'handle request: %{public}s', JSON.stringify(e));
    }
    try { conn.close(); } catch (_) {}
    this.clients.delete(id);
  }

  private async send(conn: socket.TCPSocketConnection, data: string): Promise<void> {
    try { await conn.send({ data: data } as socket.TCPSendOptions); } catch (e) { hilog.warn(DOMAIN, TAG, 'send: %{public}s', JSON.stringify(e)); }
  }
}
