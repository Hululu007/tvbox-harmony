# 双播放器代码审查（性能 / 稳定性 / 容错）

- 审查对象：`entry/src/main/ets/pages/PlayerPage.ets`（AVPlayer 播放器，3450 行）、`entry/src/main/ets/pages/MpvPlayerPage.ets`（mpv 播放器，1674 行）
- 基线：`d158c87`（工作区干净）
- 关联文件：`utils/MpvPlayerHolder.ets`、`entryability/MpvPlayerAbility.ets`、`api/SourceViewModel.ets`
- 参考依据：
  - HarmonyOS SDK `@ohos.multimedia.media.d.ts`：`VideoScaleType`（`VIDEO_SCALE_TYPE_FIT=拉伸铺满`、`FIT_CROP=等比裁剪`、实验性 `SCALED_ASPECT`）、`AVPlayer.release(): Promise<void>`
  - HarmonyOS SDK `@ohos.PiPWindow.d.ts`：`PiPController` 生命周期事件
  - `mpv-arkts` 源码：`Player.d.ets`（`seek/play/pause` 返回 `void`）、`utils/Stream.d.ets`（只有 `listen/close`，没有 `off/unsubscribe`）
  - HarmonyOS ArkUI 性能建议：缩小 `@State/@Local` 作用域、高频数据不要驱动整页重建、生命周期内配平监听器和定时器
  - 相关项目：`Amane-Harmony`、`VablePlayer-HarmonyOS` 的播放器生命周期处理做法

> 本次只审查并给出建议，未修改播放器业务代码。

---

## P1（建议下一轮优先修）

### P1-1 [PlayerPage] 重试/恢复时新建 AVPlayer 前不释放旧实例
- 位置：`PlayerPage.ets:663-686`、`PlayerPage.ets:695-700`
- 问题：`recreatePlayerForResume()` 直接 `initAVPlayer().then(startPlayback)`，没有先 `releaseAVPlayer()`；`initAVPlayer()` 里 `this.avPlayer = await media.createAVPlayer()` 会直接覆盖旧引用。旧 AVPlayer 的 native 解码实例、surface 绑定和匿名事件监听都没有释放。连续后台恢复失败会累积多个实例，最终可能卡在“创建 AVPlayer 失败”。
- 建议：创建新实例前先 `await releaseAVPlayer()`（把释放改成可 await 且带 `try/finally`），`initAVPlayer` 加单飞锁（`initInFlight`）避免并发创建；`release` 返回 Promise，必须 `await` + catch。

### P1-2 [MpvPlayerPage] 单例 Player 的 stream 监听每进一次页面重复绑定且从不释放
- 位置：`MpvPlayerPage.ets:211-242`、`495-517`
- 问题：
  - `this.player = MpvPlayerHolder.ensure()` 是进程级单例，但 `playing/position/duration/buffering/speed/error/videoParams` 监听在 `aboutToAppear` 里绑定，`aboutToDisappear` 完全不解绑；`listenersBound` 是页面实例字段，只能防同一个实例重复绑定，新页面实例会再接一套。
  - 旧页面被 Stream 监听闭包持有，页面状态和 native 回调一起泄漏；进入播放页 N 次后，每个 position/duration 事件会触发 N 次状态写入。
  - `duration.listen` 在 228 和 236 连续注册了两次，功能上也是重复。
- 建议：把 mpv stream 监听放进稳定的全局 `MpvPlayerBridge`（只绑定一次），页面只注册/注销当前活跃页面引用；至少添加 `disposed` 标志让旧回调短路；删除重复的 duration listener。因为 `Stream` 没有 `off`，需要从库层面或桥接层解决，不能只靠页面字段。

