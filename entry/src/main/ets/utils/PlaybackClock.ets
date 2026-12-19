/** 播放位置全局时钟：供 DanmakuView 等高频消费组件读取，避免写入页面 @State 触发整页重建。 */
export class PlaybackClock {
  static positionSec: number = 0;

  static setPosition(sec: number): void {
    PlaybackClock.positionSec = sec;
  }

  static reset(): void {
    PlaybackClock.positionSec = 0;
  }
}
