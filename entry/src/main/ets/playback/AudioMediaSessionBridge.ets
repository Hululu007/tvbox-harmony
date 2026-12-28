/**
 * 听书媒体会话桥（@kit.AVSessionKit）。
 *
 * 参考 legado-harmony MediaSessionBridge：
 * - 只有激活 AVSession 后，锁屏 / 控制中心媒体卡片 / 顶部实况窗 / 耳机线控才会出现播控并回调本应用；
 * - 系统按「有活跃音频会话」判断应用是否该在后台继续跑 —— 仅声明 module.json5 的
 *   audioPlayback 不够，还需申请 AUDIO_PLAYBACK 长时任务（否则熄屏后可能被冻结）；
 * - 本类只负责「系统 ↔ 会话」的搬运，不持有 AVPlayer 逻辑，回调经 hooks 抛回 AudioSession。
 */
import { avSession } from '@kit.AVSessionKit';
import { image } from '@kit.ImageKit';
import { http } from '@kit.NetworkKit';
import { common, wantAgent } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'AudioMediaSession';

/** 页面/会话注入的播控回调（对应锁屏/耳机/媒体卡片的按钮） */
export class AudioMediaSessionHooks {
  onPlay: () => void = (): void => {
  };
  onPause: () => void = (): void => {
  };
  onStop: () => void = (): void => {
  };
  onNext: () => void = (): void => {
  };
  onPrevious: () => void = (): void => {
  };
  onFastForward: (seconds: number) => void = (_seconds: number): void => {
  };
  onRewind: (seconds: number) => void = (_seconds: number): void => {
  };
}

/** 播放态（与系统 PlaybackState 的映射只在这一处做） */
export enum AudioMediaPlaybackState {
  PLAYING = 'playing',
  PAUSED = 'paused',
  STOPPED = 'stopped',
}

/** 系统卡片快进/快退不带时间时用的默认秒数 */
const DEFAULT_SKIP_SECONDS: number = 15;

export class AudioMediaSessionBridge {
  private static lastActive: AudioMediaSessionBridge | null = null;
  private static sharedInstance: AudioMediaSessionBridge | null = null;

  /** 听书音频会话标签 */
  static readonly TAG_AUDIO: string = 'tvbox-audio-play';
  /** 听视频（后台音频+实况窗）会话标签，与听书共用单例但归属独立 */
  static readonly TAG_VIDEO_LISTEN: string = 'tvbox-video-listen';

  private owner: string = '';
  /** 会话代际：防止迟到的 destroy 收尾停掉新会话刚申请的后台保活 */
  private epoch: number = 0;

  private session: avSession.AVSession | null = null;
  private errorText: string = '';
  private durationMs: number = 0;
  private lastState: AudioMediaPlaybackState = AudioMediaPlaybackState.STOPPED;
  private lastPositionMs: number = 0;
  private lastSpeed: number = 1.0;
  private lastActiveItem: number | undefined = undefined;
  private coverCacheUrl: string = '';
  private coverCache: image.PixelMap | null = null;
  private lastCover: image.PixelMap | null = null;
  private queueSize: number = 0;

  private ffCb: ((time?: number) => void) | null = null;
  private rewCb: ((time?: number) => void) | null = null;
  private playCb: (() => void) | null = null;
  private pauseCb: (() => void) | null = null;
  private stopCb: (() => void) | null = null;
  private nextCb: (() => void) | null = null;
  private prevCb: (() => void) | null = null;

  /** 是否已申请到音频长时任务（释放前必须 stopBackgroundRunning） */
  private keepAlive: boolean = false;
  private context: common.UIAbilityContext | null = null;

  static shared(): AudioMediaSessionBridge {
    if (AudioMediaSessionBridge.sharedInstance === null) {
      AudioMediaSessionBridge.sharedInstance = new AudioMediaSessionBridge();
    }
    return AudioMediaSessionBridge.sharedInstance;
  }

  ownerTag(): string {
    return this.owner;
  }

  lastError(): string {
    return this.errorText;
  }

  isActive(): boolean {
    return this.session !== null;
  }

  queueLength(): number {
    return this.queueSize;
  }

