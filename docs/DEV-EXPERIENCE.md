# 开发经验与踩坑记录（tvbox-harmony）

> 适用对象：接手本项目的开发者 / AI Agent。
> 阅读顺序：先读 `HANDOFF.md`（权威交接手册）→ 本文（经验与坑）→ 按需查 `docs/`。
> 本文只记录**已经踩过、验证过**的结论，不含猜测；时间跨度：0.9.0 发布后至 0.10.0 发布（2026-12-22）。

---

## 1. 工程纪律（最高优先级）

1. **编译必须后台执行 + `--no-daemon`**：避免命令行黑窗口反复弹出。
   ```bash
   export PATH="/d/HarmonyOS/DevEcoStudio/tools/hvigor/bin:$PATH"
   export DEVECO_SDK_HOME="/d/HarmonyOS/DevEcoStudio/sdk"
   hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon
   ```
2. **本地提交纪律**：用户未明确要求推送前，只做本地 commit，不 `git push`。
3. **提交格式强制**（见 `HANDOFF.md` §5）：`类型: 概述` + `【更新内容】/【影响范围】/【验证】`。
4. **改动闭环**：改代码 → commit → 编译 → 安装真机 → 验证；不要只改不验证。
5. **发布说明固定三分法**：以后所有版本发布，README 版本历史、应用内 `ReleaseNotes.ets`、GitHub Release 正文一律按 **【新增】/【优化】/【修复】** 三类区分（用户明确约定）；新能力归新增，性能与体验增强归优化，缺陷/安全/稳定性归修复。
6. **同一 bug 连续 3 次修补无效就换方案**，不要在同一思路上反复微调。
7. **排查结论要有证据**：日志、布局树、截图、数据库/偏好查询结果，不能只凭代码猜测。

---

## 2. 编译与构建

| 现象 | 原因 | 处理 |
|---|---|---|
| `Cannot find the corresponding SDK version under SDK path: .../command-line-tools/sdk` | `DEVECO_SDK_HOME` 指向错误 | 必须指向 `/d/HarmonyOS/DevEcoStudio/sdk` |
| 主题变黑、浅色无效、文字看不清 | 编译缓存导致颜色 token 未入包 | `rm -rf entry/build .hvigor/cache entry/.cxx` 后全量重编（确认 `0 up-to-date`） |
| `ProcessLibs` / `SignHap` 删除中间产物失败 | 文件占用/缓存残留 | 手动删 `entry/build` 后重编 |
| 构建产物 | 正常同时产出 signed / unsigned | `entry/build/default/outputs/default/entry-default-signed.hap` |

- 主题资源完整性基线：`base/element/color.json` 与 `dark/element/color.json` 各 74 个 `"value"`。
- 改 `BottomSheet.ets` / `HomePage.ets` 时注意：**`SheetType` 是 SDK 全局枚举（`component/common.d.ts` 的 `declare enum`），不能从 `@kit.ArkUI` import**，直接使用即可。

---

## 3. 真机调试方法（Windows + Git Bash）

### 3.1 设备与安装
```bash
hdc list targets                         # 确认设备（本机常为 4DT0224C18033421）
hdc app install entry/build/default/outputs/default/entry-default-signed.hap
hdc shell "aa start -a EntryAbility -b com.wyf.tvbox"
hdc shell "bm dump -n com.wyf.tvbox | grep -E 'versionName|versionCode'"
```
- `hdc app install` 用**相对路径**最稳。
- Git Bash 下路径会被转换，`hdc file recv` 等涉及本地绝对路径的操作改用 **PowerShell 工具**执行；或者 `hdc shell "cat /data/local/tmp/x.json" > 相对路径.json` 直接重定向。
- 截图：`hdc shell "snapshot_display -f /data/local/tmp/x.jpeg"`，扩展名必须 `.jpeg`。

