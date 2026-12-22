/**
 * mpv 独立音效：通过 mpv 原生音频滤镜链（af）实现，不依赖系统 Histen 音效。
 * 支持运行期热切换，无需重开视频。
 */
import { Player } from '@mpv-ohos/mpv-arkts';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'MpvAudioEffect';

/** 5 段均衡器中心频率（Hz） */
export const MPV_EQ_FREQS: number[] = [60, 230, 910, 3600, 14000];
export const MPV_PRESETS: string[] = ['原声', '人声增强', '重低音', '影院', '夜听', '自定义'];

export class MpvAudioEffect {
  /** 预设对应的 5 段增益（dB） */
  static presetGains(preset: string): number[] {
    if (preset === '人声增强') { return [-1, 2, 4, 3, 0]; }
    if (preset === '重低音') { return [5, 3, 0, -1, 1]; }
    if (preset === '影院') { return [3, 1, -1, 1, 3]; }
    if (preset === '夜听') { return [0, 1, 2, 1, 0]; }
    return [0, 0, 0, 0, 0];
  }

  /** 由预设与增益构造 af 滤镜链字符串；原声用 anull 占位，避免空值触发 mpv 命令错误 */
  static buildFilter(_player: Player, preset: string, gains: number[]): string {
    if (preset === '原声') { return 'anull'; }
    const parts: string[] = [];
    for (let i: number = 0; i < MPV_EQ_FREQS.length && i < gains.length; i++) {
      const g: number = gains[i];
      if (Math.abs(g) >= 0.1) {
        parts.push(`equalizer=f=${MPV_EQ_FREQS[i]}:t=q:w=1:g=${g.toFixed(1)}`);
      }
    }
    if (preset === '夜听') {
      parts.push('dynaudnorm=f=150:g=15');
    }
    return parts.length > 0 ? parts.join(',') : 'anull';
  }

  /** 运行期应用音效滤镜链；返回是否成功 */
  static apply(player: Player, preset: string, gains: number[]): boolean {
    const af: string = MpvAudioEffect.buildFilter(player, preset, gains);
    try {
      player.native.setProperty('af', af);
      hilog.info(DOMAIN, TAG, 'audio effect applied preset=%{public}s af=%{public}s', preset, af);
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'apply audio effect failed: %{public}s', String(e));
      return false;
    }
  }
}
