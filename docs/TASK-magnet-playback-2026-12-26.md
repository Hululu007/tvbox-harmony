# 任务单：为 tvbox-harmony 增加磁力链播放能力（Magnet Playback）

- 日期：2026-12-26
- 目标工程：`D:\HarmonyOS\Workspace\tvbox-harmony`（`com.wyf.tvbox`，0.11.0 / versionCode 11000000）
- 交付对象：另一个实现 Agent（可按里程碑独立提交、独立验收）
- 文档定位：**可直接编码落地的方案与任务单**，不是概念调研
- 约束：不改签名配置、不改 `build-profile.json5`、不动 JVM/QuickJS/Node/Python 运行时启动逻辑；不新增受限 ACL 权限

---

## 1. 一句话目标

让 `magnet:?xt=urn:btih:...`（以及 `.torrent` 文件）在本应用内完成元数据解析 → 文件列表 → **边下边播（起播、拖进度、缓冲提示）**，替换当前 `PlayerPage.ets` 中「该源返回磁力链接，无法直接播放」与「复制链接到下载工具」的失败分支。

---

## 2. GitHub 调研结论（已核实，2026-12-26）

### 2.1 核心可读参考仓库

| 仓库                                                                                                                                                  | 许可                                      | 核实结论                                                                                                                     | 本项目用法                                                           |
| --------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------- |
| **ches2010/ohos-magnet** <https://github.com/ches2010/ohos-magnet>                                                                                  | **未声明许可（默认保留所有权利）**                     | **最有价值的思路与真机排障参考**：HarmonyOS 7.0+ `libtorrent 2.0.11` 交叉编译 + NAPI + 7 轮真机排障记录；M3（本地 Range 流服务 + AVPlayer）在其路线图中但尚未实现     | **只借鉴思路与参数，不得复制其 `.cpp`/`.sh` 源码**；由本 Agent 自行编写实现代码（见 §7 许可纪律） |
| **MrLauZeo/magnetdown** <https://github.com/MrLauZeo/magnetdown>                                                                                    | **未声明许可（默认保留所有权利）**                     | 鸿蒙磁力下载器，ArkTS + C++ NAPI（init/addMagnet/pause/resume/remove/poll）、RDB 持久化                                                | 仅参考 NAPI 接口形态；不得复制源码；其 `poll()` 手拼 JSON 有转义缺陷，不要照抄              |
| **openharmony-sig/tpc_c_cplusplus** `thirdparty/libtorrent` <https://gitcode.com/openharmony-sig/tpc_c_cplusplus/tree/master/thirdparty/libtorrent> | BSD-3-Clause（libtorrent）                | 官方 TPC 适配：`libtorrent 2.0.10` + `boost 1.81.0`，含 `HPKBUILD` / `HPKCHECK` / `libtorrent_oh_pkg.patch`，lycium 产出 arm64-v8a | 若自编译脚本失败，改用 lycium 路线                                           |
| **Andy88/Harmony-qBittorrent** / **iCode5s/Harmony-qBittorrent** <https://gitcode.com/Andy88/Harmony-qBittorrent>                                   | GPL-2.0（qBittorrent）+ BSD-3（libtorrent） | `qBittorrent 5.2.3 + libtorrent-rasterbar 2.0.11` 的 OHOS arm64 交叉构建脚本、13 hunk 补丁、C++20 ranges 兼容头                        | 只参考其 libtorrent 构建补丁；**不要引入 qBittorrent 源码**（GPL 传染）            |
| **arvidn/libtorrent** <https://github.com/arvidn/libtorrent>                                                                                        | BSD-3-Clause（上游）                        | 上游 C++ 内核，支持 DHT/BEP9/uTP/`sequential_download`/`set_piece_deadline`                                                     | 选用 `v2.0.11` 静态库                                                |
| **sunjianspss/mydl** <https://github.com/sunjianspss/mydl>                                                                                          | MIT                                     | Rust/librqbit 的「边下边播」本地流媒体服务设计（127.0.0.1 + 一次性 token）                                                                    | 仅借鉴 HTTP Range 协议与 token 设计思想                                   |
| **OpenHarmonyPCDeveloper/ohos_FDM** <https://gitcode.com/OpenHarmonyPCDeveloper/ohos_FDM>                                                           | GPL-2.0（aria2）                          | aria2 1.37.0 静态链接、NAPI 进程内运行、仅 `INTERNET` 权限、已上架                                                                         | 备选路线；**aria2 的 GPL-2.0 与本工程 Apache-2.0 冲突，否决**                  |

