# 鸿视（tvbox-harmony）交接手册（权威版）

> **接手第一件事**：先读本文件全文，再读 `docs/DEV-EXPERIENCE.md`（踩坑与经验），按需要查 `README.md`（产品说明）与 `docs/`（历史审查存档）。
> 本文件是当前唯一权威交接入口，快照时间 **2026-12-23 21:10 CST**（0.10.1 发布快照）。
>
> ⚠️ `HANDOFF-STATE.md` / `HANDOFF-VERIFY.md` 是 **v0.8.0 时代的旧文档**（Linux 路径 `/vol3/...`、旧 SHA、旧版本号），
> 已归档，**不要照它执行**。以本文件为准。

---

## 1. 项目速览

| 项 | 当前值（2026-12-23 实测） |
|---|---|
| 产品 | 鸿视，`com.wyf.tvbox`，ArkTS / HarmonyOS NEXT（API 26） |
| 版本 | **0.10.1**（`versionCode=10010000`，`versionName=0.10.1`） |
| 工程根 | `D:\HarmonyOS\Workspace\tvbox-harmony` |
| 本地分支 | `main`，已追踪 `origin/main` |
| 本地 HEAD | 以 `git log -1` 为准（本次发布提交含版本号与文档升级） |
| 远端 | `https://github.com/Wyf841015/tvbox-harmony.git`（直连 + `http.sslBackend=schannel`） |
| tag | `v0.10.1`（指向本次发布提交，推送后与 `origin/main` 一致） |
| GitHub Release | `v0.10.1`，标题「鸿视 0.10.1（未签名 HAP）」，仅上传未签名 HAP `com.wyf.tvbox-0.10.1-YYYYMMDD-HHMM-unsigned.hap`（以 Release 页面实际资产为准） |
| 编译状态 | 后台 `--no-daemon` 编译 `BUILD SUCCESSFUL`，0 ERROR；signed / unsigned HAP 均产出 |
| 真机 | 有线连接，device id `4DT0224C18033421` |
| 工作区 | 干净（`git status` 无输出）；`origin/main` 与本地 HEAD 一致 |

**一句话**：0.10.1 发布，汇总 0.10.0 后全部改动；默认播放器为 mpv，新增网盘并发加速、配置线路管理、双播放器手势与统一源站策略控制面，修复 Release 运行态、mpv 小窗后台残留与加载图标等问题。

### 1.1 0.10.1 包含的改动（自 0.10.0 起，本版已发布）