### 3.2 UI 自动化与坐标定位（不要凭感觉点）
```bash
hdc shell "uitest dumpLayout -p /data/local/tmp/l.json -b com.wyf.tvbox"
hdc shell "uitest uiInput click <x> <y>"
hdc shell "uitest uiInput swipe <x1> <y1> <x2> <y2> <durationMs>"
hdc shell "uitest uiInput longClick <x> <y>"
hdc shell "uinput -T -c <x> <y>"         # 备用点击
```
- 先用 `dumpLayout` 拉布局树，用 node 解析 `attributes.text` 与 `bounds` 精确定位，再操作。
- 验证手势类需求必须用 `uitest uiInput swipe/longClick` 实测，并再次 `dumpLayout` 确认目标控件（如「删除」按钮）真的出现、页面没有误跳。

### 3.3 日志
```bash
timeout 15 hdc shell hilog | grep -E "YSC|EntryAbility|..." | tail -50
```
- 加 `timeout` 防止管道挂起；不要长时间 dump 到 `/data/local/tmp`（曾堆到 3G+ 导致真机空间不足）。

---

## 4. 运行时架构经验

### 4.1 JVM（TVBox 普通源）
- 同一进程 `DestroyJavaVM` 后无法再次 `JNI_CreateJavaVM`（`rc=-5`），因此 **JVM 常驻不销毁**。
- Node 猫源活跃时跳过 `guardWarmup`，避免 `guard-warmup` 线程 SIGSEGV。
- `SpiderRunner` 反射调用必须**保留参数透传**：曾因 `case "home"` 写死 `m.invoke(spider, false)` 且 `JvmSpider.homeContent(filter)` 丢 filter，导致豆瓣源筛选失效。修改 `SpiderRunner.java` 后需用 JDK17 重编并核对 HAP 内 `resfile/jvm-host/SpiderRunner.class` 哈希。

### 4.2 Node.js 猫源
- `@fellow99/node-runtime 24.2.0` + 自编译 NAPI `catvod_node_napi.c`，裸名 `dlopen("libnode.so")`。
- 手机无法申请可写代码内存权限，历史方案 `--jitless` 已移除并真机验证可启用 V8 JIT（`jitless=0` 无 SIGSYS/SIGSEGV/WASM 崩溃），保留 fetch polyfill 兜底；`NODE_ENV=production` 关闭 pino 每条请求完整 JSON 日志；`waitHealth` 改 100→200→400→500ms 指数退避。
- 内部端口 `127.0.0.1:18988`；`CatVodNodeRuntime.ensure()` 拉 `.md5` 与 `index.js` 走 `httpGet/httpGetBytes`（已受 GitHub 代理开关覆盖），本地 `/full-config` 不走代理。
- spider 内部 GitHub 请求：在 `catvod_fetch_polyfill.js` 的 `preload` 拦截 `node:http/https`，GET/HEAD 优先镜像、失败/错误状态/劫持 HTML 回落；带 `Authorization`/`Cookie` 保持直连；镜像重定向仅跟随 GitHub 域名。修改 JS 后必须跑 `scripts/gen-catvod-polyfill.js` 重新生成 `catvod_fetch_polyfill.inc`。

### 4.3 内嵌 CPython 3.12（py 源）
- 关键点：`Py_Initialize` + `PyEval_SaveThread` 释放 GIL；每次调用 `PyGILState_Ensure/Release`。
- 曾出现的问题与解法：
  - **GIL 卡死**：初始化后未释放 GIL → `PyEval_SaveThread`。
  - **requests 证书失败**：注入 certifi CA 环境变量。
  - **`site-packages.zip` 内字面 `/n`**：重建 zip 修复。
  - **并发 `Another Python call is already running`**：独立 globals + native 有界并发池（3 路）+ 源级 `KeyedMutex`（同源串行、跨源并发）。
  - **冷启动重复解压/加载**：py 脚本落盘缓存 + `.url` stamp 复用；升级时用 SHA256 stamp 校验，防止旧 zip 残留。
