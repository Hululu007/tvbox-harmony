# 双播放器稳定性与性能复审（2026-12-19）

审查对象：
- `entry/src/main/ets/pages/PlayerPage.ets`（AVPlayer）
- `entry/src/main/ets/pages/MpvPlayerPage.ets`（mpv）
- `entry/src/main/ets/viewmodel/SourceViewModel.ets`（播放地址解析）

基线：`245c1ce`（播放器相关逻辑此前已落地 P1-1..P1-11 与部分 P2）。

## 本轮发现并已修复

### P1-A [SourceViewModel] 预取失败被当成成功 null，正式解析被跳过
- 位置：`SourceViewModel.ets:400-429`
- 原因：`prefetchPlayContent()` 用 `.catch(() => null)` 生成的新 Promise 存入 `pendingPlayPromise`；`getPlayContentWithPrefetch()` 等到的是 `null`，不抛错、不走 fallback，播放页误以为解析结果为空而直接播放原始 URL。
- 修复：保留原始 Promise（另挂 catch 仅防 unhandled rejection）；`getPlayContentWithPrefetch()` 捕获失败后正常落到新的解析请求。
- 同时给 `pendingPlayPromise` 增加 `pendingPlayKey`（sourceKey/flag/id），只消费匹配的预取，避免跨集/跨线路误用预取结果。

### P1-B [SourceViewModel] 播放地址解析无超时
- 位置：`SourceViewModel.ets:354-370`
- 原因：`getPlayContent()` 依赖底层 `spider.playerContent()`，没有页面级超时；mpv 页面没有加载看门狗，解析挂住时一直黑屏。
- 修复：`getPlayContent()` 用 `Promise.race` 加 12 秒超时（`解析播放地址超时，请重试或切换线路`），`finally` 清理定时器。AVPlayer 与 mpv 的所有解析入口同时受益。

### P1-C [MpvPlayerPage] 失败状态无重试入口
- 位置：`MpvPlayerPage.ets:537-590`、`1420-1440`
- 原因：`this.error` 非空后只显示错误文字，没有重试按钮；解析失败后页面只能退出重进。
- 修复：记录 `lastParams`；新增 `retryMpvPlayback()`（按当前集原始 URL 重新解析播放地址并重新 `openMedia`，带请求代际与 disposed 保护），失败页增加「重试」按钮。

### P1-D [MpvPlayerPage] `startMpvPiP()` 在 PiP 创建失败时异步无限递归
- 位置：`MpvPlayerPage.ets:874-897`
- 原因：controller 为 null 时调用 `ensureMpvPiP().then(() => this.startMpvPiP())`；`ensureMpvPiP()` 内部 catch 后仅复位 `pipInited`，Promise 正常 resolve，controller 仍为 null，形成无延迟死循环反复创建 PiP。
- 修复：拆出 `startMpvPiPWith(c)`；controller 创建失败只记录警告并停止，不再递归重试。

### P1-E [PlayerPage] `ensurePiP()` 并发初始化竞态
- 位置：`PlayerPage.ets:2299-2364`
- 原因：入口先判 `pipInited`，随后 `await PreferencesUtil.getBool()` 才置 `pipInited=true`，期间重复调用（playing 事件 + 定时器）会并发创建多个 PiPController。
- 修复：增加 `pipInitializing` 锁，锁在 `finally` 释放；`pipInited` 放到 `PiPWindow.create` 成功后设置，失败路径可重试。

### P1-F [PlayerPage] 播放中可恢复错误被全局忽略
- 位置：`PlayerPage.ets:976-987`
- 原因：`player.on('error')` 在 `hasActuallyPlayed === true` 时全部忽略；终端错误或网络读取/超时错误（5400103/5400104）发生后页面既不提示也不重试。
- 修复：`hasActuallyPlayed` 状态下仅对终端错误或 5400103/5400104 走 `handlePlaybackError()`。成功起播时重置 `errorRetryCount/lastRetryAt`，保证中途错误仍有完整重试额度。

### P2-A [PlayerPage] `timeUpdate` 高频写入大页面状态
- 位置：`PlayerPage.ets:990-1003`
- 修复：`currentTime` 与 `danmakuPosition/sliderValue` 一起做 250ms 节流写入；`applySkipIntroOutro` 继续使用原始时间保证跳片逻辑实时。大页面每秒重建次数下降。