### 2.2 被否决的路线

- **WebTorrent / WebRTC（含 oh-electron/ohos-webtorrent）**：鸿蒙沙箱禁止应用监听 TCP/UDP 端口、禁止 `child_process`、ArkWeb 坚盾模式禁 RTCDataChannel 与非代理 UDP；适配记录明确「P2P 不可行，只有本地文件播放可用」。
- **libtorrent4j / Android .so**：HarmonyOS NEXT 无 ART/JNI，Android `.so` 依赖 bionic，OHOS 用 musl，不能 `dlopen`；只借其「顺序下载 + NanoHTTPD 流服务」设计思路。
- **纯 ArkTS 实现 BT 协议**：DHT/BEP3/BEP9/uTP 工作量与健壮性不可接受。
- **aria2 内核**：GPL-2.0 许可传染，且无 `read_piece`/顺序 deadline 级别的流式读取接口，边下边播体验更差。

### 2.3 本工程已有的加分项（大幅降低 M3 风险）

本工程 `entry/src/main/ets/util/LocalProxyServer.ets`（`127.0.0.1:9979`）与 `PanBoostProxy.ets`（`:mpv` 进程 `127.0.0.1:9981`）**已经在真机验证过「回环明文 HTTP + Range → AVPlayer / mpv 播放」可行**，并已实现随机 token 防枚举（`randomPanProxyId()`）。因此本任务不需要从零验证「AVPlayer 能否播 127.0.0.1」，只需把数据源从网盘 CDN 换成 libtorrent 分片。

现有权限已齐：`ohos.permission.INTERNET`、`GET_NETWORK_INFO`、`KEEP_BACKGROUND_RUNNING` 已在 `entry/src/main/module.json5` 声明（L68-99），**无需新增权限**。当前 HAP 约 339MB（含 JVM/Python/Node），新增 `libtorrent_napi.so` 约 11~20MB 可接受。

---

## 3. 总体架构

```
ArkTS 层
  PlayerPage.ets (L1435 磁力分支) ─┐
  MpvPlayerPage.ets (openMedia)  ─┼─► MagnetTaskManager (单例/轮询/RDB)
  DetailPage.ets (resolveDownloadEpisode) ─┘        │
  MagnetTasksPage.ets (输入/任务列表/文件列表)        │ NAPI (同步控制 + 500ms poll)
                                                    ▼
Native 层  libtorrent_napi.so  (C++17, 静态链接 libtorrent-rasterbar.a + libssl.a + libcrypto.a)
  ├─ lt::session / 句柄表 / alert_pump
  ├─ 顺序调度：sequential_download + set_piece_deadline
  └─ 本地 HTTP Range 服务：127.0.0.1:<随机端口>/s/<token>/<taskId>/<fileIdx>
                                                    │ 206/416/503, pread()
                                                    ▼
播放层  media.createAVPlayer() ← http://127.0.0.1:<port>/s/<token>/<taskId>/<fileIdx>
        (XComponent surfaceId 渲染，复用 PlayerPage 的控制条/进度/缓冲样式)
沙箱磁盘  context.filesDir/torrents/{data,meta,resume,logs}/
```

**为什么播放承载选系统 AVPlayer 而不是 mpv-arkts（v1）**：

1. `MpvPlayerHolder.ets` 明确要求 mpv 单例必须在 JVM native 库加载之前创建，且 PC/2in1 上 `MpvPlayerAbility` 走 `:mpv` 独立进程；把新 NAPI 塞进 mpv 进程会带来双进程加载与初始化顺序风险。
2. 系统 AVPlayer 已在本工程 `PlayerPage.ets` 完整实现（控制条、进度、倍速、投屏、字幕、AVSession），接入成本最低。
3. v2 可再把本地 HTTP URL 交给 mpv-arkts（mpv 天然支持 HTTP Range），作为格式兜底。

---

## 4. 需求与边界

