/**
 * CatVod Node 源运行时（index.js.md5 猫源整包入口）
 *
 * 只处理以 .js.md5 结尾的订阅地址，不影响现有 TVBox JSON / JS / jar 源。
 * .md5 是 32 字节校验值，真正的服务端是同目录 index.js（Node bundle）。
 *
 * 启动用 entry 模块自编译的 libcatvod_node_napi.so（裸名 dlopen libnode.so），
 * 与 libjvm_napi.so 同 namespace；不用 HAR 的 libnode_bridge.so（真机闪退）。
 * 网盘 / B 站 Cookie 从 App 设置读取后通过猫源本地管理接口写进去。
 */
import { httpGet, httpGetWithMirrorRace, httpGetBytesWithMirrorRace, httpPut, formatError, getMirrorSites } from '../utils/HttpUtil';
import { PreferencesUtil, getInjectedContext } from '../utils/PreferencesUtil';
import { md5 } from '../util/AESUtil';
import { PanConfig, PanCredential, PanKind } from '../utils/PanConfig';
import { BiliConfig } from '../utils/BiliConfig';
import { fileIo } from '@kit.CoreFileKit';
import { buffer } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
// 用默认导入而非具名导入：Release 的 -enable-export-obfuscation 会把具名 import
// 绑定改名（g25），而 .so 的 napi_define_properties 导出名是运行期字符串、不能混淆。
import catvodNode from 'libcatvod_node_napi.so';

const PORT: number = 18988;
const SUB_DIR: string = 'catvod';
const DOMAIN: number = 0x0001;

class CatVodNodeRuntime {
  private started: boolean = false;
  private starting: Promise<string> | null = null;
  private base: string = 'http://127.0.0.1:' + PORT.toString();
  private configCache: string | null = null;
  private credsSynced: boolean = false;
  private syncing: Promise<void> | null = null;

  isCatVodApi(api: string): boolean {
    return api.startsWith(this.base + '/spider/');
  }

  getBase(): string {
    return this.base;
  }

  isStarted(): boolean {
    return this.started;
  }

  /** 切回 TVBox/JVM 前停止 Node（不 dlclose，先 uv_stop 让 libuv 线程退出） */
  async stop(): Promise<void> {
    if (!this.started) { return; }
    try {
      const ok: boolean = catvodNode.stopNode();
      hilog.info(DOMAIN, 'CatVodNode', 'stopNode ok=%{public}s', String(ok));
    } catch (e) {
      hilog.warn(DOMAIN, 'CatVodNode', 'stopNode exception: %{public}s', formatError(e));
    }
    this.started = false;
    this.configCache = null;
    this.credsSynced = false;
    AppStorage.setOrCreate<number>('runtime_version', Date.now());
  }

  async ensure(md5Url: string): Promise<string> {
    if (this.started) { return this.base; }
    if (this.starting !== null) { return await this.starting; }
    this.starting = this.doStart(md5Url);
    try {
      return await this.starting;
    } finally {
      this.starting = null;
    }
  }

