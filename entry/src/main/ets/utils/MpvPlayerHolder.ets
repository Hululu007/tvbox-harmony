import { MpvLogLevel, Player, PlayerConfig } from '@mpv-ohos/mpv-arkts';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { PreferencesUtil, getInjectedContext } from './PreferencesUtil';

const CONF_VERSION: string = 'tvbox-mpv-conf: 2';

/**
 * 起播/缓存调优参数（v2：兼顾首帧与持续播放流畅度）。
 *
 * v1 为了首帧快与降低内存，把 demuxer-max-bytes 压到 64MiB（其中 back-bytes 占 32MiB，
 * 前向仅剩 32MiB）、readahead 压到 6s、lavf 探测压到 256KB/0.4s + nostreams。
 * 实测在 4K 原画（20~50Mbps）下前向缓存只够 5~13 秒，网络稍有抖动就触发
 * cache-pause 暂停，体感明显不如系统 AVPlayer（系统缓冲窗口通常 20~30 秒以上）。
 *
 * v2 调整：
 * - demuxer-max-bytes 64MiB -> 256MiB、max-back-bytes 32MiB -> 64MiB，前向可用 192MiB，
 *   4K 50Mbps 约 30 秒缓冲；低码率按需增长，不会预分配 256MiB。
 * - demuxer-readahead-secs 6 -> 20，并设 hysteresis=20 减少缓存满后反复断连重连。
 * - cache-pause-wait=2，容忍 2 秒内短暂带宽抖动而不立刻暂停播放。
 * - lavf 探测 256KB/0.4s -> 2MiB/1s、probe-info 恢复 auto，保证大码率容器/索引可靠识别，
 *   仍显著快于 mpv 默认 5MB/1.5s，首帧开销可控。
 *
 * 注意：hwdec 与画面比例（keepaspect-window）由 PlayerConfig / 页面控制，不写进 conf。
 */
const CONF_TEXT: string = [
  `# ${CONF_VERSION}`,
  '# 由 MpvPlayerHolder 自动生成，请勿手改',
  'cache=yes',
  'stream-buffer-size=4MiB',
  'demuxer-max-bytes=256MiB',
  'demuxer-max-back-bytes=64MiB',
  'demuxer-readahead-secs=20',
  'demuxer-hysteresis-secs=20',
  'demuxer-lavf-probesize=2097152',
  'demuxer-lavf-analyzeduration=1',
  'demuxer-lavf-probe-info=auto',
  'cache-pause-initial=no',
  'cache-pause=yes',
  'cache-pause-wait=2',
  'demuxer-seekable-cache=yes',
  'hr-seek=no'
].join('\n');

/** 需要在 onReady 回读并自愈的运行期参数 */
const TUNING_EXPECT: Map<string, string> = new Map<string, string>([
  ['cache', 'yes'],
  ['stream-buffer-size', '4194304'],
  ['demuxer-max-bytes', '268435456'],
  ['demuxer-max-back-bytes', '67108864'],
  ['demuxer-readahead-secs', '20'],
  ['demuxer-hysteresis-secs', '20'],
  ['demuxer-lavf-probesize', '2097152'],
  ['demuxer-lavf-analyzeduration', '1'],
  ['demuxer-lavf-probe-info', 'auto'],
  ['cache-pause-initial', 'no'],
  ['cache-pause', 'yes'],
  ['cache-pause-wait', '2'],
  ['hr-seek', 'no']
]);

/** 字幕样式预设：0 标准 / 1 大字 / 2 粗描边 / 3 半透明底 */
const SUB_STYLE_FONT: number[] = [50, 66, 50, 50];
const SUB_STYLE_OUTLINE: number[] = [3, 3, 5, 3];
const SUB_STYLE_BG: string[] = ['#00000000', '#00000000', '#00000000', '#8C000000'];

/**
 * mpv 播放器单例：必须在 JVM native 库加载前创建。
 * HarmonyOS 同进程内先加载 JVM 再调用 mpv_create() 会返回 null。
 *
 * 硬解必须使用鸿蒙原生 OHCodec（ohcodec）：mpv-arkts 的 PlayerConfig 默认即为
 * hwdec=ohcodec + hwdec-codecs=h264,hevc,...，与系统 AVPlayer 共用同一套解码器。
 * 若改成 auto-safe/auto，会落到 Android 遗留的 mediacodec 或纯软解，
 * MP4（H.264/HEVC）会出现首帧慢、卡顿、黑屏等稳定性问题。
 */
export class MpvPlayerHolder {
  private static instance: Player | null = null;
  private static readonly HWDEC_OHOS: string = 'ohcodec';
  private static tuningVerified: boolean = false;