| 编号 | 需求      | 说明                                                                                                                      |
| -- | ------- | ----------------------------------------------------------------------------------------------------------------------- |
| R1 | 识别磁力链   | 识别 `magnet:?xt=urn:btih:<40hex\|32base32>`，兼容多 `xt` / 多 `tr` / `dn` / `xl`                                              |
| R2 | 元数据获取   | 经 DHT + tracker 拿到 info dict，展示种子名与文件列表                                                                                 |
| R3 | 选文件边下边播 | 选中视频文件 → 顺序下载 + 本地 Range 流 → AVPlayer 起播、seek、缓冲提示                                                                      |
| R4 | 入口打通    | 源返回磁力、手动粘贴磁力、`.torrent` 文件三种入口都能进入                                                                                      |
| R5 | 不阻断现有功能 | 非磁力地址的播放/下载/解析链路行为与改前完全一致                                                                                               |
| R6 | 诊断可观测   | hilog tag `MagnetNapi` / `MagnetTask`；可导出最近告警与会话状态                                                                      |
| R7 | 合规      | 不内置索引/资源/搜索；日志不记完整磁力 URI（只记 info_hash，避免 tracker passkey 泄露）；`THIRD-PARTY-NOTICES.md` 补 BSD-3 / BSL-1.0 / Apache-2.0 署名 |

**非目标（v1 不做）**：资源搜索与 DHT 爬虫、做种与分享率、PT 站认证、MKV 内嵌多音轨/字幕转封装、x86_64 模拟器、外部 `magnet:` Intent 拉起（列 M4 可选）。

---

## 5. 现状代码定位（已核实）

| 文件                                                 | 位置                                                            | 作用 / 改动点                                                                                                                                        |
| -------------------------------------------------- | ------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------- |
| `entry/src/main/ets/pages/PlayerPage.ets`          | L1435-1458                                                    | **必须改**：当前命中 `/^(magnet:\|thunder:\|ed2k:)/i` 弹「无法直接播放」+「复制链接」，改为「用磁力引擎播放」并跳转                                                                   |
| `entry/src/main/ets/pages/MpvPlayerPage.ets`       | `openMedia` L935-1010                                         | **必须改**：`resolvePlaybackUrl` 之前拦截 `magnet:`，否则 mpv 当文件名打开报错                                                                                     |
| `entry/src/main/ets/pages/DetailPage.ets`          | `resolveDownloadEpisode` L855-878、`downloadCurrentVideo` L981 | **必须改**：L873 `if (!targetUrl.startsWith('http://') && !targetUrl.startsWith('https://')) return null` 会把磁力悄悄丢弃；改为返回 `{ kind: 'magnet' }` 并交给任务页 |
| `entry/src/main/ets/utils/PlaybackUrlResolver.ets` | `resolvePlaybackUrl`                                          | 确认对 `magnet:` 原样返回（不要抛错）；必要时加短路                                                                                                                 |
| `entry/src/main/ets/util/LocalProxyServer.ets`     | 全文                                                            | 复用 `127.0.0.1` + 随机 token 的安全约定（**不改其既有路由**）                                                                                                    |
| `entry/src/main/ets/utils/DownloadDispatcher.ets`  | L90-134                                                       | 与「已交给系统下载后无反应」问题相关，见第 10 节；v1 **不改**                                                                                                            |
| `entry/src/main/ets/pages/SettingsPage.ets`        | 设置项区域                                                         | 新增「磁力引擎」入口（打开任务页 / 导出诊断日志）                                                                                                                      |
| `entry/src/main/cpp/CMakeLists.txt`                | 末尾                                                            | 新增 `torrent_napi` 目标与 prebuilt 静态库链接                                                                                                            |
| `entry/src/main/module.json5`                      | L68-99                                                        | 权限已齐；仅当做 M4 外部 `magnet:` 拉起时才加 skills                                                                                                           |
| `AppScope/app.json5` / `build-profile.json5`       | —                                                             | **不要改**（签名材料与 SDK 版本保持原样）                                                                                                                       |

---

## 6. 实现方案

### 6.1 第 0 步：交叉编译 libtorrent（最大风险项，先做）

参考 `ches2010/ohos-magnet` 公开的思路与参数，**由本 Agent 独立编写** `scripts/build-libtorrent-ohos.sh`（不复制其源码，原因见 §7「代码许可纪律」），产物落在 D 盘（遵守「非必要不写 C 盘」）：

- 版本基线：`OpenSSL 3.0.15`（静态）、`Boost 1.86.0`（仅头文件）、`libtorrent-rasterbar 2.0.11`（静态）。
- 工具链：`OHOS_NDK=D:/HarmonyOS/DevEcoStudio/sdk/default/openharmony/native`（需含 `llvm/bin/clang` 与 `build/cmake/ohos.toolchain.cmake`），`--target=aarch64-linux-ohos --sysroot=...`。
- **必须保留的 Boost 补丁**（OHOS musl）：  
  `sed -i 's/#if defined(BOOST_HAS_PTHREADS) \&\& !defined(__ANDROID__)/#if 0/' boost/core/detail/sp_thread_sleep.hpp`  
  （OHOS 头未声明 `pthread_setcancelstate`）。
