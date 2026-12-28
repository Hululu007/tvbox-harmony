/**
 * 听视频模式公共开关。
 *
 * 与画中画（float_play_enabled）互斥：设置页切换时成对写入 Preferences，
 * 播放器在退后台/回前台时按这里读取同步值决定走听视频还是原逻辑。
 */
import { PreferencesUtil } from './PreferencesUtil';

export const FLOAT_PLAY_ENABLED_KEY: string = 'float_play_enabled';
export const LISTEN_VIDEO_ENABLED_KEY: string = 'listen_video_enabled';

export function isListenVideoEnabled(): boolean {
  try {
    return PreferencesUtil.getBoolSync(LISTEN_VIDEO_ENABLED_KEY, false);
  } catch (_e) {
    return false;
  }
}