  /** 声明播控中心要显示的控制元素（声明什么，媒体中心才亮什么） */
  private async declareControls(session: avSession.AVSession): Promise<void> {
    const types: Array<avSession.AVMediaCenterControlType> = [
      'playPrevious', 'playNext', 'rewind', 'fastForward'
    ];
    try {
      await session.setMediaCenterControlType(types);
      hilog.info(DOMAIN, TAG, '已声明播控中心控件');
    } catch (raw) {
      hilog.warn(DOMAIN, TAG, 'setMediaCenterControlType 不可用: %{public}s', AudioMediaSessionBridge.reasonOf(raw));
    }
  }

  updateDuration(durationMs: number): void {
    if (durationMs === this.durationMs) {
      return;
    }
    this.durationMs = durationMs;
    this.pushStateOnly();
  }

  private pushStateOnly(): void {
    if (this.lastState === AudioMediaPlaybackState.STOPPED && this.durationMs <= 0) {
      return;
    }
    this.setState(this.lastState, this.lastPositionMs, this.lastSpeed, this.lastActiveItem).catch((): void => {});
  }

  private bindHooks(session: avSession.AVSession, hooks: AudioMediaSessionHooks): void {
    this.unbindHooks(session);
    this.playCb = (): void => {
      hilog.info(DOMAIN, TAG, 'system cmd: play');
      hooks.onPlay();
    };
    this.pauseCb = (): void => {
      hilog.info(DOMAIN, TAG, 'system cmd: pause');
      hooks.onPause();
    };
    this.stopCb = (): void => {
      hilog.info(DOMAIN, TAG, 'system cmd: stop');
      hooks.onStop();
    };
    this.nextCb = (): void => {
      hilog.info(DOMAIN, TAG, 'system cmd: playNext');
      hooks.onNext();
    };
    this.prevCb = (): void => {
      hilog.info(DOMAIN, TAG, 'system cmd: playPrevious');
      hooks.onPrevious();
    };
    this.ffCb = (time?: number): void => {
      hilog.info(DOMAIN, TAG, 'system cmd: fastForward time=%{public}s', `${time}`);
      hooks.onFastForward(time !== undefined && time > 0 ? time : DEFAULT_SKIP_SECONDS);
    };
    this.rewCb = (time?: number): void => {
      hilog.info(DOMAIN, TAG, 'system cmd: rewind time=%{public}s', `${time}`);
      hooks.onRewind(time !== undefined && time > 0 ? time : DEFAULT_SKIP_SECONDS);
    };
    try {
      // 用事件式 on('xxx')：与 setMediaCenterControlType 声明的控件对应
      session.on('play', this.playCb);
      session.on('pause', this.pauseCb);
      session.on('stop', this.stopCb);
      session.on('playNext', this.nextCb);
      session.on('playPrevious', this.prevCb);
      session.on('fastForward', this.ffCb);
      session.on('rewind', this.rewCb);
    } catch (raw) {
      this.errorText = AudioMediaSessionBridge.reasonOf(raw);
      hilog.error(DOMAIN, TAG, '播控回调注册失败: %{public}s', this.errorText);
    }
  }

  private unbindHooks(session: avSession.AVSession): void {
    try {
      if (this.playCb !== null) session.off('play', this.playCb);
      if (this.pauseCb !== null) session.off('pause', this.pauseCb);
      if (this.stopCb !== null) session.off('stop', this.stopCb);
      if (this.nextCb !== null) session.off('playNext', this.nextCb);
      if (this.prevCb !== null) session.off('playPrevious', this.prevCb);
      if (this.ffCb !== null) session.off('fastForward', this.ffCb);
      if (this.rewCb !== null) session.off('rewind', this.rewCb);
    } catch (raw) {
      this.errorText = AudioMediaSessionBridge.reasonOf(raw);
    }
    this.playCb = null;
    this.pauseCb = null;
    this.stopCb = null;
    this.nextCb = null;
    this.prevCb = null;
    this.ffCb = null;
    this.rewCb = null;
  }

  /** 串行执行 start/destroy 的异步段，避免旧会话未销毁完又建新会话导致 6600101 */
  private opChain: Promise<void> = Promise.resolve();

  private enqueue<T>(task: () => Promise<T>): Promise<T> {
    const run: Promise<T> = this.opChain.then(task, task);
    this.opChain = run.then((): void => {}, (): void => {});
    return run;
  }