## 第二轮继续优化（同日）
- `PlayerPage.saveHistory()` 增加 try/catch，避免数据库写入失败产生未处理 Promise rejection；进度保存定时器 5s → 10s，并仅在进度变化 ≥2s 时落库，暂停/缓冲期间不再重复写。
- `MpvPlayerPage.saveHistory()` 增加位置/集数变化判断（变化 ≥2s 才写定时快照），退出与暂停路径强制保存，避免重复写入历史库。
- `MpvPlayerPage` 裁剪检测不再在 `videoParams` 阶段无条件执行截图落盘：改为首次真正播放后且启用 PiP + 浮窗开关时执行一次，并检查 disposed/actualPlaying，减少无谓的 PNG 写入与 RGBA 缓冲分配。
- `isNonFatalAvError` / `isTerminalAvError` 有错误码时优先按错误码判断，仅在 `code == 0` 时回退英文 message 子串。

## 第三轮继续优化（同日）
- **下一集预取**：`PlayerPage` 与 `MpvPlayerPage` 在进度距结尾 30 秒内时通过 `SourceViewModel.prefetchPlayContent()` 预解析下一集地址（按 flag+集号去重，只触发一次），缩短切集等待；与已有预取 key 校验配合，消费失败自动回落正式解析。
- **MPV 错误自动重试一次**：流错误且尚未真正起播、错误属于网络/超时类（DNS、连接拒绝、超时等）时，自动调用一次 `retryMpvPlayback()`；同 URL/集再次失败则展示错误，不循环重试。
- **MPV 错误文案本地化**：新增 `utils/PlayerErrorUtil.ets`，按网络/DNS/超时/403/404/格式/服务端错误映射中文提示，未知错误保留原文；`pendingError` 展示与 `openMedia` 打开失败统一走 `describeMpvError()`。

## 页面级架构优化（第四轮，逐项提交）
1. `be469d8` AVPlayer 页面：`currentTime`/`sliderValue`/`danmakuPosition` 从页面 @State 迁出，改为 `PlayerProgressState(@Observed)` + `PlayerProgressControl(@ObjectLink)`；弹幕改读 `PlaybackClock` 全局时钟。
2. `98ad432` mpv 页面：进度/弹幕改为 `PlaybackProgressV2(@ObservedV2/@Trace)` + `MpvProgressControl(@ComponentV2/@Event)`，弹幕同样使用 `PlaybackClock`。
3. `2efeef6` 抽出 `PiPStopWatcher` 共享 PiP 停止轮询器，统一两页 400ms 轮询注册/释放；顺带修复 AVPlayer 退出未清理该轮询的泄漏。
4. `c6fd9f7` 抽出 `loadDanmakuPrefs()` 统一弹幕偏好读取，替换两页共 4 处重复加载链；双页面各自用 `applyDanmakuPrefs()` 应用结果。
5. `6b401ae` 抽出 `PlayerHistorySaver` 统一历史进度节流（同集变化≥2s）与异常兜底，替换两页历史保存实现。
6. `d6ff6f5` 抽出 `decideSkipSeek()` 统一片头片尾跳过判定，两页只保留各自 seek 与时间单位（ms/秒）适配。
7. `a577f40` 抽出 `SubtitleSession` 统一字幕本地查找、在线搜索、本地选择记忆、在线下载记忆流程。

## 仍保留的已知优化项（未在本轮改动）
- P2-10：进度/弹幕、PiP 停止轮询、弹幕偏好、历史保存、片头片尾判定、字幕会话均已抽共享模块；两页仍保留各自 UI 渲染与播放器事件绑定（AVPlayer / mpv 引擎差异）。
- P2-4：错误码表目前覆盖 5400101–5400107 的常用映射；遇到新系统版本新增码时需要继续补全。
- P2-9：`keepScreenOn(false)`/`restoreSystemBars()` 在 `aboutToDisappear` 中未 await。
- 旧 P1-10 残留：mpv 裁剪检测已改为按需执行且仅一次，但实现仍走 `screenshot-to-file` 落盘 `pip_frame.png` 再读取；后续可评估内存截图方案。

## 验证
- `hvigorw assembleHap --no-daemon`：`BUILD SUCCESSFUL`
- 真机安装成功（`install bundle successfully`），安装后已 `aa force-stop com.wyf.tvbox`