  private async doStart(md5Url: string): Promise<string> {
    const ctx = getInjectedContext();
    if (ctx === null) { throw new Error('CatVod Node: 应用上下文尚未初始化'); }
    const dir: string = ctx.filesDir + '/' + SUB_DIR;
    if (!fileIo.accessSync(dir)) { fileIo.mkdirSync(dir, true); }
    const jsPath: string = dir + '/index.js';

    // 冷启动时校验远端 .md5：猫源订阅持续更新规则/站点，仅靠本地缓存会导致更新长期不生效。
    // 已在运行的 Node 不重启；网络失败时静默沿用缓存，保证离线可用。
    if (!catvodNode.isNodeStarted()) {
      await this.ensureBundleFresh(md5Url, dir, jsPath);
    }
    if (!fileIo.accessSync(jsPath)) {
      throw new Error('CatVod Node: index.js 不存在且下载失败');
    }

    // 环境变量在 Node 启动前落盘，垫片会读进 process.env（B 站 Cookie 等）
    const biliCookie: string = await BiliConfig.get();
    const envObj: Record<string, string> = {
      // NODE_ENV=production 并不会关掉猫源 pino 请求日志（实测每条 /spider 仍打两条 JSON，
      // axios 失败还会把整个 config + 调用栈按 info 打出来，单行 20KB+）。
      // LOG_LEVEL 才是猫源日志级别开关（不在 RAW_ENV_KEYS 内，process.env 直接生效），
      // warn 只保留告警与错误，node.log 体积实测下降约 90%。
      // 与 catvod_node_napi.c 的 setenv 保持一致
      'NODE_ENV': 'production',
      'LOG_LEVEL': 'warn',
      'BILIBILI_COOKIE': biliCookie
    };
    this.writeText(dir, 'catvod_env.json', JSON.stringify(envObj));
    // GitHub 镜像配置落盘，preload 会在请求时热读取
    this.writeMirrorConfig();

    const logPath: string = dir + '/node.log';
    if (!catvodNode.isNodeStarted()) {
      this.rotateNodeLog(logPath);
      // 读取用户选择的 Node.js 运行模式：'jit' 启用 V8 JIT（快），'nojit' 走 --jitless（兼容性好）。
      // 默认 'jit'（真机已验证 RWX 权限可用、无 WASM/SIGSYS 崩溃）。
      const nodeMode: string = await getNodeRunMode();
      const jitless: boolean = nodeMode !== 'jit';
      hilog.info(DOMAIN, 'CatVodNode', 'startNode mode=%{public}s jitless=%{public}d', nodeMode, jitless ? 1 : 0);
      const err: string = catvodNode.startNode(jsPath, dir, logPath, jitless);
      hilog.info(DOMAIN, 'CatVodNode', 'startNode err=%{public}s native=%{public}s',
        err, catvodNode.lastNodeError());
      if (err.length > 0) { throw new Error('CatVod Node 启动失败: ' + err); }
    }
    this.started = true;
    await this.waitHealth();
    // Node/V8 会安装全局 SIGSEGV handler，破坏 JVM 的信号处理链；
    // 待 Node 完全就绪后恢复 JVM 启动时保存的 handler。
    const restored: string = catvodNode.restoreJvmSignals();
    hilog.info(DOMAIN, 'CatVodNode', 'restoreJvmSignals: %{public}s', restored);
    AppStorage.setOrCreate<number>('runtime_version', Date.now());
    return this.base;
  }

  private readText(path: string): string {
    const st = fileIo.statSync(path);
    if (st.size <= 0 || st.size > 65536) { return ''; }
    const buf = new ArrayBuffer(st.size);
    const f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    try {
      fileIo.readSync(f.fd, buf);
    } finally {
      fileIo.closeSync(f);
    }
    return buffer.from(buf).toString('utf8');
  }

  /** 按 .md5 判断远端猫源 bundle 是否更新；更新时重新下载并校验，失败时保留本地缓存 */
  private async ensureBundleFresh(md5Url: string, dir: string, jsPath: string): Promise<void> {
    const md5Path: string = dir + '/index.md5';
    const srcPath: string = dir + '/catvod_source.txt';
    const cachedMd5: string = fileIo.accessSync(md5Path)
      ? this.readText(md5Path).trim().toLowerCase() : '';
    const cachedSrc: string = fileIo.accessSync(srcPath) ? this.readText(srcPath).trim() : '';
    let expected: string = '';
    try {
      expected = (await httpGetWithMirrorRace(md5Url, undefined, 5000)).trim().toLowerCase();
    } catch (e) {
      hilog.warn(DOMAIN, 'CatVodNode', 'md5 check skipped (offline): %{public}s', formatError(e));
      return;
    }
    if (!/^[0-9a-f]{32}$/.test(expected)) {
      hilog.warn(DOMAIN, 'CatVodNode', 'md5 check skipped: invalid hash');
      return;
    }
    if (fileIo.accessSync(jsPath) && expected === cachedMd5 && cachedSrc === md5Url) { return; }
    const jsUrl: string = md5Url.replace(/\.md5(\?.*)?$/, '');
    const bytes: Uint8Array = await httpGetBytesWithMirrorRace(jsUrl, undefined, 120000);
    const text: string = buffer.from(bytes.buffer).toString('utf8');
    const actual: string = (await md5(text)).toLowerCase();
    if (actual !== expected) {
      throw new Error('CatVod Node: index.js 校验失败（期望 ' + expected + '，实际 ' + actual + '）');
    }
    this.writeText(dir, 'index.js', text);
    this.writeText(dir, 'index.md5', expected);
    this.writeText(dir, 'catvod_source.txt', md5Url);
    hilog.info(DOMAIN, 'CatVodNode', 'bundle updated md5=%{public}s', expected);
  }