- CMake 关键选项：`-DCMAKE_TOOLCHAIN_FILE=$OHOS_NDK/build/cmake/ohos.toolchain.cmake -DOHOS_ARCH=arm64-v8a -DOHOS_PLATFORM=OHOS -DBUILD_SHARED_LIBS=OFF -Dbuild_tests=OFF -Dbuild_examples=OFF -Dbuild_tools=OFF -Dpython-bindings=OFF -Ddeprecated-functions=ON -Dencryption=ON -DCMAKE_CXX_FLAGS="-fPIC -D_GNU_SOURCE"`。
- 产物：`entry/src/main/cpp/third_party/libtorrent/arm64-v8a/lib/{libtorrent-rasterbar.a,libssl.a,libcrypto.a}` 与 `include/{libtorrent,boost}`；在 `.gitignore` 中排除 `entry/src/main/cpp/third_party/libtorrent/arm64-v8a/`，脚本可重复生成。
- 若链接缺符号：CMake 追加 `-latomic -lm`；若 libtorrent API 编译报错，核对 2.0.x 头文件（`alert_category` 等，不要混用 1.2 写法）。

`CMakeLists.txt` 追加（仿照现有 `mem_napi` 写法）：

```cmake
# ===== 磁力引擎（libtorrent 2.0.11 静态链接，BSD-3-Clause）=====
set(LT_DIR ${CMAKE_CURRENT_SOURCE_DIR}/third_party/libtorrent/arm64-v8a)
if (NOT EXISTS ${LT_DIR}/lib/libtorrent-rasterbar.a)
    message(FATAL_ERROR "缺少 libtorrent-rasterbar.a，请先运行 scripts/build-libtorrent-ohos.sh")
endif()
add_library(torrent_napi SHARED torrent_napi.cpp)
target_include_directories(torrent_napi PRIVATE ${LT_DIR}/include)
target_compile_definitions(torrent_napi PRIVATE _GNU_SOURCE)
target_link_libraries(torrent_napi PUBLIC
    ${LT_DIR}/lib/libtorrent-rasterbar.a
    ${LT_DIR}/lib/libssl.a
    ${LT_DIR}/lib/libcrypto.a
    libace_napi.z.so libhilog_ndk.z.so)
target_compile_options(torrent_napi PRIVATE -fexceptions -frtti -fvisibility=hidden)
target_link_options(torrent_napi PRIVATE -Wl,--exclude-libs,ALL)
set_target_properties(torrent_napi PROPERTIES PREFIX "lib" SUFFIX ".so")
```


### 6.2 第 1 步：NAPI 与会话初始化（沙箱坑必须全部规避）

新增 `entry/src/main/cpp/torrent_napi.cpp`，C++17，`lt::session` 单例 + `std::map<int, lt::torrent_handle>` + `std::mutex`。**以下 6 条均来自 ohos-magnet 7 轮真机排障，缺一会导致「永远 fetching_metadata、peers=0」**：

1. `pack.set_bool(lt::settings_pack::enable_ip_notifier, false);`
   原因：OHOS 沙箱对 netlink socket `bind()` 返回 `EACCES`，libtorrent `ip_change_notifier` 抛异常 → `session_error_alert` → 会话自动 `pause()` 且 `reopen_listen_sockets()` 未执行，TCP/UDP/DHT 全无 socket。
2. `listen_interfaces` 用 `0.0.0.0:<port>,<本机IPv4>:<port>`；本机 IPv4 用 UDP `connect()` + `getsockname()` 探测（不依赖 netlink 枚举）；端口自适应探测 6881 → 51413 → 16881 → 40000 → 临时端口；关闭 `enable_lsd` / `enable_upnp` / `enable_natpmp`。
3. 见到 `session_error_alert` 且 `is_listening()==false` 时，先 `session->resume()`，再通过 `apply_settings(proxy_peer_connections=true)` 触发 `reopen_listen_sockets()` 补建监听（仅一次）。
|  |  |
| --- | --- |
4. `atp.flags |= lt::torrent_flags::auto_managed; atp.flags &= ~lt::torrent_flags::paused;`（libtorrent 2.x `default_flags` 含 `paused`）。
5. `enable_dht=true`，`dht_bootstrap_nodes` 配 6 个域名 + 4 个公共 router IP 兜底；补充 11 个公共 tracker（磁力已有 `tr=` 不重复），`announce_to_all_trackers=true`、`announce_to_all_tiers=true`；`active_downloads=4`；无元数据任务每 15s `force_reannounce(0,-1)` + `force_dht_announce()`。
|  |  |  |  |  |  |  |
| --- | --- | --- | --- | --- | --- | --- |
6. `alert_mask` 含 `status | error | storage | tracker | connect | dht | session_log`；ring buffer 保存最近 40 条告警 + 300 条 session_log，不记完整磁力 URI（脱敏只记 `info_hash`）。

