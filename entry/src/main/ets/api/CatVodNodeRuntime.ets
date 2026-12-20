/**
 * CatVod Node 源运行时（index.js.md5 猫源整包入口）
 *
 * 只处理以 .js.md5 结尾的订阅地址，不影响现有 TVBox JSON / JS / jar 源。
 * .md5 是 32 字节校验值，真正的服务端是同目录 index.js（Node bundle）。
 */
import { NodeRuntime, NodeState } from '@fellow99/node-bridge';
import { httpGet, httpGetBytes, httpPost, formatError } from '../utils/HttpUtil';
import { getInjectedContext } from '../utils/PreferencesUtil';
import { md5 } from '../util/AESUtil';
import { fileIo } from '@kit.CoreFileKit';
import { buffer } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { deviceInfo } from '@kit.BasicServicesKit';

const PORT: number = 18988;
const SUB_DIR: string = 'catvod';
const DOMAIN: number = 0x0001;

class CatVodNodeRuntime {
  private started: boolean = false;
  private starting: Promise<string> | null = null;
  private base: string = 'http://127.0.0.1:' + PORT.toString();

  /** 该 api 是否由本运行时提供（用于 ApiConfig 选择 CatVodNodeSpider） */
  isCatVodApi(api: string): boolean {
    return api.startsWith(this.base + '/spider/');
  }

  getBase(): string {
    return this.base;
  }

  /** 启动（幂等）并返回本地服务基地址 */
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
    // 真机实测：phone 上 libnode.so 的 dlopen 被命名空间策略拒绝，且引导件会直接 exit(1)
    // 导致整个 App 闪退。phone 上明确拒绝，不进入原生启动路径；平板/2in1 仍可用。
    if (deviceInfo.deviceType === 'phone') {
      throw new Error('当前设备不支持内嵌 Node 运行时（phone 的 dlopen 受限），请改用平板/2in1 或外部桥接源');
    }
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

    const runtime = NodeRuntime.getInstance();
    const state: NodeState = runtime.getState();
    if (state !== NodeState.IDLE && !this.started) {
      if (state === NodeState.RUNNING) {
        this.started = true;
        await this.waitHealth();
        return this.base;
      }
      throw new Error('CatVod Node: 运行时状态为 ' + state + '，无法启动（每进程只能启动一次）');
    }

    const result = runtime.start(ctx, {
      scriptPath: jsPath,
      cwd: dir,
      homeDir: dir,
      logPath: dir + '/node.log',
      // 无 ALLOW_WRITABLE_CODE_MEMORY ACL 时用 jitless 兜底；WebAssembly 会失效
      jitless: true,
      env: { 'PORT': PORT.toString(), 'HOST': '127.0.0.1' }
    });
    hilog.info(DOMAIN, 'CatVodNode', 'start result ok=%{public}s msg=%{public}s state=%{public}s',
      String(result.ok), result.message, String(runtime.getState()));
    if (!result.ok) { throw new Error('CatVod Node 启动失败: ' + result.message); }
    await runtime.waitUntilRunning(30000);
    this.started = true;
    hilog.info(DOMAIN, 'CatVodNode', 'running state=%{public}s lastError=%{public}s',
      String(runtime.getState()), runtime.getLastError());
    await this.waitHealth();
    return this.base;
  }

  /** 读取 Node 服务生成的 TVBox 配置，并把相对 api 改写为本地绝对地址 */
  async loadConfigJson(md5Url: string): Promise<string> {
    const base: string = await this.ensure(md5Url);
    const text: string = await httpGet(base + '/full-config', undefined, 20000, 1);
    const rewritten: string = text.replace(/"api"\s*:\s*"\/spider\//g, '"api":"' + base + '/spider/');
    hilog.info(DOMAIN, 'CatVodNode', 'full-config raw=%{public}d rewritten=%{public}d head=%{public}s',
      text.length, rewritten.length, rewritten.substring(0, 120));
    return rewritten;
  }

  private async waitHealth(): Promise<void> {
    for (let i: number = 0; i < 60; i++) {
      try {
        const body: string = await httpGet(this.base + '/health', undefined, 2000, 0);
        if (body.length > 0) { return; }
      } catch (_e) {}
      await new Promise<void>((resolve): void => { setTimeout(resolve, 500); });
    }
    const runtime = NodeRuntime.getInstance();
    hilog.error(DOMAIN, 'CatVodNode', 'health timeout, lastError=%{public}s', runtime.getLastError());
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