### P1-3 [PlayerPage] 恢复进度加载与起播存在竞态，可能丢失续播位置
- 位置：`PlayerPage.ets:310-312`、`PlayerPage.ets:725-730`、`1301-1310`、`1379-1385`
- 问题：`initNormalPlayer()` 里 `loadPlayUrl(); loadDetail(); checkResume();` 都是不 await 的并发调用。`checkResume()` 读历史是异步的；`onPrepared().then()` 里的 `applySavedResumeIfNeeded()` 可能在 `checkResume()` 完成前就执行，此时 `savedResumeMs` 还是 0，导致本该续播的剧集从 0 开始。`checkResume` 完成后也没有第二次应用。
- 建议：启动流程改为 `await checkResume()` 后再 `loadPlayUrl()`（或让 `checkResume` 完成后，如果播放已开始，再执行一次 seek）；统一给启动链路加 `startupSeq` 防止旧异步结果覆盖。

### P1-4 [MpvPlayerPage] 解析地址失败后仍继续打开原地址，并把错误信息清空
- 位置：`MpvPlayerPage.ets:295-315`、`MpvPlayerPage.ets:383-394`
- 问题：`applyParams` 中 `SourceViewModel.getPlayContentWithPrefetch` 抛异常时，`catch` 只设置 `this.error = '解析播放地址失败：...'`，但没有 `return`。随后仍然 `this.url = playUrl`（原 URL）并调用 `openMedia()`；`openMedia()` 第 385 行立刻把 `this.error = ''`，用户看不到解析错误，只看到 mpv 打开失败或黑屏。
- 建议：解析失败直接 `return`，保留错误状态并提供“重试解析/切换源”按钮；`openMedia()` 不应无条件清空已有解析错误。

### P1-5 [两页面] PiP 初始化失败后标记永久卡死
- 位置：`PlayerPage.ets:2150-2206`、`MpvPlayerPage.ets:537-594`
- 问题：两个页面都在 `await PiPWindow.create(...)` 之前就 `this.pipInited = true`。如果 `create` 失败（系统暂时不允许 PiP、窗口未就绪等），`catch` 只记日志，没有把 `pipInited` 复位；本次页面生命周期内再也无法初始化 PiP，退桌面也不会自动小窗。
- 建议：使用 `pipInitializing` 做并发保护，`pipInited = true` 放到 `create` 成功之后；`catch` 中复位并允许低频重试（例如 onPageShow / 下次 playing 时重试一次）。

### P1-6 [MpvPlayerPage] 退出页面不停止播放，MpvPlayerAbility.onDestroy 为空
- 位置：`MpvPlayerPage.ets:495-517`、`572-643`、`MpvPlayerAbility.ets:54`
- 问题：`MpvPlayerPage` 是单例 `Player`，`aboutToDisappear()` 只清理定时器和事件，不调用 `player.pause()/stop()`；`exitWithFloat()` 直接 `terminateSelf()`；`MpvPlayerAbility.onDestroy()` 是空实现。退出播放页后 mpv 解码器和音频可能继续运行（取决于进程/能力生命周期），既耗电又可能出现“页面已关但还有声音”的现象。
- 建议：明确退出语义：未进入 PiP 时在 `aboutToDisappear`/`onDestroy` 执行 `player.stop()` 或 `pause()` 并清理字幕/音轨；进入 PiP 时保留播放并在 PiP STOPPED 时停止；`MpvPlayerHolder` 增加 `release()`（谨慎保留单例可重建能力）。

### P1-7 [PlayerPage] 背景切走且开启小窗时直接 return，PiP 失败会留下后台播放
- 位置：`PlayerPage.ets:599-623`
- 问题：`onPageHide()` 只要 `float_play_enabled` 为 true 且 `hasActuallyPlayed` 就直接 `return`，不暂停 AVPlayer。如果系统 PiP 被拒绝/创建失败/用户未授予画中画权限，播放器会在后台继续放音频，且 `pausedForBackground` 为 false，回到前台也不会走恢复逻辑。
- 建议：只在 `pipActive === true` 或“已确认开始 PiP”时跳过暂停；否则进入原有的暂停逻辑；增加 1~2 秒兜底检查 `pipActive`，未进入 PiP 就暂停并保存进度。

