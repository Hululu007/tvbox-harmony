/**
 * 许可声明：本文件依据公开 HTTP 接口协议独立实现，未复制 AGPL-3.0 / CC BY-NC-SA 项目源码。
 * 详见仓库 THIRD-PARTY-NOTICES.md §8「新增网盘接口实现依据」。
 */
/**
 * QuarkClient - 夸克网盘 & UC 网盘直链解析
 * 二者接口几乎一致：pan.quark.cn 与 drive.uc.cn 只是域名不同。
 * UC 额外支持「TV Token」：填写 UC TV 版 access_token 后，
 * 可走 UC 转存 + open-api-drive.uc.cn TV 播放接口取直链（失败自动回退 Cookie 路径）。
 */
import { PanClient, PanResolveResult, singleResolveResult, emptyResolveResult } from './PanTypes';
import { PanConfig, PanCredential, PanKind } from '../../utils/PanConfig';
import { panRequest, panPostJson, PanHttpResponse } from './PanHttp';
import { md5, sha256Hex } from '../../util/AESUtil';
import { refreshUcTvToken, UcTvTokenResult } from './UcTvAuth';
import { applySetCookies } from './PanCookieSync';

const REFERER_QUARK: string = 'https://pan.quark.cn/';
const REFERER_UC: string = 'https://drive.uc.cn/';
const UA_QUARK: string = 'Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36 Quark/1.0';
const UA_UC: string = 'Mozilla/5.0 (Linux; U; Android 10) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 UCBrowser/13.0';
const UA_UC_TV: string = 'Mozilla/5.0 (Linux; Android 9) AppleWebKit/533.1 (KHTML, like Gecko) Mobile Safari/533.1';

const UC_OPEN_API_BASE: string = 'https://open-api-drive.uc.cn';
const UC_OPEN_API_CLIENT_ID: string = '5acf882d27b74502b7040b0c65519aa7';
const UC_OPEN_API_SIGN_KEY: string = 'l3srvtd7p42l0d0x1u8d7yc8ye9kki4d';
const UC_OPEN_API_APP_VER: string = '1.6.8';
const UC_OPEN_API_CHANNEL: string = 'UCTVOFFICIALWEB';

interface ShareFile { shareId: string; fileId: string; sharePwd: string; }
interface QuarkFileInfo { fid: string; fidToken: string; }

export class QuarkClient implements PanClient {
  private kind: PanKind;

  constructor(kind: PanKind) {
    this.kind = kind === 'uc' ? 'uc' : 'quark';
  }

  match(rawUrl: string): boolean {
    if (rawUrl.length === 0) return false;
    const lower: string = rawUrl.toLowerCase();
    if (this.kind === 'quark') {
      return lower.startsWith('quark://') || lower.includes('pan.quark.cn/s/');
    }
    return lower.startsWith('uc://') || lower.includes('drive.uc.cn/s/');
  }

  async resolve(rawUrl: string): Promise<PanResolveResult> {
    const cred: PanCredential = await PanConfig.get(this.kind);
    if (cred.cookie.length === 0) {
      return emptyResolveResult((this.kind === 'quark' ? '夸克' : 'UC') + '网盘未配置：请在【设置】→【Cookie 配置】填入 Cookie');
    }
    const parsed: ShareFile = this.extractShareFile(rawUrl);
    if (parsed.shareId.length === 0) {
      return emptyResolveResult('链接缺少 shareId：' + rawUrl);
    }
    try {
      const stoken: string = await this.getStoken(cred, parsed.shareId, parsed.sharePwd);
      const fileInfo: QuarkFileInfo = parsed.fileId.length > 0
        ? { 'fid': parsed.fileId, 'fidToken': '' }
        : await this.getFirstFileInfo(cred, parsed.shareId, stoken);
      if (fileInfo.fid.length === 0) throw new Error('未找到可播放文件');
      let url: string = '';
      let usedTv: boolean = false;
      if (this.kind === 'uc' && cred.token.trim().length > 0) {
        try {
          await this.ensureUcTvToken(cred);
          url = await this.getUcTvUrl(cred, parsed.shareId, stoken, fileInfo);
          if (url.length > 0) usedTv = true;
        } catch (_eTv) {
          url = '';
        }
      }
      if (url.length === 0) {
        url = await this.getDownloadUrl(cred, parsed.shareId, stoken, fileInfo.fid);
      }
      const headers: Map<string, string> = new Map();
      headers.set('Referer', this.kind === 'quark' ? REFERER_QUARK : REFERER_UC);
      headers.set('User-Agent', cred.ua.length > 0 ? cred.ua : (usedTv ? UA_UC_TV : (this.kind === 'quark' ? UA_QUARK : UA_UC)));
      if (!usedTv) headers.set('Cookie', cred.cookie);
      return singleResolveResult(url, headers, '原画');
    } catch (e) {
      return emptyResolveResult('换取直链失败：' + (e as Error).message);
    }
  }