- 性能优化：launcher 一次性初始化瘦身、结果改走 Python 全局变量直读（省掉 out/err 文件 IO）。
- 检测超时：py 源默认检测超时由 15s 提到 75s，分类重试预算 30s，避免代理切换未完成就误判失败。
- 运行环境识别：切换 py 源时自动识别并切到 CPython；首页标签通过 `loadHomeWithRuntimeGate()` + `runtimeLabelSeq` 主动刷新，避免显示旧运行环境。
- 升级校验：`extractZip` 按 rawfile 内容 SHA256 写 `<dst>.sha256` stamp，App 升级后即使 zip 大小相同也能触发重新释放；否则旧 `site-packages.zip` 会让 py 源加载失败。
- 并发模型：`python_napi.cpp` 用 `MAX_PY_CONCURRENCY=3` + FIFO `DrainPending`，TS 层不再加全局串行链；每次 `ExecutePyRun` 复制 `__main__` 为独立 `taskDict` 隔离命名空间，全局注册表 `__py_spiders/__py_instances` 在 native boot 初始化以便被 taskDict 继承；结果写 `__main__.__py_result` 直读，省掉每次约 10 次 out/err 文件 IO。
- 源级锁：`PythonSpider.withKeyLock('py:'+safeKey)` 覆盖 `ensureLoaded→callMethod`，同源串行、跨源并发；`playerContent` 仅锁 Python 调用段，后续 sniff 保持并发。
- 冷启动：`PythonSpider` 远端脚本落盘并用 `.url` stamp 复用；下载独立 20s 超时，URL 未变且下载失败时 stale-while-error 回退旧脚本；py 检测硬超时 75s、分类重试预算 30s。

---

## 5. 网络与 GitHub 代理

- 策略：**代理开关打开时镜像优先，失败回落直连**；只覆盖 ArkTS 层与猫源 spider 内部 GitHub 请求，其他 spider 内部请求不动。
- 默认镜像：`https://gh-proxy.com/`、`https://gitproxy.click/`；设置项 `mirror_enabled`（默认开）、`mirror_sites`。
- 统一入口 `HttpUtil.downloadCandidates(url)`：`httpRequest`（GET/POST/PUT）、`httpGetBytes`、`httpRace`、`JvmSpider.downloadFile()` 均已接入。
- **配置地址加载已自动覆盖**：`ApiConfig.fetchConfigTextUncached()` → `httpGet()` → `httpRequest()` → `downloadCandidates()`，主配置、多仓线路、子配置全部生效，无需重复改代码。
- 设置页「网络代理」独立成栏（放在「界面材质」下方），支持 App 内自动获取节点并测速：`GhProxySpeedTest.ets` 用 `prefix + favicon.ico?_ghfast=随机串` 6 路并发探测 31 节点、4500ms 超时、排除错误页，裸 HTTP 避免镜像前缀二次嵌套，取延迟最短 5 个写入 `mirror_sites`。
- 源菜单耗时：`source_scan_cost_ms_v1` 持久化；无记录的源不显示耗时、排末尾；1 秒内绿（success）、超 1 秒红（danger），随主题适配。

---

## 6. 数据缓存与切源一致性

- `DataCache.ets` 两级缓存：内存 LRU（64 条 / 4 MiB）+ 磁盘 `cacheDir/datacache/v1`（300 条 / 16 MiB）；单条上限 256 KiB。
- TTL：首页 10min、分类第 1 页 5min、第 2 页起 2min；P0/P1/P2 分级淘汰，80% 低水位回收。
- key = `配置版本哈希 + sourceKey + op + 参数`；`KEY_CACHE_VERSION` 持久化，仅版本变化才清磁盘缓存（避免每次启动清缓存）。
- 全源检测绕过写入；detail/play/search 不缓存；过短占位内容（`<128` 且不含 `vod_id`/`<video>`/`"id"`）不缓存。
- 强制刷新：首页搜索后加强制刷新按钮；顶部长下滑（`scrollPos <= 0` 武装、0.65 阻尼、最大 130vp、阈值 90）触发 `clearPrefix` 重取。
- **切源串源防护三层**：
  1. 请求级 `sourceKey` / seq 校验；
  2. Swiper 状态机（`switchingSource` / `swiperSyncing` / `swiperSyncSeq` / `switchSourceSeq` / `loadedSortSourceKey` / `syncSwiperTo`）；
  3. UI key 重建 `homeSwiper_<sourceKey>`。
- 曾修过两次：第一轮只做请求校验不够，第二轮定位到 **Swiper 回弹**导致分类未复位，通过状态机锁住 `syncSwiperTo` 解决。

---

## 7. ArkUI / ArkTS 踩坑（高频）