- `cc5e506` / `e43883a` / `c837d7b`：mpv 硬解改 `ohcodec` + `mpv_hwdec_manual`；`change-list http-header-fields set` 绕开 `Media.httpHeaders` 编码缺陷；渲染瞬时错误容错；Release 混淆保留 NAPI 导出名与 `libdexvm_bridge.so` 打包修复，恢复 Node/Python/JVM 全源检测。
- 配置线路管理：新增 `ConfigLineStore.ets`（`config_lines_v1` / `config_line_scan_records_v1`，兼容旧 `config_history` 与 `config_history_names`）；线路仅保存 `url/name`（去掉无法准确判定的类型）；配置地址时弹窗为单仓/多仓逐条命名并与已存线路自动去重；每条线路独立保存检测结果，切换时无记录直接检测、有记录提示上次检测时间并让用户选择「不检测」回放历史或「重新检测」清记录重检（超过 3 天追加建议）；设置页支持编辑线路名称；`AppReset` 同步纳入新键。
- 真机已验证单仓命名与去重、线路列表去类型显示；多仓命名弹窗未做最终真机确认，后续可补测。
- mpv 缓存策略 v2（`MpvPlayerHolder.ets` `tvbox-mpv-conf: 2` + `MpvPlayerPage.ets` 缓冲遮罩去抖）：针对「MPV 总是卡缓存，没有 AVPlayer 缓存快」，把 v1 过激的首帧优先参数放宽为预读优先 —— `demuxer-max-bytes` 64MiB→256MiB、`demuxer-max-back-bytes` 32MiB→64MiB（前向可用 192MiB）、`demuxer-readahead-secs` 6→20、新增 `demuxer-hysteresis-secs=20` 与 `cache-pause-wait=2` 抗抖动；`demuxer-lavf-probesize` 256KB→2MiB、`analyzeduration` 0.4→1、`probe-info` 恢复 `auto`，避免大码率容器识别不足引发中途重探。`verifyTuning()` 回读项由 7 项扩到 13 项并自愈；缓冲遮罩起播 warmup 3s→5s、常规阈值 450ms→800ms。后台 `--no-daemon` 编译 0 ERROR；真机确认 13 项参数全部回读一致（无自愈），同一「快映|4K / 夸克原画」4K 原画首帧从 v1 的 7982ms 降至 3382ms / 3322ms（两次独立测量），画面与音轨正常。同资源切系统 AVPlayer 对照：AVPlayer 下载码率约 6.3–7.8 Mbps 且同样在播放 8 秒后触发 `BUFFERING_START`，说明当前 10.7GB 4K 原画在真机网络下两个内核都会周期性缓冲；mpv 瞬时吞吐低于 AVPlayer，若要进一步逼近需评估本地代理多线程分块预取（较大改造，尚未实施）。
- 统一播放地址规范化（快映|4K / 夸克原画 base64 token 修复）：新增 `PlaybackUrlResolver.ets`，识别 base64 JSON 网盘播放令牌并按 `providerId` 换取真实 HTTP(S) 直链（夸克/UC 优先 `rich_text/preview`，回退 `video/preview` 多通道与已登录 Cookie `/file/download`；其他网盘委托对应 `PanClient`）；`MAX_PLAYBACK_URL_LEN=3072` 拦截超长伪直链并给可读错误，避免 mpv `Filename too long`。接入 `SourceViewModel.getPlayContentRaw()`、`MpvPlayerPage.openMedia()`、`PlayerPage.loadPlayUrl()/applyPanItem()/startPlayback()`、`PanResolver`、`VideoParseRulerManager` 与各 Spider 嗅探旁路、`DetailPage` 下载解析、`CastSessionHelper` 投屏元数据、`PlayerErrorUtil` 错误文案与缓存清理；后台 `--no-daemon` 编译 0 ERROR；本地提交 `a2fd754`（含 HANDOFF 更新）。真机已验证：夸克原画 token 成功换链为 `dl-c-zb-u.drive.quark.cn` 直链，mpv 播 3840×1608 4K H.265/OHCodec 首帧正常出图、音轨 2 / 字幕 1、时长 1:50:11，无 `Filename too long`；重启应用首页加载 96 源无异常。
- 其他网盘长 token 加固（`PlaybackUrlResolver.ets`）：`decodePlaybackToken()` 原始令牌上限 16384→32768；`isTokenObject()` 不再强制顶层 `providerId`，兼容 `shareId+fileId`、`pickCode`、`fidToken/stoken` 等组合；支持嵌套令牌（顶层仅 `playToken/token` 字符串、内层 JSON 含 provider 与分享字段）；`findNestedUrl()` 扩展 `aliyuncs.com/alipan.com/baidu.com/115.com/guangyapan.com/pan.wo.cn` CDN 域名；`resolveOtherProvider()` 扩展阿里/百度/115/光鸭/我盘别名与错误提示。静态审查确认 `PanResolver` 将 base64 令牌统一转交 `resolvePlaybackUrl()`，其他网盘无绕过路径。
- 网盘并发加速（4 路 Range 预取）：新增 `PanBoostProxy.ets`（端口 `9981`，仅绑定 `127.0.0.1`，可在 `:mpv` 进程加载、不触碰 JVM），`BOOST_CONCURRENCY=4`、`BLOCK_SIZE=2MiB`、`MAX_PENDING_BLOCKS=8`，顺序输出缓存 + 流式发送 + 首块成功后才发响应头，首块前失败回退单连接。`MpvPlayerPage.openMedia()` 对支持 Range 的网盘 CDN 直链启用 `http://127.0.0.1:9981/boost?id=...`；`LocalProxyServer`（9979）`/pan?id=` 同步接入 `streamPanRange()`（与主进程 `/proxy?`、JVM 桥互不干扰）；设置页新增 `pan_boost_enabled`「网盘并发加速」默认开启。CDN 实测单连接约 1.06–1.11 MB/s，4 路 2.62–3.64 MB/s（2.5–3.3x），6 路 2.96 MB/s、8 路 2.14 MB/s，4 路为最佳点。真机日志确认 `boost proxy listening on 127.0.0.1:9981`、`pan boost enabled`、夸克原画 `stream range=3597479677-11499999792/11499999793 blocks=3769 sent=130023647 fallback=false`（约 3.02 MB/s），无回退；seek/关闭产生的 `send failed at block N` 属客户端中止连接的正常告警。
- 双播放器竖屏底部按钮：`MpvPlayerPage.ets` 与 `PlayerPage.ets` 均将「音效」「信息」从 `if (isWide(this.bp))` 移到通用区域，竖屏底部显示「重播 / 选集 / 倍速 / 音效 / 信息」且横向 Scroll 不溢出；真机已分别验证 mpv 与 AVPlayer 竖屏。
- mpv 播放截图修复与用户可见目录保存：`takeScreenshot()` 改为 `command(['screenshot-to-file', ...])` + 200ms 轮询至多 3500ms（修复 4K PNG 编码超过 250ms 被误判失败）；`captureAndDetectCrop()` 增加 `!this.hasStarted` 守卫，消除首帧前 PiP 裁切截图 `Taking screenshot failed` 噪声；播放信息面板增加「画面截图」「含字幕截图」「最近截图」与预览（预览层 `zIndex(1200)`、不透明背景、打开时关闭信息面板并释放 PixelMap）。按用户要求截图不再留在应用私有目录：先落沙箱临时 PNG，随后通过 `photoAccessHelper.showAssetsCreationDialog()` 弹窗授权写入用户可见相册（不申请受限权限 `WRITE_IMAGEVIDEO`），成功后删除沙箱副本，取消则保留沙箱副本供应用内查看。真机端到端验证通过：系统弹窗「允许"鸿视"保存 1 张图片？」→ 允许 → 日志 `screenshot saved to gallery file://media/Photo/.../鸿视截图_20261223_120825.png`，用户可见。注意：公开 API 不能强制写入系统「截图」相册目录，由系统弹窗决定保存位置。AVPlayer 页面目前仍未实现截图能力。
- 双播放器屏幕左右滑动快进快退（`4416b12`）：`MpvPlayerPage.ets` 补齐水平滑动 seek（`panAxis: 'h'` 锁定、整屏宽度映射全片时长、实时 HUD 与进度预览），`GestureGroup` 改 `GestureMode.Parallel`；`PlayerPage.ets` 加固长按 2x 与滑动互斥（滑动/长按时先结束对方），两页滑动结束 300ms 内忽略单击。真机验证 mpv 右滑/左滑 `commitSeek` 与 HUD、纵向亮度、AVPlayer `SeekTo` 与单击控制栏全部正确，用户确认「都是正确的」。
- 源解析 P0 优化（`b7ee268`）：统一 `ApiConfig.withSpider(sourceKey, ...)` 与 `KeyedMutex('spider:' + key)` 串行屏障，降低首屏与全源检测并发争抢。
- 源解析 P1 优化（`4a0f0f2`）：`DataCache.ets` 磁盘索引延迟合并落盘（1.5s debounce / 16 次强制写）、512KB 单条上限、90s detail 短 TTL + stale-while-revalidate，`EntryAbility.onBackground()` 调 `DataCache.flush()`；`SourceViewModel.ets` 抽出 `fetchDetailOnce()` 统一前台与后台 SWR 详情超时；`SearchCapacity.ets` 新增 `engineWeightForApi()/weightedSortKeys()/WeightedSlotPool`，重引擎源占 2 槽；`JsSpider.ets` 新增引擎/站点/ESM 脚本 URL 指纹磁盘缓存（`engine_cache_v1`，4MiB 上限，修复 `let code` 编译错误）；`CspSpider.ets` 按 jar 哈希共享解压目录 + `.done` + `KeyedMutex`；`JvmSpider.clearJvmCaches(true)` 在配置切换时保留仍存在 jar 的 `guardWarmed`；`qjs_napi.cpp` DNS single-flight 跟随者 2.5s 等待上限、TLS 握手收紧与客户端会话复用。后台 `--no-daemon` 编译 0 ERROR。
- 统一源站请求策略阶段 1（`4f3d0e8`，仅控制面）：新增 `SourceNetPolicy.ets` 集中 GitHub 镜像配置/候选生成、镜像主机连续失败 3 次熔断 120s、源站主机仅观测不阻断、检测期状态与 `policySummary()`；`HttpUtil.ets` 委托策略层并保留 `isGithubUrl/getMirrorSites/downloadCandidates` 同名导出，竞速与串行回退均记录结果并跳过熔断镜像节点；新增 `mirror_race_for_all` 可选开关（默认关闭，保持原串行回退行为）；`SettingsPage.ets` 在主动全源检测、镜像配置/开关变更时清空熔断，检测期同步 `setDetectMode` 并打印策略摘要。仅控制面，不改传输层与 JVM/Python/Node 内部网络栈。后台 `--no-daemon` 编译 0 ERROR；真机安装后 98 源全源检测完成（59 成功 / 39 失败），日志 `source net policy: mirrorCooling=0 originFails=0`，无策略异常与崩溃。
- 后续阶段（仅评估路线，未授权实施）：阶段 2 native C++ 代理模块先接 ArkTS `HttpUtil` + QuickJS；阶段 3 条件接 CPython/Node；JVM/Guard（含外部 `libdexvm_bridge.so`）默认排除，仅实验开关。播放链路 `PanBoostProxy`(9981) 与 `LocalProxyServer`(9979) 必须排除在通用源代理之外。


