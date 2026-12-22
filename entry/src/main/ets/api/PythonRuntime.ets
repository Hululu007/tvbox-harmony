/**
 * PythonRuntime —— 内嵌 CPython 3.12 运行时（懒加载单例）。
 *
 * 职责：
 *   1. 首次使用时把 rawfile 中 python312.zip（标准库）和 site-packages.zip
 *      （requests/urllib3/certifi/charset_normalizer/idna + base.spider）释放到沙箱；
 *   2. dlopen libpython3.12.so 并初始化解释器（由 libpython_napi.so 完成）；
 *   3. 提供 exec(body) 异步执行接口：body 为 Python 源码，需给 RESULT 赋值；
 *      运行时自动注入 CA 证书路径、超时、异常捕获与结果回传。
 *
 * 注意：解释器常驻单实例；native 层 pythonRun 为异步 NAPI + 串行占位，
 * 不会阻塞 UI 线程，也不会触发 GIL 竞争。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import common from '@ohos.app.ability.common';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { buffer } from '@kit.ArkTS';
import { bytesToHex } from '../util/AESUtil';
import python from 'libpython_napi.so';

const DOMAIN: number = 0x0001;
const TAG: string = 'PythonRuntime';

/** 计算字节数组的 SHA256 十六进制串 */
function sha256Hex(data: Uint8Array): string {
  try {
    const gen = cryptoFramework.createMd('SHA256');
    gen.updateSync({ data: data });
    return bytesToHex(gen.digestSync().data);
  } catch (_e) {
    return '';
  }
}

/**
 * 按内容 SHA256 校验释放 rawfile zip 到沙箱。
 * 标记文件 <dst>.sha256 记录 rawfile 内容 hash：App 升级后 zip 内容变化（哪怕大小相同、
 * 版本号不变）也会自动重新解压，解决旧缓存导致 py 源加载失败的问题。
 * 供正式运行时与 PoC 测试页共用同一套校验逻辑。
 */
