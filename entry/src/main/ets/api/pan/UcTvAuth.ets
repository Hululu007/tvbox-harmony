/**
 * 许可声明：本文件依据公开 HTTP 接口协议独立实现，未复制 AGPL-3.0 / CC BY-NC-SA 项目源码。
 * 详见仓库 THIRD-PARTY-NOTICES.md §8「新增网盘接口实现依据」。
 */
/**
 * UcTvAuth - UC 网盘 TV Token 扫码授权
 * 流程：/oauth/authorize 获取二维码 -> 轮询 /oauth/code -> /ucdrive/token 换 access_token/refresh_token
 */
import { panRequest, PanHttpResponse } from './PanHttp';
import { md5, sha256Hex } from '../../util/AESUtil';

const API_BASE: string = 'https://open-api-drive.uc.cn';
const CODE_API_BASE: string = 'https://api.extscreen.com/ucdrive';
const CLIENT_ID: string = '5acf882d27b74502b7040b0c65519aa7';
const SIGN_KEY: string = 'l3srvtd7p42l0d0x1u8d7yc8ye9kki4d';
const APP_VER: string = '1.6.8';
const CHANNEL: string = 'UCTVOFFICIALWEB';
const USER_AGENT: string = 'Mozilla/5.0 (Linux; U; Android 13; zh-cn; M2004J7AC Build/UKQ1.231108.001) AppleWebKit/533.1 (KHTML, like Gecko) Mobile Safari/533.1';

export interface UcTvQrResult {
  qrData: string;
  queryToken: string;
  deviceId: string;
}

export interface UcTvTokenResult {
  accessToken: string;
  refreshToken: string;
  expiresIn: number;
}

interface UcSign {
  ts: string;
  reqId: string;
  headers: Map<string, string>;
}

function enc(v: string): string {
  return encodeURIComponent(v);
}

async function buildSign(method: string, pathname: string, deviceId: string): Promise<UcSign> {
  const ts: string = String(Date.now());
  const reqId: string = await md5(deviceId + ts);
  const xPanToken: string = await sha256Hex(method + '&' + pathname + '&' + ts + '&' + SIGN_KEY);
  const headers: Map<string, string> = new Map();
  headers.set('Accept', 'application/json, text/plain, */*');
  headers.set('User-Agent', USER_AGENT);
  headers.set('x-pan-tm', ts);
  headers.set('x-pan-token', xPanToken);
  headers.set('x-pan-client-id', CLIENT_ID);
  return { 'ts': ts, 'reqId': reqId, 'headers': headers };
}

function baseQuery(reqId: string, deviceId: string, extra: string): string {
  return 'req_id=' + enc(reqId)
    + '&access_token='
    + '&app_ver=' + enc(APP_VER)
    + '&device_id=' + enc(deviceId)
    + '&device_brand=Xiaomi'
    + '&platform=tv'
    + '&device_name=M2004J7AC'
    + '&device_model=M2004J7AC'
    + '&build_device=M2004J7AC'
    + '&build_product=M2004J7AC'
    + '&device_gpu=' + enc('Adreno (TM) 550')
    + '&activity_rect=' + enc('{}')
    + '&channel=' + enc(CHANNEL)
    + (extra.length > 0 ? '&' + extra : '');
}

export async function createUcTvQr(): Promise<UcTvQrResult> {
  const deviceId: string = await md5(String(Date.now()));
  const sign: UcSign = await buildSign('GET', '/oauth/authorize', deviceId);
  const extra: string = 'auth_type=code&client_id=' + enc(CLIENT_ID)
    + '&scope=netdisk&qrcode=1&qr_width=460&qr_height=460';
  const url: string = API_BASE + '/oauth/authorize?' + baseQuery(sign.reqId, deviceId, extra);
  const resp: PanHttpResponse = await panRequest(url, { 'method': 'GET', 'headers': sign.headers });
  let obj: Record<string, Object>;
  try {
    obj = JSON.parse(resp.body) as Record<string, Object>;
  } catch (_e) {
    throw new Error('获取二维码响应解析失败：' + resp.body);
  }
  const status: string = obj['status'] !== undefined ? String(obj['status']) : '';
  if (status !== '0') {
    const msg: string = obj['error_info'] !== undefined ? String(obj['error_info']) : ('状态 ' + status);
    throw new Error(msg);
  }
  const qrData: string = obj['qr_data'] !== undefined ? String(obj['qr_data']) : '';
  const queryToken: string = obj['query_token'] !== undefined ? String(obj['query_token']) : '';
  if (qrData.length === 0 || queryToken.length === 0) throw new Error('未获取到二维码数据');
  return { 'qrData': qrData, 'queryToken': queryToken, 'deviceId': deviceId };
}