---

## 2. 环境事实（本机 Windows 路径，命令可照抄）

### 2.1 工具链路径

```bash
# Git Bash 中
export PATH="/d/HarmonyOS/DevEcoStudio/tools/hvigor/bin:$PATH"
export DEVECO_SDK_HOME="/d/HarmonyOS/DevEcoStudio/sdk"
HDC="/d/HarmonyOS/DevEcoStudio/sdk/default/openharmony/toolchains/hdc.exe"
```

- `DEVECO_SDK_HOME` **必须**指向 DevEcoStudio 的 sdk，否则报
  `Cannot find the corresponding SDK version under SDK path: D:/HarmonyOS/command-line-tools/sdk`。
- hdc 在 Git Bash 下路径会被错误转换，涉及截图 / 拉取的操作建议用 PowerShell 或注意相对路径。

### 2.2 编译（后台 + --no-daemon，用户明确要求）

```bash
cd /d/HarmonyOS/Workspace/tvbox-harmony
export PATH="/d/HarmonyOS/DevEcoStudio/tools/hvigor/bin:$PATH"
export DEVECO_SDK_HOME="/d/HarmonyOS/DevEcoStudio/sdk"
hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon
```

- **必须后台执行 + `--no-daemon`**：用户明确要求，避免命令行黑窗口一直弹窗。
- 正常情况下会**同时产出** signed 和 unsigned HAP，无需改 `build-profile.json5` 删签名配置。
- 产物：
  - `entry/build/default/outputs/default/entry-default-signed.hap`（约 305 MB）
  - `entry/build/default/outputs/default/entry-default-unsigned.hap`（约 300 MB）

