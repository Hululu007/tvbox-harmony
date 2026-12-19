/**
 * PanCredentialBridge - 把「设置 > Cookie 配置」里的凭证写进内嵌 JVM。
 *
 * Guard spider 是这样读凭证的：
 *   newwex 的 merge.y0.e.I("Wex_quark_cookie", "")
 *   → SharedPreferences("NewWexFnw_preferences")
 * 我们内嵌 JVM 的 SharedPreferences 是内存桩，之前从没被写入，
 * 所以设置页保存的 Cookie/token 对 jar 里的 spider 完全不可见，
 * 网盘类资源解析/播放自然失败。这里在每次 spider 调用前把凭证灌进去。
 */
import jvm from 'libjvm_napi.so';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PanConfig, PanCredential, PanKind } from './PanConfig';
import { getInjectedContext } from './PreferencesUtil';
import fs from '@ohos.file.fs';
import { common } from '@kit.AbilityKit';
import { BiliConfig } from './BiliConfig';

/** 给内嵌 JVM 网盘 spider 写文件凭证：Context.getFilesDir()/lzxw/<file> */
function randomHex(len: number): string {
  const chars: string = '0123456789abcdef';
  let out: string = '';
  for (let i: number = 0; i < len; i++) out += chars.charAt(Math.floor(Math.random() * 16));
  return out;
}

function extraString(cred: PanCredential, key: string): string {
  if (cred.extra.length === 0) return '';
  try {
    const obj = JSON.parse(cred.extra) as Record<string, Object>;
    return obj[key] !== undefined && obj[key] !== null ? String(obj[key]) : '';
  } catch (_e) { return ''; }
}

function jsonText(obj: Record<string, Object>): string {
  return JSON.stringify(obj);
}