### 7.1 `ForEach` 的 key 必须包含影响子组件渲染的状态
- 症状：长按后 `selectedKey` 已变化，但「删除」按钮不出现。
- 原因：`ForEach` key 不含选中位，ArkUI 复用旧组件，`if (selectedKey === ...)` 不重建。
- 解法：key 追加选中位：
  ```ts
  (rec, index) => index + '_' + rec.vodId + '_' + rec.sourceKey + '_' +
    (this.selectedKey === this.recordKey(rec) ? '1' : '0')
  ```

### 7.2 `Image` 默认 `draggable=true` 会吞掉父级手势
- 症状：长按标题能选中，长按海报无反应。
- 原因：API 10 起 `Image` 默认可拖拽，拖拽手势拦截父级 `LongPressGesture` / `SwipeGesture`。
- 解法：`NetworkImage.ets` 的 `Image` 分支统一加 `.draggable(false)`。

### 7.3 滑动识别：`PanGesture` 比 `SwipeGesture` 可靠
- `SwipeGesture({ speed: 600 })` 在自动化/慢速拖动下（约 287 vp/s）不触发。
- 解法：`GestureGroup(GestureMode.Exclusive, LongPressGesture, PanGesture({ direction: PanDirection.Left, distance: 24 }))`，在 `onActionEnd` 里判断 `event.offsetX <= -24`。
- `SwipeGestureEvent.angle` 语义：正水平方向为 0°，顺时针 0~180°、逆时针 0~-180°，左滑为 ±180°。
- 选中后卡片点击先取消选中（`if (selectedKey.length > 0) { selectedKey = ''; return; }`），删除按钮点击设 `suppressNavUntil` 防止事件穿透误进详情。

### 7.4 页面返回/路由
- `FloatingTabBar` 回主页曾偶发无反应：`router.back({ url: 'pages/HomePage' })` 在返回栈无 HomePage 时静默失败。
- 解法：先用 `getStateByUrl('pages/HomePage')` 预检，无则 `replaceUrl` 兜底。

### 7.5 半模态与弹窗
- 长列表选择不要用 `Menu`（手机宽度固定 224vp，显示不全）；用 `bindSheet` 半模态 + 可滚动列表 + 搜索框。
- `BottomSheet` 的 `preferType`：窄屏 `SheetType.BOTTOM`、宽屏 `SheetType.CENTER`。
- `BottomSheet` 外层已有 `Scroll()`，内部菜单不要再嵌套滚动容器。
- 清空等破坏性操作加二次确认：`promptAction.showDialog`，按 `r.index` 判断按钮。

### 7.6 其他
- 监听注册/注销：`avoidAreaChange` 的匿名回调无法 `off`，必须保存回调引用与窗口实例，在 `aboutToDisappear` 中 `off`，否则页面实例泄漏。
- `loadContent` 回调里 router 尚未就绪，需要延迟（`setTimeout`）再路由。
- 自定义手势写在 `Column` 上时，注意子组件（`Image`、`Scroll`、按钮）的手势优先级。
- 设计系统/主题 token 要统一走 `Palette` / `DesignSystem`，避免硬编码颜色导致深浅主题失效。

---

## 8. 播放器经验

### 8.1 系统播放器（AVPlayer）
- 轨道读取：`getTrackDescription()` / `getSelectedTracks()` / `getCurrentTrack(MEDIA_TYPE_AUD / MEDIA_TYPE_SUBTITLE)`。
- 切换：`selectTrack(index)` / `deselectTrack(index)`。
- 选中态回显需显式记录 `selectedAudioTrackId` / `selectedSubtitleTrackId`。