### 2.3 主题异常的标准处理（重要，反复踩过）

**症状**：设置页变黑底、文字看不清，浅色主题选了也黑。
**根因**：编译缓存导致颜色 token 资源没有正确编译进 HAP，源码本身是对的。
**处理**（每次改主题/图标后如出现，照做）：

```bash
# 1. 停应用
hdc -t 4DT0224C18033421 shell aa force-stop com.wyf.tvbox
# 2. 清编译缓存（关键）
rm -rf entry/build .hvigor/cache entry/.cxx
# 3. 全量重编（确认日志 34 tasks executed, 0 up-to-date）
# 4. 安装 + 截图验证浅色主题恢复
```

主题资源完整性基线：`base/element/color.json` 与 `dark/element/color.json` 各 **74 个 `"value"`**。

### 2.4 安装到真机

```bash
HDC="/d/HarmonyOS/DevEcoStudio/sdk/default/openharmony/toolchains/hdc.exe"
"$HDC" -t 4DT0224C18033421 app install -r entry/build/default/outputs/default/entry-default-signed.hap
"$HDC" -t 4DT0224C18033421 shell aa start -a EntryAbility -b com.wyf.tvbox
"$HDC" -t 4DT0224C18033421 shell "bm dump -n com.wyf.tvbox | grep -E 'versionName|versionCode'"
```