  private writeText(dir: string, name: string, text: string): void {
    const path: string = dir + '/' + name;
    const f = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(f.fd, buffer.from(text, 'utf8').buffer);
    } finally {
      fileIo.closeSync(f);
    }
  }

  /**
   * node.log 轮转：原生侧以 O_APPEND 打开日志，Node 长时间运行后文件会持续增长
   * （实测一次全源解析即可写出 1MB+）。启动前超过阈值就改名为 node.log.old，
   * 只保留一代历史，避免占满应用沙箱。
   */
  private rotateNodeLog(logPath: string): void {
    const MAX_BYTES: number = 2 * 1024 * 1024;
    try {
      if (!fileIo.accessSync(logPath)) { return; }
      const size: number = fileIo.statSync(logPath).size;
      if (size <= MAX_BYTES) { return; }
      const old: string = logPath + '.old';
      if (fileIo.accessSync(old)) { fileIo.unlinkSync(old); }
      fileIo.renameSync(logPath, old);
      hilog.info(DOMAIN, 'CatVodNode', 'node.log rotated: %{public}d B', size);
    } catch (e) {
      hilog.warn(DOMAIN, 'CatVodNode', 'rotate node.log failed: %{public}s', formatError(e));
    }
  }

  /**
   * 把 GitHub 镜像配置写入猫源目录，供 Node preload 改写 axios 等内部 GitHub 请求。
   * 设置页修改镜像开关/站点后调用；Node 未启动时写文件也无副作用，下次启动直接生效。
   */
  writeMirrorConfig(): void {
    try {
      const ctx = getInjectedContext();
      if (ctx === null) { return; }
      const dir: string = ctx.filesDir + '/' + SUB_DIR;
      if (!fileIo.accessSync(dir)) { fileIo.mkdirSync(dir, true); }
      const sites: string[] = getMirrorSites();
      this.writeText(dir, 'catvod_mirror.json', JSON.stringify({ enabled: sites.length > 0, sites: sites }));
    } catch (e) {
      hilog.warn(DOMAIN, 'CatVodNode', 'writeMirrorConfig failed: %{public}s', formatError(e));
    }
  }

  /** 读取 Node 服务生成的 TVBox 配置，并把相对 api 改写为本地绝对地址 */
  async loadConfigJson(md5Url: string): Promise<string> {
    const base: string = await this.ensure(md5Url);
    if (this.configCache !== null) { return this.configCache; }
    await this.syncCredentials(true);
    const text: string = await httpGet(base + '/full-config', undefined, 20000, 1);
    const rewritten: string = text.replace(/"api"\s*:\s*"\/spider\//g, '"api":"' + base + '/spider/');
    // /full-config 的 sites 在 video 子对象里；本 App 的 parseConfigJson 只读顶层 sites。
    const raw: Record<string, Object> = JSON.parse(rewritten) as Record<string, Object>;
    const video: Record<string, Object> = (raw['video'] !== undefined ? raw['video'] : {}) as Record<string, Object>;
    const flat: Record<string, Object> = {};
    for (const k of ['spider', 'jarCache', 'wallpaper', 'homepage', 'sites', 'danmuSearchUrl']) {
      const v: Object | undefined = video[k];
      if (v !== undefined) { flat[k] = v; }
    }
    for (const k of ['spider', 'jarCache', 'wallpaper', 'homepage', 'sites']) {
      const v: Object | undefined = raw[k];
      if (v !== undefined) { flat[k] = v; }
    }
    const out: string = JSON.stringify(flat);
    const siteArr: Object[] = flat['sites'] !== undefined ? flat['sites'] as Object[] : [];
    hilog.info(DOMAIN, 'CatVodNode', 'full-config raw=%{public}d sites=%{public}d',
      text.length, siteArr.length);
    this.configCache = out;
    return out;
  }

  /** 设置页保存 Cookie 后调用，立即刷新到 Node 服务 */
  async syncCredentials(force: boolean = false): Promise<void> {
    if (this.syncing !== null) { return await this.syncing; }
    if (this.credsSynced && !force) { return; }
    this.syncing = this.doSyncCredentials();
    try {
      await this.syncing;
    } finally {
      this.syncing = null;
    }
  }

  private async doSyncCredentials(): Promise<void> {
    await PanConfig.loadAll();
    const headers: Map<string, string> = new Map();
    headers.set('Content-Type', 'application/json');
    const putJson = async (path: string, body: Record<string, string>): Promise<void> => {
      try {
        await httpPut(this.base + path, JSON.stringify(body), headers, 5000, 0);
      } catch (e) {
        hilog.warn(DOMAIN, 'CatVodNode', 'credential write failed path=%{public}s err=%{public}s',
          path, formatError(e));
      }
    };
    const generic = async (provider: string, field: string, value: string): Promise<void> => {
      if (value.length === 0) { return; }
      await putJson('/website/api/credential/' + provider + '/' + field, { 'value': value });
    };
    const kinds: PanKind[] = PanConfig.kinds();
    for (const kind of kinds) {
      const cred: PanCredential = PanConfig.getSync(kind);
      if (kind === 'quark') { await generic('quark', 'cookie', cred.cookie); }
      else if (kind === 'baidu') { await generic('baidu', 'cookie', cred.cookie); }
      else if (kind === 'uc') {
        await generic('uc', 'cookie', cred.cookie);
        await generic('uc', 'token', cred.token);
        await generic('uc', 'refreshtoken', cred.accessToken);
      } else if (kind === 's115') {
        if (cred.cookie.length > 0) {
          await putJson('/website/api/pan115/cookie', { 'value': cred.cookie });
        }
      } else if (kind === 'guangya') {
        if (cred.cookie.length > 0) {
          await putJson('/website/api/guangya/token', { 'value': cred.cookie });
        }
      }
    }
    const bili: string = await BiliConfig.get();
    if (bili.length > 0) {
      await putJson('/website/api/bili/cookie', { 'cookie': bili });
    }
    this.credsSynced = true;
    hilog.info(DOMAIN, 'CatVodNode', 'credentials synced from app settings');
  }

  private async waitHealth(): Promise<void> {
    // 【性能】指数退避：Node 通常在 1~2 秒内就绪，前几次快速探测可显著缩短冷启动等待；
    // 退避到 500ms 后保持，避免长启动场景忙等。总预算保持约 40 秒。
    let delay: number = 100;
    const deadline: number = Date.now() + 40000;
    while (Date.now() < deadline) {
      try {
        const body: string = await httpGet(this.base + '/health', undefined, 2000, 0);
        if (body.length > 0) { return; }
      } catch (_e) {}
      await new Promise<void>((resolve): void => { setTimeout(resolve, delay); });
      if (delay < 500) { delay = Math.min(delay * 2, 500); }
    }
    hilog.error(DOMAIN, 'CatVodNode', 'health timeout native=%{public}s', catvodNode.lastNodeError());
    throw new Error('CatVod Node: /health 探活超时');
  }
}

