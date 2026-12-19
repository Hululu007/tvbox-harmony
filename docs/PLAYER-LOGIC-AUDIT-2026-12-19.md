# 双播放器逻辑与功能审查（2026-12-19）

> 修复状态（2026-12-19）：6 项 P1 + 5 项 P2 已全部修复，提交 `20e3e9b`；mpv 拖动进度补充 220ms 防抖兜底提交，提交 `774f810`。已重新编译、真机安装。

对象：
- `PlayerPage.ets`（AVPlayer，约 3640 行）
- `MpvPlayerPage.ets`（mpv，约 2050 行）
- 关联新抽出的 `PlayerProgressV2.ets` / `PlayerHistorySaver.ets` / `VideoSkipDecision.ets` / `SubtitleSession.ets`

本轮只审查，未改业务代码。重点看“逻辑错误 / 影响功能实现”。

---

## P1（应优先修）

### P1-1 [PlayerPage] 返回按钮无参 `saveHistory()` 把进度写成 0
- 位置：`PlayerPage.ets:1627`（`saveHistory(position=0, duration=0)`）、`PlayerPage.ets:2468-2471`（`goBack`）、`PlayerPage.ets:2486-2490`（`onBackPress` 栈底分支）
- 问题：`goBack()` 和栈底返回都调用 `this.saveHistory()`，默认参数就是 `position=0, duration=0`；而正常记录应在 `aboutToDisappear()` 用 `progress.currentMs` 再写一次。两次异步写入存在竞态，最坏结果是用 0 覆盖续播进度。
- 建议：所有退出口统一传当前进度：`this.saveHistory(this.progress.currentMs, this.duration)`，或让无参 `saveHistory()` 在函数内部默认使用 `this.progress.currentMs / this.duration`。

### P1-2 [PlayerPage] 点击进度条不 seek（Click 分支不可达）
- 位置：`PlayerPage.ets:1988-2008`
- 问题：
  - 第一分支 `else if (mode === SliderChangeMode.Click)` 只关闭弹窗；
  - 后面的 `else if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click)` 永远收不到 Click。
- 影响：用户点击进度条任意位置不会跳转到对应时间（拖动可以，点击不行），与 mpv 行为不一致。
- 建议：把 Click 合并到 seek 分支；Begin/Moving 仅拖动 UI，End/Click 执行 `avPlayer.seek(value)` 并同步 `progress`/`PlaybackClock`。

### P1-3 [PlayerPage] 播放中错误重试会从 0 重新开始，且重试计数可能无限累积
- 位置：`PlayerPage.ets:2647-2690`，`on('error')` 路径在 `PlayerPage.ets:980-998`
- 问题：
  1. 中段可恢复错误（本轮新增的 5400103/5400104/终端错误）进入 `handlePlaybackError()` 后重试分支只是 `stopCurrentPlayer()` + `reset()` + `startPlayback()`，没有把当前 `progress.currentMs` 写入 `pendingSeek` → 重试后从头播放。
  2. `stateChange('playing')` 每次起播都 `errorRetryCount = 0; lastRetryAt = 0`；若流反复“短暂起播后报错”，重试计数永远归零，可能无限重试而不是切换源/线路。
- 建议：重试前记录 `pendingSeek = progress.currentMs`；只有稳定播放超过 N 秒（或进入新集）才重置 `errorRetryCount`，不要把每次 playing 事件都当成功恢复。

### P1-4 [MpvPlayerPage] 切集解析失败后，重试仍重试旧集；侧栏也不关闭
- 位置：`MpvPlayerPage.ets:1294-1338`（`openEpisode`）、`MpvPlayerPage.ets:560-620`（`retryMpvPlayback`）
- 问题：`openEpisode(index)` 在 `await getPlayContentWithPrefetch()` 失败时直接 `this.error = ...; return;`：
  - `this.epIndex/title/url/headers` 仍停留在旧集；
  - `this.showEpisodes` 仍为 true；
  - 错误页重试按钮调用 `retryMpvPlayback` 时，回退取 `this.episodes[this.epIndex].url` 或 `lastParams.url`，即旧集，用户选中的新集永远不会被重试。
- 建议：解析前先更新 `epIndex/episode 目标`（或保存 `pendingEpisodeIndex`），失败时关闭选集/侧栏并保留失败目标 URL；`retryMpvPlayback` 优先重试失败目标。

### P1-5 [MpvPlayerPage] 自动重试次数在 onPlaying 被清零，可能出现无限自动重试
- 位置：`MpvPlayerPage.ets:318-329`（`onPlaying` 重置 `autoRetryKey=''`）、`MpvPlayerPage.ets:372-395`（`onError` 自动重试）
- 问题：每次 `onPlaying(true)` 都清空 `autoRetryKey`。若某 URL 每次都能短暂起播后报网络错误，会形成“失败→自动重试→起播清 key→再失败→再自动重试”的循环；重试没有按媒体/会话计数上限。
- 建议：`autoRetryKey` 只在切换 URL/集时重置，并给自动重试增加每集上限（例如 1 次）和冷却时间。