- 有线 device id：`4DT0224C18033421`（每次重连可能变，用 `hdc list targets` 确认）。
- 截图：`hdc shell snapshot_display -f /data/local/tmp/x.jpeg` 再 `hdc file recv`，**扩展名必须 `.jpeg`**。

---

## 3. 当前运行架构（必须理解，不要随意改回旧方案）

### 3.1 Node.js 猫源（`.js.md5`）
- 入口：`ApiConfig.ets` 识别 `.js.md5` → `CatVodNodeRuntime.ets` + `CatVodNodeSpider.ets`。
- 运行时：`@fellow99/node-runtime 24.2.0`，经自编译 NAPI `catvod_node_napi.c` 裸名 `dlopen("libnode.so")`。
- 已启用 V8 JIT（去掉 `--jitless`），`NODE_ENV=production` 减少日志 I/O，探活 100→200→400→500ms 指数退避；首次启动与设置可独立选 Node.js 模式（`node_run_mode`）。
- 映射首页/分类/详情/搜索/播放；网盘与 B 站 Cookie 自动同步；`preload` 拦截 `node:http/https`，GitHub 系 GET/HEAD 优先走镜像、失败或劫持 HTML 回落，带认证头保持直连。
- 内部端口 `127.0.0.1:18988`。

### 3.2 JVM（TVBox 普通源）与常驻共存
- 入口：`JvmBoot.ets` + `entry/src/main/cpp/jvm_napi.cpp`。
- **硬限制**：同一进程 `DestroyJavaVM` 后不能再次 `JNI_CreateJavaVM`（`rc=-5`）。因此 JVM 常驻，不销毁。
- Node 活跃时 `JvmSpider` 跳过 `guardWarmup`，避免 `guard-warmup` 线程 SIGSEGV。
- `call/callJar` 的 `methodID` 用线程安全 `cachedMethod` 缓存。
- 首页运行方式标注按 `config_url` 判断：`.js.md5` → `Node.js`，`.py` → `Python`，否则按 `jvm_run_mode` → `JVM · JIT` / `JVM · 解释`；由 `loadHomeWithRuntimeGate()` + `runtimeLabelSeq` 保证冷启动/切源/重试均准确刷新。
- 运行模式切换（JIT / 解释、Node JIT / 无 JIT）在「设置 → 通用」，选择后自动重启生效；诊断页显示并导出 JVM / Node.js / CPython 状态。

### 3.3 主题系统
- `ThemeManager.getSavedMode()` 读用户保存主题；`AppStorage('isDarkMode')` 驱动 UI。
- `SplashOverlay.isDarkTheme()` 直接读 `ThemeManager.getSavedMode()`，避免启动瞬间 AppStorage 滞后。
- 主题异常多为**编译缓存**问题，不是源码问题（见 §2.3）。

### 3.4 其他 0.9.0 能力
- **应用图标库**：`AppIconManager.ets`，`app.json5` 的 `alternateIcons` + `bundleManager.setAlternateIcon`，桌面/应用内同步切换，默认「白底·暖金」。
- **开机闪屏**：`SplashOverlay.ets`，单一时间源 `Date.now()` 同时驱动圆环/图标/文字，2.7 秒。
- **清除数据分类**：`AppReset.ets` 的 `ClearDataOptions` + `PreferencesUtil.deleteKeys()` 按 key 精确清除。
- **详情页**：刮削后替换高清海报、相册图片放大页 `ImageViewerPage.ets`、演员/制作方 TMDB 详情、代表作直达搜索。