  private domain(): string {
    return this.kind === 'quark' ? 'https://drive-pc.quark.cn' : 'https://pc-api.uc.cn';
  }

  private commonHeaders(cred: PanCredential): Map<string, string> {
    const map: Map<string, string> = new Map();
    map.set('Cookie', cred.cookie);
    map.set('Referer', this.kind === 'quark' ? REFERER_QUARK : REFERER_UC);
    map.set('User-Agent', cred.ua.length > 0 ? cred.ua : (this.kind === 'quark' ? UA_QUARK : UA_UC));
    return map;
  }

  private extractShareFile(rawUrl: string): ShareFile {
    let shareId: string = '';
    let fileId: string = '';
    let sharePwd: string = '';
    const scheme: string = this.kind === 'quark' ? 'quark://' : 'uc://';
    if (rawUrl.toLowerCase().startsWith(scheme)) {
      const withoutScheme: string = rawUrl.substring(scheme.length);
      const qIdx: number = withoutScheme.indexOf('?');
      const path: string = qIdx >= 0 ? withoutScheme.substring(0, qIdx) : withoutScheme;
      const query: string = qIdx >= 0 ? withoutScheme.substring(qIdx + 1) : '';
      const atIdx: number = path.indexOf('@');
      if (atIdx >= 0) { shareId = path.substring(0, atIdx); fileId = path.substring(atIdx + 1); }
      else { shareId = path; }
      this.parseQuery(query, (k: string, v: string): void => {
        if (k === 'pwd' || k === 'share_pwd') sharePwd = v;
        else if (k === 'file_id' && fileId.length === 0) fileId = v;
      });
      return { shareId, fileId, sharePwd };
    }
    try {
      const proto: number = rawUrl.indexOf('://');
      const rest: string = rawUrl.substring(proto + 3);
      const slash: number = rest.indexOf('/');
      const pathAll: string = slash >= 0 ? rest.substring(slash) : '';
      const q: number = pathAll.indexOf('?');
      const path: string = q >= 0 ? pathAll.substring(0, q) : pathAll;
      const query: string = q >= 0 ? pathAll.substring(q + 1) : '';
      const arr: string[] = path.split('/');
      for (let i = 0; i < arr.length; i++) {
        if (arr[i] === 's' && i + 1 < arr.length) { shareId = arr[i + 1]; break; }
      }
      this.parseQuery(query, (k: string, v: string): void => {
        if (k === 'pwd' || k === 'share_pwd') sharePwd = v;
        else if (k === 'file_id' || k === 'fid') fileId = v;
      });
    } catch (_e) {}
    return { shareId, fileId, sharePwd };
  }

  private parseQuery(query: string, cb: (k: string, v: string) => void): void {
    if (query.length === 0) return;
    const kvs: string[] = query.split('&');
    for (const kv of kvs) {
      const eq: number = kv.indexOf('=');
      if (eq <= 0) continue;
      const k: string = kv.substring(0, eq);
      const v: string = decodeURIComponent(kv.substring(eq + 1));
      cb(k, v);
    }
  }

  private async getStoken(cred: PanCredential, shareId: string, sharePwd: string): Promise<string> {
    const bodyObj: Record<string, Object> = { 'pwd_id': shareId, 'passcode': sharePwd };
    const resp: PanHttpResponse = await panPostJson(this.domain() + '/1/clouddrive/share/sharepage/token?pr=ucpro&fr=pc', bodyObj, this.commonHeaders(cred));
    await applySetCookies(cred, resp);
    if (resp.status < 200 || resp.status >= 300) throw new Error('HTTP ' + resp.status + ' ' + resp.body);
    const obj = JSON.parse(resp.body) as Record<string, Object>;
    const data = obj['data'] as Record<string, Object> | undefined;
    if (data === undefined || data === null) throw new Error('response missing data: ' + resp.body);
    return data['stoken'] !== undefined ? String(data['stoken']) : '';
  }

