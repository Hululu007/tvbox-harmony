# 鸿视 (TvBoxHarmony)

面向 HarmonyOS NEXT 的原生视频聚合播放应用，ArkTS / ArkUI 编写，支持手机、平板与 2in1 设备。

> 桌面显示名「鸿视」、包名 `com.wyf.tvbox`、仓库名 `TvBoxHarmony` 指的是同一个项目。

本项目以 [yuppiesnotzhuhao/TvBoxHarmony](https://github.com/yuppiesnotzhuhao/TvBoxHarmony)（`3914aae`）为基线重写。截至 0.13.0 发布共 1182 个提交，0.14.0 在其基础上继续迭代；代码规模约 200 个 `.ets` / 7.9 万行 ArkTS，另有 201 个 Rust 源文件（dexvm fork 与宿主 shim）。

一句话概括差异：**上游只能跑 JSON / XML / WebView JS 三类源；这里补上了 TVBox 生态里真正难跑的 Java `jar` 源、`csp_*` 源、加密 Guard 源和 drpy 源，并把 JS 引擎从 WebView 换成编译进 HAP 的 native QuickJS；后续又接入内嵌 Node.js / CPython 3.12 运行时、海阔（Hiker）规则引擎、冷启动内存压力提醒与本地磁力引擎边下边播。**

---

## 与上游基线对比

| 能力 | 上游 `3914aae` | 本版本 |
|---|---|---|
| JSON / XML 源（type 0 / 1） | ✅ | ✅ |
| JS 源（type 3 `.js`） | WebView 引擎 | ✅ native QuickJS，无 WebView 白屏 |
| type 2 / type 4 | ❌ | ✅ `T2Spider` / `T4Spider` |
| drpy / drpy2 源 | ❌ | ✅ 内置引擎 + 网络兜底 |
| `csp_XBPQ` 明文规则源 | ❌ | ✅ 专用规则引擎 |
| `csp_<Java类名>` jar / 字节码源 | ❌ | ✅ 内嵌 JVM + 运行时 dex2jar |
| `csp_*Guard` 加密源 | ❌ | ✅ 自解密 + 规则生成 + JVM payload 兜底 |
| 海阔规则源（Hiker） | ❌ | ✅ 内嵌 Rhino 沙箱 + 独立线路 |
| 多线路 `urls` 配置 | 取第一条 | ✅ 全部展开合并、按 key/名称去重 |
| 配置相对路径 `./js/xxx.js` | 部分 | ✅ 按配置 URL 自动转绝对地址 |
| 全源检测状态 | 无 | ✅ 逐源进度、耗时、错误、仅看成功 |
| 播放代理 | 无 | ✅ `proxy://`、DASH→HLS、HLS 路径改写 |
| UDF/ISO 蓝光原盘 | ❌ | ✅ 远端 Range 解析 UDF 镜像，自动提取最大 M2TS 轨道并转 TS 播放 |
| 本地磁力引擎（BT 解析 / 边下边播） | ❌ | ✅ libtorrent 2.0.11 + 本地 HTTP Range 流式播放 |
| 主题 / 首页 / 设置 UI | 旧版 | ✅ HarmonyOS 7 规范重构 |

---

## 各类源的解析能力（重点）

| 源类型 | 配置形态 | 解析引擎 | 状态 |
|---|---|---|---|
| CMS JSON（type 0） | `api: https://.../api.php/...` | `Spider` + `JsonParser` | ✅ 完整支持 |
| CMS XML（type 1） | `api: https://.../xml` | `Spider` + `XmlParser` | ✅ 完整支持 |
| JSON 扩展（type 2） | `api` 为 CMS 接口，`ext` 拼详情/播放 | `T2Spider` | ✅ 完整支持 |
| T4 后端（type 4） | `api: https://...` | `T4Spider` | ✅ 完整支持 |
| 远程 JS spider | `api: https://.../xxx.js`，或 `./js/xxx.js` | `JsSpider` + native QuickJS | ✅ 完整支持（JS0、`export default`、`__jsEvalReturn`、`req`、ESM 依赖、async） |
| drpy / drpy2 | `api/ext` 均为 `.js`，含 `drpy2` 或改名引擎（如 `通用api数据.js`） | `DrpyEngine` + QuickJS | ✅ 完整支持；HTML 错误页拒绝加载 |
| `csp_XBPQ` | `api: csp_XBPQ...`，`ext` 为明文中文规则 JSON | `XbpqSpider` | ✅ 完整支持，类名大小写不敏感 |
| `csp_<Java类名>` | `api: csp_Hxq` 等，站点 jar 或内置类 | `JvmSpider`（内嵌 OpenJDK 17 HotSpot JVM，JIT / `-Xint` 解释） | ✅ 支持；jar 运行时 dex2jar、child-first 类加载 |
| jar 内 JS 源 | `csp_*` + `jar`，jar 内是 JS | `CspSpider` + QuickJS | ✅ 支持 |
| `csp_*Guard` 加密源 | 外层 jar 伪装 `.jpg`，内含加密 payload | `WexDecrypt` + 规则引擎 + `JvmSpider` | ⚠️ 部分支持；规则驱动已覆盖一部分，JVM payload 路线本地 63/85 类出真实片单 |
| 猫源 Node 整包 | `api: https://.../index.js.md5`，同目录 `index.js` 为 Node bundle | `CatVodNodeRuntime` + 内嵌 Node.js | ✅ 支持；映射首页/分类/详情/搜索/播放，网盘与 B 站 Cookie 自动同步 |
| 本地配置文件 / ZIP 本地包 | 「设置 → 播放源 → 配置地址」导入本地配置或 ZIP 包 | `LocalPackageManager` + `ApiConfig` | ✅ 支持；按内容识别 JSON、兼容多种目录结构，相对路径与直播地址自动改写 |
| Python spider | `api: ./py/xxx.py` 或 `.py` URL（`type:3`） | `PythonSpider` + 内嵌 CPython 3.12 | ✅ 支持；内置 `base.spider.Spider` 与 `requests`，按需懒加载，映射首页/分类/详情/搜索/播放 |
| 海阔规则（Hiker） | 云口令 / 规则 JSON / hkzip / `hiker:<key>` | `HikerRule` + JVM 内嵌 Rhino 沙箱 | ✅ 支持；作为独立线路加载，视频/音频类写入线路、`type=live` 及含直播特征的 `type=all/other` 规则接入直播列表，支持规则内 UI 分类与下拉筛选、详情多线路与播放地址解析 |

> 判定口径是「代码层能实际分发并调用」，不等于站点一定存活。真实订阅里大量源本身会超时、403、返回畸形 JSON 或已停服；这类失败可以在「全源检测」里逐条看到原因。

---

## 新增能力详解

### 1. 内嵌 JVM：把 TVBox 的 Java spider 真正跑起来

- JVM 以 `.so` 形式随 HAP 分发，通过 NAPI 在进程内 `JNI_CreateJavaVM` 启动，不 fork/exec；
- 内嵌 JVM 为 OpenJDK 17.0.19（ARM64）HotSpot，支持 JIT（`-Xshare:off`）与 `-Xint` 纯解释两种模式：首次运行弹出模式选择并记忆，JIT 需要可执行内存权限，失败或闪退后自动回落解释模式（设置 → 通用 → 「JVM 模式」也可手动切换，切换后自动重启）；`libffi.so.8` 随 JRE 一起分发；
- 启动固定加 `-Xverify:none`：站点 jar 大量由 dex 转 class，字节码不规范，默认验证器会误报 `VerifyError`；
- 站点 jar 运行时 `dex2jar`（classes.dex → class jar），child-first `URLClassLoader` 优先加载站点类；
- 修复 dex2jar 2.4 对 R8 优化 dex 的两处错误（匿名类/`TypeToken` 被错误实例化）；
- 修复 `Pan.init` 被编译成自递归的 `invokespecial` 问题（`ClassFilePatcher`）；
- 注册 Android 风格 `AES/ECB/PKCS7Padding`，解决 JVM `NoSuchAlgorithmException`；
- 补 `com.github.catvod.crawler.SpiderApi` 兼容类、org.json 宽松 `getString`；
- 代理入口类名自动适配 `ProxyOrigin` / `Proxy`，端口探测 `do=ck` 直接返回 `ok`。

这些修复直接决定了 `csp_Hxq`、`csp_Bili`、`csp_AppDrama` 等原本失败的源能进入播放链路。

### 2. Guard 源：解密、规则生成与 payload 执行

```
加密 jar（伪装 .jpg）
  → WexDecrypt（256 字节 S-Box 单字节还原）
  → wexshinidie.guard → 2MB dex
  → DexStrings 抽字符串 + RuleProbe 站点探测
  → 生成 GuardRule / 持久化
  → 运行时规则表；规则接不住时走 JVM payload 类
```

站点变更时 jar 变化会触发重新抽取与探测，不依赖预制规则。相关实现见 `GuardAutoRule.ets`、`GuardRuleSpider.ets`、`JvmSpider.ets` 与 `scripts/wexguard_reverse/`。

### 3. JS / drpy 引擎从 WebView 换成 native QuickJS

- `QuickJsEngine.ets`：编译进 HAP，启动快、无 WebView 白屏；
- 兼容 TVBox JS0、`export default`、`__jsEvalReturn`、异步 `Promise` 与 ESM 依赖；
- 内置 CA bundle，HTTPS 源不再依赖系统证书；
- 引擎脚本本地优先、网络兜底；识别被改名的 drpy 引擎（如 `通用api数据.js`），避免把 drpy 源当普通 JS 源导致空结果；
- 对返回 HTML 错误页的脚本直接拒绝加载，避免把登录页当 JS 执行。

### 4. 配置加载：多线路聚合与容错

- `urls` 多线路配置不再只取第一条：全部并发展开、按原顺序合并；
- 每条线路自己的 `spider` jar 注入该线路源，避免合并后 jar 全部错用第一条；
- 重复 `key` 不再丢源：按 `key#2` / `key#3` 自动改名保留；直播源按名称去重；
- 配置解析容忍 BOM、`//` 注释行和尾部多余数据；
- 相对路径（`./js/xxx.js`、`./lib/drpy2.min.js`、`../xxx.jar`）按配置 URL 自动转绝对地址；
- 配置 `rules` 嗅探规则：读取配置中的 `rules`（`name` / `hosts` / `regex` / `script`），支持字面量、正则与 `a=b` 域名替换，以及按 `regex` 白名单过滤嗅探候选；多仓合并按名称去重，切换配置同步清空；
- 加载锁与代际号避免并发加载时旧请求覆盖新配置。

实测一个 15 线路的多线路配置：7 条可下载线路合并去重后得到 654 个源（其余线路为超时 / 404 / 连接重置 / 返回非 JSON）。

### 5. 播放代理链路

- `proxy://` → `http://127.0.0.1:9979/proxy?`；
- 对齐 catvod `do=ck` 端口探测：在进 JVM 前直接返回 `ok`；
- 新版本 spider.jar 代理入口 `Proxy` / `ProxyOrigin` 双类名兼容；
- AVPlayer 靠 URL 后缀判断协议：HLS 统一改写成 `/proxy.m3u8?...`，DASH 额外加 `&hls=main` 走本地 HLS 桥；
- 韩圈实测：`127.0.0.1:9979/proxy.m3u8?do=hxq&type=hls&...` 返回 `application/vnd.apple.mpegurl`，1080p 正常播放；
- 播放解析接口兜底：解析接口返回支持嵌套 `data` / 数组 / `header` 与无扩展名直链，结果缓存 10 分钟 / 64 条，自动解析按「上次成功优先 + 失败次数少优先」分批竞速，源标记 `parse=1` / `jx=1` 时统一兜底（8s 硬预算，超时保留原地址）；
- 页面嗅探增强：还原 `\/` 转义并提取 video.js / jwplayer `sources`、`player.src(...)`、相对路径与纯字符串数组，配合配置 `rules` 的 `regex` 白名单与 `script` 规则自动视频白名单过滤候选。

### 6. 可诊断性

- 「设置 → 播放源 → 源检测」逐源显示成功/失败、耗时、错误阶段；
- 新增「仅看成功」过滤；
- 检测行实时刷新（120ms 节流更新），完成后统计成功/失败总数；
- 加载配置后自动进入检测，并把耗时最短的可用源设为默认源（用户手选优先级更高）；
- 全源检测耗时落盘（`source_scan_cost_ms_v1`），首页源列表按耗时升序排序并以绿色（<1s）/红色（≥1s）分色显示，无记录源排末尾；
- 全源检测并发按机型性能分级（高配手机 12、高配平板/2in1 14、中配 8、低配 4，封顶 14）；`csp_`/`py` 长尾源延后到第二轮，第一轮完成即可先落盘可用源与最快源；
- 诊断导出与 JVM Spider 诊断入口统一放在「设置 → 调试」，反馈入口在「设置 → 关于」；源状态 / 全源状态 / 源检测在「设置 → 播放源」页；诊断同时展示 JVM、Node.js 与 CPython 运行模式和状态。

### 7. 猫源 Node 整包运行时（`.js.md5`）

- 订阅地址以 `.js.md5` 结尾时走 `CatVodNodeRuntime` / `CatVodNodeSpider`，不进 TVBox JSON / JS / jar 链路；`.md5` 为 32 位十六进制校验值，真正的服务端是同目录 `index.js`（Node bundle）；
- 内嵌 Node.js 运行时（`@fellow99/node-runtime` 的 `libnode.so`，随包按需启动），通过自编译 NAPI + fetch 垫片把 Node 源接入首页/分类/详情/搜索/播放；
- 猫源与 TVBox 源可共存切换：输入猫源/切线路自动停 JVM 切 Node，反向自动启 JVM，切换过程有等待提示；首页按当前配置地址与源类型标注实际运行方式（Node.js / Python / JVM · JIT / JVM · 解释 / JVM · 海阔 / JVM · 海阔(解释)）；
- 网盘凭证与 B 站 Cookie 从设置统一同步到猫源运行时，配置切换时保持一致；
- 首次启动与「设置 → 通用」可独立选择「JVM 模式」（JIT / 解释，切换后自动重启）与「Node.js 模式」（JIT / 无 JIT，下次启动猫源生效）；Node 已启用 V8 JIT（去掉 `--jitless`），`NODE_ENV=production` 减少请求日志 I/O，探活改为指数退避；
- `preload` 拦截 `node:http/https`，GitHub 系域名 GET/HEAD 优先走用户配置镜像，失败或劫持 HTML 自动回落，带认证头的请求保持直连。

### 8. 本地配置与 ZIP 本地包

- 「设置 → 播放源」支持导入本地配置文件与 ZIP 本地包，不必须联网订阅；
- 兼容多种目录结构、前导空格、`listFileSync` 绝对路径与绝对沙箱路径；按内容识别 JSON，修复 `本地仓.txt` 被当纯文本导致 0 个源的问题；
- 支持带 `//` 注释的配置与直播相对路径改写；切换线路显示名称并支持删除；
- 配置线路管理：单仓/多仓逐条命名与自动去重，线路列表按类型 TAB 分组并支持搜索过滤、编辑名称与删除；每条线路独立保存检测结果，切换时无记录直接检测、有记录可回放历史或重新检测（超过 3 天追加建议）；
- 备份还原独立分页：多版本时间戳备份、WebDAV / 本地导出导入、退出自动备份，恢复后重载配置并触发源检测；本地与 WebDAV 备份仅保留最近 20 个文件；备份格式 v2 的 `files` 字段按白名单打包本地 Python 源与海阔规则文件（兼容 v1），恢复时先安全写回本地文件再重载配置，并以独立进度弹窗展示逐项进度。

### 9. 网盘与播放器

- 网盘：AList v3、WebDAV 目录浏览可直接播放；夸克、UC、阿里、百度、115、光鸭、我盘等网盘直链解析（统一由 `PlaybackUrlResolver` 识别 base64 JSON 播放令牌并按 `providerId` 换取真实 HTTP(S) 直链）；光鸭云盘、联通云盘分享直链解析；115 分享链接解析与 UC TV Token（手动配置 / 扫码获取 / 过期自动刷新，授权接口已切 HTTPS）；凭证统一在「Cookie 配置」维护；本地代理 `/pan?id=` 使用 128-bit 随机索引并校验来源，避免 Cookie 凭据被外部页面探测；
- 网盘并发加速：新增 `PanBoostProxy`（127.0.0.1:9981，4 路 Range 并发预取 + 顺序输出缓存 + 首块前失败回退单连接；上游 429/503/418 限流时全体冷却、并发减半并逐步恢复），对支持 Range 的网盘 CDN 直链默认启用（「设置 → 网络 → 网盘 → 网盘并发加速」可关闭），夸克原画实测最高约 3.3 倍速（按单连接限速的 CDN 有效；若上游按会话/账号整体限速则多线程不提速）；
- **UDF/ISO 蓝光原盘直播**：新增纯 ArkTS `UdfIsoParser`，对支持 HTTP Range 的 `.iso` 远端地址直接解析 UDF 文件系统（AVDP → MVDS → PD/LVD → FSD → Root FE → FID → File Entry → Extent），无需整镜像下载；兼容 `BEA01`/`NSR03`/`TEA01` 卷描述符签名位于扇区 `+0` 或 `+1` 字节，兼容 tsMuxer 自定义 ICB FileType `0xF9`；递归目录挑出体积最大的视频轨道（`.m2ts` / `.mts` / `.mkv` / `.mp4` / `.ts` / `.vob` / `.avi` 等），按物理 extent 映射输出；识别 M2TS 192 字节包（4 字节 `TP_extra_header` + 188 字节 TS）后剥离时间戳，以 `video/mp2t` 虚拟 Range 地址供播放器按标准 MPEG-TS 流式读取（`virtualSize = floor(size / 192) * 188`），其余格式按原始 extent 透传。解析已挂入 `PanBoostProxy.register()` 自动识别，在「设置 → 网络 → 网盘 → 网盘并发加速」开启时透明生效；实测 24GB 蓝光原盘 ISO 定位到 `BDMV/STREAM/00000.m2ts`（24 个 extent），mpv 首帧约 4.2s 正常起播；
- 播放器：**默认播放器已改为 mpv 内核**（系统 AVPlayer 作为兼容性备选，可在「设置 → 播放 → 默认播放器」随时切回）；双内核均支持投屏（DLNA / Cast+）、右侧滑调音量、左侧滑调亮度、整屏左右滑动快进快退（与长按 2x 倍速互斥）、画中画、倍速、字幕、片头/片尾、续播、弹幕（自配 API / 本地 XML/JSON / dandanplay 兼容接口）；锁屏后锁屏按钮 5 秒自动隐藏，再次点击屏幕重新显示解锁按钮；
- 轨道与字幕：两个播放器统一支持影片内嵌音轨/字幕解析与切换、中文语言名归一化、字幕显示总开关，以及在线自动匹配、本地文件与外挂字幕，菜单统一为全宽 pill 样式；
- 扩展播放能力：mpv 与 AVPlayer 均支持独立音效（mpv 5 段 EQ 预设与 `af` 滤镜链；AVPlayer `setLoudnessGain` 响度增益）、播放信息面板（编码/分辨率/帧率/采样率/码率/缓冲/卡顿，每秒自动刷新）、A-B 循环、循环模式（不循环/单集/列表）与随机播放；入口仅在横屏显示，竖屏底部提供「音效」「信息」入口；mpv 额外支持播放截图（保留最近 5 张，经系统授权弹窗写入用户可见相册）、音画/字幕延迟微调、长按临时 2x 倍速、失败一键回退系统内核及硬解开关；
- 弹窗命中：横屏侧栏与 BottomSheet 使用 `HitTestMode.Default`，打开时组件获得焦点并禁用底层进度条，避免点击穿透与菜单不可点；
- 小窗播放支持拖动与缩放；封面磁盘缓存同步解码避免起播黑闪；历史/收藏缺封面自动补全；大图按设备断点选竖版海报或横版背景；历史与收藏支持长按/左滑选中删除与清空二次确认；详情加载失败停留错误态并提供重试/跨源搜索。

### 10. 内嵌 CPython：运行 TVBox py 类源

- 随 HAP 分发 OpenHarmony ARM64 版 CPython 3.12（约 23MB：标准库 zip + `libpython3.12.so` + `_ssl`/`_socket`/`zlib`/`_json` 等 C 扩展 + OpenSSL/zlib），`libpython_napi.so` 以 `dlopen`/`dlsym` 调用稳定 ABI，不修改 CPython 源码；
- `PythonRuntime` 懒加载：仅在订阅包含 `.py` 源时才把标准库与依赖释放到沙箱并初始化解释器，不影响现有 TVBox / JS / JVM / 猫源；
- 内置 `base.spider.Spider` 最小兼容基类及 `requests` 等纯 Python 依赖；自动把应用 CA bundle 注入 `SSL_CERT_FILE` / `REQUESTS_CA_BUNDLE` / `certifi.where()`，HTTPS 可直接访问；
- `PythonSpider` 映射 `homeContent` / `homeVideoContent` / `categoryContent` / `detailContent` / `searchContent` / `playerContent` 到 Python Spider 同名方法，异步 NAPI（`napi_create_async_work`）+ GIL 释放，避免阻塞 UI；
- 支持远程 `.py` URL、配置内 `./py/xxx.py` 相对路径以及 ZIP 本地包内的 py 脚本；
- 脚本落盘缓存并以 `.url` stamp 复用，避免冷启动重复下载；升级按 SHA256 stamp 校验自动重新解压，检测超时由 15s 提到 75s；
- 性能优化：launcher 一次性初始化瘦身、结果改走 Python 全局变量直读、独立 globals 隔离命名空间、native 3 路有界并发池 + 源级 `KeyedMutex`（同源串行、跨源并发），首页按当前源准确显示 `Python` 运行环境标签。

### 11. 数据缓存与 GitHub 代理加速

- `DataCache` 两级缓存：内存 LRU（64 条 / 4 MiB）+ 磁盘 `cacheDir/datacache/v1`（300 条 / 16 MiB），P0/P1/P2 分级淘汰与 80% 低水位回收；TTL 首页 10min、分类第 1 页 5min、第 2 页起 2min；
- 缓存 key 带配置版本哈希，仅版本变化清空磁盘缓存；全源检测与诊断绕过写入，detail/play/search 不缓存；「设置 → 通用 → 数据缓存」可切换容量档位（关闭/轻量/标准/宽松）与一键清除，引擎诊断显示命中/淘汰统计；
- 首页搜索后提供强制刷新按钮，顶部回顶后长下滑也可清除当前页缓存并重取；切源采用请求代际校验 + Swiper 状态机 + UI key 重建三层防护，杜绝串源；
- GitHub 系下载（配置、脚本、jar、图片）统一走 `HttpUtil.downloadCandidates()`：代理开关打开时镜像优先、失败回落直连，默认镜像 `gh-proxy.com`、`gitproxy.click`；「设置 → 网络 → 网络代理」独立成栏，支持并发测速 31 个内置节点并自动写入最快的 5 个；仅覆盖 ArkTS 层与猫源 spider 内部 GitHub 请求，其他 spider 内部请求不动。

### 12. 海阔规则（Hiker）源

- 规则在宿主 JVM 内嵌的 Rhino 安全沙箱中执行（类白名单、指令预算可配置，默认 600M，规则脚本默认超时 20s），按官方手册补齐 100 项 API 覆盖矩阵：全局上下文变量与核心结果 API、网络与 Cookie Jar、存储与虚拟文件（路径穿越防护）、加密/编码/插件脚本、协议/页面/模块、规则流程解析（列表/搜索/详情/子页面/`lazyRule`/`preRule`/最新章节）及结果列表动态变更 API；
- 支持 17 类导入协议与规则合集（8 种包装形态）：`云6oooole/xxxxxx/<id>` 与 `云5oooole/<id>`（cmd.im）云口令（含两行式，自动忽略小程序说明行）、`hiker:<key>`、`￥home_rule`、规则 JSON、hkzip 本地包等；配置地址支持批量导入并自动去重；
- 配置地址新增「源类型」选择（自动识别 / TVBox / 猫源 / 海阔）；海阔规则作为独立线路（`hiker:<key>`）加载与切换，不与 TVBox / 猫源混合，首页源菜单可直接切换海阔线路，运行环境标签区分「JVM · 海阔」；仅视频/音频类规则写入影视线路，`type=live` 及带直播特征的 `type=all/other` 规则（含内置 ZRF聚合直播、91看电视）展开为频道分组追加到直播列表，分类无频道时回退首页列表，点击时对非媒体接口地址走详情/JSON 二段解析动态换取真实直链；
- 规则内 UI 分类与筛选：通用提取规则内 UI 分类与下拉筛选按钮并接入 TVBox filters，顶栏「分类」伪分类自动下钻为真实分类（如河豚4K、咸鱼影视），支持子页筛选与分页；详情支持多线路分组；分类解析阶段按分类名与 `type_id` 语义自动隐藏小说/漫画/图片/壁纸/文章等非音视频类，保留视频、直播与听书/音频/音乐（不依赖规则 `type`，正向视频词如「小说改编剧」「音乐MV」优先保留；直播规则保留央视/卫视/购物等频道分类），可在「设置 → 播放源 → 源过滤」中关闭；
- `video://` 网页嗅探播放：按手册 §43 在宿主播放阶段将 `video://` 指向的网页解析为真实音视频直链，支持 JS/JSON 转义（`\/`、`\u002F`、`&amp;`）、内联 JSON 字段、绝对/相对媒体地址、详情页 → 播放页与 iframe 最多 2 层下钻、循环防护与请求头继承（北觅影视 7 条线路本地复验 7/7 解析出真实 m3u8）；
- 受控 Java 兼容层（`Packages.java.*` / `java.nio.file` 等）：大字节句柄、流式 HTTP、AES-CTR/GCM/CBC/ECB、RSA、受控文件读写与 GZIP，恢复依赖这些能力的海阔规则播放地址解析（红果剧场 / 红果短剧等）。

---

## 已知边界

- `csp_*Guard` 中规则驱动路线只覆盖部分源；JVM payload 路线对 dex 外部依赖和配置中心依赖仍敏感。
- 部分源站本身已失效、反爬或返回畸形数据，属于订阅源问题，不是引擎分发失败。
- 内嵌 JVM 为 OpenJDK 17.0.19（ARM64）HotSpot，支持 JIT（`-Xshare:off`）与 `-Xint` 纯解释两种模式：首次运行弹出模式选择，JIT 需要可执行内存权限，失败或闪退后自动回落解释模式；解释模式更稳但更慢；
- 实验性的 Rust dexvm（`DexVmEngine`）保留在仓库中，但默认解析链路是内嵌 JVM 与规则引擎。

---

## 目录结构

```
entry/src/main/ets/
  api/            数据源解析与播放接口
    ApiConfig.ets       配置解析、多线路合并、getSpider 分发
    JvmSpider.ets       csp_/jar 源 JVM 执行
    JsSpider.ets        JS 源执行
    DrpyEngine.ets      drpy 引擎
    QuickJsEngine.ets   native QuickJS 引擎
    CspSpider.ets       jar 内 JS 源
    Xbpq*.ets           XBPQ 明文规则源
    Guard*.ets          Guard 解密、规则生成与执行
    RuleProbe.ets       站点探测
  components/     通用 UI 组件
  data/           本地数据库（收藏、历史等）
  model/          数据模型
  pages/          首页、播放、直播、搜索、设置、诊断等
  util/           解析器、HTTP、代理工具
  utils/          设计系统、偏好存储、导航
  viewmodel/      业务视图模型

entry/src/main/cpp/
  qjs_napi.cpp        native QuickJS + 同步/异步 HTTP
  jvm_napi.cpp        内嵌 JVM + JNI 入口
  dexvm_napi.cpp      Rust dexvm 实验入口

scripts/
  dexvm-poc/          Rust dexvm fork + 宿主 shim
  wexguard_reverse/   Guard 解密脚本与逆向记录
  parse-tests/        解析器回归测试
```

## 编译

- DevEco Studio 6.0+ / Command Line Tools 26，HarmonyOS SDK API 26。
- 需要 `DEVECO_SDK_HOME` 指向 DevEco Studio 自带 SDK，并把 `hvigorw`、`ohpm`、`hdc` 与 JDK 21 加入 `PATH`（DevEco Studio 自带 Command Line Tools 即可；也可用自备的 `env.sh` 一次性配置）。
- `entry/libs/arm64-v8a/jre/` 与 `entry/src/main/resources/resfile/jvm-host/` 已随仓库提交，克隆后可直接编译/运行；`oh_modules/` 不入库，首次需 `ohpm install --all` 重新拉取。

**首次克隆完整流程：**

```bash
git clone https://github.com/Wyf841015/tvbox-harmony.git
cd tvbox-harmony

# 先确保 DEVECO_SDK_HOME、JDK 21 与 hvigorw/ohpm 在 PATH 中
ohpm install --all          # 按 oh-package-lock.json5 安装 @fellow99/node-runtime 等依赖
hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon
```

产物：`entry/build/default/outputs/default/entry-default-signed.hap`（约 339MB；未签名版 `entry-default-unsigned.hap` 约 333MB）。
已实测干净克隆：`ohpm install --all` 约 8 秒，编译约 5 分钟，输出 `BUILD SUCCESSFUL`。

需要验证构建时可执行：

```bash
ls -lh entry/build/default/outputs/default/entry-default-signed.hap
sha256sum entry/build/default/outputs/default/entry-default-signed.hap
python3 scripts/verify_hap.py                                # HAP 原生库/符号/版本产物级断言
python3 scripts/hiker-verify/check_invariants.py             # 海阔宿主静态不变量
bash scripts/hiker-verify/run_offline_regression.sh          # 海阔离线回归（本地 fixture，不依赖外网）
```

发布归档：按约定复制到自建归档目录，命名 `包名-版本-时间-标签.hap` 并 `chmod 644`（GitHub Release 只上传未签名 HAP，命名 `com.wyf.tvbox-X.Y.Z-YYYYMMDD-HHMM-unsigned.hap`）。

> 打包所需的每个原生组件（JVM 运行时、jvm-host、Go dex2jar、dexvm、mbedTLS、AMNS 等）的来源与重建方式见 `HANDOFF-STATE.md §2「打包依赖清单」`；Go dex2jar 的重建脚本在 `tools/go-dex2jar/build.sh`，jvm-host 宿主类的重建脚本在 `tools/jvm-host/build-host.sh`。

> 不要用外部项目的通用构建脚本（硬编码了其他工程的路径）；本工程一律用仓库根目录的 `hvigor` 配置构建。

> `@fellow99/node-runtime` 的 HAR 默认只声明 `tablet / 2in1`；根 `oh-package.json5` 的 `postInstall` 钩子会自动补上 `phone` 声明（`scripts/patch-node-device-types.js`），`ohpm install --all` 后无需手工处理。

### 签名

仓库里不含个人证书。`build-profile.json5` 中的 `keyPassword` / `storePassword` 是 DevEco 生成并加密的字符串，由 hvigor 自动解密读取；不要提交明文密码、私钥、证书或 Profile 文件。

- 测试：`File → Project Structure → Signing Configs → Automatically generate signature`
- 发布：自备 `.p12` / `.cer` / `.p7b`，填 alias 与加密密码

## 订阅地址

在「设置 → 播放源 → 配置地址」填入订阅地址。配置来源有三种：

- **远程订阅**：标准 TVBox JSON 地址，支持多线路 `urls` 配置、相对路径脚本、注释行与尾部杂项；
- **本地包**：不联网时可在「设置 → 播放源 → 配置地址」导入本地配置文件或 ZIP 本地包（详见「新增能力详解 §8」）；
- **猫源整包**：以 `.js.md5` 结尾的地址走内嵌 Node.js 运行时（详见「新增能力详解 §7」）；
- **Python 源**：配置中 `api: ./py/xxx.py` 或 `.py` URL 由内嵌 CPython 3.12 执行（详见「新增能力详解 §10」）；
- **海阔规则**：支持云口令（含两行式）、规则 JSON、hkzip 本地包等导入为独立线路（详见「新增能力详解 §12」）。

首页展示当前源的推荐内容，可在设置里切换默认源或运行全源检测。

## 首次启动与版本提示

- 首次打开会弹出「版权声明」：本项目为开源播放框架，不内置影视资源、不存储或分发版权内容，内容均来自用户自行配置的第三方订阅源；
- 冷启动会先检查系统可用内存，过低时在加载解析引擎前弹出「内存不足提醒」，点击「知道了」后继续启动；
- 版本升级后首次启动会弹出「版本更新」，显示当前版本的更新摘要（更新内容已打包在 App 内，无需跳转到仓库查看）；
- 「设置 → 关于」提供「版权声明」「更新说明」「检查更新」入口，后者可一次查看所有已发布版本的完整更新内容；
- 「设置 → 关于」按「品牌信息 → 更新说明 → 快捷操作 → 轻启应用 ID → 反馈与交流 → 版权与许可」排序；诊断报告导出与 JVM Spider 诊断独立放在「设置 → 调试」。

## 说明

- 应用不内置任何视频源，所有内容来自用户自行填写的第三方订阅地址。
- 首页提示「去设置」时直接跳转「设置 → 播放源」，方便立即填写配置地址。
- 请遵守当地法律法规与订阅源服务条款。
- 播放或解析异常时，可在「设置 → 调试」导出诊断报告或打开 JVM Spider 诊断。

## 版本历史

### 0.14.0

基线：`v0.13.0`（`478eafc`）→ `0.14.0`，共 16 个提交。

**新增**

- **配置 `rules` 嗅探规则接入**：`ParseRule` 重构为贴合 TVBox 配置的 `{ name, hosts, regex, script }`，`hosts` 支持字面量、`.*xxx.*` 正则与 `a=b` 域名替换（只替换 host 段），命中且配了 `regex` 时按视频格式白名单过滤嗅探候选；多仓合并按名称去重，切配置同步清空；`script` 字段仅保留不执行；
- **HTML/JS 播放器配置嗅探增强**：先还原 `\/` 转义，新增 video.js / jwplayer 的 `sources` 配置、`player.src(...)` 调用、相对路径与纯字符串数组提取，覆盖「点击播放按钮才触发媒体请求」的页面；无 `regex` 的 `script` 规则自动补视频格式白名单（`.m3u8/.mp4/.flv/.mkv/.m4v/.ts`、`video/tos/`），命中 rules 的站点也纳入页面嗅探；
- **播放解析接口兜底增强**：支持嵌套 `data`/数组/`header` 与无扩展名直链，新增 10 分钟 / 64 条结果缓存；自动解析按「上次成功优先 + 失败次数少优先」分批竞速（每批 3 个、最多 3 批），非 VIP 域名的非直链地址也尝试解析，拒绝解析接口回显的 VIP 播放页；源标记 `parse=1`/`jx=1` 时统一走解析接口兜底（8s 硬预算，超时保留原地址）；
- **备份格式 v2**：新增 `files` 字段，按白名单打包 `hiker/index.json`、`hiker/rules`、`hiker/files` 与 `localpkg/files`、`localpkg/pkgs` 下的本地源文件（base64 保真，单文件 8MB / 总量 64MB / 最多 512 个），兼容 v1 旧备份。

**优化**

- **猫源 Node 日志与超时**：注入 `LOG_LEVEL=warn`，tee 按行过滤 fastify 请求日志并截断 hilog，`node.log` 超过 2MB 自动轮转；play 默认超时 25s、其余 20s；
- **启动内存压力判据**：上调冷启动阈值（2500MB / 0.25 / 0.25 / 0.20），procfs 判据改为绝对阈值与比例阈值取小，sysinfo 比例回落至 0.05，消除正常态误报；
- **在线源更新进度反馈**：拉取/加载期间显示「正在更新在线源」弹窗，完成后展示成功/失败地址数、影视源数量变化与失败原因；
- **首页顶栏自适应**：按可用宽度收缩品牌与源名，窄屏/横屏自动进入紧凑模式，保住搜索与强制刷新按钮；
- **播放器方向与系统栏收敛**：非播放页按「设置-通用」保存的方向恢复（同值不重复设置）；新增 `PlayerSystemBars` 统一管理系统栏隐藏与画中画还原复刷；
- **备份恢复进度显示**：逐项上报总项数/已完成项数/类别/条目名，恢复期间显示独立进度弹窗（逐项文案、进度条与百分比），WebDAV 传输超时提高至 90s。

**修复**

- **猫源链路**：首页 `/home` 无列表时自动分发到 `/homeVideo` / `/homeVod`；检测期超时透传、本地请求取消重试；play.url 兼容字符串/数组/对象、header 兼容 JSON 字符串；冷启动按远端 `.md5` 校验更新 bundle，离线静默沿用缓存；
- **画中画反复退桌面**：系统还原全屏后重建 PiP 控制器并重新开启 autoStart；返回全屏后重新隐藏状态栏并延时复刷，避免状态栏残留；
- **海阔规则兼容**：嵌套 `rule://<base64>` 内嵌规则展开为详情列表；`x5Rule://` / `webRule://` / `x5WebView://` 静态降级抓页嗅探真实直链；`deleteCache` 按 URL 精准清理（新增 `listItemKeys` 与 `requireCache` options）、`lazyRule` 直播与 flex/scroll_button 选集识别、控件与鸣谢卡片过滤，同步 API 覆盖矩阵与离线回归；
- **备份恢复补齐本地源文件**：补齐本地 Python 源与海阔规则文件，并在重载配置前安全写回（`hiker/index.json` 最后落盘，校验相对路径），避免恢复后规则文件缺失；
- **直播横竖屏切换断流**：AVPlayer 在 `prepared/playing/paused/completed/stopped` 状态直接重设 `surfaceId` 并在新窗口继续渲染，不再 `stop/reset/重设 url` 掐断直播流；仅当系统拒绝就地切换时才退回重连兜底。

### 0.13.0

基线：`v0.12.0`（`38a68b8`）→ `0.13.0`，共 36 个提交。

**新增**

- **本地 PY 源与听视频**：配置地址支持导入本地 `.py` 文件并加入线路，补齐 Crypto / bs4 / `_lzma` / HOME 等运行时依赖与官方预编译 `libtorrent_napi.so` 打包，导入后先写入配置地址、加载后自动添加线路并打开线路切换；新增听视频独立后台音频播放与实况窗（与画中画互斥），起播前释放已占用的投屏 AVSession，避免 `6600101` 无法进入后台；
- **在线源更新提示**：在线源加载前联网检测订阅配置有无更新，有更新时由用户选择「直接加载」或「更新后加载」，检测失败静默沿用本地配置；
- **mpv 浏览本地文件**：播放中的 mpv 播放器新增「浏览」按钮（手动输入地址页同步提供入口），选取本地视频后复制到沙箱直接播放，仅保留最近 3 个临时文件；
- **全源解析强化**：补齐 `XBiubiu` 宿主类（14 站）、公共共享 dex jar 池（258 类）、`GuardSiteFallback` 多模板兜底与 `ctyl.jar` UTF8 常量池修复；固化 JVM stackmap 兼容策略与 `g_jvmGen` / owner/gen 代际防护；硬缺类 311 → 39 站（剩余 37 类为私有 jar / 本地凭据 / 加密 ext），42 条真实源 A/B 回归 38 一致、4 改善、0 回归。

**优化与修复**

- **播放与方向**：统一经 `OrientationManager` 应用方向（`AUTO_ROTATION_*`、同值先复位），修复设置-通用横竖屏切换偶发无效与横屏回不去竖屏；自动切集增加受控重解析（AVPlayer 400ms 新鲜解析，mpv 最多两次解析且第二次绕过预取，超时 20s→25s），减少必须手动点「重试」；手机端 mpv 改应用内路由并同步 XComponent 宽高，使拉伸 / 平铺 / 全屏生效并与 AVPlayer 体验对齐；
- **界面与交互**：首页横屏轮播按窗口高度限幅并改为居中三卡并排（中间主卡更大、两侧完整可见）；搜索页左右滑动切源联动顶部来源栏、跨源搜索统一顶部横向来源栏、图标选择弹窗显示当前图标；移除底部导航栏外层渐变蒙层灰暗带；直播横屏菜单底色对齐点播选集面板并支持三栏独立收缩、节目单切换自动定位当前节目；首页滚回顶部自动恢复顶部栏；
- **Cookie 持久化**：新增 `getPanCredentialsAsync` JVM 凭证回读通道；凭证桥双向同步并串行化（普通同步先 pull 后 push，用户主动保存/清除强制推送），禁止旧 Cookie 覆盖新 Cookie；全网盘 `Set-Cookie` 统一合并落盘并规范手动 Cookie 保存，日志仅输出长度与变化标记、不打印明文。
- **直播画面比例与居中**：系统内核按真实显示宽高比居中缩放（默认等比 / 拉伸 / 平铺裁剪），mpv 内核改用 DAR 计算画面层并同步 `keepaspect-window`，换台重置旧流尺寸；修复旧 surface 销毁回调误清 `mpvSurfaceAttached` 导致 `ohos-surface-size` 停止同步、画面偏心与比例错误；
- **普通页顶栏避让与备份裁剪日志**：Cookie 配置、备份还原、AList/WebDAV 网盘浏览、B站/网盘/UC TV 登录等 7 个页面按安全区 + 56vp 补齐顶部占位，修复顶栏遮挡正文；本地与 WebDAV 备份最多保留 20 个、超出删除最早文件的裁剪逻辑补充执行与失败原因日志。

### 0.12.0

基线：`v0.11.0`（`808bb6c`）→ `v0.12.0`，共 56 个提交。

**新增**

- **本地磁力引擎**：OHOS arm64 交叉编译 `libtorrent-rasterbar 2.0.11` + Boost 1.86.0 + OpenSSL 3.0.15，新增 `torrent_napi.cpp` 与 ArkTS 任务管理、任务页、「设置 → 磁力引擎」顶级标签页；支持任务持久化、本地 HTTP Range 边下边播与外部播放器直连、Tracker 每日自动更新与订阅源管理，进详情页前预解析元数据并按视频文件展示播放线路，国内网络适配（DHT/Tracker 增强、监听端口优先 51413、btmh v2）；仅作为本地 BT 协议解析与播放工具，不内置任何资源索引、搜索或推荐；
- **搜索页增强**：顶部展示规则内站点并支持按站分站加载，规则网关入口不计入结果与来源栏；新增关联度过滤与阈值设置、来源筛选修复、站点质量持久化与封面后补；通用支持海阔工具型搜索规则与磁力复制载荷；
- **首页推荐与线路切换**：首页推荐新增百度热搜与猫眼榜单，开关文案统一为「百度热搜」「猫眼榜单」「豆瓣推荐」「TMDB热门」，默认仅开启猫眼榜单、开关变化自动刷新；首页新增线路切换面板并对齐设置页；
- **HarmonyOS 7 UI/UX 规范化改造**：按 P0/P1/P2 重组设置页标签并随内容切换居中、统一分组标题与弹幕开关样式；修复深色品牌色对比度并补齐无障碍与标签居中；统一 AVPlayer / mpv 顶部信息栏样式与空间避让，未锁屏时锁屏按钮随播控显隐；
- **海阔规则与生态**：对齐官方 8.83 P0/P1/P2 规格并修复云享4K 多线路，修复电影先生详情链路并内置聚合直播接入直播列表，新增独立听书播放器；适配磁力君.简等现代 JS 规则与 `LoadNiMa` 宿主纯 Java 替身；兼容 MINO 小程序式规则与咕噜咕噜云口令（首页/分类/搜索/详情/播放全链路）。

**优化**

- **网盘与播放**：`PanBoostProxy` 上游限流时自适应降并发并逐步恢复、集成 UDF/ISO 蓝光原盘解析自动提取 M2TS 并转 TS 播放；播放令牌换链增加 singleflight 并发去重；mpv 编解码探测失败时定向放宽 lavf 探测窗口并自动重试一次；
- **工程与验证**：新增 HAP 产物级符号断言与海阔离线回归校验；云口令测试表校准为仅本地测试口径；
- **直播页改版**（配色沿用现有深/浅主题）：竖屏改为顶栏频道信息 + 投屏/信息，16:9 播放区悬浮控件（画面比例、全屏、播放/暂停、截图、设置）5 秒无操作自动隐藏、单击画面切换显隐，分组/频道/节目/线路四段标签，频道列表展示台标与 EPG 当前节目/结束时间，EPG 接入 51zmt（DIYP 接口，额度用尽自动切 XMLTV 整包兜底），支持节目单、线路切换与直播设置/信息弹窗；横屏改为全屏悬浮控制层（左上频道名、右上投屏、左侧频道列表与退出全屏、中央播放暂停、右侧旋转锁与截图、左下线路、右下画面比例与设置），同样自动隐藏，频道菜单为分组/频道/节目三栏联动，锁定后仅保留解锁按钮；与点播一致，返回桌面自动进入系统画中画（PiP）并持续播放，返回应用自动收起小窗；状态栏透明并按方向切换图标颜色。

**修复**

- **磁力链路**：恢复完整 HTTP Range 区间流式响应，修复边下边播响应超时与缓存灌满、多文件种子流偏移、连接线程即时退出、元数据解析失败自动移除任务与任务卡片刷新、详情扩展信息与封面匹配；复制磁力链条目归一化为单条「磁力播放 / 复制」，跳过磁力多字幕默认选中；
- **搜索与播放**：修复来源筛选点击无响应、结果封面后补不生效；修复网盘源本机代理长播放地址被误判为非法直链、mpv 独立进程后台停播兜底与 AVPlayer 起播状态判断；
- **海阔兼容**：修复小程序式规则存储默认值、EC 私钥参数、gzip 请求、超长按钮动作与数值型 `extra` 的 `.0` 后缀（分类列表进入详情失败）；补齐咕噜咕噜所需的 Java 互操作（`Deflater`/`Inflater`、`BigInteger`、UTF-8、HTTP body 缓存与 keep-alive）、详情逐集预解析超时与电影多线路按钮解析、`@rule=` 播放解析为空、`lazyRule` 冷启动 10s 超时与播放直链尾部 `@` 后缀清洗；
- **直播页横竖屏**：修复横竖屏切换后画面丢失、竖屏偶发无画面与横屏画面未居中（Surface 重建后重新绑定播放器，mpv 渲染区域按 `XComponent` 实际尺寸同步）。

### 0.11.0

基线：`v0.10.1` → `v0.11.0`，共 123 个提交。

**新增**

- **海阔（Hiker）规则引擎正式支持**：在宿主 JVM 内嵌 Rhino 安全沙箱（类白名单、指令预算可配置、默认 600M、规则脚本默认超时 20s）中执行海阔规则，按官方手册补齐 100 项 API 覆盖矩阵（JS API、网页桥、链接路由、协议/页面/模块、存储与虚拟文件、加密编码、网络与 Cookie Jar、规则流程与结果 API、结果列表动态变更）；输出 TVBox 标准 JSON（home/category/search/detail/player）；配置地址新增「源类型」选择（自动识别/TVBox/猫源/海阔），海阔规则作为独立线路（`hiker:<key>`）加载与切换，首页源菜单可直接切换海阔线路，运行环境标签区分「JVM · 海阔」；
- **云口令与规则导入**：支持 `云6oooole/xxxxxx/<id>` 与 `云5oooole/<id>`（cmd.im）云口令（含两行式，自动忽略小程序说明行）、`hiker:<key>`、`￥home_rule`、规则 JSON、hkzip 等 17 类导入协议与规则合集（8 种包装形态），配置地址支持批量导入并自动去重；仅保留视频/音频类规则写入线路，带直播特征的 `type=all/other` 规则自动归入直播列表，其它非视频类导入时明确提示并跳过；
- **规则内 UI 分类与筛选**：通用提取海阔规则内的 UI 分类与下拉筛选按钮并接入 TVBox filters，顶栏「分类」伪分类自动下钻为真实分类（河豚4K、咸鱼影视等），支持子页筛选与分页；详情支持多线路分组；分类解析隐藏小说/漫画/图片/文章等非音视频类，保留视频、直播与听书/音频（可继续解析播放）；小程序式子页目录（如红果短剧听书 `hiker://page/audio` → `hiker://page/aplay`）自动提升为标准选集，播放时执行子页脚本取真实音频直链；
- **冷启动内存压力提醒**：在 JVM 与 mpv 加载前检查系统可用内存（优先 native 读取 `/proc/meminfo`，`sysinfo` 兜底），压力高时提前弹出「内存不足提醒」（「应用可用内存过低，可能导致闪退，建议清理内存后再次打开。」「若已发生闪退，请清理后台应用后再次运行。」），用户点击「知道了」后才继续启动；读取失败 fail-open 不误报，不新增权限；
- **受控 Java 兼容层（Packages/java）**：支持大字节句柄、流式 HTTP、AES-CTR/GCM/CBC/ECB、RSA、受控文件读写、GZIP、`java.nio.file` 等，恢复依赖这些能力的海阔规则播放地址解析（红果剧场 / 红果短剧等），受控媒体流式下载落盘上限 200MB；
- **设置与首页体验**：设置线路切换改为类型 TAB 并支持搜索过滤；赞助二维码支持点击全屏放大、再点收回；本地与 WebDAV 备份仅保留最近 20 个文件；首页豆瓣推荐点击直接进入跨源搜索。

**优化**

- **全源检测性能**：并发按机型性能分级（高配手机 12、高配平板/2in1 14、中配 8、低配 4，封顶 14），`csp_`/`py` 长尾源拆分到第二轮隔离，第一轮完成即可使用并落盘最快源；同源分类补测预算收紧（普通源 6s、py 源 12s）；
- **海阔规则性能与兼容**：沙箱指令上限提高并可配置；统一 URL 分发归一化与 ES2019 语法兼容；补齐 `$.log`/`.b64`/`.select`、`globalMap0`、页面标识与全角规则、自定义 DNS 等能力；
- **海阔线路体验**：切换海阔线路时首页立即清旧数据并显示加载状态；重启后配置地址显示当前海阔规则 key，后台订阅刷新不再覆盖海阔独立线路；
- **双播放器锁屏体验**：锁屏后锁屏按钮 5 秒自动隐藏，再次点击屏幕仅重新显示解锁按钮并重新计时，点击解锁后恢复原有控制栏；
- **mpv 超大选集列表**：改为落盘传递，避免 Want parcel 超限导致播放页无法启动。

**修复**

- **内存检查与原生加载串行**：新增启动内存门，EntryAbility 冷启动即关闭，检查通过或告警确认后才打开，JvmBoot 所有入口在加载 mpv 与 JVM 前等待；`sysinfo` 兜底阈值由 0.08 调至 0.05，修复正常态误报；
- **海阔解析与播放链路**：修复详情为空（沙箱预算不足）、选集被误判为控件、`hiker://page` 子页详情、分类查找错位、播放地址归一化与 `.html` 网页回落拒绝、播放解析失败误回退原始 `@lazyRule`、富文本标题 HTML 泄漏（疯狂影视选集）、河豚4K 动态 eval 播放失败、票根（MINO）失效自动刷新详情并重试、275听书 HTTPS 握手（内置 OISTE/TuringSign 根 CA）、红果短剧/剧场解析与播放（受控媒体流式下载落盘与 AES-CTR 原地解密）；
- **海阔线路与分类**：红果短剧按影视布局识别为视频不再误判非视频类；红果剧场过滤「清除缓存」等伪分类与功能按钮；删除线路后列表即时刷新；海阔线路首页展示规则自身数据不套用豆瓣热门；修复线路切换弹窗派生 getter 闪退、重启后配置地址显示异常；
- **其他**：首页运行环境标识区分海阔 JVM/Rhino 环境；支持 `hiker://empty?s=` 详情入口；修复 275听书分类与 `MY_PAGE` 注入、选集播放 ID 含 `$` 被截断等兼容问题。

### 0.10.1

基线：`v0.10.0` → HEAD，共 14 个提交及本版界面/交互调整。

**新增**

- **网盘并发加速**：新增 `PanBoostProxy`（127.0.0.1:9981，`BOOST_CONCURRENCY=4`、2MiB 分块 Range 并发预取 + 顺序输出缓存 + 首块前失败回退单连接），可在 `:mpv` 独立进程加载；`MpvPlayerPage` 对支持 Range 的网盘 CDN 直链启用并发代理，`LocalProxyServer /pan?id=` 同步接入 `streamPanRange()`；设置页新增「网盘并发加速」默认开启。真机夸克原画实测单连接约 1.06–1.11 MB/s，4 路约 2.62–3.64 MB/s（2.5–3.3x，6/8 路反而下降）；
- **配置线路管理**：新增 `ConfigLineStore`（`config_lines_v1` / `config_line_scan_records_v1`，兼容旧 `config_history` 与 `config_history_names`），线路仅保存 `url/name` 并自动去重；配置地址时弹窗为单仓/多仓逐条命名，每条线路独立保存检测结果，切换时无记录直接检测、有记录提示上次检测时间并让用户选择「不检测」回放历史或「重新检测」清记录重检（超过 3 天追加建议）；设置页支持编辑线路名称，首页源列表按耗时排序显示；
- **双播放器屏幕左右滑动快进快退**：`MpvPlayerPage` 补齐水平滑动 seek（`panAxis: 'h'` 锁定、整屏宽度映射全片时长、实时目标时间 HUD 与进度预览，手势组改 `GestureMode.Parallel`）；`PlayerPage` 加固长按 2x 与滑动互斥；两页滑动结束 300ms 内忽略单击，避免误触控制栏；
- **双播放器竖屏入口与截图体验**：竖屏底部均增加「音效」「信息」按钮；mpv 播放信息面板增加画面截图、含字幕截图与最近截图预览；截图改为通过系统授权弹窗写入用户可见相册，成功后删除私有沙箱副本，取消则保留应用内查看；
- **统一播放地址规范化**：新增 `PlaybackUrlResolver`，统一识别网盘 base64 JSON 播放令牌并按 `providerId` 换取真实 HTTP(S) 直链（夸克/UC 优先 `rich_text/preview`，回退 `video/preview` 与已登录 Cookie `/file/download`）；原始令牌上限 32768、兼容无顶层 `providerId` 与嵌套令牌，扩展阿里/百度/115/光鸭/我盘 CDN 与 provider 别名，接入 `SourceViewModel`、`MpvPlayerPage`、`PlayerPage`、`PanResolver`、`VideoParseRuler`、详情下载与投屏元数据；
- **统一源站请求策略阶段 1**：新增 `SourceNetPolicy.ets` 作为镜像配置与主机级熔断的唯一控制面（镜像主机连续失败 3 次熔断 120s、源站主机仅观测不阻断、检测期状态与诊断摘要）；`HttpUtil.ets` 委托策略层并保留同名导出；新增可选 `mirror_race_for_all` 开关（默认关闭）。

**优化**

- **mpv 硬解与起播调优**：硬解后端由 `auto-safe` 改为鸿蒙原生 `ohcodec`（与系统 AVPlayer 共用解码器），新增 `mpv_hwdec_manual` 避免旧版误判自动关闭硬解；引入 `configDir + mpv.conf` 起播调优与 `verifyTuning` 自愈（13 项回读）、字幕样式预设与缓冲遮罩去抖；缓存预读 v2 将 `demuxer-max-bytes` 64MiB→256MiB、`demuxer-readahead-secs` 6→20、新增 `demuxer-hysteresis-secs=20` 与 `cache-pause-wait=2`，4K 原画首帧从约 8 秒降至约 3.3 秒；
- **源解析 P0**：首页豆瓣推荐缓存新鲜时跳过无效的源 `homeVideoContent` 二次请求；全源检测分类兜底预算收紧，慢源超时熔断持久化到 `source_scan_cooldown_v1`；HTTP 增加 ASCII URL 编码快路径、GitHub 镜像竞速与脚本/引擎下载短超时不重试，详情页与嗅探改用 5s 短超时；自动解析前 3 个解析接口改为并发竞速；
- **源解析 P1**：`DataCache` 磁盘索引延迟合并落盘（1.5s debounce / 16 次强制写）、单条上限 512KB、90s detail 短 TTL 与 stale-while-revalidate 后台刷新；`JsSpider` 按完整 URL 指纹缓存引擎/站点/ESM 脚本；`CspSpider` 按 jarHash 共享解压目录并串行解压，`JvmSpider` 换配置保留 `guardWarmed`；`qjs_napi` DNS single-flight（跟随者 2.5s 上限）、TLS 握手超时收紧与会话复用；搜索与全源检测按引擎权重和历史耗时排序，重引擎源占 2 槽；
- **详情页与首页布局**：播放/搜索/下载按钮移至评分之下、团队之上，隐藏家长指导；播放线路调整到相似作品上方；首页卡片与轮播剧名改为单行居中滚动显示，与历史记录保持一致。

**修复**

- **Release 构建与运行态**：保留全部自编译 NAPI 导出名（`obfuscation-rules.txt` 同时 `-keep-global-name` / `-keep-property-name`），`CatVodNodeRuntime` 改默认导入，补齐 `libdexvm_bridge.so` 到 `entry/libs/arm64-v8a/` 并在 CMake 配置期自动同步，修复 Release 包 Node/Python/JVM 全运行态失效与 `csp_*Guard` 源检测失败；
- **mpv 播放链路**：改用 `change-list http-header-fields set` 绕开 `Media.httpHeaders` 的 `%n%` 编码缺陷，修复带 `Authorization`/`Cookie` 请求头播放失败；`PlayerErrorUtil` 将 `GL_OUT_OF_MEMORY` / OpenGL error 纳入瞬时错误自动重试一次；扩展硬解错误识别与解码器/容器诊断日志；
- **mpv 小窗关闭后台残留音频**：`PiPState.STOPPED` 区分 `panelActionDelete` / `dragDelete`（旧系统 `reason='0'` 用主动停止标记兜底）与 `panelActionRestore`，用户关闭小窗时主动停止播放、关闭 `autoStart` 并结束 `:mpv` Ability，不再 300ms 后重建 PiP，避免长时任务残留后台活动页与音频；
- **mpv 起播加载图标**：5 秒 warmup 抑制仅限已出画面后的二次缓冲，首帧出现前（含解析与 `open` 阶段）持续显示加载图标；
- **AVPlayer 失败页「用 mpv 播放」**：手动点击强制绕过 `mpvFallbackTried` 去重标记，解析失败时仍可将原始 `epUrl` 交给 mpv 侧再解析，修复按钮点击无效；
- **播放截图与网盘令牌**：`screenshot-to-file` 改 200ms 轮询等待 4K PNG 编码完成并加首帧前裁切截图守卫；统一解析网盘 base64 播放令牌并拦截超长伪直链，避免 mpv `Filename too long`。

### 0.10.0

基线：`v0.9.0` → HEAD，共 44 个提交。

**新增**

- **内嵌 CPython 3.12 运行时**：随包分发 ARM64 CPython 3.12.15、`libpython_napi.so` 桥接、`requests` 与最小 `base.spider.Spider` 兼容基类，支持 TVBox `.py` 源（首页/分类/详情/搜索/播放）按需懒加载；脚本本地缓存复用，py 源检测超时由 15s 提到 75s；launcher 一次性初始化瘦身、结果改走全局变量直读、独立 globals 隔离、native 3 路有界并发池与源级 `KeyedMutex`（同源串行、跨源并发）；首页按当前源准确显示 `Python` 标签；
- **运行模式与诊断**：首次启动与「设置 → 通用」新增 Node.js 运行模式选择（JIT / 无 JIT），「关于 → 诊断」展示并导出 JVM / Node.js / CPython 模式与状态；清除数据-运行模式纳入 `node_run_mode`；
- **运行时性能**：猫源 Node 启用 V8 JIT（去掉 `--jitless`），`NODE_ENV` 改 `production` 减少请求日志 I/O，探活由固定 500ms 轮询改指数退避；JVM `methodID` 改线程安全缓存；
- **GitHub 镜像加速与网络代理**：ArkTS 层 GitHub 下载改为代理优先、失败回落直连（`HttpUtil.downloadCandidates()`，默认 `gh-proxy.com` / `gitproxy.click`）；猫源 spider 内部 GitHub 请求经 `preload` 拦截接入镜像，带认证头请求保持直连；设置页「网络代理」独立成栏，支持并发测速 31 个内置节点并自动写入最快的 5 个；
- **源内容两级缓存与强制刷新**：`DataCache` 内存 LRU（64 条 / 4 MiB）+ 磁盘（300 条 / 16 MiB），P0/P1/P2 分级淘汰、配置版本哈希失效、检测绕过写入；设置页可调容量档位与清除内容缓存，引擎诊断显示命中/淘汰统计；首页搜索后新增强制刷新按钮，顶部长下滑清当前页缓存重取；
- **全源检测耗时与切源面板**：耗时落盘 `source_scan_cost_ms_v1` 并在首页源列表按快慢排序、1 秒内绿/超 1 秒红分色显示；切源由 `bindMenu` 改为 Half-modal 半模态面板，支持源名搜索与长列表滚动；
- **播放器能力全面补齐**：默认播放器改为 **mpv 内核**（系统 AVPlayer 保留为兼容备选）；mpv 补齐失败一键回退系统内核、长按临时 2x 倍速、投屏状态同步、独立音效（5 段 EQ / `equalizer` + `dynaudnorm`）、音画与字幕延迟微调、播放信息、截图（保留最近 5 张）、A-B 循环、循环/随机与 mpv 硬解开关；AVPlayer 同步补齐独立音效（`setLoudnessGain` 预设与 -24~+12dB 滑杆）、播放信息、A-B 循环与循环/随机，新增入口仅横屏显示；
- **内嵌音轨/字幕**：两个播放器统一支持影片内嵌音轨与字幕的解析、选中态展示与手动切换，统一中文语言命名与字幕显示总开关，菜单统一为全宽 pill 样式；
- **历史与收藏**：支持长按/左滑选中删除与清空二次确认；两个播放器失败页「重试」后新增「搜索」按钮；
- **文档与工程规范**：新增权威交接手册 `HANDOFF.md`、开发经验 `docs/DEV-EXPERIENCE.md` 与 `AGENTS.md`，固化提交规范与发布流程。

**优化**

- **Node.js / JVM 运行时**：猫源 Node 启用 V8 JIT（去掉 `--jitless`），`NODE_ENV` 改 `production` 减少请求日志 I/O，探活由固定 500ms 轮询改指数退避；JVM `call/callJar` 的 `methodID` 改线程安全缓存；
- **CPython 并发与冷启动**：launcher 一次性 boot 瘦身、结果改走 `__main__.__py_result` 全局变量直读（省去每次约 10 次文件 IO）、独立 globals 隔离命名空间、native 3 路有界并发池 + 源级 `KeyedMutex`（同源串行、跨源并发）；py 脚本落盘缓存复用，检测超时由 15s 提到 75s；
- **缓存与组件去重**：两级缓存使首页首屏加载从约 1.1s 降到 8ms；抽取公共 `OrientationToggle` 组件统一两个播放页方向按钮；`BackupService` 还原复用 `readLocalBackup` 减少重复读逻辑。

**修复**

- **安全与并发审查**：UC 网盘授权码与 `refresh_token` 接口由明文 HTTP 切为 HTTPS；本地代理 `/pan?id=` 改 128-bit 加密随机并增加 `Origin` / `Sec-Fetch-Site` 来源校验、移除 CORS 头；`ApiConfig.withSpider()` 同步递增在途计数消除 drain 微任务竞态；`Database.getStore()` 改 single-flight 并补迁移日志；`BackupService` 循环校验读写字节数处理短写/短读、容错非法 `%` 编码；`FloatPlayerPage` 清理 `pipWatchTimer`；抽取公共 `OrientationToggle` 组件；
- **播放器弹窗与图标**：修复弹窗点击穿透进度条、横屏菜单无法点击与点空白无法关闭，面板获得焦点并禁用底层进度条；播放信息面板改为递归每秒自动刷新，关闭/互斥切换/销毁时通过序号终止；横竖屏按钮图标按 HarmonyOS Symbol 规范修正（`auto_mode` → `screen_rotation_1`，横屏改 `rectangle_portrait` 旋转 90°）；统一横屏选集侧栏底色；
- **mpv 稳定性与体验**：补齐权限范围与 `audioPlayback` 后台模式，修复 `volumeChange` 监听器泄漏、封面 `PixelMap` 内存累积、裁剪截图内存/CPU 峰值、手动 URL 清空旧请求头、重试锁竞态、轨道刷新抖动、投屏重复下发与错误态播放标志；硬解异常自动落软解重试一次；本地文件错误中文映射；
- **AVPlayer 播放信息**：修复 `setPlaybackRange` 播放中调用非法状态（先 pause 再设区间）与 `MD_KEY_FRAME_RATE` 帧率单位（/100）；
- **导航、切源与任务卡片**：修复设置页点击主页偶发无反应（返回栈预检 + `replaceUrl` 兜底）、后台出现两个同名「鸿视」任务卡片（`removeMissionAfterTerminate` + 独立 label）、缓存切源串源与 Swiper 回弹导致分类未复位（请求校验 + Swiper 状态机 + UI key 重建三层防护）；
- **源解析与运行环境**：修复豆瓣源 `csp_NewDouBanGuard` 首页筛选参数透传失效（重编 `SpiderRunner.class`）；修复 py 升级后旧 `site-packages.zip` 缓存导致加载失败（改 SHA256 stamp 校验）；修复首页运行环境标签未显示 Python；
- **历史与收藏手势**：`NetworkImage` 加 `.draggable(false)` 避免图片拖拽拦截手势，`ForEach` key 加入选中位，长按/左滑改用 `PanGesture` 替代受速度阈值限制的 `SwipeGesture`；
- **详情页**：详情加载失败改为停留错误态，不再自动跳转聚合搜索，提供「重试」「跨源搜索」与返回入口。

### 0.9.0

**新增**

- 应用图标库：内置多款图标（蓝底/白底/悬浮/ios 等配色），通过 `alternateIcons` 在运行时切换桌面图标并同步应用内图标，默认「白底·暖金」；低版本系统自动降级为仅应用内切换。图标由 `hongshi-icons-all.html` 内联 SVG 经 resvg-js 精确渲染，保证与源图一致。
- 开机闪屏动画：新增 `SplashOverlay`，Progress Ring 逐段画出光环，图标与「鸿视」文字共用同一时间源严格同步放大淡入（图标放大完即圆环画满）；背景/圆环/文字按深浅主题各用一套配色、图标本身颜色不变，整体约 2.7 秒。
- 猫源 Node 整包运行时：新增 `CatVodNodeRuntime` / `CatVodNodeSpider`，支持以 `.js.md5` 结尾的订阅地址，内嵌 Node 服务映射首页/分类/详情/搜索/播放，并在切换配置时保持与网盘凭证同步。
- 运行模式切换：设置 → 通用新增「运行模式」选择（JIT / 解释模式），选择后自动重启生效，并提示闪退时重进选择解释模式；新增预期重启标记，区分主动重启与 JIT 闪退。
- 清除数据按类别选择：设置 → 通用「清除缓存」改为勾选式对话框，订阅配置、运行模式、其他偏好、观看历史、收藏、应用文件、应用缓存各自独立，按 key 精确切分、勾哪个清哪个；仅清历史/收藏/文件/缓存不重启。
- 详情页与影片信息：刮削后替换高清海报；新增相册图片放大查看（缩放/滑动/自适应屏幕/点空白返回）；演员与制作方点击可查看 TMDB 详情（请求失败降级本地信息），演员代表作转为链接可直接进入搜索。
- 加固源准入识别：识别 FishGuard 加固源的 `hostAdmission:pending` 占位响应，不再把「分类为空、搜索无结果」的占位 JSON 误判为解析成功，诊断与检测口径统一。

**修复**

- 稳定性：新增配置切换排空与 spider 调用互斥（key 锁），修复猫源↔TVBox 切换时 native 调用与配置销毁交错导致的 SIGSEGV 闪退；Guard 预热改为 single-flight，修复多源并发共享 jar 时的预热竞态闪退。
- 运行环境就绪：JVM 启动改为 single-flight 并带超时等待，冷启动/重进时等待 JVM 就绪再取数，避免首轮请求失败或首页无限挂起；给出明确的加载等待提示，避免误以为数据加载失败。
- 主题配色：更换图标后浅色/深色主题颜色 token 失效、文字变黑的问题；闪屏背景与主页主题不一致（启动瞬间 AppStorage 滞后）。
- 闪屏细节：多余三角形、重复显示暖金全屏、圆环被图标压盖、圆环阴影浅蓝方框、圆环先画完图标后放大不同步、图标下方多余圆形底、图标选择弹窗标题与图标空隙过大及图标未水平居中。
- 图片清晰度：列表缩略图与详情大图分离解码上限与缓存 key，避免低清图污染高清大图；大图选图按设备断点优先竖版海报/横版背景，修复高清海报不清晰、详情页刮削后未替换的问题。

### 0.8.0

- 启动与 JVM：去掉机型黑名单，改为运行时探测后优先 JIT；首次启动弹窗让用户选择运行模式（推荐 JIT），只有启动成功才落盘，失败或闪退下次仍可选择；保留自动检测代码但默认不执行。不支持 JIT 的设备不再闪退：native 启动 fatal 守卫、非启动线程信号转发、30 秒看门狗、pending 标记与解释模式自动回落；审查修复启动状态机、落盘校验与日志异常。
- Java 源解析：dex2jar 改为 Go 原生（`GOOS=openharmony`）转换，增加耗时日志与 180 秒超时；Guard jar 转换前清空派生缓存目录，避免残留导致源检测全部失败；探测 RWX 不可用时禁用 JIT 仅走 `-Xint`。首次安装无本地配置时跳过 mpv/JVM 原生启动，避免部分机型启动闪退。
- mpv 播放器：新增与 AVPlayer 同款投屏按钮（AVCastPicker，支持 DLNA / Cast+）；右侧上下滑调系统音量、左侧上下滑调窗口亮度，带 HUD 提示；封面缓存改异步解码避免阻塞首帧；播放地址解析加 8 秒硬超时并显示缓冲态；弹幕定时器按需启停，暂停/无弹幕不再 60Hz 空转；弹幕偏好并发读取、历史剧集 JSON 缓存与 surface size 防抖，改善解析/加载/播放流畅度。
- 界面与设置：应用图标恢复深色高对比底色并加「鸿视」品牌字标，闪屏图标主体放大到画布 84% 并按屏幕等比显示；取消底部 Tab 导航栏滚动自动隐藏，底栏常驻；设置页 37 个按钮统一样式，弹幕接口地址/本地弹幕文件行左右对齐，本地弹幕按钮改为行内紧凑按钮；运行模式选择弹窗改不透明卡片，避免背景加载图标透出遮挡按钮。
- 影片信息与搜索：影片信息源网络检测增加进度弹窗（逐个地址更新完成数与结果，结束再汇总）；doubaninfo / TMDB / OMDb / Bangumi Key 保存前实测校验，不可用则保留弹窗提示；Bangumi 多镜像并发竞速、6 秒短超时、失败冷却与负缓存，缓解网络抖动；剧集分页显示并按当前页行数算满高，进入详情加载播放记录定位续播集数并高亮；影片信息获取与弹幕自动匹配默认关闭。
- 合规与文档：同步版权声明、第三方许可与 libffi 许可文本；新增 JVM 启动守卫、性能审查与本次发布的说明文档。

### 0.7.0

- 界面与交互：全量接入 Navigation / PageNav 自绘顶栏与 bindSheet 统一 BottomSheet，设置、备份、播放器、直播弹窗样式统一；长列表改 LazyForEach。按 HarmonyOS 7 沉浸光感重做顶栏/底栏/材质，液态玻璃总开关与强度真正生效，底部胶囊加入按压回弹；修复普通页顶栏滚动自动隐藏与回弹误恢复；图标重新设计并统一桌面、应用内、闪屏三处同源。
- 播放器：统一 AVPlayer / mpv 弹出界面与横竖屏侧栏，进度条、选集、倍速、字幕、片头片尾、续播全部 BottomSheet 化；修复 mpv 横屏选集、拖动进度、错误闪现、PiP 比例与反复进入、网速显示；播放进度与历史写入重构为子组件加节流；按剧名跨源记忆剧集与播放进度；预告片改为内置播放器播放。
- 直播：直播页内嵌 mpv 内核并跟随系统默认播放器设置；AVPlayer 解析/缓存失败自动切换到 mpv；无扩展名直播地址补 .m3u8 提示。
- 封面与转场：mpv 起播前显示封面并使用磁盘缓存同步解码，避免黑闪；历史/收藏缺封面自动补全并按名称搜索兜底；两个播放器加入封面淡入淡出转场，mpv 启动页去图标改深色影院背景；控制栏改沉浸渐变全宽铺满，重播按钮恢复中性态。
- 详情页与影片信息：全屏详情页重构；doubaninfo / TMDB 富元数据与 7 天落盘缓存，补充 IMDb 评分；新增 Bangumi 资料源，移除 apizero / Fanart.tv / TVMaze；扩展信息增加总开关与各数据源独立开关；详情页新增下载按钮与聚合搜索来源筛选。
- 搜索与稳定性：多线程搜索按机型自动定并发并保持全量搜索；md5 / sha1 / sha256 改 native mbedtls 本地计算；修复多轮搜索越搜越慢；完成全面代码审查 P0/P1/P2 修复（QuickJS 跨线程桥、worker 异常兜底、同 handle 并发锁、JVM 日志轮转、规则原子写、引擎自愈入口）。
- 数据与网盘：备份还原独立分页，支持多版本时间戳备份、WebDAV / 本地导出导入与退出自动备份；支持导入本地配置文件与 ZIP 本地包；网盘凭证配置统一，新增光鸭云盘、联通云盘与 115 / UC TV Token 能力；通用设置新增「清除缓存与数据」。
- 版本说明：全部版本更新内容打包进 App；版本升级后首次启动弹出当前版本说明；「设置 → 关于 → 查看更新说明」一次查看所有版本。

### 0.6.0

- 本地配置与本地包：支持导入本地配置文件与 ZIP 本地包，兼容多种目录结构、前导空格、`listFileSync` 绝对路径与绝对沙箱路径；按内容识别 JSON，修复 `本地仓.txt` 被当纯文本导致 0 个源；支持带 `//` 注释的配置与直播相对路径改写；切换线路显示名称并支持删除。
- 播放器与 mpv：修复 mpv 点击播放无反应、重复启动、PiP 画面比例/尺寸/无画面、横屏安全区与系统栏、播放错误闪现与瞬时错误误报；点击播放立即拉起 mpv，相同参数合并并防抖；缓存提示移到播放器中央并加加载图标；默认播放速度同步读取并传入系统/mpv 播放器。
- 弹幕：弹幕外推按视频播放倍速计算，修复 2x 下抖动；修复 mpv 首次加载竞态导致弹幕不加载。
- 片头片尾：改为分秒数字调整并自动落盘，稳定跳转与配置加载竞态；暂停后不自动拉起 PiP；横屏弹窗居中并适配主题。
- 下载与聚合：详情页新增下载按钮，优先调用 OneDM，支持批量地址与文件名；下载范围/解析进度改用主题化遮罩并拦截返回；聚合搜索改为左侧来源筛选 + 右侧结果。
- 多设备自适应：按 HarmonyOS 7 官方规范改造首页/搜索/收藏/历史/详情/播放器的 GridRow/GridCol 与纵向断点，监听窗口尺寸与密度变化并避让安全区；2in1 设备形态声明；恢复首页三栏分区与通栏 Banner。
- 网盘能力：新增光鸭云盘、联通云盘 Cookie 配置与直链解析；重写 115 分享链接解析；UC 增加 TV Token 手动配置、扫码自动获取与过期自动刷新；全部网盘凭证同步到 T4 后端与内嵌 JVM 文件凭证，UC TV Token 一并桥接。
- 设置：通用设置新增「清除缓存与数据」，一键清理配置、数据库、文件与缓存并重启恢复初始状态。
- 图标与合规：重新设计应用图标（深海蓝青渐变 + 玻璃光环播放键）；补全版权声明、修改说明、第三方许可正文与自研边界，移除许可不明的 `libwexproxy.so`。

### 0.5.0

- 播放器：统一使用系统画中画，退桌面继续播放、回应用恢复；修复 mpv PiP 画面比例与反复进入 PiP 失效；新增中央悬浮播控、锁屏、三态横竖屏切换、默认播放速度、片头片尾跳过（支持自定义秒数 / mm:ss）。
- 弹幕：新增完整弹幕功能，支持用户自配 API、本地 XML / JSON 弹幕文件、B站 XML 与 dandanplay / danmu_api 兼容接口；播放页增加弹幕开关；设置中可配置字号（数字 12-72）、透明度、速度、显示区域、随机颜色；弹幕改为 60fps 渲染，增加文本宽度缓存、轨道防重叠与溢出丢弃。
- 字幕：两个播放器支持在线搜索与本地字幕，接入 TheSubtitleDB 免 key、字幕共享计划索引与 gh-proxy 加速；自动匹配已下载字幕并直接加载，完善 AVPlayer 外挂字幕轨选择与诊断日志。
- 设置：播放相关设置独立为「播放」分页并分类；新增系统音效开关；备份还原独立为「备份」页，支持多版本时间戳备份、WebDAV / 本地导出导入、退出自动备份、恢复后重载配置并触发源检测；设置页左右滑动切换，底部导航材质生效。
- 检查更新：关于页新增轻启检查更新按钮；商店应用未上架时回退打开 GitHub 发布页并提示原因。
- 历史与收藏：收藏 / 历史封面缺失时自动补全，并避免保存进度时覆盖已有封面。

### 0.2.0

- HarmonyOS 7 液态玻璃：接入沉浸材质场景映射、顶部玻璃栏与材质强度设置；栏体随滚动自动隐藏，下滑显示，并修复遮挡横幅正文。
- 播放器：接入 `mpv-arkts` 可选内核，可在设置中切换 AVPlayer / mpv；控件对齐 AVPlayer，修复 `mpv_create` 失败、ability 复用参数刷新、详情页直接启动与切集标题更新。
- 历史续播：记录源地址、集数与播放进度，点击历史直接续播；按当前默认播放器启动，跨 AVPlayer / mpv 不再出现黑色桥接页。
- 网盘能力：扩展播放结果契约，支持清晰度 / 线路 / 字幕 / 续播字段；播放失败可自动切换网盘线路。
- 新增 AList v3 与 WebDAV 目录浏览，可直接播放网盘视频；本地代理支持请求头注入与 Range 透传。
- AList / WebDAV 配置并入「Cookie 配置」，与其他网盘凭证样式统一，输入框改为紧凑单行。
- 配置订阅：支持多仓 / 变体源（`urls`、`storeHouse`、数组、纯文本列表与图片封装 JSON）。
- 底部导航按 `legado-harmony` 悬浮胶囊规范重做并水平居中。

### 0.1.0

- 首个鸿视版本：支持 JSON/XML、JS、drpy、csp_* jar / Guard 等多种订阅源。
- 内嵌 JVM + 运行时 dex2jar，补上 TVBox 生态 Java 源解析链路。
- JS 引擎改为 native QuickJS，修复 WebView 白屏与异步脚本失败。
- 新增全源检测、逐源诊断、诊断导出与 JVM Spider 诊断入口。
- 首页 / 直播 / 播放 / 设置界面按 HarmonyOS 7 规范重构，支持横竖屏与折叠屏。

## License

本项目采用 [Apache License 2.0](LICENSE)，基于 [yuppiesnotzhuhao/TvBoxHarmony](https://github.com/yuppiesnotzhuhao/TvBoxHarmony)（Apache-2.0，基线 `3914aae`）。

内置 / 随包的第三方组件及其许可：

| 组件 | 许可 | 版权 |
|---|---|---|
| dexvm（tachibana-shin/dexvm，fork 修改） | Apache-2.0 | © tachibana-shin |
| QuickJS（quickjs-ng） | MIT | © Fabrice Bellard 等 |
| mbedTLS 3.6.4 | Apache-2.0 | © Arm Limited |
| OpenJDK JRE（17.0.19，含 Zero VM 补丁 / HotSpot） | GPL-2.0 + Classpath Exception | © Oracle / OpenJDK 贡献者 |
| ohos-zero 补丁（OpenJDK Zero 解释器适配） | Apache-2.0 | © ohos_netbeans 项目贡献者 |
| libffi 3.4.8 | MIT | © 1996-2024 Anthony Green, Red Hat, Inc. and others |
| javajive（纯 Go dex2jar 实现） | MIT | © 2026 VillanCh |
| Go runtime（ohos_golang_go，GOOS=openharmony） | BSD-3-Clause | © 2009 The Go Authors |
| mpv-arkts（`@mpv-ohos/mpv-arkts`，可选依赖） | MIT | © 2026 ErBW_s |
| Node.js 运行时（`@fellow99/node-runtime`，`libnode.so`，仅猫源按需启动） | MIT | © Node.js contributors |
| `@fellow99/node-bridge`（NAPI 引导/宿主桥） | MIT | © 2026 fellow99 |
| libtorrent-rasterbar 2.0.11（磁力引擎 BT 会话 / DHT / 元数据解析，静态库） | BSD-3-Clause | © 2003-2026 Arvid Norberg and contributors |
| Boost 1.86.0（仅头文件，libtorrent 编译期依赖） | BSL-1.0 | © Boost contributors |
| OpenSSL 3.0.15（静态 `libssl.a` / `libcrypto.a`，磁力引擎 MSE/PE 加密传输） | Apache-2.0 | © The OpenSSL Project Authors |
| CPython 3.12.15（`libpython3.12.so` / 标准库 / C 扩展，仅 py 源按需启动） | PSF-2.0 | © Python Software Foundation |
| OpenSSL 3.0.15 / zlib（`libssl.so.3` / `libcrypto.so.3` / `libz.so`） | OpenSSL License / zlib License | © OpenSSL Project / Jean-loup Gailly & Mark Adler |
| requests / urllib3 / certifi / charset_normalizer / idna（py 源依赖） | Apache-2.0 / MIT / MPL-2.0 / MIT / BSD-3-Clause | © 各库贡献者 |
| libmpv / FFmpeg（mpv 播放内核，可选依赖） | LGPL-3.0-or-later | © mpv / FFmpeg 贡献者 |
| dexlib2（dex-translator/reader/ir） | Apache-2.0 | © Google / smali |
| ASM 9.5 | BSD-3-Clause | © OW2 |
| OkHttp / Okio / Gson / Picasso | Apache-2.0 | © Square, Inc. / Google |
| Kotlin stdlib | Apache-2.0 | © JetBrains |
| JSON-java | JSON License | © JSON.org |
| Protobuf / Brotli / SLF4J / PersistentCookieJar | BSD-3-Clause / MIT / MIT / Apache-2.0 | © Google / QOS.ch / Francisco Montiel |
| drpy / drpy2 及随附 JS 库（cheerio、crypto-js、crypto-hiker、jinja-js、cat.js 等） | LGPL-3.0 / MIT / BSD-3-Clause | © hjdhnx、Jeff Mott、Cédric Mesnil、sstur 等 |
| Rhino 1.7.13（海阔规则 JS 引擎，JVM 宿主 jar） | MPL-2.0 | © Mozilla Foundation / Rhino contributors |
| jsoup 1.9.2（JVM 宿主 jar，海阔规则 HTML 解析） | MIT | © Jonathan Hedley |
| jsoup 接口（Rust 重写，dexvm 侧） | MIT | © Jonathan Hedley |
| libc++_shared.so | Apache-2.0 with LLVM Exception | © LLVM Project |
| libaki_jsbind.so / libmpv_wrapper.so | MIT | © 2026 ErBW_s（随 mpv-arkts） |
| 光鸭 / 115 / UC TV 接口 | 依据公开接口协议自研 | 未复制 AGPL / CC 项目源码 |
| 联通云盘接口协议 | MIT | © 2026 Lumjiel（参考 `Lumjiel/wocloud`） |
| AMNS / awdm 私有 native 资源（`aowunnn.amns`、`libawdm-v8.so`） | 许可未声明（上游私有资源） | 版权归原权利人所有，见 `THIRD-PARTY-NOTICES.md §14` |

新增部分的版权声明与修改说明见 `LICENSE` 末尾；MIT / BSD-3-Clause / BSL-1.0 / JSON License / PSF-2.0 / OpenSSL / zlib / MPL-2.0 正文见 `licenses/`。
完整第三方许可清单见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)（含 §13 磁力引擎依赖署名与合规边界、§14 AMNS/awdm 许可状态说明），应用内也可在「设置 → 关于 → 版权与许可」查看。

> **磁力引擎合规说明**：磁力引擎仅作为本地 BT 协议解析与播放工具，不内置任何资源索引、搜索、排行榜或推荐；
> 诊断日志仅记录 `info_hash`，不记录完整磁力 URI（避免 tracker passkey 泄露）。请仅对已获合法授权的内容使用，
> 并遵守所在地区版权与网络法律法规。