**NAPI 导出接口（同步调用，ArkTS 侧 500ms 轮询 `poll()`，不做阻塞式 `waitMeta`）**：

| 接口 | 入参 | 返回 | 说明 |
|---|---|---|---|
| `init` | `saveDir: string` | `boolean` | 创建 session、启动 HTTP 监听线程；重复调用幂等 |
| `addMagnet` | `uri: string` | `number` | 返回 taskId，失败 `-1`；解析用 `lt::parse_magnet_uri` |
| `addTorrentBuffer` | `data: Uint8Array` | `number` | 从 `.torrent` 加载，元数据立即可用 |
| `listFiles` | `taskId: number` | `string(JSON)` | `{"ok":bool,"hasMeta":bool,"count":N,"files":[{"index","path","size","offset"}]}` |
| `setFilePriority` | `taskId, idxs: number[], prio: number` | `boolean` | 0=不下载 / 1=普通 / 2=高；非选中文件设 0 |
| `setSequential` | `taskId, on: boolean` | `boolean` | 置 `torrent_flags::sequential_download` |
| `openStream` | `taskId, fileIdx` | `string(JSON)` | 返回 `{"ok":true,"streamId":N,"url":"http://127.0.0.1:<port>/s/<token>/<taskId>/<fileIdx>","length":bytes}` |
| `closeStream` | `streamId: number` | `boolean` | 释放等待与 token |
| `setSeekWindow` | `taskId, fileIdx, byteOffset` | `boolean` | 重算 `set_piece_deadline` 窗口 |
| `pause` / `resume` / `remove` | `taskId[, deleteFiles]` | `boolean` | — |
| `saveResume` / `restoreTasks` | `taskId` / 无 | `boolean` / `number` | `fastresume` + `.torrent` |
| `poll` | 无 | `string(JSON)` | 任务数组：state/hasMeta/done/total/downRate/peers/seeds/trkOk/trkErr/lastErr |
| `netCheck` | 无 | `string` | `tcp443 / bind / dns / lis / ip / paused` 自检 |
| `exportLog` | `path: string` | `string` | 会话/任务/告警汇总写沙箱文件并返回全文 |
| `shutdown` | 无 | `boolean` | 停 HTTP 服务、保存 resume、析构 session |

NAPI 约定：所有 C++ 异常在边界内 catch，失败返回 `-1`/`false`；所有字符串进 JSON 前经统一 `jsonEscape`；锁内执行 `pop_alerts` 并更新本地 `piece_finished` 位图。

### 6.3 第 2 步：本地 HTTP Range 流服务（在 `torrent_napi.cpp` 内实现）

- 监听 `127.0.0.1` + 端口 `0`（系统随机分配）；`openStream` 生成 32 位随机 hex token（进程内有效、不落盘）。
- 端点：`GET/HEAD http://127.0.0.1:<port>/s/<token>/<taskId>/<fileIdx>`，支持 `Range: bytes=a-b` / `bytes=a-`。
- 响应头：`Content-Type`（按扩展名）、`Content-Length`、`Content-Range`、`Accept-Ranges: bytes`、`Cache-Control: no-store`、`Connection: keep-alive`；禁用 gzip；不读 `Accept-Encoding`。
- 状态码：单区间成功 `206`；无 Range `200`；越界 `416`；未下载区段**挂起等待** `piece_finished_alert` 最长 30s，超时 `503 + Retry-After: 1`；客户端断开（EPIPE/ECONNRESET）立即取消等待。
- 数据来源：分片完成后用 `pread()` 直接读沙箱文件（libtorrent 默认按文件独立存储），由 `piece_finished_alert` 维护的位图判定是否就绪；**M1 必须实测确认所选 libtorrent 版本的 `file_storage::file_offset`/文件内偏移与磁盘布局一致**。并发 2~4 个 worker（AVPlayer 通常开 2~3 条连接）。
- 顺序调度：加种即置 `sequential_download`；`openStream`/`setSeekWindow` 后对窗口 `[p, p+K)` 调 `set_piece_deadline(i, 100ms*(i-p))`，`K = max(8, ceil(16MB / piece_length))`，每 1s 重算；窗口外交回自然顺序下载。AVPlayer 自身按缓冲水位暂停拉流，无需自造缓冲控制。

