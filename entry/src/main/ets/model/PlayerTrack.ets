/**
 * 播放器轨道选项：统一系统 AVPlayer 与 mpv 的音轨/字幕展示模型。
 */
export interface PlayerTrackOption {
  /** 轨道唯一标识：AVPlayer 用 track index，mpv 用 aid/sid */
  id: string;
  /** audio / subtitle */
  type: string;
  /** 展示文案 */
  label: string;
  /** 语言标记（可能为空） */
  lang: string;
  /** 是否当前选中 */
  selected: boolean;
  /** 是否外挂轨道（区别于影片内嵌轨道） */
  external: boolean;
}
