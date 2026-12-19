import { PreferencesUtil } from './PreferencesUtil';

export interface DanmakuPrefs {
  enabled: boolean;
  opacity: number;
  fontSize: number;
  randomColor: boolean;
  speed: number;
  area: number;
}

/** 统一加载弹幕相关偏好，避免播放器页面重复 6 组相同读取逻辑。 */
export async function loadDanmakuPrefs(): Promise<DanmakuPrefs> {
  const results: Array<boolean | string> = await Promise.all([
    PreferencesUtil.getBool('danmaku_enabled', false),
    PreferencesUtil.get('danmaku_opacity', '1'),
    PreferencesUtil.get('danmaku_font_size', '25'),
    PreferencesUtil.getBool('danmaku_random_color', false),
    PreferencesUtil.get('danmaku_speed', '1'),
    PreferencesUtil.get('danmaku_area', '0.75')
  ]);
  const enabled: boolean = results[0] as boolean;
  const opacity: number = Number(results[1] as string) || 1;
  const fontRaw: number = Number(results[2] as string);
  const fontSize: number = fontRaw >= 12 && fontRaw <= 72 ? fontRaw : 25;
  const randomColor: boolean = results[3] as boolean;
  const speed: number = Number(results[4] as string) || 1;
  const area: number = Number(results[5] as string) || 0.75;
  return {
    enabled: enabled,
    opacity: opacity,
    fontSize: fontSize,
    randomColor: randomColor,
    speed: speed,
    area: area
  };
}