### 3.5 0.10.0 核心架构
- **内嵌 CPython 3.12**：`python_napi.cpp` + `libpython3.12.so` + `PythonRuntime.ets` + `PythonSpider.ets`，仅 `.py` 源懒加载；`Py_Initialize` 后 `PyEval_SaveThread` 释放 GIL，异步 NAPI 执行；launcher 一次性 boot 瘦身、结果走 `__main__.__py_result` 全局变量直读、每次任务复制独立 globals；native 3 路有界并发池 + 源级 `KeyedMutex`（同源串行、跨源并发）；升级按 `<dst>.sha256` stamp 校验重解压；py 检测超时 75s、分类重试预算 30s。
- **两级数据缓存**：`DataCache.ets` 内存 LRU（64 条 / 4 MiB）+ 磁盘（300 条 / 16 MiB），P0/P1/P2 分级淘汰、80% 低水位回收；key 带配置版本哈希，仅版本变化清空磁盘；全源检测绕过写入，detail/play/search 不缓存；`clearPrefix` 支撑首页强制刷新。
- **GitHub 代理**：`HttpUtil.downloadCandidates()` 代理优先、失败回落直连（默认 `gh-proxy.com`、`gitproxy.click`），覆盖 ArkTS 层配置/脚本/jar/图片；`GhProxySpeedTest.ets` 并发测速 31 节点；设置页「网络代理」独立成栏；猫源 spider 内部 GitHub 请求另由 `catvod_fetch_polyfill.inc` 拦截镜像。
- **播放器**：默认 `player_engine` 为 `'mpv 内核'`；`MpvPlayerAbility` 独立进程 `:mpv` + `removeMissionAfterTerminate=true`；mpv 与 AVPlayer 均支持内嵌音轨/字幕、独立音效、播放信息、A-B 循环与循环随机；`OrientationToggle.ets` 统一方向按钮；`BottomSheet` / `EpisodeSidePanel` 用 `HitTestMode.Default` 防穿透，弹窗打开时禁用底层进度条。
- **安全与并发**：UC TV Token 授权接口走 HTTPS；`LocalProxyServer` 的 `/pan?id=` 用 128-bit 加密随机 + `Origin`/`Sec-Fetch-Site` 校验、不返回 CORS 头；`KeyedMutex` + `inFlightSpiderOps` 同步计数保证切源排空；`Database.getStore()` cached Promise single-flight；`BackupService.writeAllSync/readAllSync` 校验字节数。

---

## 4. 已知坑（接手先看）

1. **编译弹窗**：必须后台 + `--no-daemon`，否则黑窗口一直弹（用户明确要求）。
2. **主题缓存**：改主题/图标后若变黑，清缓存全量重编（§2.3）。
3. **SDK 路径**：`DEVECO_SDK_HOME` 必须指向 DevEcoStudio/sdk。
4. **构建删除失败**：偶发 `ProcessLibs` / `SignHap` 删除中间产物失败，手动删 `entry/build` 后重编。
5. **TLS 推送失败**：已设本地 `http.sslBackend=schannel`；若仍失败可临时用 gh-proxy 克隆/推送。
6. **git 历史**：早已不是无父提交，本地 `main` 已追踪 `origin/main`，**直接 `git push` 即可，无需隔离目录**。
7. **tag 与分支**：发布 tag（`v0.10.1`）与 `origin/main` 指向同一发布提交；若移动 tag 需 `git tag -d vX.Y.Z && git tag -a vX.Y.Z -m "..." && git push --force origin vX.Y.Z`。
8. **测试基线**：`node --test scripts/parse-tests/*.test.js` 当前 26/26 通过（`diagnostic.test.js` 的历史漂移已随实现修正，不要改松断言）。
9. **协作节奏**：用户常用单字「继续/已操作」推进；同一 bug 类连续 3 次修补无效就换方案；改动后立即 commit、编译、安装验证。
10. **ArkUI 高频坑**（详见 `docs/DEV-EXPERIENCE.md`）：
    - `ForEach` key 必须包含影响子组件渲染的状态（如选中态），否则 UI 不刷新；
    - `Image` 默认 `draggable=true` 会拦截父级长按/滑动手势，需 `.draggable(false)`；
    - 滑动识别优先用 `PanGesture`（`SwipeGesture` 受 `speed` 阈值影响，慢速拖动不触发）；
    - `SheetType` 是 SDK 全局枚举，不能从 `@kit.ArkUI` import；
    - 切源串源需三层防护（请求校验 + Swiper 状态机 + UI key 重建），详见经验文档 §6。

