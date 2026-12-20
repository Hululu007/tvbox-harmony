/**
 * CatVod Node 源运行时（index.js.md5 猫源整包入口）
 *
 * 只处理以 .js.md5 结尾的订阅地址，不影响现有 TVBox JSON / JS / jar 源。
 * .md5 是 32 字节校验值，真正的服务端是同目录 index.js（Node bundle）。
 *
 * 启动用 entry 模块自编译的 libcatvod_node_napi.so（裸名 dlopen libnode.so），
 * 与 libjvm_napi.so 同 namespace；不用 HAR 的 libnode_bridge.so（真机闪退）。
 */
import { httpGet, httpGetBytes, formatError } from '../utils/HttpUtil';
import { getInjectedContext } from '../utils/PreferencesUtil';
import { md5 } from '../util/AESUtil';
import { fileIo } from '@kit.CoreFileKit';
import { buffer } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { startNode, isNodeStarted, lastNodeError } from 'libcatvod_node_napi.so';

const PORT: number = 18988;
const SUB_DIR: string = 'catvod';
const DOMAIN: number = 0x0001;

class CatVodNodeRuntime {
  private started: boolean = false;
  private starting: Promise<string> | null = null;
  private base: string = 'http://127.0.0.1:' + PORT.toString();

  isCatVodApi(api: string): boolean {
    return api.startsWith(this.base + '/spider/');
  }

  getBase(): string {
    return this.base;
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

    if (!fileIo.accessSync(jsPath)) {
      const jsUrl: string = md5Url.replace(/\.md5(\?.*)?$/, '');
      const expected: string = (await httpGet(md5Url, undefined, 20000, 1)).trim().toLowerCase();
      if (!/^[0-9a-f]{32}$/.test(expected)) { throw new Error('CatVod Node: .md5 文件内容不是 32 位哈希'); }
      const bytes: Uint8Array = await httpGetBytes(jsUrl, undefined, 120000);
      const text: string = buffer.from(bytes.buffer).toString('utf8');
      const actual: string = (await md5(text)).toLowerCase();
      if (actual !== expected) {
        throw new Error('CatVod Node: index.js 校验失败（期望 ' + expected + '，实际 ' + actual + '）');
      }
      const f = fileIo.openSync(jsPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, bytes.buffer);
      } finally {
        fileIo.closeSync(f);
      }
    }

    const logPath: string = dir + '/node.log';
    if (!isNodeStarted()) {
      const err: string = startNode(jsPath, dir, logPath, true);
      hilog.info(DOMAIN, 'CatVodNode', 'startNode err=%{public}s native=%{public}s',
        err, lastNodeError());
      if (err.length > 0) { throw new Error('CatVod Node 启动失败: ' + err); }
    }
    this.started = true;
    await this.waitHealth();
    return this.base;
  }

  /** 读取 Node 服务生成的 TVBox 配置，并把相对 api 改写为本地绝对地址 */
  async loadConfigJson(md5Url: string): Promise<string> {
    const base: string = await this.ensure(md5Url);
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
    // 顶层同名项优先（若猫源以后直接给标准 TVBox 配置）
    for (const k of ['spider', 'jarCache', 'wallpaper', 'homepage', 'sites']) {
      const v: Object | undefined = raw[k];
      if (v !== undefined) { flat[k] = v; }
    }
    const out: string = JSON.stringify(flat);
    const siteArr: Object[] = flat['sites'] !== undefined ? flat['sites'] as Object[] : [];
    hilog.info(DOMAIN, 'CatVodNode', 'full-config raw=%{public}d rewritten=%{public}d sites=%{public}d',
      text.length, rewritten.length, siteArr.length);
    return out;
  }

  private async waitHealth(): Promise<void> {
    for (let i: number = 0; i < 80; i++) {
      try {
        const body: string = await httpGet(this.base + '/health', undefined, 2000, 0);
        if (body.length > 0) { return; }
      } catch (_e) {}
      await new Promise<void>((resolve): void => { setTimeout(resolve, 500); });
    }
    hilog.error(DOMAIN, 'CatVodNode', 'health timeout native=%{public}s', lastNodeError());
    throw new Error('CatVod Node: /health 探活超时');
  }
}

const instance: CatVodNodeRuntime = new CatVodNodeRuntime();

export function getCatVodNodeRuntime(): CatVodNodeRuntime {
  return instance;
}

export function isCatVodMd5Url(url: string): boolean {
  return /\.js\.md5(\?.*)?$/i.test(url.trim());
}

export function catVodError(e: Object): string {
  return formatError(e);
}