  private async getFirstFileInfo(cred: PanCredential, shareId: string, stoken: string): Promise<QuarkFileInfo> {
    const url: string = this.domain() + '/1/clouddrive/share/sharepage/detail'
      + '?pr=ucpro&fr=pc&pwd_id=' + encodeURIComponent(shareId)
      + '&stoken=' + encodeURIComponent(stoken)
      + '&pdir_fid=0&force=0&_page=1&_size=50&_fetch_banner=0&_fetch_share=0&_fetch_total=1&_sort=file_type:asc,updated_at:desc';
    const resp: PanHttpResponse = await panRequest(url, { method: 'GET', headers: this.commonHeaders(cred) });
    await applySetCookies(cred, resp);
    if (resp.status < 200 || resp.status >= 300) throw new Error('HTTP ' + resp.status + ' ' + resp.body);
    const obj = JSON.parse(resp.body) as Record<string, Object>;
    const data = obj['data'] as Record<string, Object> | undefined;
    if (data === undefined || data === null) throw new Error('response missing data');
    const list = data['list'] as Object[] | undefined;
    if (list === undefined || list === null || list.length === 0) return { 'fid': '', 'fidToken': '' };
    for (let i: number = 0; i < list.length; i++) {
      const rec = list[i] as Record<string, Object>;
      if (rec['dir'] === false || rec['dir'] === undefined) {
        const fid: string = rec['fid'] !== undefined ? String(rec['fid']) : '';
        let token: string = '';
        if (rec['share_fid_token'] !== undefined && rec['share_fid_token'] !== null) token = String(rec['share_fid_token']);
        else if (rec['fid_token'] !== undefined && rec['fid_token'] !== null) token = String(rec['fid_token']);
        else if (rec['share_token'] !== undefined && rec['share_token'] !== null) token = String(rec['share_token']);
        return { 'fid': fid, 'fidToken': token };
      }
    }
    const rec0 = list[0] as Record<string, Object>;
    return { 'fid': rec0['fid'] !== undefined ? String(rec0['fid']) : '', 'fidToken': '' };
  }

  private async sleep(ms: number): Promise<void> {
    await new Promise<void>((resolve: () => void): void => { setTimeout((): void => { resolve(); }, ms); });
  }

  private async getUcUt(cred: PanCredential): Promise<string> {
    try {
      const resp: PanHttpResponse = await panRequest('https://pc-api.uc.cn/1/clouddrive/file', { 'method': 'GET' });
      if (resp.status >= 200 && resp.status < 300) {
        const text: string = resp.body.trim();
        if (text.length > 0 && text.length < 256 && !text.startsWith('{') && !text.startsWith('[')) return text;
      }
    } catch (_e) {}
    try {
      const resp2: PanHttpResponse = await panRequest('https://pc-api.uc.cn/1/clouddrive/file', { 'method': 'GET', 'headers': this.commonHeaders(cred) });
      await applySetCookies(cred, resp2);
      if (resp2.status >= 200 && resp2.status < 300) {
        const text2: string = resp2.body.trim();
        if (text2.length > 0 && text2.length < 256 && !text2.startsWith('{') && !text2.startsWith('[')) return text2;
      }
    } catch (_e2) {}
    return '';
  }

  private async createUcTempFolder(cred: PanCredential, ut: string): Promise<string> {
    const suffix: string = ut.length > 0 ? '&ut=' + encodeURIComponent(ut) : '';
    const body: Record<string, Object> = {
      'pdir_fid': '0',
      'file_name': 'TVBox_temp_' + Date.now(),
      'dir_path': '',
      'dir_init_lock': false
    };
    const resp: PanHttpResponse = await panPostJson(this.domain() + '/1/clouddrive/file?pr=ucpro&fr=pc' + suffix, body, this.commonHeaders(cred));
    await applySetCookies(cred, resp);
    if (resp.status < 200 || resp.status >= 300) throw new Error('创建临时目录 HTTP ' + resp.status);
    const obj = JSON.parse(resp.body) as Record<string, Object>;
    const data = obj['data'] as Record<string, Object> | undefined;
    if (data === undefined || data === null) throw new Error('创建临时目录失败');
    const fid: string = data['fid'] !== undefined ? String(data['fid']) : (data['file_id'] !== undefined ? String(data['file_id']) : '');
    if (fid.length === 0) throw new Error('创建临时目录未返回 fid');
    return fid;
  }

