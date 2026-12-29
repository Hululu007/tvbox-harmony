/**
 * 许可声明：本文件依据公开 HTTP 接口协议独立实现，未复制 AGPL-3.0 / CC BY-NC-SA 项目源码。
 * 详见仓库 THIRD-PARTY-NOTICES.md §8「新增网盘接口实现依据」。
 */
/**
 * S115Client - 115 网盘直链解析
 * 支持：
 *   115://<pickCode>                个人文件直链
 *   https://115.com/s/<shareCode>   分享链接（分享者 UID 从 share/snap 获取）
 *   https://115cdn.com/s/... / 115rc.com/s/...
 */
import { PanClient, PanResolveResult, singleResolveResult, emptyResolveResult } from './PanTypes';
import { PanConfig, PanCredential } from '../../utils/PanConfig';
import { panRequest, PanHttpResponse } from './PanHttp';
import { applySetCookies } from './PanCookieSync';

const REFERER: string = 'https://115.com/';
const WEB_UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36';
const CLIENT_UA: string = 'Mozilla/5.0 115Browser/36.0.1';

interface S115File {
  fid: string;
  cid: string;
  name: string;
  size: number;
  isDir: boolean;
}

interface S115SharePage {
  files: S115File[];
  userId: string;
  total: number;
}

function firstText(obj: Record<string, Object>, keys: string[]): string {
  for (let i: number = 0; i < keys.length; i++) {
    const v: Object | undefined = obj[keys[i]];
    if (v !== undefined && v !== null) {
      const s: string = String(v).trim();
      if (s.length > 0 && s !== 'null' && s !== 'undefined') return s;
    }
  }
  return '';
}

function isVideoName(name: string): boolean {
  const lower: string = name.toLowerCase();
  const exts: string[] = ['.mp4', '.mkv', '.m3u8', '.avi', '.mov', '.flv', '.ts', '.webm', '.rmvb', '.wmv', '.m4v'];
  for (let i: number = 0; i < exts.length; i++) {
    if (lower.endsWith(exts[i])) return true;
  }
  return false;
}

export class S115Client implements PanClient {
  match(rawUrl: string): boolean {
    if (rawUrl.length === 0) return false;
    const lower: string = rawUrl.toLowerCase();
    return lower.startsWith('115://') || lower.includes('115.com/s/') || lower.includes('115cdn.com/s/') || lower.includes('115rc.com/s/');
  }

  async resolve(rawUrl: string): Promise<PanResolveResult> {
    const cred: PanCredential = await PanConfig.get('s115');
    if (cred.cookie.length === 0) {
      return emptyResolveResult('115 网盘未配置：请在【设置】→【Cookie 配置】填入 Cookie');
    }
    const lower: string = rawUrl.toLowerCase();
    if (lower.startsWith('115://')) {
      const pickCode: string = this.extractPickCode(rawUrl);
      if (pickCode.length === 0) {
        return emptyResolveResult('115 链接缺少 pickCode，无法直接换取直链：' + rawUrl);
      }
      try {
        const url: string = await this.getDownloadUrl(cred, pickCode);
        const headers: Map<string, string> = new Map();
        headers.set('Cookie', cred.cookie);
        headers.set('Referer', REFERER);
        headers.set('User-Agent', cred.ua.length > 0 ? cred.ua : CLIENT_UA);
        return singleResolveResult(url, headers, '原画');
      } catch (e) {
        return emptyResolveResult('115 换取直链失败：' + (e as Error).message);
      }
    }
    try {
      const shareCode: string = this.extractShareCode(rawUrl);
      const receiveCode: string = this.extractReceiveCode(rawUrl);
      if (shareCode.length === 0) return emptyResolveResult('115 分享链接缺少 share_code：' + rawUrl);
      const root: S115SharePage = await this.getSharePage(cred, shareCode, receiveCode, '0');
      const file: S115File | null = await this.findShareFile(cred, shareCode, receiveCode, root);
      if (file === null) return emptyResolveResult('115 分享中未找到可播放文件');
      const url: string = await this.getShareDownloadUrl(cred, shareCode, receiveCode, root.userId, file.fid);
      const headers: Map<string, string> = new Map();
      headers.set('Cookie', cred.cookie);
      headers.set('Referer', this.shareReferer(shareCode, receiveCode));
      headers.set('User-Agent', cred.ua.length > 0 ? cred.ua : CLIENT_UA);
      return singleResolveResult(url, headers, file.name.length > 0 ? file.name : '原画');
    } catch (e) {
      return emptyResolveResult('115 分享解析失败：' + (e as Error).message);
    }
  }

  private extractPickCode(rawUrl: string): string {
    if (rawUrl.toLowerCase().startsWith('115://')) {
      const rest: string = rawUrl.substring(6);
      const q: number = rest.indexOf('?');
      return q >= 0 ? rest.substring(0, q) : rest;
    }
    return '';
  }

