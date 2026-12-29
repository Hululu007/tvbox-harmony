/**
 * PanCredentialBridge - 「设置 > Cookie 配置」凭证与内嵌 JVM 的双向同步桥。
 *
 * Guard spider 是这样读凭证的：
 *   newwex 的 merge.y0.e.I("Wex_quark_cookie", "")
 *   → SharedPreferences("NewWexFnw_preferences")
 * 我们内嵌 JVM 的 SharedPreferences 是内存桩，之前从没被写入，
 * 所以设置页保存的 Cookie/token 对 jar 里的 spider 完全不可见，
 * 网盘类资源解析/播放自然失败。这里在每次 spider 调用前把凭证灌进去。
 *
 * 同时 Guard spider 在 auth/pc/flush 等请求后会刷新 Wex_* 内存值，
 * 必须通过 jvm.getPanCredentialsAsync() 回读并持久化到 PanConfig，
 * 否则 App/JVM 重启后旧 Cookie 会反向覆盖刷新后的新 Cookie。
 *
 * 日志只允许输出长度/变化标记，禁止输出 Cookie/token 明文。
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
    let device: string = extraString(cred, 'tvDeviceId');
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
    files['guangya.txt'] = jsonText({
      'access_token': access,
      'refresh_token': refresh.length > 0 ? refresh : access,
      'deviceid': device.length > 0 ? device : randomHex(16)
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

const JVM_KEY_TO_KIND: Record<string, PanKind> = {
  'Wex_ali_token': 'ali',
  'Wex_quark_cookie': 'quark',
  'Wex_ucpan_cookie': 'uc',
  'Wex_pan115_cookie': 's115',
  'Wex_baidu_cookie': 'baidu',
  'Wex_guangya_cookie': 'guangya',
  'Wex_wopan_cookie': 'wopan'
};

let lastSynced: string = '';
let lastChecked: number = 0;
let lastFilesSig: string = '';
let forcePushNext: boolean = false;
/** 所有 pull/push 串行排队，避免并发交错读写 lastSynced / credCache */
let credChain: Promise<void> = Promise.resolve();

function enqueue<T>(task: () => Promise<T>): Promise<T> {
  const result: Promise<T> = credChain.then(task, task);
  credChain = result.then((): void => {}, (): void => {});
  return result;
}

function parseOkJson(raw: string): Record<string, Object> | null {
  try {
    const obj = JSON.parse(raw) as Record<string, Object>;
    return obj !== null && obj['ok'] === true ? obj : null;
  } catch (_e) { return null; }
}

/**
 * 从 JVM 回读 Guard spider 刷新后的 Wex_* 凭证并持久化到 PanConfig。
 * 返回本轮实际持久化的凭证数量（0 表示无变化/JVM 未启动/失败）。
 * 需在 credChain 内调用；外部请使用导出的 pullPanCredentialsFromJvm()。
 */
async function pullPanCredentialsFromJvmInternal(): Promise<number> {
  let raw: string;
  try {
    raw = await jvm.getPanCredentialsAsync();
  } catch (_e) {
    return 0;
  }
  const out: Record<string, Object> | null = parseOkJson(raw);
  if (out === null) return 0;
  const values = out['values'] as Record<string, Object> | undefined;
  if (values === undefined || values === null) return 0;
  const keys: string[] = Object.keys(values);
  const quarkVal: Object | undefined = values['Wex_quark_cookie'];
  const quarkLen: number = quarkVal !== undefined && quarkVal !== null ? String(quarkVal).length : 0;
  let changed: number = 0;
  const changedFiles: Record<string, string> = {};
  const kinds: PanKind[] = PanConfig.kinds();
  for (const key of keys) {
    const kind: PanKind | undefined = JVM_KEY_TO_KIND[key];
    if (kind === undefined) continue;
    const v: Object | undefined = values[key];
    if (v === undefined || v === null) continue;
    const value: string = String(v);
    if (value.length === 0) continue;
    const cred: PanCredential = await PanConfig.get(kind);
    const current: string = kind === 'ali' ? cred.token : cred.cookie;
    if (value === current) continue;
    if (kind === 'ali') cred.token = value;
    else cred.cookie = value;
    if (!(await PanConfig.set(cred))) continue;
    changed++;
    hilog.info(0x0001, 'YSC', 'PanCredentialBridge pull %{public}s len=%{public}d changed=1',
      kind, value.length);
    const oneFile: Record<string, string> = await panFilesFor(kind, cred);
    const fnames: string[] = Object.keys(oneFile);
    for (let i: number = 0; i < fnames.length; i++) changedFiles[fnames[i]] = oneFile[fnames[i]];
  }
  if (changed > 0) {
    await writePanFiles(changedFiles);
    // 刷新已落盘文件指纹，避免下一次同步把刚写好的文件误判为变化并重写
    const allFiles: Record<string, string> = {};
    for (const kind of kinds) {
      const oneFile: Record<string, string> = await panFilesFor(kind, PanConfig.getSync(kind));
      const fnames: string[] = Object.keys(oneFile);
      for (let i: number = 0; i < fnames.length; i++) allFiles[fnames[i]] = oneFile[fnames[i]];
    }
    lastFilesSig = JSON.stringify(allFiles);
  }
  hilog.info(0x0001, 'YSC', 'PanCredentialBridge pull ok=true n=%{public}d quarkLen=%{public}d changed=%{public}d',
    keys.length, quarkLen, changed);
  return changed;
}

