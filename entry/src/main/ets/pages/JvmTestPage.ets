/**
 * JvmTestPage —— 内嵌 JVM 跑 TVBox spider 的最小验证页。
 * 侧载专用诊断工具：验证 libjvm.so 能否在 HAP 内启动 + 花卷 spider 能否出数据。
 */
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { bundleManager } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { writeRuleTextToUri } from '../api/GuardRuleStore';
import common from '@ohos.app.ability.common';
import { SafeAreaBinding } from '../utils/SafeAreaHelper';
import { fileIo as fs } from '@kit.CoreFileKit';
import jvm from 'libjvm_napi.so';
import { PageNav } from '../components/PageNav';

@Entry
@Component
struct JvmTestPage {
  @State result: string = '未开始';
  @State jreHome: string = '';
  @State jreDataHome: string = '';
  @State classPath: string = '';
  @State lightMode: boolean = false;
  @State copyHint: string = '';
  private context = getContext(this) as common.UIAbilityContext;
  @State topInset: number = 38;
  @State bottomInset: number = AppStorage.get<number>('SAFE_BOTTOM') ?? 0;
  @State leftInset: number = AppStorage.get<number>('SAFE_LEFT') ?? 0;
  @State rightInset: number = AppStorage.get<number>('SAFE_RIGHT') ?? 0;
  private safeArea: SafeAreaBinding = new SafeAreaBinding();

  aboutToAppear() {
    this.safeArea.init(this.context, {
      setTop: (v: number): void => { if (v > 0) this.topInset = v; },
      setBottom: (v: number): void => { this.bottomInset = v; },
      setLeft: (v: number): void => { this.leftInset = v; },
      setRight: (v: number): void => { this.rightInset = v; }
    });
    // jadx 布局：JRE 在 <bundle>/libs/arm64/jre/（真机把 arm64-v8a 规范化为 arm64），
    // 由 native 从 libjvm_napi.so 同级的 jre 子目录加载（RPATH=$ORIGIN/jre/lib/server）。
    // resfile 只放 spider class（jvm-host）和 jvm-options.txt。
    // jreHome/jreDataHome 仍传 resfile/jre：native 用它拼 jvm-options.txt 路径（/../ = resfile）。
    const resfile = this.context.resourceDir;  // .../bundle/entry/resources/resfile
    this.jreHome = resfile + '/jre';
    this.jreDataHome = resfile + '/jre';
    const host = resfile + '/jvm-host';
    // 必须与 JvmBoot 的 classPath 完全一致（含 dex2jar 工具链），否则诊断结果不代表真实运行环境
    const jars = host + '/lib/lmw-classes.jar:' + host + '/lib/json.jar:' +
      host + '/lib/gson.jar:' + host + '/lib/okhttp.jar:' + host + '/lib/okio.jar:' +
      host + '/lib/kotlin-stdlib.jar:' +
      host + '/lib/dex-translator-v2.4.jar:' + host + '/lib/dex-reader-v2.4.jar:' +
      host + '/lib/dex-reader-api-v2.4.jar:' + host + '/lib/dex-ir-v2.4.jar:' +
      host + '/lib/asm-9.5.jar:' + host + '/lib/asm-commons-9.5.jar:' +
      host + '/lib/asm-tree-9.5.jar:' + host + '/lib/asm-util-9.5.jar:' +
      host + '/lib/asm-analysis-9.5.jar';
    this.classPath = host + ':' + jars;
    // 页面一进来就显示准确的诊断数据（完整 classPath + 实际文件探测），不再显示截断的假路径
    this.result = this.buildHeaderText();
  }

  /** 生成准确的诊断头部信息（路径、版本、JRE 文件实测结果） */
  aboutToDisappear(): void { this.safeArea.close(); }

  private buildHeaderText(): string {
    const lines: string[] = [];
    lines.push('鸿视 JVM 诊断信息');
    lines.push('导出时间: ' + new Date().toLocaleString());
    try {
      const info: bundleManager.BundleInfo =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      lines.push('应用版本: ' + info.versionName + ' (' + info.versionCode + ')');
    } catch (_e) {}
    lines.push('运行模式: ' + (AppStorage.get<string>('jvmRunMode') ?? '未知'));
    lines.push('RWX 探测: ' + (AppStorage.get<string>('jvmProbe') ?? '未探测'));
    lines.push('jar 转换: Go 原生 (javajive)');
    lines.push('bundleCodeDir: ' + this.context.bundleCodeDir);
    lines.push('resourceDir: ' + this.context.resourceDir);
    lines.push('filesDir: ' + this.context.filesDir);
    lines.push('jreHome(传参): ' + this.jreHome);
    lines.push('jreDataHome(传参): ' + this.jreDataHome);
    lines.push('classPath(完整): ' + this.classPath);
    lines.push('');
    lines.push('JRE 实际文件探测（libs/<abi>/jre）:');
    lines.push(this.probeRealJre());
    lines.push('');
    lines.push('文件存在性检查:');
    lines.push(this.probePaths());
    return lines.join('\n');
  }