---

## 5. 【强制】提交规范：每次提交必须标记更新了什么

> **这是本交接的核心要求。** 目的是让每一笔提交都能被追溯，后续整理发布新版本时可直接汇总，不必翻聊天记录。

### 5.1 提交信息格式

```
<类型>: <一句话概述>

【更新内容】
- <具体改动 1>
- <具体改动 2>
【影响范围】<涉及模块/文件，可选>
【验证】<编译/真机/单测结果，可选>
```

**类型**取其一：
- `feat` 新功能
- `fix` 修复
- `perf` 性能优化
- `refactor` 重构（无功能变化）
- `docs` 文档
- `build` 构建/依赖/签名
- `chore` 杂项

### 5.2 示例

```
fix: 修复猫源切 TVBox 时配置销毁竞态闪退

【更新内容】
- CatVodNodeRuntime 停止时先解绑回调，再释放配置，避免与 native 销毁交错
- 预热 jar 改为加锁串行，消除多源并发竞态
【影响范围】entry/src/main/ets/api/CatVodNodeRuntime.ets、JvmBoot.ets
【验证】全量编译 BUILD SUCCESSFUL；真机双向切换 3 次无闪退
```

### 5.3 纪律

- **禁止**只写 `update` / `修改` / `wip` / `修复bug` 这类无信息量的提交信息。
- 一笔提交只做一件事；多件事拆成多笔。
- 涉及用户可见变化的提交，必须写清"更新内容"，这是后续写版本说明的原料。
- 提交后如需追踪，用 `git log --format='%h %s'` 或 `git show <sha>` 查看。

---

## 6. 【强制】发布新版本流程

> 发布一个版本 = 汇总期间所有提交的「更新内容」→ 写入三处 → 编译 → 推代码 → 打 tag → 发 Release。

### 6.1 确定更新范围（关键）

- **以上一个发布 tag 为界**，取之后的全部提交：
  ```bash
  git log --format='%h %s' v0.9.0..HEAD
  ```
- 从每笔提交的「更新内容」里汇总，按 **【新增】/【优化】/【修复】** 三类整理。
- **固定约定（用户明确要求，以后所有版本发布一律执行）**：README 版本历史、`ReleaseNotes.ets` 应用内版本说明、Release 正文统一按这三类区分，不合并、不新增其他类别；性能提升与体验增强归【优化】，新能力与新入口归【新增】，缺陷/安全/稳定性问题归【修复】。
- 不要凭记忆写，逐条对照提交信息。

### 6.2 改版本号

`AppScope/app.json5`：
```json5
"versionCode": 10010000,  // 0.10.1 示例：主版本*10000000 + 次版本*1000000 + 补丁*10000
"versionName": "0.10.1",
```
命名规则：`X.Y.Z` → `versionCode = X*10000000 + Y*1000000 + Z*10000`（0.9.0 = 9000000，0.10.0 = 10000000，0.10.1 = 10010000）。

### 6.3 写三处更新说明（保持一致）

1. **`README.md` 的 `## 版本历史`** 下新增 `### X.Y.Z`，按【新增】/【修复】列条目。
2. **`entry/src/main/ets/utils/ReleaseNotes.ets`**：新增 `NOTE_XYZ` 常量，注册到 `NOTES` 字典，并把版本号加进 `VERSION_ORDER`（新版本放最前）。
3. **`docs/CHANGELOG.md`**：追加一段（可选，历史较简略）。

