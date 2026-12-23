# 鸿视 (TvBoxHarmony)

面向 HarmonyOS NEXT 的原生视频聚合播放应用，ArkTS / ArkUI 编写，支持手机、平板与 2in1 设备。

> 桌面显示名「鸿视」、包名 `com.wyf.tvbox`、仓库名 `TvBoxHarmony` 指的是同一个项目。

本项目以 [yuppiesnotzhuhao/TvBoxHarmony](https://github.com/yuppiesnotzhuhao/TvBoxHarmony)（`3914aae`）为基线重写。当前约 480 个提交，代码规模约 100 个 `.ets` / 3.1 万行 ArkTS，另有 199 个 Rust 源文件（dexvm fork 与宿主 shim）。

一句话概括差异：**上游只能跑 JSON / XML / WebView JS 三类源；这里补上了 TVBox 生态里真正难跑的 Java `jar` 源、`csp_*` 源、加密 Guard 源和 drpy 源，并把 JS 引擎从 WebView 换成编译进 HAP 的 native QuickJS。**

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
| 多线路 `urls` 配置 | 取第一条 | ✅ 全部展开合并、按 key/名称去重 |
| 配置相对路径 `./js/xxx.js` | 部分 | ✅ 按配置 URL 自动转绝对地址 |
| 全源检测状态 | 无 | ✅ 逐源进度、耗时、错误、仅看成功 |
| 播放代理 | 无 | ✅ `proxy://`、DASH→HLS、HLS 路径改写 |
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
| `csp_<Java类名>` | `api: csp_Hxq` 等，站点 jar 或内置类 | `JvmSpider`（内嵌 HotSpot JVM） | ✅ 支持；jar 运行时 dex2jar、child-first 类加载 |
| jar 内 JS 源 | `csp_*` + `jar`，jar 内是 JS | `CspSpider` + QuickJS | ✅ 支持 |
| `csp_*Guard` 加密源 | 外层 jar 伪装 `.jpg`，内含加密 payload | `WexDecrypt` + 规则引擎 + `JvmSpider` | ⚠️ 部分支持；规则驱动已覆盖一部分，JVM payload 路线本地 63/85 类出真实片单 |
| 猫源 Node 整包 | `api: https://.../index.js.md5`，同目录 `index.js` 为 Node bundle | `CatVodNodeRuntime` + 内嵌 Node.js | ✅ 支持；映射首页/分类/详情/搜索/播放，网盘与 B 站 Cookie 自动同步 |
| 本地配置文件 / ZIP 本地包 | 「设置 → 数据」导入本地配置或 ZIP 包 | `LocalPackageManager` + `ApiConfig` | ✅ 支持；按内容识别 JSON、兼容多种目录结构，相对路径与直播地址自动改写 |
| Python spider | `api: ./py/xxx.py` 或 `.py` URL（`type:3`） | `PythonSpider` + 内嵌 CPython 3.12 | ✅ 支持；内置 `base.spider.Spider` 与 `requests`，按需懒加载，映射首页/分类/详情/搜索/播放 |

> 判定口径是「代码层能实际分发并调用」，不等于站点一定存活。真实订阅里大量源本身会超时、403、返回畸形 JSON 或已停服；这类失败可以在「全源检测」里逐条看到原因。

---

## 新增能力详解

### 1. 内嵌 JVM：把 TVBox 的 Java spider 真正跑起来

- JVM 以 `.so` 形式随 HAP 分发，通过 NAPI 在进程内 `JNI_CreateJavaVM` 启动，不 fork/exec；
- 内嵌 JVM 已换为 OpenJDK 17 Zero VM（纯 C++ 解释器），无需匿名可执行内存，新机型不受 `ALLOW_WRITABLE_CODE_MEMORY` / mmap RWX 限制；`libffi.so.8` 随 JRE 一起分发；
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
- 加载锁与代际号避免并发加载时旧请求覆盖新配置。

实测一个 15 线路的多线路配置：7 条可下载线路合并去重后得到 654 个源（其余线路为超时 / 404 / 连接重置 / 返回非 JSON）。

### 5. 播放代理链路

- `proxy://` → `http://127.0.0.1:9979/proxy?`；
- 对齐 catvod `do=ck` 端口探测：在进 JVM 前直接返回 `ok`；
- 新版本 spider.jar 代理入口 `Proxy` / `ProxyOrigin` 双类名兼容；
- AVPlayer 靠 URL 后缀判断协议：HLS 统一改写成 `/proxy.m3u8?...`，DASH 额外加 `&hls=main` 走本地 HLS 桥；
- 韩圈实测：`127.0.0.1:9979/proxy.m3u8?do=hxq&type=hls&...` 返回 `application/vnd.apple.mpegurl`，1080p 正常播放。

### 6. 可诊断性

- 「设置 → 数据 → 全源检测」逐源显示成功/失败、耗时、错误阶段；
- 新增「仅看成功」过滤；
- 检测行实时刷新（120ms 节流更新），完成后统计成功/失败总数；
- 加载配置后自动进入检测，并把耗时最短的可用源设为默认源（用户手选优先级更高）；
- 全源检测耗时落盘（`source_scan_cost_ms_v1`），首页源列表按耗时升序排序并以绿色（<1s）/红色（≥1s）分色显示，无记录源排末尾；
- 诊断导出与 JVM Spider 诊断入口统一放在「设置 → 关于 → 诊断信息」，反馈入口也在关于页；源状态 / 全源状态 / 源检测在「设置 → 数据」页；关于诊断同时展示 JVM、Node.js 与 CPython 运行模式和状态。

### 7. 猫源 Node 整包运行时（`.js.md5`）

- 订阅地址以 `.js.md5` 结尾时走 `CatVodNodeRuntime` / `CatVodNodeSpider`，不进 TVBox JSON / JS / jar 链路；`.md5` 为 32 字节校验值，真正的服务端是同目录 `index.js`（Node bundle）；
- 内嵌 Node.js 运行时（`@fellow99/node-runtime` 的 `libnode.so`，随包按需启动），通过自编译 NAPI + fetch 垫片把 Node 源接入首页/分类/详情/搜索/播放；
- 猫源与 TVBox 源可共存切换：输入猫源/切线路自动停 JVM 切 Node，反向自动启 JVM，切换过程有等待提示；首页按当前配置地址标注实际运行方式（Node.js / Python / JVM·JIT / JVM·解释）；
- 网盘凭证与 B 站 Cookie 从设置统一同步到猫源运行时，配置切换时保持一致；
- 首次启动与「设置 → 通用」可独立选择 Node.js 运行模式（JIT / 无 JIT）；已启用 V8 JIT（去掉 `--jitless`），`NODE_ENV=production` 减少请求日志 I/O，探活改为指数退避；
- `preload` 拦截 `node:http/https`，GitHub 系域名 GET/HEAD 优先走用户配置镜像，失败或劫持 HTML 自动回落，带认证头的请求保持直连。

### 8. 本地配置与 ZIP 本地包

- 「设置 → 数据」支持导入本地配置文件与 ZIP 本地包，不必须联网订阅；
- 兼容多种目录结构、前导空格、`listFileSync` 绝对路径与绝对沙箱路径；按内容识别 JSON，修复 `本地仓.txt` 被当纯文本导致 0 个源的问题；
- 支持带 `//` 注释的配置与直播相对路径改写；切换线路显示名称并支持删除；
- 备份还原独立分页：多版本时间戳备份、WebDAV / 本地导出导入、退出自动备份，恢复后重载配置并触发源检测。

### 9. 网盘与播放器

- 网盘：AList v3、WebDAV 目录浏览可直接播放；光鸭云盘、联通云盘分享直链解析；115 分享链接解析与 UC TV Token（手动配置 / 扫码获取 / 过期自动刷新，授权接口已切 HTTPS）；凭证统一在「Cookie 配置」维护；本地代理 `/pan?id=` 使用 128-bit 随机索引并校验来源，避免 Cookie 凭据被外部页面探测；
- 播放器：**默认播放器已改为 mpv 内核**（系统 AVPlayer 作为兼容性备选，可在「设置 → 播放 → 默认播放器」随时切回）；双内核均支持投屏（DLNA / Cast+）、右侧滑调音量、左侧滑调亮度、画中画、倍速、字幕、片头/片尾、续播、弹幕（自配 API / 本地 XML/JSON / dandanplay 兼容接口）；
- 轨道与字幕：两个播放器统一支持影片内嵌音轨/字幕解析与切换、中文语言名归一化、字幕显示总开关，以及在线自动匹配、本地文件与外挂字幕，菜单统一为全宽 pill 样式；
- 扩展播放能力：mpv 与 AVPlayer 均支持独立音效（mpv 5 段 EQ 预设与 `af` 滤镜链；AVPlayer `setLoudnessGain` 响度增益）、播放信息面板（编码/分辨率/帧率/采样率/码率/缓冲/卡顿，每秒自动刷新）、A-B 循环、循环模式（不循环/单集/列表）与随机播放；入口仅在横屏显示，竖屏隐藏；mpv 额外支持播放截图（保留最近 5 张）、音画/字幕延迟微调、长按临时 2x 倍速、失败一键回退系统内核及硬解开关；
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
- 缓存 key 带配置版本哈希，仅版本变化清空磁盘缓存；全源检测与诊断绕过写入，detail/play/search 不缓存；「设置 → 数据」可切换容量档位（关闭/轻量/标准/宽松）与一键清除，引擎诊断显示命中/淘汰统计；
- 首页搜索后提供强制刷新按钮，顶部回顶后长下滑也可清除当前页缓存并重取；切源采用请求代际校验 + Swiper 状态机 + UI key 重建三层防护，杜绝串源；
- GitHub 系下载（配置、脚本、jar、图片）统一走 `HttpUtil.downloadCandidates()`：代理开关打开时镜像优先、失败回落直连，默认镜像 `gh-proxy.com`、`gitproxy.click`；「设置 → 网络代理」独立成栏，支持并发测速 31 个内置节点并自动写入最快的 5 个；仅覆盖 ArkTS 层与猫源 spider 内部 GitHub 请求，其他 spider 内部请求不动。

---

## 已知边界

- `csp_*Guard` 中规则驱动路线只覆盖部分源；JVM payload 路线对 dex 外部依赖和配置中心依赖仍敏感。
- 部分源站本身已失效、反爬或返回畸形数据，属于订阅源问题，不是引擎分发失败。
- 内嵌 JVM 已换为 OpenJDK 17 Zero VM（纯解释器），新机型无 RWX 权限也能启动；Zero VM 比 HotSpot JIT 慢，但不再因可执行内存被拦截而闪退/检测失败；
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
- 本机环境脚本：`/vol2/1000/DevEco/scripts/env.sh`（配置 JDK 21、ohpm、hvigorw、hdc）。
- `entry/libs/arm64-v8a/jre/` 与 `entry/src/main/resources/resfile/jvm-host/` 已随仓库提交，克隆后可直接编译/运行；`oh_modules/` 不入库，首次需 `ohpm install --all` 重新拉取。

**首次克隆完整流程：**

```bash
git clone https://github.com/Wyf841015/tvbox-harmony.git
cd tvbox-harmony

source /vol2/1000/DevEco/scripts/env.sh
ohpm install --all          # 按 oh-package-lock.json5 安装 @fellow99/node-runtime 等依赖
PATH=/usr/bin:$PATH hvigorw assembleHap --no-daemon
```

产物：`entry/build/default/outputs/default/entry-default-signed.hap`（约 318MB）。
已实测干净克隆：`ohpm install --all` 约 8 秒，编译约 5 分钟，输出 `BUILD SUCCESSFUL`。

需要验证构建时可执行：

```bash
ls -lh entry/build/default/outputs/default/entry-default-signed.hap
sha256sum entry/build/default/outputs/default/entry-default-signed.hap
```

按项目约定复制到 `/vol2/1000/DevEco/hap/`，命名 `包名-版本-时间-标签.hap` 并 `chmod 644`。

> 打包所需的每个原生组件（JVM 运行时、jvm-host、Go dex2jar、dexvm、mbedTLS、AMNS 等）的来源与重建方式见 `HANDOFF-STATE.md §2「打包依赖清单」`；Go dex2jar 的重建脚本在 `tools/go-dex2jar/build.sh`。

> 不要把 `/vol2/1000/DevEco/scripts/build.sh` 用于本工程：它硬编码了另一个项目的路径。

> `@fellow99/node-runtime` 的 HAR 默认只声明 `tablet / 2in1`；根 `oh-package.json5` 的 `postInstall` 钩子会自动补上 `phone` 声明（`scripts/patch-node-device-types.js`），`ohpm install --all` 后无需手工处理。

### 签名

仓库里不含个人证书。`build-profile.json5` 中的 `keyPassword` / `storePassword` 是 DevEco 生成并加密的字符串，由 hvigor 自动解密读取；不要提交明文密码、私钥、证书或 Profile 文件。

- 测试：`File → Project Structure → Signing Configs → Automatically generate signature`
- 发布：自备 `.p12` / `.cer` / `.p7b`，填 alias 与加密密码

## 订阅地址

在「设置 → 数据 → 配置地址」填入订阅地址。配置来源有三种：

- **远程订阅**：标准 TVBox JSON 地址，支持多线路 `urls` 配置、相对路径脚本、注释行与尾部杂项；
- **本地包**：不联网时可在「设置 → 数据」导入本地配置文件或 ZIP 本地包（详见「新增能力详解 §8」）；
- **猫源整包**：以 `.js.md5` 结尾的地址走内嵌 Node.js 运行时（详见「新增能力详解 §7」）；
- **Python 源**：配置中 `api: ./py/xxx.py` 或 `.py` URL 由内嵌 CPython 3.12 执行（详见「新增能力详解 §10」）。

首页展示当前源的推荐内容，可在设置里切换默认源或运行全源检测。

## 首次启动与版本提示

- 首次打开会弹出「版权声明」：本项目为开源播放框架，不内置影视资源、不存储或分发版权内容，内容均来自用户自行配置的第三方订阅源；
- 版本升级后首次启动会弹出「版本更新」，显示当前版本的更新摘要（更新内容已打包在 App 内，无需跳转到仓库查看）；
- 「设置 → 关于 → 版本」提供「查看版权声明」和「查看更新说明」入口，后者可一次查看所有已发布版本的完整更新内容；
- 「设置 → 关于」按「版本 → 反馈与交流 → 版权与许可 → 诊断信息」排序，诊断信息包含报告导出与 JVM Spider 诊断两个入口。

## 说明

- 应用不内置任何视频源，所有内容来自用户自行填写的第三方订阅地址。
- 首页提示「去设置」时直接跳转「设置 → 数据」页，方便立即填写配置地址。
- 请遵守当地法律法规与订阅源服务条款。
- 播放或解析异常时，可在「设置 → 关于 → 诊断信息」导出诊断报告或打开 JVM Spider 诊断。

## 版本历史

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
| jsoup 接口（Rust 重写） | MIT | © Jonathan Hedley |
| libc++_shared.so | Apache-2.0 with LLVM Exception | © LLVM Project |
| libaki_jsbind.so / libmpv_wrapper.so | MIT | © 2026 ErBW_s（随 mpv-arkts） |
| 光鸭 / 115 / UC TV 接口 | 依据公开接口协议自研 | 未复制 AGPL / CC 项目源码 |
| 联通云盘接口协议 | MIT | © 2026 Lumjiel（参考 `Lumjiel/wocloud`） |

新增部分的版权声明与修改说明见 `LICENSE` 末尾；MIT / BSD-3-Clause / JSON License / PSF-2.0 / OpenSSL / zlib 正文见 `licenses/`。
完整第三方许可清单见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)，应用内也可在「设置 → 关于 → 版权与许可」查看。