### 6.4 第 3 步：ArkTS 层新增文件

| 文件 | 职责 |
|---|---|
| `entry/src/main/ets/api/MagnetEngine.ets` | `import torrent from 'libtorrent_napi.so'`；类型定义；`isMagnetUri(s)` / `parseMagnet(uri)`（40hex + 32base32 → 40hex）；NAPI 方法封装与 `JSON.parse` 兜底 |
| `entry/src/main/ets/service/MagnetTaskManager.ets` | 单例：`ensureInit(ctx)` 懒初始化（**首次磁力才 init**，不影响冷启动）、500ms `poll()` 定时器、任务状态缓存、AppStorage 广播、fastresume 保存/恢复 |
| `entry/src/main/ets/pages/MagnetTasksPage.ets` | 磁力输入框 + 剪贴板粘贴 + `.torrent` 文件选择器 + 任务列表（状态/速度/peer/进度）+ 文件列表勾选 +「边下边播」按钮 +「网络检测 / 导出日志」+ 版权免责声明 |
| `entry/src/main/ets/utils/MagnetPlayerLauncher.ets` | 把 `openStream()` 返回的本地 URL 交给系统 AVPlayer 起播；复用 `PlayerPage` 的 `XComponent`/控制条样式或最小独立播放页（含 `timeUpdate`/`seekDone` → `setSeekWindow`、`bufferingUpdate` 提示、`AVSession` 后台保活） |

### 6.5 第 4 步：接入现有链路（最小侵入）

1. **`PlayerPage.ets` L1435-1458**：保留 `thunder:` / `ed2k:` 的「复制链接」提示；对 `magnet:` 改为三步弹窗：
   - 「磁力引擎播放」→ `MagnetTaskManager.ensureInit()` → `addMagnet(uri)` → 打开任务页（`hasMeta` 后自动选最大视频文件 `openStream` 并 `AVPlayer.url = streamUrl`）；
   - 「打开任务列表」→ 跳 `MagnetTasksPage`；
   - 「复制链接」→ 保留原剪贴板行为。
2. **`MpvPlayerPage.ets` `openMedia` L935 之前**：若 `url` 以 `magnet:` 开头，直接转交 `MagnetPlayerLauncher`（不要进入 mpv `openMedia`，也不要进 `resolvePlaybackUrl`）。
3. **`DetailPage.ets` `resolveDownloadEpisode` L873**：把 `return null` 前加一行判断，若 `targetUrl` 为 `magnet:` 则 `await MagnetTaskManager.ensureInit(ctx)` + `addMagnet(targetUrl)` + 跳 `MagnetTasksPage` 并 toast「已添加到磁力任务」。单集下载与批量下载都走此入口。
4. **`SettingsPage.ets`**：在「关于/工具」区增加「磁力引擎」入口（打开 `MagnetTasksPage`）。
5. **页面注册**：`entry/src/main/resources/base/profile/main_pages.json` 增加 `pages/MagnetTasksPage`。

### 6.6 里程碑与验收 Gate

| 里程碑 | 内容 | 通过条件（真机） |
|---|---|---|
| **M0 引擎打通** | 交叉编译 + `torrent_napi` + 会话沙箱规避 | `netCheck` 显示 `lis=1`、`paused=0`、`ip=<本机IPv4>`；一条有做种的公开磁力 ≤30s `hasMeta=true`，`listFiles` 返回 ≥1 条；连续 add/remove 10 次不崩溃 |
| **M1 流服务** | 本地 HTTP Range + 顺序调度 | 先把一个本地静态 mp4 放进沙箱，用该 HTTP 服务供 AVPlayer 播放，起播 ≤8s、seek ≤2s、206/416/503 行为正确；再接真实 BT 分片验证 `pread` 偏移 |
| **M2 业务接入** | 三个入口 + 任务页 + 播放页 | 从源详情点磁力能进任务页并播放；mpv 内核下点磁力不报错；下载按钮遇到磁力不再静默丢集；非磁力播放/下载回归通过 |
| **M3 体验与持久化** | fastresume / RDB / DATA_TRANSFER / 诊断导出 | 杀进程重启任务与进度保留、暂停态不自动恢复；息屏 5 分钟不断流（如系统策略允许，否则明确提示）；`exportLog` 可导出告警 |
| **M4 合规收口** | 三方署名 + 免责声明 + 基线 | `THIRD-PARTY-NOTICES.md` 补 libtorrent(BSD-3)/Boost(BSL-1.0)/OpenSSL(Apache-2.0)；`hvigorw assembleHap` 通过；冷启动 3 次无异常；包体增量 ≤25MB |