### P1-8 [两页面] 异步切集/切线路没有代际保护
- 位置：`PlayerPage.ets:1161-1299`、`PlayerPage.ets:2401-2418`、`MpvPlayerPage.ets:262-316`、`MpvPlayerPage.ets:966-993`
- 问题：`getPlayContentWithPrefetch` 是网络异步操作；快速连续点“下一集/切换线路/重播”时，先发出的请求可能后返回，把新的 `playUrl` 覆盖成旧地址，或在新请求之后调用 `openMedia/startPlayback`，出现“点第 3 集却播放第 2 集/旧线路”的问题。
- 建议：两个页面统一加 `playRequestSeq`：进入异步解析前 `seq = ++this.playRequestSeq`；每次 await 后赋值/开播前检查 `seq === this.playRequestSeq`，不一致直接丢弃；`openEpisode`/`loadPlayUrl` 直接复用这个守卫。

### P1-9 [两页面] 一批 setTimeout 没登记、页面销毁后仍可能回调
- 位置：`MpvPlayerPage.ets:194,393,423,576`；`PlayerPage.ets:737,767,1276(1288),2195,2449`
- 问题：这些定时器用匿名 `setTimeout`，`aboutToDisappear` 无法清理；页面销毁或切换集后回调仍会触发 `captureAndDetectCrop`/`ensureMpvPiP`/`onPrepared` 等，可能写入已销毁页面、操作已释放的 AVPlayer，或重复启动 PiP。
- 建议：统一封装 `private schedule(fn, ms)`，把 id 存入数组/字段，`aboutToDisappear` 统一 clear；回调首行检查 `disposed` 标志和请求代际号。

### P1-10 [MpvPlayerPage] 截图裁剪检测未释放 ImageSource/PixelMap，且每次播放落盘 PNG
- 位置：`MpvPlayerPage.ets:418-487`
- 问题：`createImageSource`、`createPixelMap` 得到的 native 资源没有 `release()`；`screenshot-to-file` 每次播放往 `filesDir` 写 `pip_frame.png` 也不删除；1920×1080 RGBA 缓冲约 8MB。反复播放/切换会累积内存和存储占用。
- 建议：`pm.release()`/`src.release()` 放到 `finally`（或 `onIdle` 回调），临时文件用完删除；能用 `screenshot-raw` 直接拿内存数据就不落盘；裁剪检测放到独立 task/worker 或至少降低频率，避免占用 UI 线程。

### P1-11 [PlayerPage] AVPlayer 的 release/reset/stop 异步结果未全部处理
- 位置：`PlayerPage.ets:695-700`、`2411-2412`、`2449-2451`
- 问题：SDK 中 `AVPlayer.release(): Promise<void>`；`releaseAVPlayer()` 在同步 try 中调用 `this.avPlayer.release()`，若 Promise reject 会变成未处理拒绝；`switchPanLine` 中的 `stop()/reset()` 同样没有 await/catch；`onPageShow` 返回前的 `play()` 有 catch，但其他调用没有。
- 建议：封装 `safeReleasePlayer()`、`safeResetPlayer()` 为 async + catch，并在生命周期/重试路径统一 `await`；避免对同一实例并发 stop/reset/release。

---

## P2（稳定性 / 性能 / 体验优化）

### P2-1 [两页面] 高频状态更新驱动整页重建
- 位置：`PlayerPage.ets:883-889`（`timeUpdate` 写 `currentTime/danmakuPosition/sliderValue`）、`MpvPlayerPage.ets:218-227`（position 回调写 `playbackPosition/danmakuPosition/currentPositionSec`）
- 问题：两个 `build()` 都是几百上千行的大页面；每个时间 tick 都会更新多个 `@State/@Local`，导致大范围 UI diff 和 ArkUI 脏节点遍历。频繁 seek/拖动时更明显，低端机可能出现掉帧、按钮点击延迟。
- 建议：
  1. 把进度条/时间显示、弹幕层拆成子组件，只给子组件传 `@Prop`；
  2. 时间显示和进度条节流到 4~10Hz（内部计时保持原始精度，UI 层合并更新）；
  3. 弹幕位置独立驱动，不跟随整页重建。