  /** 导出诊断信息到用户选择的文件 */
  private async exportDiag(): Promise<void> {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const dp = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSaveOptions();
      opt.newFileNames = ['hongshi_diag'];
      opt.fileSuffixChoices = ['文本文件|txt'];
      const uris: string[] = await dp.save(opt);
      if (uris.length === 0) return;
      const text: string = this.buildHeaderText() + '\n\n--- 最近测试输出 ---\n' + this.result;
      const ok: boolean = writeRuleTextToUri(uris[0], text);
      this.copyHint = ok ? '✓ 已导出诊断信息到所选文件' : '导出写入失败';
    } catch (e) {
      this.copyHint = '导出异常: ' + JSON.stringify(e);
    }
  }

  /** 探测 JRE 文件在真机上的实际位置（jadx 布局：libs/<abi>/jre/）*/
  private probePaths(): string {
    const lines: string[] = [];
    // bundle 根 = bundleCodeDir 去掉末尾 /entry/code 或 /code（真机实测 /data/storage/el1/bundle/libs/arm64/jre）
    const code = this.context.bundleCodeDir;
    let bundleRoot = code.replace(/\/entry\/code$/, '').replace(/\/code$/, '');
    // 真机把 arm64-v8a 规范化为 arm64，两种都探测
    const abis = ['arm64', 'arm64-v8a'];
    for (const abi of abis) {
      const jre = bundleRoot + '/libs/' + abi + '/jre';
      lines.push('--- ' + jre + ' ---');
      for (const rel of ['lib/server/libjvm.so', 'lib/modules', 'lib/libjava.so', 'lib/libjimage.so', 'conf/security/java.security']) {
        let ok = false;
        try { ok = fs.accessSync(jre + '/' + rel); } catch (_e) { ok = false; }
        lines.push((ok ? '✓ ' : '✗ ') + rel);
      }
    }
    // spider class（resfile/jvm-host）
    const host = this.context.resourceDir + '/jvm-host';
    let clsOk = false;
    try { clsOk = fs.accessSync(host + '/SpiderRunner.class'); } catch (_e) { clsOk = false; }
    lines.push((clsOk ? '✓ ' : '✗ ') + host + '/SpiderRunner.class');
    return lines.join('\n');
  }

  /** jar 缓存诊断：按新机制看「缓存 jar → 解压 dex → Go 转换产物」 */
  private probeJarCache(): string {
    const lines: string[] = [];
    const dir: string = this.context.filesDir;
    try {
      let jars: number = 0;
      let jarBytes: number = 0;
      let dex: number = 0;
      let converted: number = 0;
      const names: string[] = fs.listFileSync(dir);
      for (const n of names) {
        const full: string = dir + '/' + n;
        if (n.startsWith('cspjar_') && n.endsWith('.zip')) {
          jars++;
          try { jarBytes += fs.statSync(full).size; } catch (_e) {}
        }
        if ((n.startsWith('godex_') || n.startsWith('jvmguard_')) && n.endsWith('.jar')) { converted++; }
        if (n.startsWith('csp_')) {
          try {
            if (fs.statSync(full).isDirectory() && fs.accessSync(full + '/classes.dex')) { dex++; }
          } catch (_e) {}
        }
      }
      lines.push('缓存 jar(zip): ' + jars + ' 个 / ' + Math.round(jarBytes / 1024) + ' KB');
      lines.push('已解压 classes.dex: ' + dex + ' 份');
      lines.push('已转换 class jar: ' + converted + ' 个');
      lines.push('运行模式: ' + (AppStorage.get<string>('jvmRunMode') ?? '未知'));
      lines.push('RWX 探测: ' + (AppStorage.get<string>('jvmProbe') ?? '未探测'));
      lines.push('dex2jar 引擎: Go 原生 (javajive)');
    } catch (e) {
      lines.push('读取缓存失败: ' + JSON.stringify(e));
    }
    return lines.join('\n');
  }

  /** 用已缓存的 classes.dex 直接自测 Go dex2jar（不走 JVM Java 路径） */
  private testGoDex2Jar(): void {
    const dir: string = this.context.filesDir;
    let dexPath: string = '';
    try {
      const names: string[] = fs.listFileSync(dir);
      for (const n of names) {
        if (n.startsWith('csp_')) {
          const full: string = dir + '/' + n;
          try {
            if (fs.statSync(full).isDirectory() && fs.accessSync(full + '/classes.dex')) {
              dexPath = full + '/classes.dex';
              break;
            }
          } catch (_e) {}
        }
      }
    } catch (_e) {}
    if (dexPath.length === 0) {
      this.result = '未找到缓存 classes.dex。请先跑一次源检测，生成 csp_* 目录后再自测。';
      return;
    }
    try {
      const out: string = dir + '/diag_godex.jar';
      const r: string = jvm.convertDexToJar(dexPath, out);
      this.result = 'Go dex2jar 自测（新机制）\n输入: ' + dexPath +
        '\n输出: ' + out + '\n结果: ' + r.substring(0, 800);
    } catch (e) {
      this.result = 'Go dex2jar 异常: ' + JSON.stringify(e);
    }
  }

  /** native 探测真实 JRE 位置：JRE 随包在 libs/<abi>/jre，不在 resfile/jre */
  private probeRealJre(): string {
    const code: string = this.context.bundleCodeDir;
    const root: string = code.replace(/\/entry\/code$/, '').replace(/\/code$/, '');
    const candidates: string[] = [root + '/libs/arm64/jre', root + '/libs/arm64-v8a/jre'];
    const lines: string[] = [];
    for (const path of candidates) {
      try {
        lines.push(path + ': ' + jvm.probeJre(path));
      } catch (e) {
        lines.push(path + ': 异常 ' + JSON.stringify(e));
      }
    }
    lines.push('说明: jreHome 传参=' + this.jreHome + ' 仅用于 native 拼 jvm-options 路径，不是 JRE 实际位置');
    return lines.join('\n');
  }

  /** 复制结果到剪贴板 */
  private copyResult() {
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.result);
      pasteboard.getSystemPasteboard().setDataSync(data);
      this.copyHint = '✓ 已复制 ' + this.result.length + ' 字';
    } catch (e) {
      this.copyHint = '复制失败: ' + JSON.stringify(e);
    }
  }

  private runTest(useInterpreter: number) {
    try {
      this.result = this.buildHeaderText() + '\n\n启动 JVM' + (useInterpreter ? '(-Xint)' : '') + '...';
      const r1: string = jvm.jreStart(this.jreHome, this.jreDataHome, this.classPath, this.context.bundleCodeDir, useInterpreter, this.context.filesDir);
      this.result += '\njreStart: ' + r1;
      // native 的 JVM 是全局单例：已启动时 jreStart 不会真的按本次参数重启
      if (r1.includes('already started')) {
        this.result += '\n注意: JVM 本次会话已启动，此按钮不会切换 JIT/-Xint 模式；要换模式请先重启应用。';
      }
      if (!r1.includes('"ok":true')) return;
      // 花卷 home（真机验证：应返回 6 分类 JSON）
      const ext = '{"site":["https://www.hjzhencai.top"]}';
      const r2: string = jvm.call('com.github.catvod.spider.HJZhenCai', 'home', ext, '', '');
      this.result += '\n\n花卷 home 结果（前500字）:\n' + r2.substring(0, 500);
      this.result += `\n\n总长度=${r2.length}`;
    } catch (e) {
      const err = e as BusinessError;
      this.result += '\n异常: ' + JSON.stringify(err);
    }
  }

  // 统一页面转场：淡入淡出替代系统默认滑动，消除大屏切换跳切感
  pageTransition() {
    PageTransitionEnter({ type: RouteType.None, duration: 150, curve: Curve.EaseOut })
      .opacity(0)
    PageTransitionExit({ type: RouteType.None, duration: 120, curve: Curve.EaseIn })
      .opacity(0)
  }

  build() {
    Stack() {
      PageNav({ hideTitleBar: true, showBack: false }) {
        Column() {
          Text('JVM Spider 诊断').fontSize(24).fontWeight(FontWeight.Bold).margin({ bottom: 16 })
          Text('侧载专用 · 验证内嵌 JVM 能否跑 TVBox spider')
            .fontSize(14).fontColor($r('app.color.font_secondary')).margin({ bottom: 20 })

          Button('⓪ 探测 RWX + 运行模式（先测这个）')
            .width('100%').height(44).margin({ bottom: 12 })
            .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => {
              try {
                const raw: string = String(jvm.probeExecMem());
                AppStorage.setOrCreate<string>('jvmProbe', raw);
                this.result = 'RWX 探测: ' + raw +
                  '\n当前运行模式: ' + (AppStorage.get<string>('jvmRunMode') ?? '未知') +
                  '\n说明: 探测通过则启动 JIT，失败自动回落 -Xint';
              } catch (e) { this.result = 'RWX 探测异常: ' + JSON.stringify(e); }
            })

          Button('① 启动 JVM + 跑花卷 home（JIT 优先）')
            .width('100%').height(44).margin({ bottom: 12 })
            .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => this.runTest(0))

          Button('② 强制 -Xint（仅诊断，不改启动流程）')
            .width('100%').height(44).margin({ bottom: 12 })
            .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => this.runTest(1))

          Button('③ 读 JVM 启动/致命日志 (vfprintf/hs_err)')
            .width('100%').height(44).margin({ bottom: 12 })
            .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => {
              try { this.result = 'JVM 致命/启动日志（读取 jvm_vfprintf.log，回退 jvm_boot.log；非 hs_err_pid 文件）:\n' + jvm.readCrashLog(); }
              catch (e) { this.result = '读日志异常: ' + JSON.stringify(e); }
            })

          Button('④ 列出已加载 .so (诊断依赖)')
            .width('100%').height(44).margin({ bottom: 12 })
            .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => {
              try { this.result = '已加载 .so: ' + jvm.diagSoList(); }
              catch (e) { this.result = '列so异常: ' + JSON.stringify(e); }
            })

          Button('⑤ 探测 JRE 文件可读性 (modules/libjvm)')
            .width('100%').height(44).margin({ bottom: 12 })
            .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => {
              this.result = 'JRE 真实路径探测:\n' + this.probeRealJre();
            })

          Button('⑥ jar 缓存诊断（jar → dex → Go 转换产物）')
            .width('100%').height(44).margin({ bottom: 12 })
            .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => {
              this.result = this.probeJarCache();
            })

          Button('⑦ Go dex2jar 自测（用已缓存 classes.dex）')
            .width('100%').height(44).margin({ bottom: 12 })
            .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => this.testGoDex2Jar())

          Scroll() {
            Text(this.result)
              .fontSize(12).fontFamily('monospace')
              .textAlign(TextAlign.Start).width('100%')
              .copyOption(CopyOptions.InApp)
              .fontColor($r('app.color.diagnostic_text_primary'))
          }
          .width('100%').layoutWeight(1)
          .backgroundColor($r('app.color.diagnostic_bg'))
          .padding(12)
          .margin({ top: 8 })
          .border({ width: 1, color: $r('app.color.diagnostic_border'), radius: 6 })

          Row() {
            Button(this.lightMode ? '🌙 深色' : '☀️ 浅色')
              .fontSize(12).height(36).layoutWeight(1)
              .responseRegion({ x: 0, y: -4, width: '100%', height: 44 })
              .margin({ right: 6 })
              .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => { this.lightMode = !this.lightMode; })
            Button('📋 复制结果')
              .fontSize(12).height(36).layoutWeight(1)
              .responseRegion({ x: 0, y: -4, width: '100%', height: 44 })
              .margin({ right: 6 })
              .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => this.copyResult())
            Button('📤 导出诊断')
              .fontSize(12).height(36).layoutWeight(1)
              .responseRegion({ x: 0, y: -4, width: '100%', height: 44 })
              .stateStyles({ pressed: { opacity: 0.6 }, disabled: { opacity: 0.4 } }).onClick(() => this.exportDiag())
          }
          .width('100%').margin({ top: 8 })
          Text(this.copyHint).fontSize(12).fontColor($r('app.color.success')).height(16)
        }
        .width('100%').height('100%')
        .padding({ top: this.topInset, bottom: this.bottomInset, left: 16 + this.leftInset, right: 16 + this.rightInset })
      }
    }
    .width('100%')
    .height('100%')
  }
}