**构建与安装命令**（按 `AGENTS.md`：后台执行 + `--no-daemon`）：

```bash
export OHOS_NDK=/d/HarmonyOS/DevEcoStudio/sdk/default/openharmony/native
bash scripts/build-libtorrent-ohos.sh
export PATH="/d/HarmonyOS/DevEcoStudio/tools/hvigor/bin:$PATH"
export DEVECO_SDK_HOME="/d/HarmonyOS/DevEcoStudio/sdk"
hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon
hdc app install entry/build/default/outputs/default/entry-default-signed.hap
hdc shell "hilog -x | grep -E 'MagnetNapi|MagnetTask'"
```

---

## 7. 风险与注意点

| 风险 | 对策 |
|---|---|
| libtorrent 2.0.11 在 OHOS NDK 下编译失败 | 用 `Andy88/Harmony-qBittorrent` 的补丁与 ranges 兼容头；或退到官方 TPC `libtorrent 2.0.10` + lycium |
| netlink `bind` EACCES 导致会话停摆 | 已给出 `enable_ip_notifier=false` + 监听自愈，M0 必须看 `netCheck` 的 `lis=1` |
| DHT 域名解析失败 / 无内置 tracker | 域名 + IP 双栈 bootstrap、11 个公共 tracker、15s 强制 reannounce；对用户明确「冷门种子可能长时间无 peer」 |
| `AVPlayer` 本地点播「禁止 file path」 | 一律传 `http://127.0.0.1:...`，不要传 `file://` 或裸路径 |
| 文件存储布局与 `pread` 偏移不一致 | M1 用多文件种子实测；必要时改用 `torrent_handle::read_piece` |
| 后台保活与做种 | v1 前台播放为主，不做种；`DATA_TRANSFER` 长时任务作为 M3 增强，失败降级为回前台续播提示 |
| **代码许可风险：低（可控）** | 仅链接 BSD-3-Clause（libtorrent）、BSL-1.0（Boost）、Apache-2.0（OpenSSL）三个宽松许可库，无 copyleft 传染；**不要**引入 GPL 的 aria2 / qBittorrent。**代码许可纪律**：`ches2010/ohos-magnet` 与 `MrLauZeo/magnetdown` 均未声明 LICENSE，GitHub 默认「保留所有权利」，**只可看思路、不可复制其 `.cpp`/`.sh` 源码**；所有 NAPI、HTTP Range、构建脚本必须自行编写。上游三方库需在 `THIRD-PARTY-NOTICES.md` 保留版权声明、许可全文/链接与 OpenSSL 源码获取说明。 |
| **内容版权/法律责任风险：中高（取决于产品形态，不可归零）** | 技术中立有法律依据：《最高人民法院关于审理侵害信息网络传播权民事纠纷案件适用法律若干问题的规定》第四条明确「仅提供……文件分享技术等网络服务」可主张不构成共同侵权，第六条要求无过错。但同一解释第七条（教唆/帮助侵权）、第九条（明知/应知）划出红线：**MIUI 论坛 BT 种子案**中平台虽非上传者，却因设影视版块、加精推荐被判帮助侵权赔偿；**「BT 天堂」案**中站长以营利为目的发布磁力/种子链接牟利 140 万，构成侵犯著作权罪判 3 年、罚金 80 万。因此只要**不内置索引、不搜索、不整理/推荐/排行磁力、不营利、不主动选择内容、收到权利通知能及时屏蔽**，可落在「中立工具」区间；但本 App 本身已有影视聚合/解析能力，再加「一键磁力播放」会提高「应知」认定风险，务必避免把磁力包装成影视资源入口。 |
| **应用市场上架风险：高** | 华为应用市场《应用审核指南》（<https://developer.huawei.com/consumer/cn/doc/app/50104>）审核维度含「版权和知识产权」「内容合规」，并明确禁止「内容聚合或罗列链接」（4.1）与「提交时隐藏、上架后开启违规功能」（4.1）。影视聚合 + BT 磁力基本无法通过公测/上架；**本任务验收以开发者签名 HAP 真机侧载为准，不把 AGC 上架作为目标**，也不要在提交审核的版本里夹带本功能。 |
| 合规产品约束（必须落实） | 不内置任何资源索引/搜索/排行榜；UI 与 README 保留「仅供合法授权内容、不提供任何资源」免责声明；日志不记完整磁力 URI（只记 `info_hash`，避免 tracker passkey 泄露）；建议提供侵权反馈入口或明确的停止使用说明；不采集、不上传用户播放/下载内容信息 |
| 与 `JvmBoot`/`MemoryGuard` 互相影响 | 磁力引擎懒初始化（首次使用才 init），不参与冷启动链路；不用改 `module.json5` 权限；不改 `JvmBoot.ets` / `jvm_napi.cpp` |