### 8.2 mpv 播放器
- 运行在独立进程 `:mpv`（`MpvPlayerAbility`，`"process": ":mpv"`），规避 native 冲突。
- 轨道读取：`Player.state.tracks.audio/subs`；当前选中以 native `getProperty('aid'/'sid')` 为准。
- 切换：`setAudioTrack()` / `setSubtitleTrack()` / `disableSubtitleTrack()`。
- 统一字幕总开关：菜单首项 pill「字幕：开启 / 字幕：已关闭」。
- 轨道中文名统一在 `PlayerTrack.ets` 做语言映射与英文语言词归一化。
- 默认播放器偏好 `player_engine` 已改为 `'mpv 内核'`。
- 独立音效：`MpvAudioEffect.buildFilter` 直接构造 `equalizer=f=...:t=q:w=1:g=...` 与 `dynaudnorm` 链；原声用 `'anull'` 占位，避免空 `af` 触发 `"Command af"` 报错；不要依赖 `af list` 探测。
- 其他能力：`screenshot-to-file`（应用目录滚动保留最近 5 张）、`ab-loop-a/b/count`、`MpvEventHub.onEof`（`player.stream.eof`）统一调度循环与随机；硬解 `auto-safe` 并提供设置项与异常自动落软解一次。
- 失败页一键回退：跨进程 `startAbility` 拉起 `EntryAbility` 并带 `forceSystemEngine`，避免再次被默认 mpv 接管形成回退循环；透传 headers/speed/resumeMs/集列表。

### 8.3 双 Ability 与任务卡片
- 每个 UIAbility 实例会生成独立 mission 快照；`:mpv` 独立进程是架构原因。
- `MpvPlayerAbility` 设置 `"removeMissionAfterTerminate": true` 并在 `string.json` 中区分 label（`鸿视 · mpv`），避免后台出现两个同名「鸿视」。
- 跨 Ability 传参：`startAbility({ bundleName, abilityName, parameters })`；`onCreate(want)` 存冷启动参数，`onNewWant(want)` 处理热启动。
- mpv 失败页「搜索」按钮：`:mpv` 进程无 JVM/配置运行时，用 `startAbility` 带 `searchKeyword` 回主进程 `EntryAbility`，`SearchPage` 读取 `router.getParams().keyword` 自动搜索。

### 8.4 缓冲
- 切换音轨/字幕后的重新缓冲来自内核 `bufferingUpdate` / `onBuffering`，App 层未强制重载；内嵌轨道切换需重建解码器，无法完全归零。

### 8.5 AVPlayer 扩展能力边界
- `setPlaybackRange(startMs, endMs, mode?)`（API 18+）：**播放中调用会非法状态报错**，必须先 `pause()` 再设区间，最后恢复播放；切集时清除，A-B 循环优先级高于单集循环/随机。
- `setLoudnessGain(db)`（API 21+）：范围 `[-90.0, 24.0]`，面板提供预设 + `-24~+12dB` 滑杆，落盘偏好并在 `onPrepared` 后生效。
- `getPlaybackInfo()` / `getPlaybackStatisticMetrics()`：播放信息面板数据源；`MD_KEY_FRAME_RATE` 单位是**每 100 秒帧数**，显示必须 `/100`。

### 8.6 弹窗命中测试与焦点（踩过两次，务必记住）
- `HitTestMode.Transparent`：自身不参与命中，事件穿透到底层 → 打开菜单时滑动会拉动进度条。
- `HitTestMode.Block`：自身响应，**子组件全部不响应** → 横屏菜单按钮点不动、遮罩空白点不掉（曾误用导致返工）。
- `HitTestMode.Default`：自身与子组件都参与命中，既不穿透又能点菜单/遮罩，是 `BottomSheet` / `EpisodeSidePanel` 的正确选择；弹窗打开时 `.focusable(this.show)`，隐藏时用 `HitTestMode.None`，并给底层进度条 `.enabled(!this.hasAnyPopup())` 作双保险。
- 播放信息自动刷新：用 `infoRefreshSeq` 序号 + 递归 `scheduleTimer(tick, 1000)`，关闭/互斥切换/页面销毁时 `stopInfoAutoRefresh()`；只调度一次定时器不会自动刷新。

### 8.7 HarmonyOS Symbol 查证方法
- 系统符号字体在 SDK `default/hms/previewer/resources/fonts/HMSymbolVF.ttf`，解析 `post 2.0` 表取符号名（Pascal 字符串需按 `nameIndex` 顺序连续读取，不能随机寻址）、`cmap` 表取码位；符号名与资源 ID 对照见 `ets/build-tools/ets-loader/sysResource.js`。
- 方向三态正确映射：`system` → `screen_rotation_1`（`0xF1018`，横竖双矩形+旋转弧）、`portrait` → `rectangle_portrait`（`0xF104E`）、`landscape` → `rectangle_portrait` + `.rotate({ angle: 90 })`；库内**没有** `rectangle_landscape`；`auto_mode`（`0xF0D92`）是汽车 AUTO 挡，`rectangle_portrait_rotate`（`0xF0038`）表示旋转动作，都不是状态图标。两个播放页已抽取公共 `OrientationToggle.ets`。