export function extractRawZip(rawName: string, dstPath: string): string {
  try {
    const dstDir: string = dstPath.substring(0, dstPath.lastIndexOf('/'));
    if (!fs.accessSync(dstDir)) fs.mkdirSync(dstDir, true);
    const ctx = getContext() as common.UIAbilityContext;
    const data: Uint8Array = ctx.resourceManager.getRawFileContentSync(rawName);
    const wantHash: string = sha256Hex(data);
    if (wantHash.length === 0) return '计算 ' + rawName + ' hash 失败';
    const stampPath: string = dstPath + '.sha256';
    let curHash: string = '';
    try { curHash = fs.readTextSync(stampPath).trim(); } catch (_e) { curHash = ''; }
    let fileOk: boolean = false;
    try { fileOk = fs.statSync(dstPath).size > 0; } catch (_e) { fileOk = false; }
    if (fileOk && curHash === wantHash) {
      hilog.info(DOMAIN, TAG, 'zip cached %{public}s sha=%{public}s', rawName, wantHash.substring(0, 12));
      return '';
    }
    const f = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
    fs.writeSync(f.fd, data.buffer);
    fs.closeSync(f);
    const sf = fs.openSync(stampPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
    fs.writeSync(sf.fd, buffer.from(wantHash, 'utf8').buffer);
    fs.closeSync(sf);
    hilog.info(DOMAIN, TAG, 'zip refreshed %{public}s sha=%{public}s (was %{public}s)',
      rawName, wantHash.substring(0, 12), curHash.length > 0 ? curHash.substring(0, 12) : 'none');
    return '';
  } catch (e) {
    return '释放 ' + rawName + ' 失败: ' + String(e);
  }
}

/**
 * native pythonRun 用 g_busy 拒绝并发调用（不排队），多个 py 源同时初始化时会互相失败。
 * 这里用模块级 Promise 链把所有 Python 调用串行化，保证同一时刻只有一个 in-flight 请求。
 */
let g_callChain: Promise<string> = Promise.resolve('');

class PythonRuntimeImpl {
  private home: string = '';
  private started: boolean = false;
  private startTask: Promise<string> | null = null;
  private seq: number = 0;

  private getHome(): string {
    if (this.home.length === 0) {
      const ctx = getContext() as common.UIAbilityContext;
      this.home = ctx.filesDir + '/python';
    }
    return this.home;
  }

  private getCertFile(): string {
    const ctx = getContext() as common.UIAbilityContext;
    return ctx.filesDir + '/ca-bundle.pem';
  }

  /** 按内容 hash 校验是否已释放，避免升级后旧缓存生效 */
  private extractZip(rawName: string, dstPath: string): string {
    return extractRawZip(rawName, dstPath);
  }

  /** 确保标准库与依赖包就绪，返回 PYTHONHOME */
  private prepareHome(): string {
    const home: string = this.getHome();
    const zipDir: string = home + '/lib/python3.12';
    const e1: string = this.extractZip('python/lib/python3.12/python312.zip', zipDir + '/python312.zip');
    if (e1.length > 0) return 'ERR ' + e1;
    const e2: string = this.extractZip('python/site-packages.zip', zipDir + '/site-packages.zip');
    if (e2.length > 0) return 'ERR ' + e2;
    const scratch: string = home + '/scratch';
    if (!fs.accessSync(scratch)) fs.mkdirSync(scratch, true);
    const spiders: string = home + '/spiders';
    if (!fs.accessSync(spiders)) fs.mkdirSync(spiders, true);
    return home;
  }

  /** 懒加载初始化解释器；并发调用共享同一个 Promise */
  async ensureStarted(): Promise<string> {
    if (this.started) return '';
    if (this.startTask !== null) return await this.startTask;
    this.startTask = this.doStart();
    const err: string = await this.startTask;
    this.startTask = null;
    if (err.length === 0) this.started = true;
    return err;
  }

  private async doStart(): Promise<string> {
    try {
      const home: string = this.prepareHome();
      if (home.startsWith('ERR')) return home;
      const extraPath: string = home + '/lib/python3.12/site-packages.zip';
      const certFile: string = this.getCertFile();
      const t0: number = Date.now();
      const err: string = python.pythonInit(home, extraPath, certFile);
      hilog.info(DOMAIN, TAG, 'init err=%{public}s cost=%{public}dms home=%{public}s',
        err.length === 0 ? 'none' : err, Date.now() - t0, home);
      if (err.length > 0) return err;
      // 初始化全局 spider 注册表（解释器生命周期内常驻）
      const boot: string = 'if "__py_spiders" not in globals(): __py_spiders = {}\n' +
        'if "__py_instances" not in globals(): __py_instances = {}\n' +
        'RESULT = "ok"';
      const r: string = await this.execRaw(boot, 'boot');
      if (r.startsWith('ERR:')) return r;
      return '';
    } catch (e) {
      return String(e);
    }
  }

  isStarted(): boolean {
    return this.started;
  }

  pythonHome(): string {
    return this.getHome();
  }

  libDir(): string {
    try { return python.pythonLibDir(); } catch (_e) { return ''; }
  }

  /** 生成带 CA/超时/异常捕获的 launcher，body 需设置 RESULT */
  private buildLauncher(body: string, outPath: string, errPath: string, certFile: string): string {
    const indentBody: string = body.split('\n').map((line: string): string => '    ' + line).join('\n');
    return 'import os, sys, json, traceback, socket\n' +
      'os.environ["SSL_CERT_FILE"] = r\'' + certFile + '\'\n' +
      'os.environ["REQUESTS_CA_BUNDLE"] = r\'' + certFile + '\'\n' +
      'os.environ["CURL_CA_BUNDLE"] = r\'' + certFile + '\'\n' +
      'socket.setdefaulttimeout(15)\n' +
      'try:\n' +
      '    import certifi\n' +
      '    certifi.where = lambda: r\'' + certFile + '\'\n' +
      'except BaseException:\n' +
      '    pass\n' +
      '__out_path = r\'' + outPath + '\'\n' +
      '__err_path = r\'' + errPath + '\'\n' +
      'try:\n' +
      indentBody + '\n' +
      '    __val = RESULT if "RESULT" in globals() else ""\n' +
      '    __text = __val if isinstance(__val, str) else json.dumps(__val, ensure_ascii=False)\n' +
      '    open(__out_path, "w", encoding="utf-8").write(__text)\n' +
      'except BaseException:\n' +
      '    open(__err_path, "w", encoding="utf-8").write(traceback.format_exc()[-4000:])\n';
  }

  /** 执行一段 Python body，返回 RESULT 字符串；异常以 ERR: 开头 */
  async exec(body: string, tag: string = 'call'): Promise<string> {
    const err: string = await this.ensureStarted();
    if (err.length > 0) return 'ERR:Python init failed: ' + err;
    return await this.execRaw(body, tag);
  }

  /** 串行化包装：native pythonRun 为单飞（g_busy），并发调用会被拒绝，必须在 TS 层排队 */
  private async execRaw(body: string, tag: string): Promise<string> {
    const task: Promise<string> = g_callChain.then((): Promise<string> => this.doExecRaw(body, tag));
    g_callChain = task.then((): string => '').catch((): string => '');
    return await task;
  }

  private async doExecRaw(body: string, tag: string): Promise<string> {
    const seq: number = ++this.seq;
    const scratch: string = this.getHome() + '/scratch/' + tag + '_' + seq;
    if (!fs.accessSync(scratch)) fs.mkdirSync(scratch, true);
    const outPath: string = scratch + '/out.txt';
    const errPath: string = scratch + '/err.txt';
    const launcher: string = this.buildLauncher(body, outPath, errPath, this.getCertFile());
    const t0: number = Date.now();
    try {
      const res: string = await python.pythonRun(launcher, outPath, errPath);
      if (res.startsWith('ERR:')) {
        hilog.warn(DOMAIN, TAG, '%{public}s #%{public}d failed: %{public}s',
          tag, seq, res.substring(0, 300));
      } else {
        hilog.info(DOMAIN, TAG, '%{public}s #%{public}d ok %{public}dms len=%{public}d',
          tag, seq, Date.now() - t0, res.length);
      }
      return res;
    } catch (e) {
      return 'ERR:pythonRun exception: ' + String(e);
    } finally {
      // 清理本次 scratch 目录，避免长跑积累临时文件
      try { fs.unlinkSync(outPath); } catch (_e) {}
      try { fs.unlinkSync(errPath); } catch (_e) {}
      try { fs.rmdirSync(scratch); } catch (_e) {}
    }
  }
}

let g_instance: PythonRuntimeImpl | null = null;

/** 模块级单例：所有 py 源共享同一个运行时实例（started 状态、seq 一致） */
export const getPythonRuntime = (): PythonRuntimeImpl => {
  if (g_instance === null) g_instance = new PythonRuntimeImpl();
  return g_instance;
};

/**
 * 关于-诊断用：读取 native 层解释器真实状态（g_started）。
 * 直接访问 native 而非 TS 层状态，避免 init 中/失败时的状态误判。
 */
export function isPythonNativeStarted(): boolean {
  try {
    return python.pythonIsStarted();
  } catch (_e) {
    return false;
  }
}

/** CPython 运行模式：内嵌解释器、懒加载常驻、异步串行执行。 */
export function pythonModeLabel(): string {
  return '内嵌 CPython 3.12（懒加载常驻）';
}