---

## 8. 附：顺带核实「点击下载提示已交给系统下载后无反应」

用户反馈的下载问题定位（**本任务不改，另案处理**，但实现者需知晓以免混淆）：

- `entry/src/main/ets/utils/DownloadDispatcher.ets` L90-134：先尝试 `ctx.startAbility` 拉起 OneDM（`com.example.onedm.lite/EntryAbility`）；真机 `bm dump -n com.example.onedm.lite` 确认该包名与 Ability 存在，且 `EntryAbility` 声明了 `ohos.want.action.viewData` + `http/https` skills。
- 若 `startAbility` 抛异常则进入兜底，逐条 `request.downloadFile(ctx, config)`，`filePath = ctx.filesDir + '/downloads/...'`，随后**无条件** toast「已交给系统下载」。
- 兜底实现只有 `complete` / `fail` 两个一次性 toast，**没有 `progress` 回调、没有应用内下载列表**；文件落在应用私有沙箱 `filesDir` 而非公共下载目录，用户在系统下载/文件管理里看不到，表现为「提示完就没反应」。
- 另 `DetailPage.resolveDownloadEpisode` L873 对非 http(s)（含磁力）直接 `return null`，若整批都解析失败会提示「解析播放地址失败」，而磁力场景应走本任务单第 6.5 节接入。
- 建议另案修复方向：记录 `startAbility` 的错误码到 hilog 定性为何回落；兜底改为应用内可见的任务列表 + `progress` 回调，或明确提示「系统下载在应用内目录，需在设置中查看」（不要把成功 toast 与实际下载结果脱钩）。

---


## 9. 交付物清单

| 文件 | 变更 |
|---|---|
| `scripts/build-libtorrent-ohos.sh` | 新增：OHOS arm64 交叉编译 OpenSSL + libtorrent |
| `entry/src/main/cpp/torrent_napi.cpp` | 新增：BT 会话、NAPI、本地 HTTP Range 服务、诊断 |
| `entry/src/main/cpp/CMakeLists.txt` | 追加 `torrent_napi` 目标与 prebuilt 静态库链接 |
| `.gitignore` | 追加 prebuilt 二进制排除 |
| `entry/src/main/ets/api/MagnetEngine.ets` | 新增：NAPI 封装与磁力解析 |
| `entry/src/main/ets/service/MagnetTaskManager.ets` | 新增：单例任务管理与轮询 |
| `entry/src/main/ets/pages/MagnetTasksPage.ets` | 新增：任务/文件/诊断 UI |
| `entry/src/main/ets/utils/MagnetPlayerLauncher.ets` | 新增：本地流交给 AVPlayer |
| `entry/src/main/ets/pages/PlayerPage.ets` | 改 L1435-1458 磁力分支 |
| `entry/src/main/ets/pages/MpvPlayerPage.ets` | `openMedia` 前磁力拦截 |
| `entry/src/main/ets/pages/DetailPage.ets` | `resolveDownloadEpisode` 磁力分流 |
| `entry/src/main/ets/pages/SettingsPage.ets` | 增加磁力引擎入口 |
| `entry/src/main/resources/base/profile/main_pages.json` | 注册 `pages/MagnetTasksPage` |
| `THIRD-PARTY-NOTICES.md` | 补 libtorrent / Boost / OpenSSL 署名与许可 |

**禁止改动**：`build-profile.json5`、`AppScope/app.json5`（含签名配置）、`JvmBoot.ets`、`jvm_napi.cpp`、`EntryAbility.bootstrapNativeAfterConfig`、`MemoryGuard.ets`。