---

## 9. 排查方法论（实战沉淀）

1. **先复现再定位**：用 `dumpLayout` 确认控件位置/是否存在，用 `uitest` 复现，用 `hilog` 看真实跳转。
2. **区分「数据缺失」与「逻辑失效」**：如切源面板耗时不显示，先查偏好表里是否真有这些源的记录，避免误改逻辑（最终确认是当前 6 个源无耗时记录，用户选择保持现状）。
3. **缓存问题先清缓存验证**：主题/资源类异常先清 `entry/build`、`.hvigor/cache`、`entry/.cxx` 全量重编。
4. **状态不刷新先查 key/监听**：`ForEach` key、`@State` 引用是否变化、事件回调是否被覆盖。
5. **手势无效先查子组件拦截**：`Image.draggable`、`Scroll` 方向竞争、手势阈值（speed/distance）。
6. **跨进程问题看 Ability 边界**：`:mpv` 独立进程无法直接共享内存/运行时，用 `AppStorage` + `startAbility` 参数传递。
7. **验证要闭环**：改动后真机实测 + dump 确认 + 截图/日志留证，再提交。

---

## 10. 测试基线

- `node --test scripts/parse-tests/*.test.js` 当前 **26/26 通过**（早期 `diagnostic.test.js` 的 200/210 历史漂移已随实现修正；不要改松断言）。
- 编译以 `BUILD SUCCESSFUL`、0 ERROR 为准；真机安装后核对 `versionName`（`bm dump -n com.wyf.tvbox | grep versionName`）。
- ArkTS 严格检查高频编译坑（0.10.0 实测）：
  - `catch (e)` 中 `throw e` 报 `arkts-limited-throw`，须 `throw e instanceof Error ? e : new Error(String(e))`；
  - `fileIo.writeSync/readSync` 的 offset/length 是第 3 个 options 对象 `{ offset, length }`，不是第 3、4 个数字参数；返回值为实际读写字节数，必须循环校验短写/短读；
  - 回调属性声明 `onToggle: () => void` 时，若目标函数返回 `Promise<void>`，箭头函数须写块体 `(): void => { fn(); }`，不能用表达式体直接返回 Promise。

---

## 11. 常用命令速查

```bash
cd /d/HarmonyOS/Workspace/tvbox-harmony

# 编译（后台 + --no-daemon）
export PATH="/d/HarmonyOS/DevEcoStudio/tools/hvigor/bin:$PATH"
export DEVECO_SDK_HOME="/d/HarmonyOS/DevEcoStudio/sdk"
hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon

# 清缓存全量重编
rm -rf entry/build .hvigor/cache entry/.cxx

# 安装与启动
hdc app install entry/build/default/outputs/default/entry-default-signed.hap
hdc shell "aa start -a EntryAbility -b com.wyf.tvbox"

# 布局与交互
hdc shell "uitest dumpLayout -p /data/local/tmp/l.json -b com.wyf.tvbox"
hdc shell "uitest uiInput click <x> <y>"
hdc shell "uitest uiInput swipe <x1> <y1> <x2> <y2> 400"

# 提交
git add <files> && git commit -F - <<'EOF'
fix: 概述
【更新内容】
- ...
【影响范围】...
【验证】...
EOF
```

---

## 12. 安全与并发审查经验（0.10.0 沉淀）