### P2-2 [MpvPlayerPage] 历史进度写入过于频繁且重复
- 位置：`MpvPlayerPage.ets:218-226`（position 回调每 3 秒触发 `saveHistory`）+ `244-246`（`setInterval` 每 5 秒再 `saveHistory`）
- 问题：一条播放链路大约每 3 秒 + 每 5 秒各写一次 DB，约 0.5 次/秒；暂停/缓冲期间也可能写；`HistoryRepository.save` 异步但无合并和背压。频繁写放大磁盘/DB 消耗。
- 建议：只保留一个节流（如 8~10 秒或 position 变化超过 N 秒才写），并加 `playing && positionChanged` 判断；在暂停/页面退出/切集时强制 flush 一次；保存失败只记日志、下次重试，不阻塞播放。

### P2-3 [PlayerPage] `VIDEO_SCALE_TYPE_FIT` 是拉伸铺满，默认会变形
- 位置：`PlayerPage.ets:713-714`
- 问题：SDK `@ohos.multimedia.media.d.ts:6816-6845` 明确 `VIDEO_SCALE_TYPE_FIT = 0` 是“拉伸到窗口”，`FIT_CROP = 1` 是等比裁剪，`SCALED_ASPECT = 2`（API 20+）是等比留黑边。当前 AVPlayer 固定使用 FIT，画面宽高比会随屏幕变化而拉伸；mpv 页已有“默认/拉伸/平铺”切换，两播放器体验不一致。
- 建议：AVPlayer 默认改为 `SCALED_ASPECT`/按 API 版本回退 `FIT_CROP` 或 `FIT`，并把“画面比例”设置做成两播放器共享；至少暴露开关，避免默认变形。

### P2-4 [两页面] 错误识别依赖英文 message 子串，不够健壮
- 位置：`PlayerPage.ets:869-880`、`2422-2441`、`MpvPlayerPage.ets:235`
- 问题：用 `err.message.indexOf(...)` 判断 nonFatal/terminal，系统版本、语言或错误码变化会让分类失效；终端错误、可重试错误、网络错误没有明确区分，用户只看到英文技术错误串。
- 建议：优先使用 SDK 错误对象中的 `code/name`（或 mpv 的 `error/code`），建立错误码→用户文案/重试策略映射；网络/DNS/403/硬件解码失败分别给出建议（换线路/等待/切换 AVPlayer/mpv）。

### P2-5 [PlayerPage] HLS + headers 直接放弃 headers
- 位置：`PlayerPage.ets:2320-2337`
- 问题：`isHls && this.playHeaders.size > 0` 分支直接 `player.url = this.playUrl`，没有把 Referer/Cookie/UA 传给 AVPlayer；如果遇到带防盗链的 HLS 源，会 403/起播失败。注释说“绝大多数不需要”，但这正是容错缺口。
- 建议：优先尝试 `createMediaSourceWithUrl`（带 header）；失败再退回直连 URL；或在本地代理层统一注入 headers（与网盘代理方案一致）。

### P2-6 [PlayerPage] 网速统计的异步定时器可能重叠
- 位置：`PlayerPage.ets:507-523`
- 问题：`setInterval(1000)` 里发起异步 `readRxBytes()`，如果 binder 返回慢或抖动，下一轮可能在上一轮未完成时发出，`lastRxBytes` 被乱序更新，速度显示跳变/负值被丢弃。
- 建议：改为 `setTimeout` 递归 + `inFlight` 检查（上一轮完成后才排下一轮），并使用 `Date.now()` 实际间隔计算速率，避免定时漂移。