/** 轮询扫码结果；未确认授权返回空串 */
export async function pollUcTvCode(deviceId: string, queryToken: string): Promise<string> {
  const sign: UcSign = await buildSign('GET', '/oauth/code', deviceId);
  const extra: string = 'client_id=' + enc(CLIENT_ID) + '&scope=netdisk&query_token=' + enc(queryToken);
  const url: string = API_BASE + '/oauth/code?' + baseQuery(sign.reqId, deviceId, extra);
  const resp: PanHttpResponse = await panRequest(url, { 'method': 'GET', 'headers': sign.headers });
  let obj: Record<string, Object>;
  try {
    obj = JSON.parse(resp.body) as Record<string, Object>;
  } catch (_e) {
    return '';
  }
  const code: string = obj['code'] !== undefined && obj['code'] !== null ? String(obj['code']) : '';
  if (code.length > 0) return code;
  const errno: string = obj['errno'] !== undefined ? String(obj['errno']) : '';
  if (errno === '11003' || errno === '11004' || errno === '11005') return '';
  const status: string = obj['status'] !== undefined ? String(obj['status']) : '';
  if (status === '-1' || errno.length > 0) {
    const msg: string = obj['error_info'] !== undefined ? String(obj['error_info']) : ('错误 ' + errno);
    throw new Error(msg);
  }
  return '';
}

async function postCodeApi(payload: Record<string, string>, deviceId: string): Promise<UcTvTokenResult> {
  const ts: string = String(Date.now());
  const reqId: string = await md5(deviceId + ts);
  const bodyObj: Record<string, Object> = {
    'req_id': reqId,
    'app_ver': APP_VER,
    'device_id': deviceId,
    'device_brand': 'Xiaomi',
    'platform': 'tv',
    'device_name': 'M2004J7AC',
    'device_model': 'M2004J7AC',
    'build_device': 'M2004J7AC',
    'build_product': 'M2004J7AC',
    'device_gpu': 'Adreno (TM) 550',
    'activity_rect': '{}',
    'channel': CHANNEL
  };
  const keys: string[] = Object.keys(payload);
  for (let i: number = 0; i < keys.length; i++) bodyObj[keys[i]] = payload[keys[i]];
  const headers: Map<string, string> = new Map();
  headers.set('Content-Type', 'application/json');
  headers.set('User-Agent', USER_AGENT);
  const resp: PanHttpResponse = await panRequest(CODE_API_BASE + '/token', {
    'method': 'POST',
    'body': JSON.stringify(bodyObj),
    'headers': headers
  });
  let obj: Record<string, Object>;
  try {
    obj = JSON.parse(resp.body) as Record<string, Object>;
  } catch (_e) {
    throw new Error('Token 响应解析失败：' + resp.body);
  }
  const codeVal: string = obj['code'] !== undefined ? String(obj['code']) : '';
  if (codeVal !== '200') {
    const msg: string = obj['message'] !== undefined ? String(obj['message']) : ('HTTP ' + resp.status + ' code=' + codeVal);
    throw new Error(msg);
  }
  const data: Record<string, Object> | undefined = obj['data'] as Record<string, Object> | undefined;
  if (data === undefined || data === null) throw new Error('Token 响应缺少 data');
  const accessToken: string = data['access_token'] !== undefined ? String(data['access_token']) : '';
  const refreshToken: string = data['refresh_token'] !== undefined ? String(data['refresh_token']) : '';
  const expStr: string = data['expires_in'] !== undefined ? String(data['expires_in']) : '0';
  const expiresIn: number = Number(expStr) > 0 ? Number(expStr) : 0;
  if (accessToken.length === 0) throw new Error('未返回 access_token');
  return { 'accessToken': accessToken, 'refreshToken': refreshToken, 'expiresIn': expiresIn };
}

export async function exchangeUcTvCode(code: string, deviceId: string): Promise<UcTvTokenResult> {
  return await postCodeApi({ 'code': code }, deviceId);
}

export async function refreshUcTvToken(refreshToken: string, deviceId: string): Promise<UcTvTokenResult> {
  return await postCodeApi({ 'refresh_token': refreshToken }, deviceId);
}