/**
 * JVM → App 单向回读；供 JvmSpider 在每次 JVM 调用成功后防抖触发。
 * JVM 未启动或返回 ok:false 时静默返回 0。
 */
export async function pullPanCredentialsFromJvm(): Promise<number> {
  return await enqueue((): Promise<number> => pullPanCredentialsFromJvmInternal());
}

/** 构造当前所有凭证的 JVM 键值与文件凭证（除首次生成设备 ID 外无副作用） */
interface CredentialPayload {
  obj: Record<string, string>;
  panFiles: Record<string, string>;
}

async function collectCredentialPayload(): Promise<CredentialPayload> {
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
  // B站 DASH 代理：BiliYs.init() 从 Wex_bili_cookie 读 Cookie，
  // 没有它 B站 playurl API 不返回 dash → proxy 返回 "BiliYs dash empty"。
  obj['Wex_bili_cookie'] = await BiliConfig.get();
  // 内嵌 JVM 没有 Go 多线程运行时，强制走 Java 多线程，
  // 否则夸克网盘解析报 "Go多线程启动失败: Go 多线程未在启动阶段初始化完成"
  obj['pan.thread_proxy_mode'] = 'java';
  return { obj, panFiles } as CredentialPayload;
}

async function syncPanCredentialsToJvmInternal(): Promise<void> {
  const now: number = Date.now();
  const forcing: boolean = forcePushNext;
  // 每次 getHomeContent/getCategory 都会调到这里；凭证未变且最近检查过就直接短路
  if (!forcing && lastSynced.length > 0 && now - lastChecked < 5000) return;
  lastChecked = now;
  // 普通同步先 pull JVM 最新值，防止用 App 旧值覆盖 JVM 运行期刷新结果
  if (!forcing) await pullPanCredentialsFromJvmInternal();
  const payload = await collectCredentialPayload();
  const filesSig: string = JSON.stringify(payload.panFiles);
  const filesChanged: boolean = forcing || filesSig !== lastFilesSig;
  if (filesChanged) await writePanFiles(payload.panFiles);
  const json: string = JSON.stringify(payload.obj);
  if (!forcing && json === lastSynced && !filesChanged) return;
  try {
    const ret: string = await jvm.setPanCredentialsAsync(json);
    // JVM 未启动时 ret 是 ok:false —— 不能标记已同步，也不能清除 force
    if (ret.indexOf('\"ok\":true') < 0) return;
    lastSynced = json;
    lastFilesSig = filesSig;
    forcePushNext = false;
    hilog.info(0x0001, 'YSC', 'PanCredentialBridge -> JVM %{public}s quarkCookieLen=%{public}d', ret,
      (payload.obj['Wex_quark_cookie'] ?? '').length);
  } catch (e) {
    // JVM 还没启动：不报错，等下次 spider 调用时再同步；force 保持待推送
  }
}

/** 把当前所有已配置凭证同步到 JVM；JVM 未启动时静默跳过，下次调用再补。 */
export async function syncPanCredentialsToJvm(): Promise<void> {
  await enqueue((): Promise<void> => syncPanCredentialsToJvmInternal());
}

/** 凭证变更后强制重新同步（设置页保存/清除后调用）；保持导出签名兼容现有调用方 */
export function resetPanCredentialSync(): void {
  lastSynced = '';
  lastChecked = 0;
  lastFilesSig = '';
  forcePushNext = true;
}