  /** 读取用户硬解偏好：仅尊重用户在设置页手动关闭的选择，避免旧版自动回落永久禁用硬解 */
  static hwdecEnabled(): boolean {
    try {
      if (!PreferencesUtil.getBoolSync('mpv_hwdec_manual', false)) {
        return true;
      }
      return PreferencesUtil.getBoolSync('mpv_hwdec', true);
    } catch (_e) { return true; }
  }

  /** 当前生效的 hwdec 模式，供日志与诊断使用 */
  static hwdecMode(): string {
    return MpvPlayerHolder.hwdecEnabled() ? MpvPlayerHolder.HWDEC_OHOS : 'no';
  }

  /** 确保沙箱内 mpv.conf 存在且为当前版本，返回 configDir（失败返回空串，不阻断播放） */
  private static ensureConfigDir(): string {
    try {
      const ctx: common.UIAbilityContext | null = getInjectedContext();
      if (ctx === null) { return ''; }
      const dir: string = ctx.filesDir + '/mpvconf';
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir);
      }
      const confPath: string = dir + '/mpv.conf';
      let text: string = '';
      if (fileIo.accessSync(confPath)) {
        const stat: fileIo.Stat = fileIo.statSync(confPath);
        const file: fileIo.File = fileIo.openSync(confPath, fileIo.OpenMode.READ_ONLY);
        try {
          const buf: ArrayBuffer = new ArrayBuffer(stat.size);
          const n: number = fileIo.readSync(file.fd, buf);
          text = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf, 0, n));
        } finally {
          fileIo.closeSync(file);
        }
      }
      if (text.indexOf(CONF_VERSION) < 0) {
        const wfile: fileIo.File = fileIo.openSync(confPath,
          fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
        try {
          const encoded: Uint8Array = new util.TextEncoder().encodeInto(CONF_TEXT);
          const buf: ArrayBuffer = new ArrayBuffer(encoded.length);
          new Uint8Array(buf).set(encoded);
          let written: number = 0;
          while (written < encoded.length) {
            const n: number = fileIo.writeSync(wfile.fd, buf, { offset: written, length: encoded.length - written });
            if (n <= 0) { break; }
            written += n;
          }
        } finally {
          fileIo.closeSync(wfile);
        }
      }
      return dir;
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerHolder', 'ensure config dir failed: %{public}s', String(e));
      return '';
    }
  }

  /** 内核就绪后回读调优参数，不一致则自愈并打一行诊断日志（每进程只执行一次） */
  static verifyTuning(player: Player): void {
    if (MpvPlayerHolder.tuningVerified) { return; }
    MpvPlayerHolder.tuningVerified = true;
    const line: string[] = [];
    TUNING_EXPECT.forEach((want: string, key: string): void => {
      let actual: string = '?';
      try {
        actual = player.native.getPropertyString(key);
      } catch (_e) {
        actual = '?';
      }
      // mpv 对浮点属性可能回读 "0.400000"，按数值比较避免误判为未生效
      let matched: boolean = actual === want;
      if (!matched) {
        const a: number = Number(actual);
        const w: number = Number(want);
        if (Number.isFinite(a) && Number.isFinite(w) && Math.abs(a - w) < 1e-6) {
          matched = true;
        }
      }
      if (!matched) {
        try {
          player.native.command(['set', key, want]);
          line.push(`${key}=${actual}->${want}`);
        } catch (_e2) {
          line.push(`${key}=${actual}!(readonly)`);
        }
      } else {
        line.push(`${key}=${actual}`);
      }
    });
    hilog.info(0x0001, 'MpvPlayerHolder', 'mpv tuned: %{public}s', line.join(' '));
    MpvPlayerHolder.applySubStyle(player);
  }

  static subStylePreset(): number {
    try {
      const n: number = Number(PreferencesUtil.getSync('mpv_sub_style', '0'));
      return Number.isFinite(n) ? Math.max(0, Math.min(3, Math.round(n))) : 0;
    } catch (_e) { return 0; }
  }

  static setSubStylePreset(preset: number): void {
    const next: number = Math.max(0, Math.min(3, Math.round(preset)));
    PreferencesUtil.put('mpv_sub_style', String(next)).catch((): void => {});
    if (MpvPlayerHolder.instance !== null) {
      MpvPlayerHolder.applySubStyle(MpvPlayerHolder.instance);
    }
  }

  /**
   * 应用 libass 字幕样式（运行时属性，不重开流）。
   * 用 command(['set', name, val]) 走字符串解析：sub-font-size / sub-pos / sub-border-size
   * 是 double 属性，直接 setProperty 传整型可能被内核静默拒绝。
   */
  static applySubStyle(player: Player): void {
    const idx: number = MpvPlayerHolder.subStylePreset();
    const outline: number = SUB_STYLE_OUTLINE[idx];
    const bg: string = SUB_STYLE_BG[idx];
    const names: string[] = ['sub-font-size', 'sub-pos', 'sub-margin-y', 'sub-border-size',
      'sub-shadow-offset', 'sub-border-style', 'sub-back-color'];
    const vals: string[] = [String(SUB_STYLE_FONT[idx]), '100', '10', String(outline),
      outline > 0 ? '2' : '0', bg === '#00000000' ? 'outline-and-shadow' : 'background-box', bg];
    const failed: string[] = [];
    for (let i: number = 0; i < names.length; i++) {
      try {
        player.native.command(['set', names[i], vals[i]]);
      } catch (_e) {
        failed.push(names[i]);
      }
    }
    hilog.info(0x0001, 'MpvPlayerHolder', 'mpv sub style preset=%{public}d font=%{public}s failed=%{public}s',
      idx, vals[0], failed.join(','));
  }

  static ensure(): Player {
    if (MpvPlayerHolder.instance === null) {
      const configDir: string = MpvPlayerHolder.ensureConfigDir();
      const config = new PlayerConfig({
        configDir: configDir.length > 0 ? configDir : undefined,
        hwdec: MpvPlayerHolder.hwdecEnabled(),
        osc: false,
        osd: false,
        logLevel: MpvLogLevel.Warn,
        onReady: (): void => {
          hilog.info(0x0001, 'MpvPlayerHolder', 'mpv onReady fired');
          // onReady 可能在构造函数返回前触发，延迟一拍避免拿到尚未赋值的单例
          setTimeout((): void => {
            if (MpvPlayerHolder.instance !== null) {
              MpvPlayerHolder.verifyTuning(MpvPlayerHolder.instance);
            }
          }, 0);
        }
      });
      MpvPlayerHolder.instance = new Player(config);
      hilog.info(0x0001, 'MpvPlayerHolder', 'mpv player created configDir=%{public}s',
        configDir.length > 0 ? configDir : '(none)');
      // 兜底：部分固件/版本 native onReady 回调不会触发，构造后延时补一次回读自愈
      setTimeout((): void => {
        if (!MpvPlayerHolder.tuningVerified && MpvPlayerHolder.instance !== null) {
          MpvPlayerHolder.verifyTuning(MpvPlayerHolder.instance);
        }
      }, 500);
      // 鸿蒙端没有 youtube-dl/yt-dlp：不禁用会让无扩展名的直链（如 /capp1）被 ytdl_hook 当成网页源解析失败
      try {
        MpvPlayerHolder.instance.native.setProperty('options/ytdl', 'no');
      } catch (_e) {}
      // 显式固定为鸿蒙 OHCodec 零拷贝硬解，异常时由 mpv 自动回落软解
      try {
        MpvPlayerHolder.instance.native.setProperty('hwdec', MpvPlayerHolder.hwdecMode());
      } catch (_e) {}
    }
    return MpvPlayerHolder.instance;
  }

  /** 运行期切换硬件解码（ohcodec / no），无需重建 Player */
  static setHwdec(enabled: boolean): void {
    if (MpvPlayerHolder.instance === null) { return; }
    try {
      MpvPlayerHolder.instance.native.setProperty('hwdec', enabled ? MpvPlayerHolder.HWDEC_OHOS : 'no');
    } catch (_e) {}
  }

  /**
   * 设置自定义 HTTP 请求头（绕开 mpv-arkts 1.0.0 Media.httpHeaders 的 %n% 编码缺陷）。
   *
   * 上游 Player.open() 把每个头拼成 "%<字节数>%<Name: Value>" 再用逗号连接，
   * 塞进 http-header-fields 字符串列表；但 mpv 0.41 的列表解析只处理反斜杠转义，
   * 不解码 %n%，导致 curl 实际发出 "%361%Authorization: Bearer ..." 这类畸形头，
   * 带鉴权的源（如次元城 cycstream）直接 Failed to open。
   * 这里按 mpv 原生 string-list 语法写入，逗号/反斜杠用反斜杠转义。
   */
  static setHttpHeaders(headers: Map<string, string>): void {
    const player: Player = MpvPlayerHolder.ensure();
    const items: string[] = [];
    headers.forEach((value: string, name: string): void => {
      if (name.length === 0) { return; }
      const safeName: string = name.replace(/\\/g, '\\\\').replace(/,/g, '\\,');
      const safeValue: string = value.replace(/\\/g, '\\\\').replace(/,/g, '\\,');
      items.push(safeName + ': ' + safeValue);
    });
    try {
      if (items.length === 0) {
        player.native.command(['change-list', 'http-header-fields', 'clr', '']);
      } else {
        player.native.command(['change-list', 'http-header-fields', 'set', items.join(',')]);
      }
    } catch (e) {
      hilog.warn(0x0001, 'MpvPlayerHolder', 'set http headers failed: %{public}s', String(e));
    }
  }

  static stopPlaying(): void {
    if (MpvPlayerHolder.instance === null) { return; }
    try { MpvPlayerHolder.instance.stop(); } catch (_e) {}
  }
}
