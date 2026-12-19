/**
 * 许可声明：本文件依据公开 HTTP 接口协议独立实现，未复制 AGPL-3.0 / CC BY-NC-SA 项目源码。
 * 详见仓库 THIRD-PARTY-NOTICES.md §8「新增网盘接口实现依据」。
 */
/**
 * GuangYaClient - 光鸭云盘分享链接直链解析
 * 分享协议：get_share_access_token -> get_share_page_files_list -> get_share_download_url
 * 免登录分享可直接取链；分享者未开启免登录下载（code 207）需要登录/转存。
 */
import { PanClient, PanResolveResult, singleResolveResult, emptyResolveResult } from './PanTypes';
import { PanConfig, PanCredential } from '../../utils/PanConfig';
import { panPostJson, PanHttpResponse } from './PanHttp';

const API_BASE: string = 'https://api.guangyapan.com';
const WEB_SITE: string = 'https://www.guangyapan.com';
const WEB_UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

interface GyFile {
  fileId: string;
  fileName: string;
  resType: number;
  fileSize: number;
}

interface GyPage {
  list: GyFile[];
  nextCursor: string;
}

function randomHex(len: number): string {
  const chars: string = '0123456789abcdef';
  let out: string = '';
  for (let i: number = 0; i < len; i++) {
    out += chars.charAt(Math.floor(Math.random() * 16));
  }
  return out;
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

function parseGuangYaToken(raw: string): string {
  const s: string = raw.trim();
  if (s.length === 0) return '';
  if (s.startsWith('{')) {
    try {
      const obj = JSON.parse(s) as Record<string, Object>;
      const v: string = firstText(obj, ['accessToken', 'access_token', 'token', 'cookie']);
      if (v.length > 0) return v;
    } catch (_e) {}
  }
  if (s.indexOf('=') >= 0) {
    const parts: string[] = s.split(';');
    for (let i: number = 0; i < parts.length; i++) {
      const kv: string = parts[i].trim();
      const eq: number = kv.indexOf('=');
      if (eq <= 0) continue;
      const k: string = kv.substring(0, eq).trim();
      if (k === 'accessToken' || k === 'access_token' || k === 'gy_token' || k === 'token') {
        return kv.substring(eq + 1).trim();
      }
    }
    return '';
  }
  return s;
}

function isVideoName(name: string): boolean {
  const lower: string = name.toLowerCase();
  const exts: string[] = ['.mp4', '.mkv', '.m3u8', '.avi', '.mov', '.flv', '.ts', '.webm', '.rmvb', '.wmv', '.m4v'];
  for (let i: number = 0; i < exts.length; i++) {
    if (lower.endsWith(exts[i])) return true;
  }
  return false;
}

export class GuangYaClient implements PanClient {
  match(rawUrl: string): boolean {
    if (rawUrl.length === 0) return false;
    const lower: string = rawUrl.toLowerCase();
    return lower.startsWith('guangya://') || lower.startsWith('gy://') || lower.includes('guangyapan.com/s/');
  }

  private parseShare(rawUrl: string): Record<string, string> {
    let shareId: string = '';
    let code: string = '';
    const lower: string = rawUrl.toLowerCase();
    if (lower.startsWith('guangya://') || lower.startsWith('gy://')) {
      const schemeLen: number = lower.startsWith('guangya://') ? 10 : 5;
      const rest: string = rawUrl.substring(schemeLen);
      const q: number = rest.indexOf('?');
      shareId = q >= 0 ? rest.substring(0, q) : rest;
      if (q >= 0) code = this.queryValue(rest.substring(q + 1), ['pwd', 'code', 'share_pwd']);
    } else {
      const idx: number = lower.indexOf('/s/');
      if (idx >= 0) {
        const rest: string = rawUrl.substring(idx + 3);
        const q: number = rest.indexOf('?');
        shareId = q >= 0 ? rest.substring(0, q) : rest;
        if (q >= 0) code = this.queryValue(rest.substring(q + 1), ['pwd', 'code', 'share_pwd']);
      }
    }
    shareId = shareId.replace(/\/+$/, '');
    return { 'shareId': shareId, 'code': code };
  }

  private queryValue(query: string, names: string[]): string {
    const parts: string[] = query.split('&');
    for (let i: number = 0; i < parts.length; i++) {
      const eq: number = parts[i].indexOf('=');
      if (eq <= 0) continue;
      const k: string = parts[i].substring(0, eq);
      for (let j: number = 0; j < names.length; j++) {
        if (k === names[j]) {
          try { return decodeURIComponent(parts[i].substring(eq + 1)); } catch (_e) { return parts[i].substring(eq + 1); }
        }
      }
    }
    return '';
  }

  private async request(path: string, body: Record<string, Object>, token: string): Promise<Record<string, Object>> {
    const headers: Map<string, string> = new Map();
    headers.set('Accept', 'application/json, text/plain, */*');
    headers.set('User-Agent', WEB_UA);
    headers.set('Origin', WEB_SITE);
    headers.set('Referer', WEB_SITE + '/');
    headers.set('dt', '4');
    headers.set('did', randomHex(32));
    headers.set('traceparent', '00-' + randomHex(32) + '-' + randomHex(16) + '-01');
    if (token.length > 0) headers.set('Authorization', 'Bearer ' + token);
    const resp: PanHttpResponse = await panPostJson(API_BASE + path, body, headers);
    if (resp.status < 200 || resp.status >= 300) {
      throw new Error('HTTP ' + resp.status + ' ' + resp.body);
    }
    try {
      return JSON.parse(resp.body) as Record<string, Object>;
    } catch (_e) {
      throw new Error('光鸭响应解析失败：' + resp.body);
    }
  }

  private ensureOk(obj: Record<string, Object>, fallback: string): void {
    const success: Object | undefined = obj['success'];
    const code: string = obj['code'] !== undefined ? String(obj['code']) : '';
    if (success === false || (code.length > 0 && code !== '0')) {
      const msg: string = firstText(obj, ['msg', 'message', 'error_description']);
      throw new Error(msg.length > 0 ? msg : fallback + '（code ' + code + '）');
    }
  }

  private async getShareAccessToken(shareId: string, code: string): Promise<string> {
    const obj: Record<string, Object> = await this.request('/userres/v1/get_share_access_token', {
      'shareId': shareId,
      'code': code
    }, '');
    this.ensureOk(obj, '获取分享令牌失败');
    const data: Record<string, Object> | undefined = obj['data'] as Record<string, Object> | undefined;
    if (data === undefined || data === null) throw new Error('分享链接无效');
    const token: string = firstText(data, ['accessToken', 'access_token']);
    if (token.length === 0) throw new Error('分享链接无效（未返回 accessToken）');
    return token;
  }

  private async listShareFiles(shareToken: string, parentId: string, cursor: string): Promise<GyPage> {
    const body: Record<string, Object> = {
      'parentId': parentId,
      'pageSize': 100,
      'orderBy': 0,
      'sortType': 0,
      'accessToken': shareToken
    };
    if (cursor.length > 0) body['cursor'] = cursor;
    const obj: Record<string, Object> = await this.request('/userres/v1/get_share_page_files_list', body, '');
    this.ensureOk(obj, '读取分享目录失败');
    const data: Record<string, Object> | undefined = obj['data'] as Record<string, Object> | undefined;
    const out: GyFile[] = [];
    let nextCursor: string = '';
    if (data === undefined || data === null) return { 'list': out, 'nextCursor': nextCursor };
    let arr: Object[] | undefined = data['list'] as Object[] | undefined;
    if (arr === undefined || arr === null) arr = [];
    for (let i: number = 0; i < arr.length; i++) {
      const it = arr[i] as Record<string, Object>;
      const fileId: string = firstText(it, ['fileId', 'file_id', 'id']);
      const fileName: string = firstText(it, ['fileName', 'name', 'filename']);
      const resTypeStr: string = firstText(it, ['resType', 'type']);
      const resType: number = resTypeStr === '2' || resTypeStr === 'folder' || resTypeStr === 'dir' ? 2 : 1;
      const sizeStr: string = firstText(it, ['fileSize', 'size']);
      const size: number = sizeStr.length > 0 ? Number(sizeStr) : 0;
      if (fileId.length > 0) out.push({ 'fileId': fileId, 'fileName': fileName, 'resType': resType, 'fileSize': size });
    }
    nextCursor = firstText(data, ['cursor']);
    const hasMore: Object | undefined = data['hasMore'];
    if (hasMore === false) nextCursor = '';
    return { 'list': out, 'nextCursor': nextCursor };
  }

  private async findPlayableFile(shareToken: string): Promise<GyFile | null> {
    const queueParent: string[] = [''];
    const queueDepth: number[] = [0];
    let head: number = 0;
    let visited: number = 0;
    let fallback: GyFile | null = null;
    while (head < queueParent.length && visited < 300) {
      const parentId: string = queueParent[head];
      const depth: number = queueDepth[head];
      head++;
      let cursor: string = '';
      let pages: number = 0;
      while (pages < 5) {
        const page: GyPage = await this.listShareFiles(shareToken, parentId, cursor);
        for (let i: number = 0; i < page.list.length; i++) {
          const f: GyFile = page.list[i];
          visited++;
          if (f.resType === 1) {
            if (isVideoName(f.fileName)) return f;
            if (fallback === null) fallback = f;
          } else if (f.resType === 2 && depth < 4) {
            queueParent.push(f.fileId);
            queueDepth.push(depth + 1);
          }
        }
        if (page.nextCursor.length === 0) break;
        cursor = page.nextCursor;
        pages++;
      }
    }
    return fallback;
  }

  private async getShareDownloadUrl(fileId: string, shareToken: string): Promise<string> {
    const obj: Record<string, Object> = await this.request('/userres/v1/get_share_download_url', {
      'fileId': fileId,
      'accessToken': shareToken
    }, '');
    const code: string = obj['code'] !== undefined ? String(obj['code']) : '';
    if (code === '207') throw new Error('分享者未开启免登录下载，需要登录光鸭并转存后播放');
    this.ensureOk(obj, '获取下载地址失败');
    const data: Record<string, Object> | undefined = obj['data'] as Record<string, Object> | undefined;
    if (data === undefined || data === null) throw new Error('未返回下载地址');
    const url: string = firstText(data, ['signedURL', 'signedUrl', 'downloadUrl', 'download_url', 'url', 'cdnUrl']);
    if (url.length === 0) throw new Error('未返回有效下载地址');
    return url;
  }

  async resolve(rawUrl: string): Promise<PanResolveResult> {
    const parsed: Record<string, string> = this.parseShare(rawUrl);
    const shareId: string = parsed['shareId'];
    if (shareId.length === 0) return emptyResolveResult('光鸭分享链接缺少 shareId：' + rawUrl);
    try {
      const cred: PanCredential = await PanConfig.get('guangya');
      const accountToken: string = parseGuangYaToken(cred.cookie);
      const shareToken: string = await this.getShareAccessToken(shareId, parsed['code']);
      const file: GyFile | null = await this.findPlayableFile(shareToken);
      if (file === null) return emptyResolveResult('光鸭分享中未找到可播放文件');
      const url: string = await this.getShareDownloadUrl(file.fileId, shareToken);
      const headers: Map<string, string> = new Map();
      headers.set('Referer', WEB_SITE + '/');
      headers.set('User-Agent', cred.ua.length > 0 ? cred.ua : WEB_UA);
      if (accountToken.length > 0) headers.set('Authorization', 'Bearer ' + accountToken);
      return singleResolveResult(url, headers, file.fileName.length > 0 ? file.fileName : '原画');
    } catch (e) {
      return emptyResolveResult('光鸭解析失败：' + (e as Error).message);
    }
  }
}
