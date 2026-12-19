/**
 * 许可声明：本文件依据公开 HTTP 接口协议独立实现，未复制 AGPL-3.0 / CC BY-NC-SA 项目源码。
 * 详见仓库 THIRD-PARTY-NOTICES.md §8「新增网盘接口实现依据」。
 */
/**
 * WopanClient - 联通云盘（wocloud / 沃盘）分享链接解析
 * 分享接口走 clientSecret 匿名加密（AES-128-CBC + 固定 IV），
 * 直链 GetDownloadUrlV2 需要登录 accessToken。
 */
import { PanClient, PanResolveResult, singleResolveResult, emptyResolveResult } from './PanTypes';
import { PanConfig, PanCredential } from '../../utils/PanConfig';
import { panRequest, panPostJson, getRespHeader, PanHttpResponse } from './PanHttp';
import { aesCBCEncryptBase64, aesCBCDecryptBase64, md5 } from '../../util/AESUtil';

const BASE_API: string = 'https://panservice.mail.wo.cn';
const AES_IV: string = 'wNSOYIB1k1DjY5lA';
const CLIENT_SECRET: string = 'XFmi9GS2hzk98jGX';
const SHARE_CLIENT_ID: string = '1001000210';
const APP_VERSION: string = '2.8.13';
const WEB_UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

interface WopanAuth {
  accessToken: string;
  refreshToken: string;
  cookie: string;
}

interface WopanResult {
  code: string;
  desc: string;
  data: Record<string, Object> | null;
  arrayData: Object[] | null;
}