const instance: CatVodNodeRuntime = new CatVodNodeRuntime();

/** Node.js 运行模式偏好 key：'jit'（V8 JIT，默认）/ 'nojit'（--jitless，兼容性好） */
const NODE_RUN_MODE_KEY: string = 'node_run_mode';

/** 读取用户选择的 Node.js 运行模式，未设置时默认 'jit' */
export async function getNodeRunMode(): Promise<string> {
  try {
    const v: string = await PreferencesUtil.get(NODE_RUN_MODE_KEY, '');
    return v === 'nojit' ? 'nojit' : 'jit';
  } catch (_e) {
    return 'jit';
  }
}

/** 保存 Node.js 运行模式；'jit' 或 'nojit' */
export async function saveNodeRunMode(mode: string): Promise<boolean> {
  const m: string = mode === 'nojit' ? 'nojit' : 'jit';
  try {
    const ok: boolean = await PreferencesUtil.put(NODE_RUN_MODE_KEY, m);
    if (ok) { AppStorage.setOrCreate<string>('nodeRunMode', m); }
    return ok;
  } catch (_e) {
    return false;
  }
}

export function getCatVodNodeRuntime(): CatVodNodeRuntime {
  return instance;
}

export async function stopCatVodNodeRuntime(): Promise<void> {
  try { await getCatVodNodeRuntime().stop(); } catch (_e) {}
}

export function isCatVodMd5Url(url: string): boolean {
  return /\.js\.md5(\?.*)?$/i.test(url.trim());
}

/** 从已保存的配置地址里提取猫源 .js.md5 地址（多线路取第一条），用于冷启动/自愈时拉起 Node */
export async function resolveSavedCatVodMd5Url(): Promise<string> {
  try {
    const raw: string = await PreferencesUtil.get('config_url', '');
    const parts: string[] = raw.split('\n');
    for (const p of parts) {
      const t: string = p.trim();
      if (t.length === 0) continue;
      if (!isCatVodMd5Url(t)) continue;
      return t.startsWith('http://') || t.startsWith('https://') ? t : 'http://' + t;
    }
  } catch (_e) {}
  return '';
}

export function catVodError(e: Object): string {
  return formatError(e);
}

/** 设置页保存凭证后调用；Node 未启动时无需同步 */
export async function syncCatVodCredentials(): Promise<void> {
  if (!instance.isStarted()) { return; }
  await instance.syncCredentials(true);
}