  private async saveUcShareFile(cred: PanCredential, shareId: string, stoken: string, file: QuarkFileInfo, folderFid: string, ut: string): Promise<string> {
    const suffix: string = ut.length > 0 ? '&ut=' + encodeURIComponent(ut) : '';
    const body: Record<string, Object> = {
      'pwd_id': shareId,
      'stoken': stoken,
      'pdir_fid': '0',
      'to_pdir_fid': folderFid,
      'scene': 'link',
      'filelist': [file.fid],
      'fid_list': [file.fid],
      'fid_token_list': [file.fidToken],
      'share_fid_token_list': [file.fidToken]
    };
    const resp: PanHttpResponse = await panPostJson(this.domain() + '/1/clouddrive/share/sharepage/save?pr=ucpro&fr=pc' + suffix, body, this.commonHeaders(cred));
    await applySetCookies(cred, resp);
    if (resp.status < 200 || resp.status >= 300) throw new Error('转存 HTTP ' + resp.status);
    const obj = JSON.parse(resp.body) as Record<string, Object>;
    const data = obj['data'] as Record<string, Object> | undefined;
    if (data === undefined || data === null) throw new Error('转存失败');
    const taskId: string = data['task_id'] !== undefined ? String(data['task_id']) : (data['taskId'] !== undefined ? String(data['taskId']) : '');
    if (taskId.length === 0) throw new Error('转存未返回 task_id');
    return taskId;
  }

  private async pollUcTask(cred: PanCredential, taskId: string, ut: string): Promise<string> {
    const suffix: string = ut.length > 0 ? '&ut=' + encodeURIComponent(ut) : '';
    for (let i: number = 0; i < 25; i++) {
      const url: string = this.domain() + '/1/clouddrive/task?pr=ucpro&fr=pc&task_id=' + encodeURIComponent(taskId)
        + '&retry_index=' + i + suffix;
      const resp: PanHttpResponse = await panRequest(url, { 'method': 'GET', 'headers': this.commonHeaders(cred) });
      await applySetCookies(cred, resp);
      if (resp.status >= 200 && resp.status < 300) {
        try {
          const obj = JSON.parse(resp.body) as Record<string, Object>;
          const data = obj['data'] as Record<string, Object> | undefined;
          if (data !== undefined && data !== null) {
            const saveAs = data['save_as'] as Record<string, Object> | undefined;
            if (saveAs !== undefined && saveAs !== null) {
              const top = saveAs['save_as_top_fids'] as Object[] | undefined;
              if (top !== undefined && top !== null && top.length > 0) return String(top[0]);
            }
            const status = data['status'];
            if (status === -1 || status === 'failed' || data['err_code'] !== undefined) {
              throw new Error('UC 转存任务失败');
            }
            if (status === 2 || status === 'finished' || status === 'success' || data['finished_at'] !== undefined) break;
          }
        } catch (e) {
          if ((e as Error).message === 'UC 转存任务失败') throw e as Error;
        }
      }
      await this.sleep(800);
    }
    throw new Error('UC 转存任务超时');
  }

  private async getUcTvStreamUrl(cred: PanCredential, savedFid: string): Promise<string> {
    const timestamp: string = String(Math.floor(Date.now() / 1000)) + '000';
    const deviceId: string = (await md5(timestamp)).substring(0, 16);
    const reqId: string = (await md5(deviceId + timestamp)).substring(0, 16);
    const xPanToken: string = await sha256Hex('GET&/file&' + timestamp + '&' + UC_OPEN_API_SIGN_KEY);
    const query: string = 'req_id=' + encodeURIComponent(reqId)
      + '&access_token=' + encodeURIComponent(cred.token.trim())
      + '&app_ver=' + encodeURIComponent(UC_OPEN_API_APP_VER)
      + '&device_id=' + encodeURIComponent(deviceId)
      + '&device_brand=Xiaomi&platform=tv&device_name=M2004J7AC&device_model=M2004J7AC'
      + '&build_device=M2004J7AC&build_product=M2004J7AC&device_gpu=' + encodeURIComponent('Adreno (TM) 550')
      + '&activity_rect=%7B%7D&channel=' + encodeURIComponent(UC_OPEN_API_CHANNEL)
      + '&method=streaming&group_by=source&fid=' + encodeURIComponent(savedFid)
      + '&resolution=' + encodeURIComponent('low,normal,high,super,2k,4k') + '&support=dolby_vision';
    const headers: Map<string, string> = new Map();
    headers.set('user-agent', UA_UC_TV);
    headers.set('connection', 'Keep-Alive');
    headers.set('x-pan-tm', timestamp);
    headers.set('x-pan-token', xPanToken);
    headers.set('content-type', 'text/plain;charset=UTF-8');
    headers.set('x-pan-client-id', UC_OPEN_API_CLIENT_ID);
    const resp: PanHttpResponse = await panRequest(UC_OPEN_API_BASE + '/file?' + query, { 'method': 'GET', 'headers': headers });
    await applySetCookies(cred, resp);
    if (resp.status < 200 || resp.status >= 300) throw new Error('UC TV 接口 HTTP ' + resp.status);
    const obj = JSON.parse(resp.body) as Record<string, Object>;
    const data = obj['data'] as Record<string, Object> | undefined;
    if (data === undefined || data === null) throw new Error('UC TV 接口无数据');
    const videoInfo = data['video_info'] as Object[] | undefined;
    if (videoInfo === undefined || videoInfo === null) throw new Error('UC TV 接口无 video_info');
    for (let i: number = 0; i < videoInfo.length; i++) {
      const item = videoInfo[i] as Record<string, Object>;
      const accessable: Object | undefined = item['accessable'];
      const urlObj: Object | undefined = item['url'];
      if ((accessable === true || accessable === 'true') && urlObj !== undefined && urlObj !== null) {
        const s: string = String(urlObj);
        if (s.length > 0) return s;
      }
    }
    throw new Error('UC TV 未返回可用视频地址');
  }

