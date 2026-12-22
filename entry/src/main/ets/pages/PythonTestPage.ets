/**
 * PythonTestPage —— 内嵌 CPython 运行时的验证页。
 * 验证：libpython3.12.so dlopen + Py_Initialize + 标准库/正则/JSON + SSL/TLS 网络。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import common from '@ohos.app.ability.common';
import { PageNav } from '../components/PageNav';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SourceBean } from '../model/SourceBean';
import { PlayInfo } from '../model/Movie';
import { PythonSpider } from '../api/PythonSpider';
import { getPythonRuntime } from '../api/PythonRuntime';
import { httpGet, isGithubUrl, getMirrorSites } from '../utils/HttpUtil';
import python from 'libpython_napi.so';

const DOMAIN: number = 0x0001;

@Entry
@Component
struct PythonTestPage {
  @State result: string = '未开始';
  @State pyResult: string = '';
  @State busy: boolean = false;
  @State stage: string = '';
  private context = getContext(this) as common.UIAbilityContext;

  aboutToAppear(): void {
    // 由 --ps poc python 进入时自动跑一次验证，便于无人值守真机验证
    hilog.info(DOMAIN, 'PythonNapi', 'PythonTestPage aboutToAppear, auto PoC');
    // 顺带验证 GitHub 镜像回退链路（直连失败/404 后经配置的镜像重试），结果写入 hilog
    this.testMirrorFallback();
    setTimeout(() => { this.runPoC(); }, 200);
  }

  /** 网络诊断：确认 isGithubUrl 识别与镜像列表读取，并触发一次 GitHub 下载验证回退链路 */
  private async testMirrorFallback(): Promise<void> {
    // 用一个确定不存在的 GitHub raw 文件：直连返回 404 -> 触发回退到镜像候选，
    // 从日志的 "mirror fallback try#N" 可证实回退链路确实被走到（镜像同样 404 属预期）。
    const testUrl: string = 'https://raw.githubusercontent.com/Wyf841015/tvbox-harmony/main/__mirror_fallback_probe_404__.py';
    hilog.info(DOMAIN, 'PythonNapi', 'MirrorDiag isGithub=%{public}d sites=%{public}d url=%{public}s',
      isGithubUrl(testUrl) ? 1 : 0, getMirrorSites().length, testUrl);
    try {
      const text: string = await httpGet(testUrl, undefined, 12000, 0);
      hilog.info(DOMAIN, 'PythonNapi', 'MirrorDiag httpGet OK len=%{public}d', text.length);
    } catch (e) {
      hilog.warn(DOMAIN, 'PythonNapi', 'MirrorDiag httpGet failed: %{public}s', String(e));
    }
  }

  /** 用内置离线 test_spider.py 端到端验证 PythonSpider 全方法链路 */
  private async runPySpiderTest(): Promise<void> {
    this.pyResult = '进行中…';
    try {
      const home: string = this.context.filesDir + '/python';
      const spiderDir: string = home + '/spiders';
      if (!fs.accessSync(spiderDir)) fs.mkdirSync(spiderDir, true);
      const localPy: string = spiderDir + '/py_selftest.py';
      if (!fs.accessSync(localPy)) {
        const data: Uint8Array = this.context.resourceManager.getRawFileContentSync('python/test_spider.py');
        const f = fs.openSync(localPy, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
        fs.writeSync(f.fd, data.buffer);
        fs.closeSync(f);
      }
      const bean: SourceBean = {
        key: 'py_selftest', name: 'Python 自测源', api: localPy, type: 3,
        searchable: 1, quickSearch: 1, filterable: 1, playerUrl: '',
        ext: '', jar: '', categories: [], playerType: -1, timeout: 0,
        clickSelector: '', style: ''
      };
      const sp: PythonSpider = new PythonSpider();
      sp.init(bean);
      const rHome: string = await sp.homeContent(true);
      const rCat: string = await sp.categoryContent('1', 2, new Map<string, string>());
      const rDetail: string = await sp.detailContent(['vod_1']);
      const rSearch: string = await sp.searchContent('测试', false, 1);
      const rPlay: PlayInfo | null = await sp.playerContent('test', 'https://example.com/a.m3u8');
      const lines: string[] = [
        '[home] ' + rHome,
        '[category] ' + rCat,
        '[detail] ' + rDetail,
        '[search] ' + rSearch,
        '[play] ' + (rPlay ? rPlay.url : 'null')
      ];
      this.pyResult = lines.join('\n');
      hilog.info(DOMAIN, 'PythonNapi', 'PySpider test:\n%{public}s', this.pyResult);
      sp.destroy();
    } catch (e) {
      this.pyResult = '[EXCEPTION] ' + String(e);
      hilog.error(DOMAIN, 'PythonNapi', 'PySpider test error: %{public}s', String(e));
    }
  }

  /** 把 rawfile 里的 python312.zip 释放到沙箱 filesDir（rawfile 路径含子目录） */
  private extractStdlib(): string {
    const home: string = this.context.filesDir + '/python';
    const zipDir: string = home + '/lib/python3.12';
    const zipPath: string = zipDir + '/python312.zip';
    try {
      if (!fs.accessSync(home)) fs.mkdirSync(home, true);
      if (!fs.accessSync(zipDir)) fs.mkdirSync(zipDir, true);
      let needCopy: boolean = true;
      try {
        needCopy = fs.statSync(zipPath).size <= 0;
      } catch (_e) {
        needCopy = true;
      }
      if (needCopy) {
        const data: Uint8Array = this.context.resourceManager.getRawFileContentSync('python/lib/python3.12/python312.zip');
        const f = fs.openSync(zipPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
        fs.writeSync(f.fd, data.buffer);
        fs.closeSync(f);
      }
      const spPath: string = zipDir + '/site-packages.zip';
      let needSp: boolean = true;
      try {
        needSp = fs.statSync(spPath).size <= 0;
      } catch (_e) {
        needSp = true;
      }
      if (needSp) {
        const sp: Uint8Array = this.context.resourceManager.getRawFileContentSync('python/site-packages.zip');
        const f = fs.openSync(spPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
        fs.writeSync(f.fd, sp.buffer);
        fs.closeSync(f);
      }
      return home;
    } catch (e) {
      return 'ERR extractStdlib: ' + String(e);
    }
  }

  private async runPoC(): Promise<void> {
    this.busy = true;
    this.result = '';
    let progressTimer: number = -1;
    try {
      this.stage = '1/4 释放标准库 zip';
      const home: string = this.extractStdlib();
      if (home.startsWith('ERR')) { this.result = home; this.busy = false; return; }
      this.result += '[OK] 标准库 zip 就绪: ' + home + '\n';

      const certFile: string = this.context.filesDir + '/ca-bundle.pem';
      const extraPath: string = home + '/lib/python3.12/site-packages.zip';
      this.stage = '2/4 初始化解释器';
      const initErr: string = python.pythonInit(home, extraPath, certFile);
      if (initErr.length > 0) {
        this.result += '[FAIL] Py_Initialize: ' + initErr + '\n';
        this.busy = false;
        return;
      }
      this.result += '[OK] Py_Initialize 成功\n';
      this.result += '    libDir: ' + python.pythonLibDir() + '\n';

      this.stage = '3/4 执行内联脚本';
      const scratch: string = this.context.filesDir + '/python/scratch';
      if (!fs.accessSync(scratch)) fs.mkdirSync(scratch, true);
      const progPath: string = scratch + '/progress.txt';
      progressTimer = setInterval(() => {
        try {
          if (fs.accessSync(progPath)) {
            const content: string = fs.readTextSync(progPath);
            hilog.info(DOMAIN, 'PythonNapi', 'progress: %{public}s', content.trim());
          }
        } catch (_e) {}
      }, 1000);
      // 路径内联进源码（CPython 快照 os.environ，setenv 无效）
      const launcher: string =
        '__py_result = ""\n' +
        '__err_text = ""\n' +
        'import sys, json, re, traceback\n' +
        'prog = open(r\'' + progPath + '\', "w", encoding="utf-8", buffering=1)\n' +
        'def mark(s):\n' +
        '    prog.write(s + "\\n"); prog.flush()\n' +
        'lines = []\n' +
        'lines.append("version=" + sys.version.split()[0])\n' +
        'lines.append("json=" + json.dumps({"a": 1, "b": [1,2,3]}, ensure_ascii=False))\n' +
        'lines.append("regex=" + str(re.findall(r"\\d+", "abc123def456")))\n' +
        'mark("stdlib ok")\n' +
        'try:\n' +
        '    mark("import ssl...")\n' +
        '    import ssl, socket, urllib.request\n' +
        '    lines.append("ssl=" + ssl.OPENSSL_VERSION)\n' +
        '    socket.setdefaulttimeout(6)\n' +
        '    mark("request...")\n' +
        '    req = urllib.request.Request("https://www.baidu.com", headers={"User-Agent": "Mozilla/5.0"})\n' +
        '    with urllib.request.urlopen(req, timeout=6) as r:\n' +
        '        body = r.read()\n' +
        '        lines.append("https=" + str(r.status) + " bytes=" + str(len(body)))\n' +
        '    mark("request done")\n' +
        '    import os\n' +
        '    os.environ["REQUESTS_CA_BUNDLE"] = r\'' + certFile + '\'\n' +
        '    import certifi\n' +
        '    certifi.where = lambda: r\'' + certFile + '\'\n' +
        '    import requests\n' +
        '    lines.append("requests=" + requests.__version__)\n' +
        '    r2 = requests.get("https://www.baidu.com", timeout=6)\n' +
        '    lines.append("requests_http=" + str(r2.status_code) + " bytes=" + str(len(r2.content)))\n' +
        '    mark("requests done")\n' +
        'except Exception as e:\n' +
        '    lines.append("net_err=" + type(e).__name__ + ":" + str(e)[:160])\n' +
        '    mark("request err")\n' +
        '__py_result = "\\n".join(lines)\n' +
        'mark("all done")\n';
      const out: string = await python.pythonRun(launcher);
      this.result += '[OK] pythonRun 返回长度=' + out.length + '\n';
      this.result += '---- 输出 ----\n' + out + '\n--------------\n';
      this.stage = '4/4 完成';
      this.result += out.startsWith('ERR:') ? '[FAIL] 脚本执行出错\n' : '[OK] PoC 全流程通过\n';
    } catch (e) {
      this.result += '[EXCEPTION] ' + String(e) + '\n';
    }
    if (progressTimer !== -1) clearInterval(progressTimer);
    this.busy = false;
    hilog.info(DOMAIN, 'PythonNapi', 'PoC result:\n%{public}s', this.result);
    await this.runPySpiderTest();
    await this.runIsolationTest();
    await this.runOverlapTest();
    await this.runKeyedMutexTest();
  }

  /** 验证每次 pythonRun 的独立 globals 隔离：并发 4 路不同结果 + 1 路异常混合 */
  private async runIsolationTest(): Promise<void> {
    this.stage = '5/7 验证并发隔离';
    const bodies: string[] = [];
    const want: string[] = [];
    for (let i: number = 0; i < 4; i++) {
      bodies.push('import time\ntime.sleep(0.12)\nRESULT = "iso_' + i + '_" + str(' + (i * 7) + ')\n');
      want.push('iso_' + i + '_' + String(i * 7));
    }
    const results: string[] = await Promise.all(
      bodies.map((b: string): Promise<string> => getPythonRuntime().exec(b, 'iso'))
    );
    let ok: boolean = results.length === want.length;
    for (let i: number = 0; i < want.length; i++) {
      if (results[i] !== want[i]) ok = false;
    }
    const errBodies: string[] = [
      'RESULT = "ok_a"',
      'raise RuntimeError("iso_err_1")',
      'RESULT = "ok_c"'
    ];
    const errResults: string[] = await Promise.all(
      errBodies.map((b: string): Promise<string> => getPythonRuntime().exec(b, 'iso_err'))
    );
    const errOk: boolean = errResults.length === 3
      && errResults[0] === 'ok_a'
      && errResults[1].startsWith('ERR:') && errResults[1].includes('iso_err_1')
      && errResults[2] === 'ok_c';
    this.result += ok
      ? '[OK] 并发隔离 4/4 结果正确（无串数据）\n'
      : '[FAIL] 并发隔离串数据: ' + JSON.stringify(results) + '\n';
    this.result += errOk
      ? '[OK] 异常隔离正确（ERR 仅落在对应调用）\n'
      : '[FAIL] 异常隔离: ' + JSON.stringify(errResults) + '\n';
    hilog.info(DOMAIN, 'PythonNapi', 'isolation ok=%{public}d errOk=%{public}d results=%{public}s',
      ok ? 1 : 0, errOk ? 1 : 0, JSON.stringify(results));
    this.stage = '5/7 完成';
  }

  /**
   * 验证有界并发池（3 路）：
   *  - 3 路 time.sleep(0.5) 应重叠，总耗时接近单路而非 3 倍；
   *  - 5 路应被 3 路上限约束，总耗时约 2 个批次，验证 FIFO 排队生效。
   */
  private async runOverlapTest(): Promise<void> {
    this.stage = '6/7 验证并发重叠耗时';
    const body: string = 'import time\ntime.sleep(0.5)\nRESULT = "sleep_ok"\n';

    const t0: number = Date.now();
    const one: string[] = await Promise.all([
      getPythonRuntime().exec(body, 'ovl1')
    ]);
    const singleMs: number = Date.now() - t0;

    const t1: number = Date.now();
    const three: string[] = await Promise.all([
      getPythonRuntime().exec(body, 'ovl3a'),
      getPythonRuntime().exec(body, 'ovl3b'),
      getPythonRuntime().exec(body, 'ovl3c')
    ]);
    const threeMs: number = Date.now() - t1;

    const t2: number = Date.now();
    const five: string[] = await Promise.all([
      getPythonRuntime().exec(body, 'ovl5a'),
      getPythonRuntime().exec(body, 'ovl5b'),
      getPythonRuntime().exec(body, 'ovl5c'),
      getPythonRuntime().exec(body, 'ovl5d'),
      getPythonRuntime().exec(body, 'ovl5e')
    ]);
    const fiveMs: number = Date.now() - t2;

    let allOk: boolean = one.length === 1 && one[0] === 'sleep_ok';
    for (const s of three) {
      if (s !== 'sleep_ok') allOk = false;
    }
    for (const s of five) {
      if (s !== 'sleep_ok') allOk = false;
    }
    // 3 路重叠：应明显小于单路的 2 倍；5 路受 3 并发限制：约两批，故 >1.4 倍且 <2.7 倍
    const overlapOk: boolean = threeMs < singleMs * 1.8;
    const boundedOk: boolean = fiveMs > singleMs * 1.4 && fiveMs < singleMs * 2.7;

    this.result += '[INFO] 重叠耗时: 1路=' + singleMs + 'ms 3路=' + threeMs + 'ms 5路=' + fiveMs + 'ms\n';
    this.result += overlapOk
      ? '[OK] 3 路执行重叠（网络等待期并发）\n'
      : '[FAIL] 3 路未重叠，仍被串行化\n';
    this.result += boundedOk
      ? '[OK] 5 路受 3 并发上限约束（FIFO 排队生效）\n'
      : '[FAIL] 5 路耗时异常，并发池上限未生效\n';
    this.result += allOk ? '[OK] 重叠测试全部返回正确结果\n' : '[FAIL] 重叠测试串数据\n';
    hilog.info(DOMAIN, 'PythonNapi', 'overlap single=%{public}dms three=%{public}dms five=%{public}dms',
      singleMs, threeMs, fiveMs);
    hilog.info(DOMAIN, 'PythonNapi', 'overlapOk=%{public}d boundedOk=%{public}d allOk=%{public}d',
      overlapOk ? 1 : 0, boundedOk ? 1 : 0, allOk ? 1 : 0);
    this.stage = '6/7 完成';
  }

  /** 构造带 sleep 的源级串行测试 spider（复用同一个离线脚本，key 不同即视为不同源） */
  private makeKmSpider(key: string, api: string): PythonSpider {
    const bean: SourceBean = {
      key: key, name: key, api: api, type: 3,
      searchable: 1, quickSearch: 1, filterable: 1, playerUrl: '',
      ext: '', jar: '', categories: [], playerType: -1, timeout: 0,
      clickSelector: '', style: ''
    };
    const sp: PythonSpider = new PythonSpider();
    sp.init(bean);
    return sp;
  }

  /**
   * 验证源级 KeyedMutex：同一 spider 实例的操作串行（约 2×0.35s），
   * 不同 key 的操作并发（约 1×0.35s，仍走 native 3 路并发池）。
   */
  private async runKeyedMutexTest(): Promise<void> {
    this.stage = '7/7 验证源级串行';
    try {
      const home: string = this.context.filesDir + '/python';
      const spiderDir: string = home + '/spiders';
      if (!fs.accessSync(spiderDir)) fs.mkdirSync(spiderDir, true);
      const script: string =
        '# -*- coding: utf-8 -*-\n' +
        'import time\n' +
        'from base.spider import Spider\n' +
        'class Spider(Spider):\n' +
        '    def init(self, extend=""):\n' +
        '        pass\n' +
        '    def homeContent(self, filter):\n' +
        '        time.sleep(0.35)\n' +
        '        return \'{"list":[]}\'\n';
      const pathA: string = spiderDir + '/py_km_a.py';
      const pathB: string = spiderDir + '/py_km_b.py';
      const paths: string[] = [pathA, pathB];
      for (const p of paths) {
        const f = fs.openSync(p, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
        fs.writeSync(f.fd, script);
        fs.closeSync(f);
      }
      const spA: PythonSpider = this.makeKmSpider('py_km_a', pathA);
      const spB: PythonSpider = this.makeKmSpider('py_km_b', pathB);

      // 预热：首次加载含 import/init，不计入耗时
      await Promise.all([spA.homeContent(true), spB.homeContent(true)]);

      const t0: number = Date.now();
      const same: string[] = await Promise.all([
        spA.homeContent(true), spA.homeContent(true)
      ]);
      const sameMs: number = Date.now() - t0;

      const t1: number = Date.now();
      const cross: string[] = await Promise.all([
        spA.homeContent(true), spB.homeContent(true)
      ]);
      const crossMs: number = Date.now() - t1;

      let resultsOk: boolean = same.length === 2 && cross.length === 2;
      for (const s of same) {
        if (!s.includes('"list"')) resultsOk = false;
      }
      for (const s of cross) {
        if (!s.includes('"list"')) resultsOk = false;
      }
      // 同源串行约 2×350ms；跨源并发约 1×350ms
      const serialOk: boolean = sameMs > 550 && sameMs < 1400;
      const parallelOk: boolean = crossMs > 250 && crossMs < 800;

      this.result += '[INFO] 源级串行: 同源2路=' + sameMs + 'ms 跨源2路=' + crossMs + 'ms\n';
      this.result += serialOk ? '[OK] 同源操作已串行（避免实例竞争）\n' : '[FAIL] 同源未串行\n';
      this.result += parallelOk ? '[OK] 跨源操作并发（native 并发池生效）\n' : '[FAIL] 跨源未并发\n';
      this.result += resultsOk ? '[OK] 串行/并发结果均正确\n' : '[FAIL] 结果异常\n';
      hilog.info(DOMAIN, 'PythonNapi', 'keyedMutex same=%{public}dms cross=%{public}dms', sameMs, crossMs);
      hilog.info(DOMAIN, 'PythonNapi', 'keyed serialOk=%{public}d parallelOk=%{public}d resultsOk=%{public}d',
        serialOk ? 1 : 0, parallelOk ? 1 : 0, resultsOk ? 1 : 0);
      spA.destroy();
      spB.destroy();
    } catch (e) {
      this.result += '[EXCEPTION] 源级串行测试: ' + String(e) + '\n';
      hilog.error(DOMAIN, 'PythonNapi', 'keyedMutex test error: %{public}s', String(e));
    }
    this.stage = '7/7 完成';
  }

  build() {
    Column() {
      PageNav({ title: 'Python 运行时 PoC', showBack: true }) {
        Scroll() {
          Column({ space: 12 }) {
            Text('验证内嵌 CPython 3.12 能否在鸿蒙真机运行。')
              .fontSize(14).fontColor('#666666')
            Button(this.busy ? ('进行中: ' + this.stage) : '开始验证')
              .fontSize(16).width('100%').height(44)
              .enabled(!this.busy)
              .onClick(() => { this.runPoC(); })
            Text(this.result)
              .fontSize(13).fontColor('#222222').width('100%')
              .lineHeight(20)
            Text('PySpider 全方法自测')
              .fontSize(15).fontWeight(FontWeight.Medium).margin({ top: 12 })
            Text(this.pyResult)
              .fontSize(12).fontColor('#333333').width('100%')
              .lineHeight(18)
          }
          .padding({ top: 68, left: 16, right: 16, bottom: 16 })
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
      }
    }
    .width('100%').height('100%')
  }
}