- **在途计数与微任务窗口**：`ApiConfig.withSpider()` 必须在 `while (configSwitching)` 结束后**同步** `inFlightSpiderOps++`，再 `await KeyedMutex.acquire()`；若先取锁再计数，中间微任务窗口会让 `drainAllSpiderOps()` 误判为空闲，切源时可能销毁仍在使用中的 spider handle。
- **数据库 single-flight**：`relationalStore.getRdbStore()` 首次打开与建表/迁移要缓存 `Promise<RdbStore>`，失败时重置以便重试；并发直接调用会出现重复开库与重复迁移 SQL。迁移 `ALTER TABLE ADD COLUMN` 的重复列异常属幂等场景，但要留 `hilog.warn`。
- **本地代理凭据**：`LocalProxyServer` 的 `/pan?id=` 索引改用 `cryptoFramework.createRandom().generateRandomSync(16)` 生成 128-bit 随机 hex；浏览器跨域请求会带 `Origin` / `Sec-Fetch-Site`，原生播放器不带，据此拒绝 `cross-site`/`same-site` 与外部 Origin，并去掉 `/pan` 响应的 `Access-Control-Allow-Origin: *`。
- **明文令牌外发**：UC 网盘 `api.extscreen.com/ucdrive/token` 的 HEAD/GET 返回 404 不代表不支持 HTTPS，用 POST `{}` 探活确认业务响应与 HTTP 一致后切换为 HTTPS；授权码与 `refresh_token` 绝不能走明文 HTTP。
- **定时器与页面销毁**：`setInterval` 必须保存到成员变量并在 `aboutToDisappear()` 中 `clearInterval` 并置 -1（如 `FloatPlayerPage.pipWatchTimer`）；播放器页面监听器/亮度/窗口/PiP/定时器统一在销毁路径释放。
- **发布资产约定**：GitHub Release 仅上传**未签名 HAP**（`entry-default-unsigned.hap`，命名 `com.wyf.tvbox-X.Y.Z-YYYYMMDD-HHMM-unsigned.hap`）；`gh` 在本机不可用，用 `git credential fill` 取 token + GitHub REST API 创建 Release 与上传资产。

---

## 13. Release 混淆与预编译原生库打包（0.10.0 后修复沉淀）

- **NAPI 导出名绝不能跟随混淆**：`.so` 的 `napi_define_properties` 注册的是运行期字符串（`startNode` / `jreStart` / `pythonInit` / `loadDex` 等），而 `obfuscation-rules.txt` 开启 `-enable-export-obfuscation` / `-enable-property-obfuscation` 后，ArkTS 侧的具名 import 绑定与属性访问会被改名（真机报 `does not provide an export name 'g25'` 或 `jreStart is not a function`）。`-keep-dts` 只保护 `cpp/types/*.d.ts` 已声明的模块，保护不足。修复：在 `obfuscation-rules.txt` 同时用 `-keep-global-name` + `-keep-property-name` 保留全部自编译 NAPI 导出名；`CatVodNodeRuntime.ets` 改默认导入 `import catvodNode from 'libcatvod_node_napi.so'`。
- **Release `-remove-log` 会删除 `console.info`**：关键启动诊断必须用 `hilog.info`，否则 Release 包在真机上无法通过日志判断 JVM / Python / Node 是否启动；排查时先 `hilog -b INFO`，再用 `hilog -x -e '...'` 非阻塞读取（不带 `-x` 会一直阻塞）。
- **`DT_NEEDED` 预编译库必须放进 `entry/libs/<abi>/`**：hvigor 的 `collectAllLibs: true` 只收集 `entry/libs/<abi>/`，`target_link_directories` 仅提供链接路径、不会把被链接的 `.so` 打进 HAP。`libdexvm_napi.so` 依赖 `libdexvm_bridge.so`，漏打包时真机报 `MUSL-LDSO: load libdexvm_bridge.so failed, errno=2`，全部 `csp_*Guard` JVM 源检测失败。修复：`CMakeLists.txt` 在配置期 `file(COPY ...)` 把 bridge 同步到 `${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/arm64-v8a`（注意 `cpp` 到 `entry` 是三级 `../../../`，少一级会误写到 `entry/src/libs/`）。
- **全运行态交叉验证基线**（同一签名 HAP 真机实测）：Node 猫源 96 源 74 成功 / 22 失败；JVM Guard 98 源 54 成功 / 44 失败；Python 193 源 116 成功 / 77 失败；失败项主要是源自身空源/超时，运行态不再出现 `MUSL-LDSO`、`export name`、`runtime not ready`。
