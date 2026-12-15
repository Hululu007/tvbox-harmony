/**
 * JvmTestPage —— 内嵌 JVM 跑 TVBox spider 的最小验证页。
 * 侧载专用诊断工具：验证 libjvm.so 能否在 HAP 内启动 + 花卷 spider 能否出数据。
 */
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import common from '@ohos.app.ability.common';
import { fileIo as fs } from '@kit.CoreFileKit';
import jvm from 'libjvm_napi.so';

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

  aboutToAppear() {
    // extractNativeLibs 只解压 libs/<abi>/根目录的 so，不解压 jre/ 子目录。
    // 整个 JRE（.so + modules + conf）放 resfile/，安装后解压到沙箱可读路径。
    // resfile 在 /data/storage/el1/bundle/ 下，属于 dlopen 允许的命名空间。
    // libs 根目录由 native 侧从 jreHome 反推（bundle 根 + /libs/arm64-v8a）
    const resfile = this.context.resourceDir;  // .../bundle/entry/resources/resfile
    this.jreHome = resfile + '/jre';
    this.jreDataHome = resfile + '/jre';
    const host = resfile + '/jvm-host';
    const jars = host + '/lib/lmw-classes.jar:' + host + '/lib/json.jar:' +
      host + '/lib/gson.jar:' + host + '/lib/okhttp.jar:' + host + '/lib/okio.jar:' +
      host + '/lib/kotlin-stdlib.jar';
    this.classPath = host + ':' + jars;
    this.result = `jreHome=${this.jreHome}\nclassPath=${this.classPath.substring(0, 80)}…`;
  }

  /** 探测 JRE 文件在真机上的实际位置（extractNativeLibs 是否解压了子目录）*/
  private probePaths(): string {
    const lines: string[] = ['jreHome=' + this.jreHome, 'classPath=' + this.classPath.substring(0, 100) + '…', ''];
    const candidates = [
      this.jreHome + '/lib/server/libjvm.so',
      this.jreHome + '/lib/libjli.so',
      this.jreHome + '/lib/modules',
      this.jreHome + '/lib/libcxxabi_shim.so',
    ];
    for (const p of candidates) {
      let exists = false;
      try { exists = fs.accessSync(p); } catch (_e) { exists = false; }
      lines.push((exists ? '✓ ' : '✗ ') + p);
    }
    // 也探测 libs 根目录（对照，确认 extractNativeLibs 行为）
    const libs = this.context.bundleCodeDir.replace('/code', '') + '/libs/arm64-v8a';
    let rootJvm = false;
    try { rootJvm = fs.accessSync(libs + '/libjvm.so'); } catch (_e) { rootJvm = false; }
    lines.push((rootJvm ? '✓ ' : '✗ ') + libs + '/libjvm.so  (libs根目录)');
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
      this.result = this.probePaths() + '\n\n启动 JVM' + (useInterpreter ? '(-Xint)' : '') + '...';
      const r1: string = jvm.jreStart(this.jreHome, this.jreDataHome, this.classPath, this.context.bundleCodeDir, useInterpreter, this.context.filesDir);
      this.result += '\njreStart: ' + r1;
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

  build() {
    Column() {
      Text('JVM Spider 诊断').fontSize(22).fontWeight(FontWeight.Bold).margin({ bottom: 16 })
      Text('侧载专用 · 验证内嵌 JVM 能否跑 TVBox spider')
        .fontSize(13).fontColor('#888').margin({ bottom: 20 })

      Button('⓪ 探测 RWX 内存权限（先测这个）')
        .width('100%').height(44).margin({ bottom: 12 })
        .onClick(() => {
          try { this.result = 'RWX 探测: ' + jvm.probeExecMem(); }
          catch (e) { this.result = 'RWX 探测异常: ' + JSON.stringify(e); }
        })

      Button('① 启动 JVM + 跑花卷 home (JIT)')
        .width('100%').height(44).margin({ bottom: 12 })
        .onClick(() => this.runTest(0))

      Button('② 纯解释模式 -Xint (绕开JIT权限)')
        .width('100%').height(44).margin({ bottom: 12 })
        .onClick(() => this.runTest(1))

      Button('③ 读 JVM 崩溃日志 hs_err')
        .width('100%').height(44).margin({ bottom: 12 })
        .onClick(() => {
          try { this.result = 'hs_err: ' + jvm.readCrashLog(); }
          catch (e) { this.result = '读日志异常: ' + JSON.stringify(e); }
        })

      Button('④ 列出已加载 .so (诊断依赖)')
        .width('100%').height(44).margin({ bottom: 12 })
        .onClick(() => {
          try { this.result = '已加载 .so: ' + jvm.diagSoList(); }
          catch (e) { this.result = '列so异常: ' + JSON.stringify(e); }
        })

      Button('⑤ 探测 JRE 文件可读性 (modules/libjvm)')
        .width('100%').height(44).margin({ bottom: 12 })
        .onClick(() => {
          try { this.result = 'JRE 探测: ' + jvm.probeJre(this.jreHome); }
          catch (e) { this.result = 'JRE 探测异常: ' + JSON.stringify(e); }
        })

      Scroll() {
        Text(this.result)
          .fontSize(12).fontFamily('monospace')
          .textAlign(TextAlign.Start).width('100%')
          .copyOption(CopyOptions.InApp)
          .fontColor(this.lightMode ? '#1a1a2e' : '#e8e8e8')
      }
      .width('100%').layoutWeight(1)
      .backgroundColor(this.lightMode ? '#f5f5f7' : '#1a1a2e')
      .padding(12)
      .margin({ top: 8 })
      .border({ width: 1, color: this.lightMode ? '#d0d0d8' : '#2a2a40', radius: 6 })

      Row() {
        Button(this.lightMode ? '🌙 深色' : '☀️ 浅色')
          .fontSize(12).height(36).layoutWeight(1)
          .margin({ right: 6 })
          .onClick(() => { this.lightMode = !this.lightMode; })
        Button('📋 复制全部结果')
          .fontSize(12).height(36).layoutWeight(1)
          .onClick(() => this.copyResult())
      }
      .width('100%').margin({ top: 8 })
      Text(this.copyHint).fontSize(11).fontColor('#4caf50').height(16)
    }
    .padding(16).width('100%').height('100%')
  }
}