  private async ensureUcTvToken(cred: PanCredential): Promise<void> {
    if (cred.token.trim().length === 0) return;
    const expireAt: number = cred.accessExpireAt;
    if (expireAt > 0 && Date.now() < expireAt - 60000) return;
    let refresh: string = '';
    let deviceId: string = '';
    try {
      const extra = JSON.parse(cred.extra) as Record<string, Object>;
      refresh = extra['tvRefreshToken'] !== undefined ? String(extra['tvRefreshToken']) : '';
      deviceId = extra['tvDeviceId'] !== undefined ? String(extra['tvDeviceId']) : '';
    } catch (_e) {
      return;
    }
    if (refresh.length === 0 || deviceId.length === 0) return;
    try {
      const res: UcTvTokenResult = await refreshUcTvToken(refresh, deviceId);
      cred.token = res.accessToken;
      const extraObj: Record<string, Object> = {};
      try {
        const oldExtra = JSON.parse(cred.extra) as Record<string, Object>;
        const keys: string[] = Object.keys(oldExtra);
        for (let i: number = 0; i < keys.length; i++) extraObj[keys[i]] = oldExtra[keys[i]];
      } catch (_e2) {}
      if (res.refreshToken.length > 0) extraObj['tvRefreshToken'] = res.refreshToken;
      extraObj['tvDeviceId'] = deviceId;
      cred.extra = JSON.stringify(extraObj);
      cred.accessExpireAt = res.expiresIn > 0 ? Date.now() + res.expiresIn * 1000 : 0;
      await PanConfig.set(cred);
    } catch (_eRefresh) {
      // 刷新失败时继续用旧 token 尝试一次
    }
  }

  private async getUcTvUrl(cred: PanCredential, shareId: string, stoken: string, file: QuarkFileInfo): Promise<string> {
    if (file.fidToken.length === 0) throw new Error('分享文件缺少 fid_token，无法转存');
    const ut: string = await this.getUcUt(cred);
    const folderFid: string = await this.createUcTempFolder(cred, ut);
    const taskId: string = await this.saveUcShareFile(cred, shareId, stoken, file, folderFid, ut);
    const savedFid: string = await this.pollUcTask(cred, taskId, ut);
    return await this.getUcTvStreamUrl(cred, savedFid);
  }

  private async getDownloadUrl(cred: PanCredential, shareId: string, stoken: string, fileId: string): Promise<string> {
    const bodyObj: Record<string, Object> = {
      'pwd_id': shareId,
      'stoken': stoken,
      'fids': [fileId],
      'fetch_share': 0
    };
    const url: string = this.domain() + '/1/clouddrive/file/download?pr=ucpro&fr=pc';
    const resp: PanHttpResponse = await panPostJson(url, bodyObj, this.commonHeaders(cred));
    await applySetCookies(cred, resp);
    if (resp.status < 200 || resp.status >= 300) throw new Error('HTTP ' + resp.status + ' ' + resp.body);
    const obj = JSON.parse(resp.body) as Record<string, Object>;
    const data = obj['data'] as Object[] | undefined;
    if (data === undefined || data === null || data.length === 0) throw new Error('response missing data: ' + resp.body);
    const rec = data[0] as Record<string, Object>;
    const dl: string = rec['download_url'] !== undefined ? String(rec['download_url']) : '';
    if (dl.length === 0) throw new Error('response missing download_url: ' + resp.body);
    return dl;
  }
}