### P2-7 [PlayerPage] windowEvent 匿名监听只能整事件清除
- 位置：`PlayerPage.ets:449-455`、`562`
- 问题：`win.on('windowEvent', (event) => {...})` 的匿名函数没有引用，`aboutToDisappear` 只能用 `winInstance.off('windowEvent')` 清除该事件的所有监听，可能误删同一窗口上其他模块注册的 windowEvent 监听。
- 建议：把监听器保存为 `private windowEventCb` 字段，退出时 `off('windowEvent', this.windowEventCb)`，与 `avoidCb` 保持一致。

### P2-8 [两页面] `videoSizeChange` 在 PlayerPage 重复绑定
- 位置：`PlayerPage.ets:783-790`、`897-900`
- 问题：同一 AVPlayer 绑定了两个 `videoSizeChange` 监听（一个更新 PiP 尺寸，一个更新页面 `videoWidth/videoHeight`），功能重复且每次事件触发两次状态逻辑。
- 建议：合并为一个处理函数，统一更新 PiP contentSize 与页面宽高；重建 player 时统一用命名回调便于清理。

### P2-9 [两页面] 屏幕亮度/系统栏/音量等副作用在异常路径复位不完整
- 位置：`PlayerPage.ets:541-597`、`hideSystemBars/restoreSystemBars:410-427`
- 问题：`aboutToDisappear` 里 `restoreSystemBars()`/`keepScreenOn(false)`/`resetToSystem()` 都是未 await 的异步调用，若页面连续切换或应用被系统回收，恢复可能滞后；`PlayerPage` 隐藏状态栏后只在退出恢复，mpv 独立 Ability 侧不统一。
- 建议：抽出可 await 的窗口状态清理器，在 `aboutToDisappear` / `MpvPlayerAbility.onDestroy` 做幂等恢复；记录原窗口状态，异常时也保证恢复。

### P2-10 [工程结构] 两页面重复实现 danmaku/片头片尾/PiP/字幕/设置加载
- 位置：`PlayerPage.ets` 与 `MpvPlayerPage.ets` 各自一套；典型如 `loadDanmaku`、`loadVideoSkipConfig`、PiP 初始化、`subtitle` 流程
- 问题：两份逻辑目前已有细微差异（如 PiP 失败复位、倒计时、参数来源不同），后续修 bug 容易只修一边；代码审查和测试成本翻倍。
- 建议：抽 `PlaybackUiController`/`DanmakuController`/`PiPManager`/`SubtitleController` 公共模块，两个页面只保留引擎差异（AVPlayer vs mpv），共享 UI 状态与生命周期。先抽 PiP 与历史保存这类高频 bug 区，不建议一次大重构。

---

## 建议执行顺序

1. **先修 P1-1、P1-2、P1-6、P1-10**：资源释放/监听泄漏/退出不停止/截图泄漏，收益最大且风险低。
2. **再修 P1-3、P1-4、P1-5、P1-7**：恢复竞态、解析错误吞掉、PiP 卡死、后台误播放，直接改善用户可感知故障。
3. **然后 P1-8、P1-9、P1-11**：异步代际和定时器统一收口，防止切集/退出偶发问题。
4. **最后 P2**：渲染拆分、历史节流、比例模式统一、错误码映射、网速/事件清理，按体验收益排期。

## 验收指标（建议补）

- 连续进入/退出 mpv 页面 10 次：stream listener 数量不增长，退出后无音频输出。
- 连续后台恢复 10 次：无 AVPlayer 实例累积，`createAVPlayer` 失败次数为 0。
- 快速连点切集 5 次：最终播放的 `epIndex`/URL 与最后一次点击一致。
- 断网/403/坏源：错误提示来自映射表，不展示裸英文异常；可重试错误能自动重试且有上限。
- PiP 首次创建失败后再次退桌面：仍能重试成功（或明确提示不支持）。
- 播放 5 分钟：历史写入次数符合节流预期，UI 时间更新无明显掉帧。
