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
import python from 'libpython_napi.so';

const DOMAIN: number = 0x0001;
const TAG: string = 'PythonRuntime';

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

  /** 按文件大小判断是否已释放，避免每次冷启动重复拷贝 10MB zip */
  private extractZip(rawName: string, dstPath: string): string {
    try {
      const dstDir: string = dstPath.substring(0, dstPath.lastIndexOf('/'));
      if (!fs.accessSync(dstDir)) fs.mkdirSync(dstDir, true);
      let ok: boolean = false;
      try {
        ok = fs.statSync(dstPath).size > 0;
      } catch (_e) {
        ok = false;
      }
      if (!ok) {
        const ctx = getContext() as common.UIAbilityContext;
        const data: Uint8Array = ctx.resourceManager.getRawFileContentSync(rawName);
        const f = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
        fs.writeSync(f.fd, data.buffer);
        fs.closeSync(f);
      }
      return '';
    } catch (e) {
      return '释放 ' + rawName + ' 失败: ' + String(e);
    }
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

  private async execRaw(body: string, tag: string): Promise<string> {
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

export const getPythonRuntime = (): PythonRuntimeImpl => new PythonRuntimeImpl();