正文能力说明也要同步：若新增了用户可见能力，在 README 正文「各类源解析能力」表格和「新增能力详解」中补上，不要只写在版本历史里。

### 6.4 编译与验证

```bash
# 清缓存全量重编（避免主题缓存问题）
rm -rf entry/build .hvigor/cache entry/.cxx
# 后台 + --no-daemon 编译，确认 BUILD SUCCESSFUL / 0 ERROR
# 安装真机，截图验证主题与关键功能
```

### 6.5 推代码、打 tag、发 Release

```bash
# 1. 提交并推送
git add . && git commit -m "release: 升级 X.Y.Z ..." # 按 §5 格式写全更新内容
git push

# 2. 建 annotated tag（保持 tagger 信息与说明风格）
git tag -a vX.Y.Z -m "鸿视 X.Y.Z 发布"
git push origin vX.Y.Z
# 若要移动已有 tag：git tag -d vX.Y.Z && git tag -a vX.Y.Z -m "..." && git push --force origin vX.Y.Z

# 3. 创建 GitHub Release 并上传无签名 HAP
#    Release 标题："鸿视 X.Y.Z（未签名 HAP）"
#    资产命名：com.wyf.tvbox-X.Y.Z-YYYYMMDD-HHMM-unsigned.hap
```

**GitHub Release 操作**（本机 `gh` 不可用，用 REST API + 缓存 token）：
```bash
TOKEN=$(printf "protocol=https\nhost=github.com\n" | git credential fill 2>/dev/null | grep '^password=' | cut -d= -f2-)
# 创建 Release / 上传 asset / 删除旧 asset 均走 api.github.com 与 uploads.github.com
# 注意：Git Bash 下 /tmp 路径偶发不可读，上传结果直接管道给 python 解析，不要落 /tmp
```

### 6.6 发布后核对清单

- [ ] `git status` 干净
- [ ] `origin/main` == 本地 HEAD == tag 指向的 commit
- [ ] Release 只剩新的 unsigned HAP，大小与本地产物一致
- [ ] 真机安装的是新版本（`bm dump` 确认 versionName）
- [ ] 主题为浅色且文字清晰（截图验证）

---

## 7. 文档地图

| 文档 | 状态 |
|---|---|
| `HANDOFF.md`（本文） | ✅ 当前权威交接入口，2026-12-23 21:10（0.10.1） |
| `AGENTS.md` | ✅ Agent 接手入口，指向本文件与经验文档 |
| `docs/DEV-EXPERIENCE.md` | ✅ 开发经验与踩坑记录（编译/真机/运行时/缓存/ArkUI/播放器） |
| `HANDOFF-STATE.md` / `HANDOFF-VERIFY.md` | ⚠️ v0.8.0 旧文档，已归档，勿照做 |
| `README.md` | 产品说明 + 版本历史 + 编译步骤（权威） |
| `entry/src/main/ets/utils/ReleaseNotes.ets` | 应用内版本说明（升级弹窗/关于页读取） |
| `docs/CHANGELOG.md` | 施工记录（较简略） |
| `docs/*.md`（大量） | 历史审查报告，按日期存档；与本文冲突时以本文为准 |

---

## 8. 快速命令速查

```bash
cd /d/HarmonyOS/Workspace/tvbox-harmony

# 同步
git pull                       # 拉取（已追踪 origin/main）
git push                       # 推送（无需指定分支）
git status -sb                 # 查看分支与追踪状态

# 编译（后台 + no-daemon）
export PATH="/d/HarmonyOS/DevEcoStudio/tools/hvigor/bin:$PATH"
export DEVECO_SDK_HOME="/d/HarmonyOS/DevEcoStudio/sdk"
hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon

# 主题异常：清缓存全量重编
rm -rf entry/build .hvigor/cache entry/.cxx

# 真机
hdc -t 4DT0224C18033421 app install -r entry/build/default/outputs/default/entry-default-signed.hap
hdc -t 4DT0224C18033421 shell aa start -a EntryAbility -b com.wyf.tvbox
```