function writeTextFile(path: string, content: string): void {
  try {
    const f: fs.File = fs.openSync(path,
      fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
    try { fs.writeSync(f.fd, content); } finally { fs.closeSync(f); }
  } catch (_e) {}
}

async function writePanFiles(files: Record<string, string>): Promise<void> {
  let ctx: common.UIAbilityContext | null = getInjectedContext();
  if (ctx === null) {
    try { ctx = getContext() as common.UIAbilityContext; } catch (_e) { ctx = null; }
  }
  if (ctx === null) return;
  const dir: string = ctx.filesDir + '/lzxw';
  try {
    if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
  } catch (_e) { return; }
  const names: string[] = Object.keys(files);
  for (let i: number = 0; i < names.length; i++) {
    writeTextFile(dir + '/' + names[i], files[names[i]]);
  }
}

/** 把单个网盘凭证转换成 JVM spider 语言的文件凭证 */
async function panFilesFor(kind: PanKind, cred: PanCredential): Promise<Record<string, string>> {
  const files: Record<string, string> = {};
  const cookie: string = cred.cookie.trim();
  if (kind === 'quark') {
    files['quark_cookie.txt'] = jsonText({ 'cookie': cookie, 'nickname': '' });
  } else if (kind === 's115') {
    files['115.txt'] = cookie;
  } else if (kind === 'baidu') {
    files['baidu.txt'] = jsonText({ 'cookie': cookie, 'nickname': '' });
  } else if (kind === 'uc') {
    files['uc_cookie.txt'] = jsonText({ 'cookie': cookie, 'nickname': '' });
    let access: string = cred.token.trim();
    let refresh: string = extraString(cred, 'tvRefreshToken');
    let device: string = extraString(cred, 'tvDeviceId');
    if (access.length === 0 && cookie.length > 0) { access = cookie; refresh = cookie; }
    if (device.length === 0 && (access.length > 0 || refresh.length > 0)) {
      device = randomHex(16);
      const extraObj: Record<string, Object> = {};
      try {
        const old = JSON.parse(cred.extra) as Record<string, Object>;
        const keys: string[] = Object.keys(old);
        for (let i: number = 0; i < keys.length; i++) extraObj[keys[i]] = old[keys[i]];
      } catch (_e) {}
      extraObj['tvDeviceId'] = device;
      cred.extra = JSON.stringify(extraObj);
      await PanConfig.set(cred);
    }
    files['uc_token.txt'] = jsonText({
      'access_token': access,
      'refresh_token': refresh,
      'device_id': device
    });
  } else if (kind === 'guangya') {
    let access: string = '';
    let refresh: string = '';
    if (cookie.startsWith('{')) {
      try {
        const obj = JSON.parse(cookie) as Record<string, Object>;
        access = obj['access_token'] !== undefined ? String(obj['access_token']) : '';
        refresh = obj['refresh_token'] !== undefined ? String(obj['refresh_token']) : '';
      } catch (_e) {}
    }
    if (access.length === 0) access = cookie;
    files['guangya.txt'] = jsonText({
      'access_token': access,
      'refresh_token': refresh.length > 0 ? refresh : access,
      'deviceid': randomHex(16)
    });
  } else if (kind === 'wopan') {
    // 内嵌 jar 还没有联通 spider，先写文件凭证，待 jar 支持后可直接消费
    files['wopan.txt'] = jsonText({ 'cookie': cookie, 'token': cred.token });
  }
  return files;
}

/** App 网盘类型 -> 新字节目 jar 使用的 SharedPreferences 键 */
const JVM_PREF_KEYS: Record<PanKind, string> = {
  'ali': 'Wex_ali_token',
  'quark': 'Wex_quark_cookie',
  'uc': 'Wex_ucpan_cookie',
  's115': 'Wex_pan115_cookie',
  'baidu': 'Wex_baidu_cookie',
  'guangya': 'Wex_guangya_cookie',
  'wopan': 'Wex_wopan_cookie'
};

let lastSynced: string = '';
let lastChecked: number = 0;

/** 把当前所有已配置凭证同步到 JVM；JVM 未启动时静默跳过，下次调用再补。 */
export async function syncPanCredentialsToJvm(): Promise<void> {
  // 每次 getHomeContent/getCategory 都会调到这里；凭证未变且最近检查过就直接短路
  const now: number = Date.now();
  if (lastSynced.length > 0 && now - lastChecked < 5000) return;
  lastChecked = now;
  const obj: Record<string, string> = {};
  const panFiles: Record<string, string> = {};
  for (const kind of PanConfig.kinds()) {
    let cred = PanConfig.getSync(kind); // 启动时 PanConfig.loadAll() 已预热内存缓存
    // 缓存未预热完成时回退异步读取，避免把空 Cookie 同步到 JVM 覆盖已有凭证
    if (cred.token.length === 0 && cred.cookie.length === 0) cred = await PanConfig.get(kind);
    const value: string = kind === 'ali' ? cred.token : cred.cookie;
    // 空串也要写：用户在设置页清空凭证后，必须把 JVM 里的旧 Cookie 抹掉
    obj[JVM_PREF_KEYS[kind]] = value;
    const oneFile: Record<string, string> = await panFilesFor(kind, cred);
    const fnames: string[] = Object.keys(oneFile);
    for (let i: number = 0; i < fnames.length; i++) panFiles[fnames[i]] = oneFile[fnames[i]];
  }
  await writePanFiles(panFiles);
  // B站 DASH 代理：BiliYs.init() 从 Wex_bili_cookie 读 Cookie，
  // 没有它 B站 playurl API 不返回 dash → proxy 返回 "BiliYs dash empty"。
  const biliCookie: string = await BiliConfig.get();
  obj['Wex_bili_cookie'] = biliCookie;
  // 内嵌 JVM 没有 Go 多线程运行时，强制走 Java 多线程，
  // 否则夸克网盘解析报 "Go多线程启动失败: Go 多线程未在启动阶段初始化完成"
  obj['pan.thread_proxy_mode'] = 'java';
  const json: string = JSON.stringify(obj);
  if (json === lastSynced) return;
  try {
    const ret: string = await jvm.setPanCredentialsAsync(json);
    // JVM 未启动时 ret 是 ok:false —— 不能标记已同步，否则 JVM 启动后再也不重试
    if (ret.indexOf('\"ok\":true') < 0) return;
    lastSynced = json;
    hilog.info(0x0001, 'YSC', 'PanCredentialBridge -> JVM %{public}s quarkCookieLen=%{public}d', ret,
      (obj['Wex_quark_cookie'] ?? '').length);
  } catch (e) {
    // JVM 还没启动：不报错，等下次 spider 调用时再同步
  }
}

/** 凭证变更后强制重新同步（设置页保存后调用） */
export function resetPanCredentialSync(): void {
  lastSynced = '';
  lastChecked = 0;
}