interface WopanShare {
  shareId: string;
  shareCode: string;
  clientId: string;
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

function parseWopanCredential(raw: string): WopanAuth {
  const s: string = raw.trim();
  const out: WopanAuth = { 'accessToken': '', 'refreshToken': '', 'cookie': '' };
  if (s.length === 0) return out;
  if (s.startsWith('{')) {
    try {
      const obj = JSON.parse(s) as Record<string, Object>;
      out.accessToken = firstText(obj, ['accessToken', 'access_token', 'token', 'WoCloud-Web-Token']);
      out.refreshToken = firstText(obj, ['refreshToken', 'refresh_token']);
      out.cookie = firstText(obj, ['cookie', 'Cookie']);
      if (out.accessToken.length > 0 || out.cookie.length > 0) return out;
    } catch (_e) {}
  }
  const parts: string[] = s.split(';');
  for (let i: number = 0; i < parts.length; i++) {
    const kv: string = parts[i].trim();
    const eq: number = kv.indexOf('=');
    if (eq <= 0) continue;
    const k: string = kv.substring(0, eq).trim();
    const v: string = kv.substring(eq + 1).trim();
    if (k === 'WoCloud-Web-Token' || k === 'accessToken' || k === 'access_token' || k === 'accesstoken' || k === 'Access-Token' || k === 'X-YP-Access-Token') {
      if (out.accessToken.length === 0) out.accessToken = v;
    } else if (k === 'WoCloud-Web-Refresh-Token' || k === 'refreshToken' || k === 'refresh_token') {
      if (out.refreshToken.length === 0) out.refreshToken = v;
    }
  }
  if (out.accessToken.length > 0) {
    out.cookie = s;
    return out;
  }
  if (s.indexOf('=') < 0 && s.indexOf(';') < 0) {
    out.accessToken = s;
  } else {
    out.cookie = s;
  }
  return out;
}

function isVideoName(name: string): boolean {
  const lower: string = name.toLowerCase();
  const exts: string[] = ['.mp4', '.mkv', '.m3u8', '.avi', '.mov', '.flv', '.ts', '.webm', '.rmvb', '.wmv', '.m4v'];
  for (let i: number = 0; i < exts.length; i++) {
    if (lower.endsWith(exts[i])) return true;
  }
  return false;
}

export class WopanClient implements PanClient {
  match(rawUrl: string): boolean {
    if (rawUrl.length === 0) return false;
    const lower: string = rawUrl.toLowerCase();
    return lower.startsWith('wopan://') || lower.startsWith('wo://') || lower.includes('pan.wo.cn/s/');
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

  private async resolveShareLink(rawUrl: string, extraCode: string): Promise<WopanShare> {
    const lower: string = rawUrl.toLowerCase();
    if (lower.startsWith('wopan://') || lower.startsWith('wo://')) {
      const schemeLen: number = lower.startsWith('wopan://') ? 8 : 5;
      const rest: string = rawUrl.substring(schemeLen);
      const q: number = rest.indexOf('?');
      const shareId: string = q >= 0 ? rest.substring(0, q) : rest;
      const shareCode: string = extraCode.length > 0 ? extraCode : (q >= 0 ? this.queryValue(rest.substring(q + 1), ['code', 'pwd', 'shareCode']) : '');
      return { 'shareId': shareId, 'shareCode': shareCode, 'clientId': SHARE_CLIENT_ID };
    }
    const idx: number = lower.indexOf('/s/');
    if (idx < 0) throw new Error('无法识别联通云盘分享链接：' + rawUrl);
    const rest: string = rawUrl.substring(idx + 3);
    const q: number = rest.indexOf('?');
    const shortCode: string = q >= 0 ? rest.substring(0, q) : rest;
    let shareCode: string = extraCode;
    if (shareCode.length === 0 && q >= 0) {
      shareCode = this.queryValue(rest.substring(q + 1), ['code', 'pwd', 'shareCode']);
    }
    const url: string = 'https://pan.wo.cn/s/' + shortCode;
    const headers: Map<string, string> = new Map();
    headers.set('User-Agent', WEB_UA);
    headers.set('Accept', 'text/html,application/xhtml+xml,*/*');
    const resp: PanHttpResponse = await panRequest(url, { 'method': 'GET', 'headers': headers, 'noFollow': true });
    let location: string = getRespHeader(resp, 'location');
    if (location.length === 0 && resp.status >= 300 && resp.status < 400) location = getRespHeader(resp, 'Location');
    if (location.length === 0) {
      // 某些环境不会暴露 3xx Location，尝试直接查询参数里的 shareId
      const directShareId: string = this.queryValue(rest, ['shareId']);
      if (directShareId.length > 0) {
        return { 'shareId': directShareId, 'shareCode': shareCode, 'clientId': SHARE_CLIENT_ID };
      }
      throw new Error('联通分享短链解析失败（HTTP ' + resp.status + '）');
    }
    const loc: string = location;
    const qi: number = loc.indexOf('?');
    const query: string = qi >= 0 ? loc.substring(qi + 1) : '';
    const shareId: string = this.queryValue(query, ['shareId']);
    if (shareId.length === 0) throw new Error('联通分享链接缺少 shareId');
    if (shareCode.length === 0) shareCode = this.queryValue(query, ['shareCode', 'code']);
    const clientId: string = this.queryValue(query, ['clientId']);
    return { 'shareId': shareId, 'shareCode': shareCode, 'clientId': clientId.length > 0 ? clientId : SHARE_CLIENT_ID };
  }

  private async dispatch(action: string, params: Record<string, Object>, clientId: string, token: string, secretMode: boolean): Promise<WopanResult> {
    const channel: string = 'wohome';
    const resTime: number = Date.now();
    const reqSeq: number = Math.floor(Math.random() * 89999) + 100000;
    const sign: string = await md5(action + String(resTime) + String(reqSeq) + channel);
    const header: Record<string, Object> = {
      'key': action,
      'resTime': resTime,
      'reqSeq': reqSeq,
      'channel': channel,
      'sign': sign,
      'version': ''
    };
    const paramObj: Record<string, Object> = {};
    const keys: string[] = Object.keys(params);
    for (let i: number = 0; i < keys.length; i++) {
      paramObj[keys[i]] = params[keys[i]];
    }
    paramObj['clientId'] = clientId;
    const encKey: string = secretMode ? CLIENT_SECRET : token;
    if (encKey.length === 0) throw new Error('联通云盘未配置 accessToken');
    const encParam: string = await aesCBCEncryptBase64(JSON.stringify(paramObj), encKey, AES_IV);
    const bodyObj: Record<string, Object> = { 'param': encParam, 'secret': true };
    if (secretMode) {
      bodyObj['secretType'] = 'clientSecret';
      bodyObj['clientId'] = clientId;
    } else if (token.length > 0) {
      header['accessToken'] = token;
    }
    const payload: Record<string, Object> = { 'header': header, 'body': bodyObj };
    const headers: Map<string, string> = new Map();
    headers.set('Content-Type', 'application/json');
    headers.set('User-Agent', WEB_UA);
    headers.set('pc-version', APP_VERSION);
    headers.set('pc-os', 'mac');
    headers.set('Sys-Version', 'Android/10');
    headers.set('platform', '4');
    headers.set('Client-Id', clientId);
    if (!secretMode && token.length > 0) {
      headers.set('accesstoken', token);
      headers.set('Access-Token', token);
      headers.set('X-YP-Access-Token', token);
    }
    const resp: PanHttpResponse = await panPostJson(BASE_API + '/wohome/dispatcher', payload, headers);
    if (resp.status < 200 || resp.status >= 300) {
      throw new Error('HTTP ' + resp.status + ' ' + resp.body);
    }
    let obj: Record<string, Object>;
    try {
      obj = JSON.parse(resp.body) as Record<string, Object>;
    } catch (_e) {
      throw new Error('联通响应解析失败：' + resp.body);
    }
    const rspObj: Record<string, Object> | undefined = obj['RSP'] as Record<string, Object> | undefined;
    if (rspObj === undefined || rspObj === null) throw new Error('联通响应缺少 RSP：' + resp.body);
    const code: string = rspObj['RSP_CODE'] !== undefined ? String(rspObj['RSP_CODE']) : '';
    const desc: string = rspObj['RSP_DESC'] !== undefined ? String(rspObj['RSP_DESC']) : '';
    let rawData: Object | undefined = rspObj['DATA'];
    let data: Record<string, Object> | null = null;
    let arrayData: Object[] | null = null;
    if (typeof rawData === 'string' && (rawData as string).length > 0) {
      const encText: string = rawData as string;
      const candidates: string[] = [encKey, CLIENT_SECRET, token];
      for (let i: number = 0; i < candidates.length; i++) {
        if (candidates[i].length === 0) continue;
        try {
          const dec: string = await aesCBCDecryptBase64(encText, candidates[i], AES_IV);
          const parsed = JSON.parse(dec) as Object;
          rawData = parsed;
          break;
        } catch (_eDec) {}
      }
    }
    if (Array.isArray(rawData)) {
      arrayData = rawData as Object[];
    } else if (rawData !== undefined && rawData !== null && typeof rawData === 'object') {
      data = rawData as Record<string, Object>;
    }
    return { 'code': code, 'desc': desc, 'data': data, 'arrayData': arrayData };
  }

  private async getShareFile(resolved: WopanShare): Promise<Record<string, string>> {
    const params: Record<string, Object> = {
      'shareId': resolved.shareId,
      'shareCode': resolved.shareCode
    };
    const result: WopanResult = await this.dispatch('ShareFileDetail', params, resolved.clientId, '', true);
    if (result.code !== '0000') {
      throw new Error(result.desc.length > 0 ? result.desc : '读取分享文件失败（' + result.code + '）');
    }
    let arr: Object[] = [];
    if (result.arrayData !== null) arr = result.arrayData;
    else if (result.data !== null) {
      const list = result.data['list'] as Object[] | undefined;
      if (list !== undefined && list !== null) arr = list;
    }
    let fallback: Record<string, string> | null = null;
    for (let i: number = 0; i < arr.length; i++) {
      const it = arr[i] as Record<string, Object>;
      const fid: string = firstText(it, ['fid', 'id', 'fileId']);
      const name: string = firstText(it, ['fileName', 'name', 'filename']);
      const typeStr: string = firstText(it, ['type', 'fileType']);
      const isDir: boolean = typeStr === '0' || typeStr.toLowerCase() === 'dir' || typeStr.toLowerCase() === 'folder';
      if (fid.length === 0 || isDir) continue;
      const file: Record<string, string> = { 'fid': fid, 'name': name };
      if (isVideoName(name)) return file;
      if (fallback === null) fallback = file;
    }
    if (fallback !== null) return fallback;
    throw new Error('联通分享中未找到可播放文件（目录分享暂不支持）');
  }

  private async getDownloadUrl(fid: string, auth: WopanAuth, clientId: string): Promise<string> {
    if (auth.accessToken.length === 0) {
      throw new Error('联通云盘未配置：请在【设置】→【Cookie 配置】填入 accessToken');
    }
    const fidList: string[] = [fid];
    const params: Record<string, Object> = { 'type': '1', 'fidList': fidList };
    const result: WopanResult = await this.dispatch('GetDownloadUrlV2', params, clientId, auth.accessToken, false);
    if (result.code !== '0000') {
      throw new Error(result.desc.length > 0 ? result.desc : '获取下载地址失败（' + result.code + '）');
    }
    let url: string = '';
    if (result.data !== null) {
      const list = result.data['list'] as Object[] | undefined;
      if (list !== undefined && list !== null && list.length > 0) {
        const first = list[0] as Record<string, Object>;
        url = firstText(first, ['downloadUrl', 'url']);
      }
    }
    if (url.length === 0) throw new Error('未返回有效下载地址');
    return url;
  }

  async resolve(rawUrl: string): Promise<PanResolveResult> {
    try {
      const resolved: WopanShare = await this.resolveShareLink(rawUrl, '');
      const file: Record<string, string> = await this.getShareFile(resolved);
      const cred: PanCredential = await PanConfig.get('wopan');
      const auth: WopanAuth = parseWopanCredential(cred.cookie);
      const url: string = await this.getDownloadUrl(file['fid'], auth, resolved.clientId);
      const headers: Map<string, string> = new Map();
      headers.set('Referer', 'https://pan.wo.cn/');
      headers.set('User-Agent', cred.ua.length > 0 ? cred.ua : WEB_UA);
      return singleResolveResult(url, headers, file['name'].length > 0 ? file['name'] : '原画');
    } catch (e) {
      return emptyResolveResult('联通云盘解析失败：' + (e as Error).message);
    }
  }
}