### P1-6 [MpvPlayerPage] 播放中 stream error 完全静默
- 位置：`MpvPlayerPage.ets:372-400`（`sink.onError`）
- 问题：只有 `!this.actualPlaying` 才进入 error timer 和错误展示；播放中（`actualPlaying === true`）的 stream error 仅写 hilog/pendingError，不更新 `this.error`、不重试、不提示。用户看到的是“突然停了/不动了”但没有错误和重试入口。
- 建议：`actualPlaying` 时也进入延迟确认流程（短延迟确认是否掉到非播放态）；若确认失败则展示错误并复用 `retryMpvPlayback`。

---

## P2（逻辑一致性 / 体验）

### P2-1 [PlayerPage] 只更新 `progress.currentMs` 不更新 `progress.sliderMs`
- 位置：`PlayerPage.ets:1513`（重播）、`1540`（恢复进度）、`1725`（切集）
- 问题：重播/恢复进度/切集只改当前时间文本，Slider 绑定的是 `sliderMs`，在暂停状态或下一帧 timeUpdate 到来前滑块仍停在旧位置。
- 建议：增加统一 `setProgressMs(ms)` 同步 `currentMs/sliderMs` 和 `PlaybackClock`。

### P2-2 [MpvPlayerPage] 新参数未重置 `currentDurationSec`
- 位置：`MpvPlayerPage.ets:448-452`
- 问题：`applyParams` 重置了 `progress/currentPositionSec/duration`，但没清零 `currentDurationSec`；旧时长残留会参与 `applySkipIntroOutro`（片头片尾判定）和下一集预取阈值（`currentDurationSec - 30`），新集元数据到达前可能错误跳过片尾/不触发预取。
- 建议：同一处补 `this.currentDurationSec = 0;`，并重置 `isSeeking/resumePlayAfterSeek`。

### P2-3 [MpvPlayerPage] `aboutToDisappear` 中 `if (!this.pipActive)` 恒为 true
- 位置：`MpvPlayerPage.ets:774-786`
- 问题：`pipController !== null` 分支内已经把 `this.pipActive = false`，后面 `if (!this.pipActive) this.player.stop()` 永远成立；并且之前还无条件 `pip.stopPiP()`。如果存在“退出页面但保持 PiP”的设计意图，已被破坏。
- 建议：先保存 `const wasPipActive = this.pipActive;`，明确页面退出/进 PiP 的语义，再决定是否停止 player。

### P2-4 [PlayerPage] 初始化 AVPlayer 与 loadPlayUrl 存在 3 秒等待上限竞态
- 位置：`PlayerPage.ets:335`（`this.initAVPlayer()` 不 await）、`PlayerPage.ets:1400-1405`（`waitCount < 60` 50ms 轮询）
- 问题：设备慢/首次初始化超过 3 秒时，`loadPlayUrl` 结束等待后直接 `startPlayback()`，但此时 `avPlayer` 可能仍为空，`startPlayback` 直接 return；页面进入 loading，只能等 15 秒看门狗再切线路。
- 建议：让 `initAVPlayer()` 完成后再触发首次 `loadPlayUrl()`，或在 `loadPlayUrl` 等待超时后给 `initAVPlayer` 挂 then 回调重试，而不是静默 return。

### P2-5 [MpvPlayerPage] Click 模式没捕获播放态，存在点击进度后不恢复风险
- 位置：`MpvPlayerPage.ets:1233-1258`
- 问题：`resumePlayAfterSeek` 只在 `Begin` 分支赋值；若系统对纯点击只回调 `Click` 不回调 `Begin`，`resumePlayAfterSeek` 为 false，seek 后不会显式 `play()`。拖动已有 Begin 保护，但点击可能不走恢复。
- 建议：Click 分支进入时读取 `const wasPlaying = this.playing;`，seek 后若 `wasPlaying` 则 `play()`。

---

## 建议修复顺序

1. P1-1（返回进度被 0 覆盖，用户可见数据丢失）
2. P1-2（AVPlayer 点击进度条不生效）
3. P1-4（MPV 切集失败重试错集）
4. P1-3 / P1-5 / P1-6（重试状态机与播放中错误）
5. P2-1 ~ P2-5

## 修复选项

1. 只修 P1（P1-1 ~ P1-6）
2. 修全部 P1 + P2（P2-1 ~ P2-5）
3. 先修用户直接影响最大的 3 项（P1-1、P1-2、P1-4）
4. 暂不修，继续按文件补充检查
