import { Player, PlayerLog, Track, Tracks } from '@mpv-ohos/mpv-arkts';
import { hilog } from '@kit.PerformanceAnalysisKit';

/** mpv 视频参数（与 MpvPlayerPage 内部 MpvVideoParams 结构一致） */
export interface MpvVideoParams {
  w: number;
  h: number;
  dw: number;
  dh: number;
  aspect?: number;
}

/** mpv 播放器事件回调槽：页面实现需要的回调，其余空实现即可 */
export class MpvEventSink {
  onPlaying: (value: boolean) => void = (_value: boolean): void => {};
  onEof: (value: boolean) => void = (_value: boolean): void => {};
  onPosition: (value: number) => void = (_value: number): void => {};
  onDuration: (value: number) => void = (_value: number): void => {};
  onBuffering: (value: boolean) => void = (_value: boolean): void => {};
  onSpeed: (value: number) => void = (_value: number): void => {};
  onError: (value: string) => void = (_value: string): void => {};
  onVideoParams: (value: MpvVideoParams) => void = (_value: MpvVideoParams): void => {};
  onTracks: (value: Tracks) => void = (_value: Tracks): void => {};
  onTrack: (value: Track) => void = (_value: Track): void => {};
}

/**
 * 全局只绑定一次 mpv 单例流的监听，页面通过 sink 切换，避免 listener 随页面实例累积。
 * 供 MpvPlayerPage 与直播页共用同一个 mpv 单例。
 */
export class MpvPlayerEventHub {
  private static boundPlayer: Player | null = null;
  private static sink: MpvEventSink | null = null;

  static setSink(sink: MpvEventSink): void {
    MpvPlayerEventHub.sink = sink;
  }

  static clearSink(sink: MpvEventSink): void {
    if (MpvPlayerEventHub.sink === sink) { MpvPlayerEventHub.sink = null; }
  }

  static bind(player: Player): void {
    if (MpvPlayerEventHub.boundPlayer === player) { return; }
    MpvPlayerEventHub.boundPlayer = player;
    player.stream.playing.listen((value: boolean): void => {
      const sink: MpvEventSink | null = MpvPlayerEventHub.sink;
      if (sink !== null) { sink.onPlaying(value); }
    });
    player.stream.eof.listen((value: boolean): void => {
      const sink: MpvEventSink | null = MpvPlayerEventHub.sink;
      if (sink !== null) { sink.onEof(value); }
    });
    player.stream.position.listen((value: number): void => {
      const sink: MpvEventSink | null = MpvPlayerEventHub.sink;
      if (sink !== null) { sink.onPosition(value); }
    });
    player.stream.duration.listen((value: number): void => {
      const sink: MpvEventSink | null = MpvPlayerEventHub.sink;
      if (sink !== null) { sink.onDuration(value); }
    });
    player.stream.buffering.listen((value: boolean): void => {
      const sink: MpvEventSink | null = MpvPlayerEventHub.sink;
      if (sink !== null) { sink.onBuffering(value); }
    });
    player.stream.speed.listen((value: number): void => {
      const sink: MpvEventSink | null = MpvPlayerEventHub.sink;
      if (sink !== null) { sink.onSpeed(value); }
    });
    player.stream.error.listen((value: string): void => {
      const sink: MpvEventSink | null = MpvPlayerEventHub.sink;
      if (sink !== null) { sink.onError(value); }
    });
    player.stream.log.listen((log: PlayerLog): void => {
      if (log.level === 'error' || log.level === 'warn') {
        hilog.warn(0x0001, 'MpvNative', '[%{public}s/%{public}s] %{public}s', log.prefix, log.level, log.text);
      }
    });
    player.stream.videoParams.listen((value: MpvVideoParams): void => {
      const sink: MpvEventSink | null = MpvPlayerEventHub.sink;
      if (sink !== null) { sink.onVideoParams(value); }
    });
    player.stream.tracks.listen((value: Tracks): void => {
      const sink: MpvEventSink | null = MpvPlayerEventHub.sink;
      if (sink !== null) { sink.onTracks(value); }
    });
    player.stream.track.listen((value: Track): void => {
      const sink: MpvEventSink | null = MpvPlayerEventHub.sink;
      if (sink !== null) { sink.onTrack(value); }
    });
  }
}