  private extractShareCode(rawUrl: string): string {
    const lower: string = rawUrl.toLowerCase();
    const idx: number = lower.indexOf('/s/');
    if (idx >= 0) {
      const rest: string = rawUrl.substring(idx + 3);
      const end: number = rest.search(/[?#/]/);
      return end >= 0 ? rest.substring(0, end) : rest;
    }
    const cmd: RegExpMatchArray | null = rawUrl.match(/115(?:cdn|rc)?\.com\/(sw[A-Za-z0-9]+)-([A-Za-z0-9]+)/);
    if (cmd !== null && cmd.length > 1) return cmd[1];
    return '';
  }

  private extractReceiveCode(rawUrl: string): string {
    const cmd: RegExpMatchArray | null = rawUrl.match(/115(?:cdn|rc)?\.com\/(sw[A-Za-z0-9]+)-([A-Za-z0-9]+)/);
    if (cmd !== null && cmd.length > 2) return cmd[2];
    const q: number = rawUrl.indexOf('?');
    if (q < 0) return '';
    const parts: string[] = rawUrl.substring(q + 1).split('&');
    for (let i: number = 0; i < parts.length; i++) {
      const eq: number = parts[i].indexOf('=');
      if (eq <= 0) continue;
      const k: string = parts[i].substring(0, eq);
      if (k === 'password' || k === 'pwd' || k === 'receive_code') {
        try { return decodeURIComponent(parts[i].substring(eq + 1)); } catch (_e) { return parts[i].substring(eq + 1); }
      }
    }
    return '';
  }

  private shareReferer(shareCode: string, receiveCode: string): string {
    if (receiveCode.length === 0) return 'https://115cdn.com/s/' + shareCode;
    return 'https://115cdn.com/s/' + shareCode + '?password=' + receiveCode + '&';
  }

  private shareHeaders(cred: PanCredential, shareCode: string, receiveCode: string, clientUa: boolean): Map<string, string> {
    const headers: Map<string, string> = new Map();
    headers.set('User-Agent', cred.ua.length > 0 ? cred.ua : (clientUa ? CLIENT_UA : WEB_UA));
    headers.set('Accept', 'application/json, text/plain, */*');
    headers.set('X-Requested-With', 'XMLHttpRequest');
    headers.set('Referer', this.shareReferer(shareCode, receiveCode));
    headers.set('Cookie', cred.cookie);
    return headers;
  }

  private async getSharePage(cred: PanCredential, shareCode: string, receiveCode: string, cid: string): Promise<S115SharePage> {
    const url: string = 'https://webapi.115.com/share/snap?share_code=' + encodeURIComponent(shareCode)
      + '&receive_code=' + encodeURIComponent(receiveCode)
      + '&offset=0&limit=100&asc=0&cid=' + encodeURIComponent(cid) + '&format=json';
    const resp: PanHttpResponse = await panRequest(url, { 'method': 'GET', 'headers': this.shareHeaders(cred, shareCode, receiveCode, false) });
    await applySetCookies(cred, resp);
    if (resp.status < 200 || resp.status >= 300) throw new Error('HTTP ' + resp.status + ' ' + resp.body);
    let obj: Record<string, Object>;
    try { obj = JSON.parse(resp.body) as Record<string, Object>; } catch (_e) { throw new Error('响应解析失败：' + resp.body); }
    const state: Object | undefined = obj['state'];
    if (state === false || obj['errno'] !== undefined) {
      const errno: string = firstText(obj, ['errno']);
      if (errno.length > 0 && errno !== '0') {
        const msg: string = firstText(obj, ['error', 'msg', 'message']);
        throw new Error(msg.length > 0 ? msg : '115 错误 ' + errno);
      }
    }
    const data: Record<string, Object> | undefined = obj['data'] as Record<string, Object> | undefined;
    if (data === undefined || data === null) return { 'files': [], 'userId': '', 'total': 0 };
    const files: S115File[] = [];
    const list: Object[] | undefined = data['list'] as Object[] | undefined;
    if (list !== undefined && list !== null) {
      for (let i: number = 0; i < list.length; i++) {
        const it = list[i] as Record<string, Object>;
        const fid: string = firstText(it, ['fid']);
        const fc: string = firstText(it, ['fc']);
        const isDir: boolean = fc === '0' || (fid.length === 0 && firstText(it, ['cid']).length > 0);
        const id: string = isDir ? firstText(it, ['cid']) : fid;
        if (id.length === 0) continue;
        const sizeStr: string = firstText(it, ['s']);
        files.push({
          'fid': id,
          'cid': firstText(it, ['cid']),
          'name': firstText(it, ['n']),
          'size': sizeStr.length > 0 ? Number(sizeStr) : 0,
          'isDir': isDir
        });
      }
    }
    const userinfo: Record<string, Object> | undefined = data['userinfo'] as Record<string, Object> | undefined;
    const userId: string = userinfo !== undefined && userinfo !== null ? firstText(userinfo, ['user_id']) : '';
    const countStr: string = firstText(data, ['count']);
    return { 'files': files, 'userId': userId, 'total': countStr.length > 0 ? Number(countStr) : 0 };
  }

  private async findShareFile(cred: PanCredential, shareCode: string, receiveCode: string, root: S115SharePage): Promise<S115File | null> {
    const queueCid: string[] = ['0'];
    const queueDepth: number[] = [0];
    let head: number = 0;
    let visited: number = 0;
    let fallback: S115File | null = null;
    while (head < queueCid.length && visited < 200) {
      const cid: string = queueCid[head];
      const depth: number = queueDepth[head];
      head++;
      const page: S115SharePage = cid === '0' && head === 1 ? root : await this.getSharePage(cred, shareCode, receiveCode, cid);
      for (let i: number = 0; i < page.files.length; i++) {
        const f: S115File = page.files[i];
        visited++;
        if (f.isDir) {
          if (depth < 3) { queueCid.push(f.fid); queueDepth.push(depth + 1); }
        } else if (isVideoName(f.name)) {
          return f;
        } else if (fallback === null) {
          fallback = f;
        }
      }
    }
    return fallback;
  }

  private async getShareDownloadUrl(cred: PanCredential, shareCode: string, receiveCode: string, userId: string, fileId: string): Promise<string> {
    if (userId.length === 0) throw new Error('115 分享缺少分享者 user_id');
    let url: string = 'https://webapi.115.com/share/downurl?dl=1&user_id=' + encodeURIComponent(userId)
      + '&share_code=' + encodeURIComponent(shareCode) + '&file_id=' + encodeURIComponent(fileId);
    if (receiveCode.length > 0) url += '&receive_code=' + encodeURIComponent(receiveCode);
    const resp: PanHttpResponse = await panRequest(url, { 'method': 'GET', 'headers': this.shareHeaders(cred, shareCode, receiveCode, true) });
    await applySetCookies(cred, resp);
    if (resp.status < 200 || resp.status >= 300) throw new Error('HTTP ' + resp.status + ' ' + resp.body);
    let obj: Record<string, Object>;
    try { obj = JSON.parse(resp.body) as Record<string, Object>; } catch (_e) { throw new Error('响应解析失败：' + resp.body); }
    const state: Object | undefined = obj['state'];
    if (state === false) {
      const msg: string = firstText(obj, ['error', 'msg', 'message']);
      throw new Error(msg.length > 0 ? msg : '115 分享取链失败');
    }
    const data: Record<string, Object> | undefined = obj['data'] as Record<string, Object> | undefined;
    if (data === undefined || data === null) throw new Error('115 未返回下载数据');
    let fileUrl: string = firstText(data, ['file_url_302', 'file_url']);
    if (fileUrl.length === 0) {
      const u = data['url'] as Record<string, Object> | undefined;
      if (u !== undefined && u !== null) fileUrl = firstText(u, ['url']);
    }
    if (fileUrl.length === 0) throw new Error('115 未返回有效下载地址');
    return fileUrl;
  }

  private async getDownloadUrl(cred: PanCredential, pickCode: string): Promise<string> {
    const ts: number = Math.floor(Date.now() / 1000);
    const url: string = 'https://webapi.115.com/files/download?pickcode=' + encodeURIComponent(pickCode) + '&_=' + ts;
    const headers: Map<string, string> = new Map();
    headers.set('Cookie', cred.cookie);
    headers.set('Referer', REFERER);
    headers.set('User-Agent', cred.ua.length > 0 ? cred.ua : CLIENT_UA);
    const resp: PanHttpResponse = await panRequest(url, { 'method': 'GET', 'headers': headers });
    await applySetCookies(cred, resp);
    if (resp.status < 200 || resp.status >= 300) throw new Error('HTTP ' + resp.status + ' ' + resp.body);
    const obj: Record<string, Object> = JSON.parse(resp.body) as Record<string, Object>;
    if (obj['state'] === false) throw new Error(String(obj['msg'] ?? resp.body));
    const fileUrl = obj['file_url'];
    if (fileUrl !== undefined && fileUrl !== null) {
      const s: string = String(fileUrl);
      if (s.length > 0) return s;
    }
    const fileObj = obj['file_info'] as Record<string, Object> | undefined;
    if (fileObj !== undefined && fileObj !== null) {
      const u = fileObj['url'];
      if (u !== undefined && u !== null) {
        const s: string = String(u);
        if (s.length > 0) return s;
      }
    }
    throw new Error('response missing file_url: ' + resp.body);
  }
}
