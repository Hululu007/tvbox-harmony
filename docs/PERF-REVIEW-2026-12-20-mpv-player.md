# mpv 播放器：解析 / 加载 / 播放性能审查（2026-12-20）

范围：`entry/src/main/ets/pages/MpvPlayerPage.ets`、`DanmakuView.ets`、`CastSessionHelper.ets`、`SourceViewModel.ets`。
说明：以下为代码路径级审查，收益未在真机做 A/B 计时，按「热路径 / 冷路径」标注优先级；未修改代码。

## 已做对的地方（不要动）
- `MpvPlayerPage.ets:351-355`：进度 UI 已做 250ms 节流，不是每帧写状态。
- `MpvPlayerPage.ets:2203`：剧集列表已用 `LazyForEach`，不是全量 `ForEach`。
- `SourceViewModel.ets:425-441`：下一集预取会被 `getPlayContentWithPrefetch` 消费，不是无效预取。
- `PlayerHistorySaver.ets:17-22`：同集进度变化 <2s 不写库，历史写入已节流。
- `DanmakuView.ets:117-126`：弹幕轨道分配按 key 缓存，不是每帧重排。

## P1（热路径，建议优先）

### P1-1 弹幕 60fps 定时器常驻，暂停/无弹幕时仍在跑
- 文件：`entry/src/main/ets/components/DanmakuView.ets:10`、`74`、`84-105`
- 问题：`FRAME_MS=16`，`aboutToAppear` 起 `setInterval` 后一直 60Hz 调用 `tick()`；`tick()` 即使 `!visible` 也先取时间、再 return，可见且暂停时仍每帧 `rebuildActive()+draw()`。
- 建议：按 `playing && visible && items.length>0` 动态启停定时器；暂停时清屏一次后停表，恢复播放/新弹幕到达时再起。`onAreaChange` 里同步 `canvasW/H` 后也可跳过无效帧。

### P1-2 封面同步解码阻塞首帧
- 文件：`MpvPlayerPage.ets:419-435`、`468`
- 问题：`applyParams` 中同步 `fs.accessSync/statSync/openSync/readSync` + `image.createPixelMapSync()`，大图（几 MB）在 UI 线程解码会推迟 `openMedia`。
- 建议：改 `image.createImageSource(buf).createPixelMap()` 异步版并放在首帧之后；或直接复用 `Image(this.pic)` 让系统缓存组件解码，去掉自写同步缓存读取。

### P1-3 解析串行阻塞起播
- 文件：`MpvPlayerPage.ets:494-526`
- 问题：`resolved !== true` 时 `await SourceViewModel.getPlayContentWithPrefetch(...)` 完成后才 `openMedia`；解析慢 = 黑屏等待，且期间没有可见进度/取消入口。
- 建议：①进入即显示“解析播放地址…”状态（已有 loading 态可复用）；②给解析加独立超时（如 8s）与失败即展示重试；③若 `lastParams.resolved===true` 或命中预取，直接 `openMedia`，不要多等一次。

## P2（冷路径 / 收益较小）

### P2-1 弹幕偏好 4 次串行 IPC
- 文件：`MpvPlayerPage.ets:563,566,574,576`
- 问题：`danmaku_enabled` / `danmaku_local_path` / `danmaku_auto` / `danmaku_api_url` 四次 `await PreferencesUtil.get...` 串行；虽在起播后异步执行，但会拖慢弹幕首次出现。
- 建议：用 `PreferencesUtil.getAll([...])` 或 `Promise.all` 一次并发取回。

### P2-2 每次历史写库都 `JSON.stringify(this.episodes)`
- 文件：`MpvPlayerPage.ets:282`、`687-700`
- 问题：10s 定时器 + 进度变化 ≥2s 时调用，`saveHistory` 每次都把完整剧集数组序列化；长剧集（数百集）产生无意义分配。
- 建议：剧集列表不变时缓存序列化结果，仅 `episodeDS` 变化时重算。

### P2-3 投播会话在页面创建时就初始化
- 文件：`MpvPlayerPage.ets:805`
- 问题：`aboutToAppear` 无条件 `castHelper.ensure()`，创建/激活 AVSession + 设置元数据 + 查询输出设备；绝大多数不投屏的启动也要付这份 IPC。
- 建议：与 AVPlayer 保持一致可暂不改；若要优化，首次 `AVCastPicker` 出现/被点击时再 ensure，并保留输出设备变化监听。

### P2-4 XComponent 区域变化即写 native 属性
- 文件：`MpvPlayerPage.ets:1819-1822`
- 问题：`onAreaChange` 每次回调都 `setProperty('ohos-surface-size', ...)`，旋转/分屏期间可能高频跨桥调用。
- 建议：仅当 `wPx/hPx` 与上次不同才写，并做 100ms 防抖。

### P2-5 定时器和监听器清理核对
- 文件：`MpvPlayerPage.ets:784-820`、`1471-1498`
- 问题：`historyTimer`、`netTimerId`、`gestureHudTimer`、`volumeCb`、`brightWin` 已在 `aboutToDisappear` 清理；本项核实为**非缺陷**，列出仅作回归清单。

## 建议实施顺序
1. P1-1（弹幕定时器按需启停，收益最直接、改动最小）
2. P1-2（封面异步解码，改善首帧）
3. P1-3（解析超时与状态可见，改善“点了没反应”体感）
4. P2 按需要挑，不建议一次全改。


## 修复状态（2026-12-20）
- ✅ P1-1 `39b31c3`：弹幕定时器按需启停（播放中 16ms；空闲切 200ms 探测并清屏）。
- ✅ P1-2 `59ae27a`：封面缓存改异步 `createPixelMap()`，不再阻塞首帧。
- ✅ P1-3 `cb1fd73`：解析加 8s 硬超时 + 缓冲态显示，覆盖首次起播/重试/切集三处。
- ✅ P2-1/2/4 `4eaafac`：弹幕偏好 `Promise.all` 并发读取；历史剧集 JSON 仅在列表变化时重算；surface size 只在尺寸变化后 100ms 防抖写 native。
- ⏭️ P2-3（投播会话延迟初始化）未改：与 AVPlayer 行为保持一致，避免两内核投屏体验不一致。
- 验证：三项 P1 + P2 均编译通过；真机安装 `...-202656-perf.hap` 后播放器 UI / 控制栏 / 投屏按钮正常，无 ArkTS 异常。测试用本地 mp4 受沙箱读取限制未出画（与本次改动无关，改用应用内真实片源复测播放链路）。