  private static delay(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, ms);
    });
  }

  private async safeReleaseSession(session: avSession.AVSession): Promise<void> {
    try {
      await session.deactivate();
    } catch (raw) {
      hilog.warn(DOMAIN, TAG, 'deactivate failed: %{public}s', AudioMediaSessionBridge.reasonOf(raw));
    }
    try {
      await session.destroy();
    } catch (raw) {
      hilog.warn(DOMAIN, TAG, 'destroy session failed: %{public}s', AudioMediaSessionBridge.reasonOf(raw));
    }
  }

  /** 建立并激活音频 AVSession，随后申请长时任务（全程串行，并发调用自动复用已建会话） */
  start(context: common.UIAbilityContext, hooks: AudioMediaSessionHooks,
    tag: string = AudioMediaSessionBridge.TAG_AUDIO): Promise<boolean> {
    return this.enqueue((): Promise<boolean> => this.doStart(context, hooks, tag));
  }

  private async doStart(context: common.UIAbilityContext, hooks: AudioMediaSessionHooks,
    tag: string): Promise<boolean> {
    this.owner = tag;
    this.epoch++;
    if (this.session !== null) {
      // 会话还在但回调必须换成当前会话的 hooks（否则按钮打到已释放的旧对象）
      this.bindHooks(this.session, hooks);
      this.context = context;
      await this.startKeepAlive(context);
      return true;
    }
    let created: avSession.AVSession | null = null;
    try {
      // 即便串行化，系统侧销毁也可能有极短滞后；遇 6600101 session is existed 延时重试
      for (let attempt: number = 0; attempt < 4; attempt++) {
        try {
          created = await avSession.createAVSession(context, tag, 'audio');
          break;
        } catch (raw) {
          const reason: string = AudioMediaSessionBridge.reasonOf(raw);
          if ((reason.indexOf('6600101') >= 0 || reason.indexOf('session is existed') >= 0)
            && attempt < 3) {
            hilog.warn(DOMAIN, TAG, 'session existed (attempt %{public}d), retry after delay', attempt + 1);
            await AudioMediaSessionBridge.delay(350);
            continue;
          }
          throw new Error(reason);
        }
      }
      if (created === null) {
        throw new Error('createAVSession returned null');
      }
      this.bindHooks(created, hooks);
      await created.activate();
      this.session = created;
      // 必须在 activate 之后声明播控中心控件
      await this.declareControls(created);
      try {
        const info: wantAgent.WantAgentInfo = {
          wants: [{
            bundleName: context.abilityInfo.bundleName,
            abilityName: context.abilityInfo.name
          }],
          operationType: wantAgent.OperationType.START_ABILITY,
          requestCode: 0,
          wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
        };
        const agent = await wantAgent.getWantAgent(info);
        await created.setLaunchAbility(agent);
      } catch (raw) {
        hilog.warn(DOMAIN, TAG, 'setLaunchAbility failed: %{public}s', AudioMediaSessionBridge.reasonOf(raw));
      }
      this.errorText = '';
      this.context = context;
      await this.startKeepAlive(context);
      return true;
    } catch (raw) {
      this.errorText = AudioMediaSessionBridge.reasonOf(raw);
      if (created !== null) {
        if (this.session === created) this.session = null;
        this.unbindHooks(created);
        await this.safeReleaseSession(created);
      }
      hilog.error(DOMAIN, TAG, 'start failed: %{public}s', this.errorText);
      return false;
    }
  }

  /** 元数据：书名 + 章节名（锁屏/实况窗标题与副标题） */
  async setMetadata(assetId: string, bookTitle: string, chapterTitle: string,
    cover?: image.PixelMap | null, durationMs?: number): Promise<void> {
    const session: avSession.AVSession | null = this.session;
    if (session === null) {
      return;
    }
    let artistText: string = chapterTitle;
    if (durationMs !== undefined && durationMs > 0) {
      const durText: string = AudioMediaSessionBridge.formatDuration(durationMs);
      artistText = chapterTitle.length > 0 ? `${chapterTitle} · ${durText}` : durText;
    }
    const metadata: avSession.AVMetadata = {
      assetId: assetId.length > 0 ? assetId : 'tvbox-audio',
      title: bookTitle.length > 0 ? bookTitle : '听书',
      artist: artistText,
      avQueueName: bookTitle
    };
    if (durationMs !== undefined && durationMs > 0) {
      metadata.duration = durationMs;
      this.durationMs = durationMs;
    }
    if (cover !== undefined && cover !== null) {
      this.lastCover = cover;
    }
    if (this.lastCover !== null) {
      metadata.mediaImage = this.lastCover;
      metadata.avQueueImage = this.lastCover;
    }
    try {
      await session.setAVMetadata(metadata);
    } catch (raw) {
      this.errorText = AudioMediaSessionBridge.reasonOf(raw);
      hilog.warn(DOMAIN, TAG, 'setAVMetadata failed: %{public}s', this.errorText);
    }
  }

  /** 播放态 + 进度 + 倍速 */
  async setState(state: AudioMediaPlaybackState, positionMs: number, speed: number,
    activeItemId?: number): Promise<void> {
    const session: avSession.AVSession | null = this.session;
    if (session === null) {
      return;
    }
    const playbackState: avSession.AVPlaybackState = {
      state: AudioMediaSessionBridge.toSystemState(state),
      speed: speed,
      position: {
        elapsedTime: positionMs > 0 ? positionMs : 0,
        updateTime: Date.now()
      }
    };
    if (activeItemId !== undefined && activeItemId >= 0) {
      playbackState.activeItemId = activeItemId;
    }
    if (this.durationMs > 0) {
      playbackState.duration = this.durationMs;
    }
    this.lastState = state;
    this.lastPositionMs = positionMs;
    this.lastSpeed = speed;
    this.lastActiveItem = activeItemId;
    try {
      await session.setAVPlaybackState(playbackState);
    } catch (raw) {
      this.errorText = AudioMediaSessionBridge.reasonOf(raw);
    }
  }

  /** 设置播放队列（有队列 + 监听时系统卡片才出现上一章/下一章） */
  async setQueue(bookTitle: string, chapterTitles: string[]): Promise<void> {
    const session: avSession.AVSession | null = this.session;
    if (session === null || chapterTitles.length === 0) {
      return;
    }
    try {
      const items: avSession.AVQueueItem[] = [];
      for (let i: number = 0; i < chapterTitles.length; i++) {
        const raw: string = chapterTitles[i];
        const description: avSession.AVMediaDescription = {
          assetId: `audio-ep-${i}`,
          title: raw.length > 0 ? raw : `第 ${i + 1} 集`,
          subtitle: bookTitle
        };
        items.push({ itemId: i, description: description });
      }
      await session.setAVQueueItems(items);
      await session.setAVQueueTitle(bookTitle);
      this.queueSize = items.length;
    } catch (raw) {
      this.errorText = AudioMediaSessionBridge.reasonOf(raw);
    }
  }

  /** 把网络封面解成 PixelMap（系统媒体卡片只认 PixelMap 或本地 URI） */
  async loadCover(coverUrl: string): Promise<image.PixelMap | null> {
    if (coverUrl.length === 0) {
      return null;
    }
    if (this.coverCacheUrl === coverUrl && this.coverCache !== null) {
      return this.coverCache;
    }
    let pixelMap: image.PixelMap | null = null;
    try {
      if (coverUrl.startsWith('file://') || coverUrl.startsWith('/data')) {
        const src: image.ImageSource = image.createImageSource(coverUrl);
        pixelMap = await src.createPixelMap();
        src.release();
      } else if (coverUrl.startsWith('http')) {
        const request: http.HttpRequest = http.createHttp();
        try {
          const response: http.HttpResponse = await request.request(coverUrl, {
            method: http.RequestMethod.GET,
            header: { 'User-Agent': 'Mozilla/5.0' },
            expectDataType: http.HttpDataType.ARRAY_BUFFER,
            connectTimeout: 8000,
            readTimeout: 8000
          });
          const body: ArrayBuffer | string = response.result as ArrayBuffer | string;
          if (response.responseCode === 200 && body instanceof ArrayBuffer) {
            const src: image.ImageSource = image.createImageSource(body);
            pixelMap = await src.createPixelMap();
            src.release();
          } else {
            hilog.warn(DOMAIN, TAG, '封面下载失败 code=%{public}d', response.responseCode);
          }
        } finally {
          request.destroy();
        }
      }
    } catch (raw) {
      this.errorText = AudioMediaSessionBridge.reasonOf(raw);
      pixelMap = null;
    }
    this.coverCacheUrl = coverUrl;
    this.coverCache = pixelMap;
    return pixelMap;
  }

  /** 毫秒 → `12:30` / `1:02:30` */
  static formatDuration(ms: number): string {
    const total: number = Math.max(0, Math.round(ms / 1000));
    const hours: number = Math.floor(total / 3600);
    const minutes: number = Math.floor((total % 3600) / 60);
    const seconds: number = total % 60;
    const mm: string = minutes < 10 && hours > 0 ? `0${minutes}` : `${minutes}`;
    const ss: string = seconds < 10 ? `0${seconds}` : `${seconds}`;
    return hours > 0 ? `${hours}:${mm}:${ss}` : `${mm}:${ss}`;
  }

  /**
   * 释放会话并停掉长时任务（仅归属标签匹配时才销毁）。
   * 同步摘除引用并解绑回调（防止排队的旧 destroy 解绑掉新会话回调），异步销毁进串行队列。
   */
  destroy(onlyOwner: string = ''): Promise<void> {
    if (onlyOwner.length > 0 && this.owner.length > 0 && this.owner !== onlyOwner) {
      hilog.info(DOMAIN, TAG, 'destroy skipped: owner=%{public}s caller=%{public}s', this.owner, onlyOwner);
      return Promise.resolve();
    }
    const session: avSession.AVSession | null = this.session;
    this.session = null;
    this.owner = '';
    this.epoch++;
    if (session !== null) {
      this.unbindHooks(session);
      this.queueSize = 0;
    }
    return this.enqueue((): Promise<void> => this.doDestroy(session));
  }

  private async doDestroy(session: avSession.AVSession | null): Promise<void> {
    await this.stopKeepAlive();
    if (session === null) return;
    await this.safeReleaseSession(session);
    hilog.info(DOMAIN, TAG, 'session destroyed');
  }

  /** 申请音频播放长时任务（失败只降级为前台可播） */
  private async startKeepAlive(context: common.UIAbilityContext): Promise<void> {
    if (this.keepAlive) {
      return;
    }
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [{
          bundleName: context.abilityInfo.bundleName,
          abilityName: context.abilityInfo.name
        }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      this.context = context;
      const agent = await wantAgent.getWantAgent(info);
      await backgroundTaskManager.startBackgroundRunning(context,
        backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK, agent);
      this.keepAlive = true;
      AudioMediaSessionBridge.lastActive = this;
      hilog.info(DOMAIN, TAG, 'startBackgroundRunning ok');
    } catch (raw) {
      this.errorText = '申请音频长时任务失败：' + AudioMediaSessionBridge.reasonOf(raw);
      hilog.warn(DOMAIN, TAG, '%{public}s', this.errorText);
    }
  }

  /** 释放长时任务（不释放会一直挂着一条后台播放通知） */
  async stopKeepAlive(): Promise<void> {
    if (!this.keepAlive) {
      return;
    }
    this.keepAlive = false;
    const ctx: common.UIAbilityContext | null = this.context;
    this.context = null;
    if (ctx === null) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(ctx);
    } catch (raw) {
      hilog.warn(DOMAIN, TAG, '释放长时任务失败: %{public}s', AudioMediaSessionBridge.reasonOf(raw));
    }
  }

  static async releaseKeepAlive(onlyOwner: string = ''): Promise<void> {
    const bridge: AudioMediaSessionBridge | null = AudioMediaSessionBridge.lastActive;
    if (bridge === null) {
      return;
    }
    if (onlyOwner.length > 0 && bridge.ownerTag().length > 0 && bridge.ownerTag() !== onlyOwner) {
      return;
    }
    AudioMediaSessionBridge.lastActive = null;
    await bridge.stopKeepAlive();
  }

  static toSystemState(state: AudioMediaPlaybackState): avSession.PlaybackState {
    if (state === AudioMediaPlaybackState.PLAYING) {
      return avSession.PlaybackState.PLAYBACK_STATE_PLAY;
    }
    if (state === AudioMediaPlaybackState.PAUSED) {
      return avSession.PlaybackState.PLAYBACK_STATE_PAUSE;
    }
    return avSession.PlaybackState.PLAYBACK_STATE_STOP;
  }

  private static reasonOf(raw: Object): string {
    const err: BusinessError = raw as BusinessError;
    if (err !== null && err !== undefined && err.message !== undefined) {
      return err.code !== undefined && err.code !== null ? `${err.code}: ${err.message}` : err.message;
    }
    return `${raw}`;
  }
}
