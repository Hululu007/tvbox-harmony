# 第三方组件与许可声明 (Third-Party Notices)

本项目（鸿视 / TvBoxHarmony）自身以 [Apache License 2.0](LICENSE) 发布。
本项目新增部分版权声明：Copyright 2026 wyf（鸿视 / TvBoxHarmony）。

本项目基于 **yuppiesnotzhuhao/TvBoxHarmony**（Apache-2.0，基线提交 `3914aae`）移植 / 二次开发，
修改起始年份 2026；主要修改包括 HarmonyOS NEXT 适配、播放器与弹幕、本地包与直播、
网盘凭证配置与直链解析、UC TV 扫码授权、JVM/T4 后端凭证桥接、缓存与诊断功能。
上游版权归 yuppiesnotzhuhao 及贡献者所有，本项目新增部分版权归上述版权人所有。

下列组件随仓库或随 HAP 一起分发，均遵循其各自许可，版权归各自权利人所有。

## 1. 上游基线

| 组件 | 许可 | 版权 / 来源 |
|---|---|---|
| yuppiesnotzhuhao/TvBoxHarmony | Apache-2.0 | © yuppiesnotzhuhao 及贡献者 · https://github.com/yuppiesnotzhuhao/TvBoxHarmony |

## 2. Native / 引擎层

| 组件 | 版本 | 许可 | 版权 / 来源 | 位置 |
|---|---|---|---|---|
| dexvm（Rust Dalvik VM，fork 并改） | 0.2.1 | Apache-2.0 | © tachibana-shin · https://github.com/tachibana-shin/dexvm · 许可全文：`scripts/dexvm-poc/vendor/dexvm/LICENSE` | `entry/src/main/cpp/third_party/dexvm`、`scripts/dexvm-poc` |
| QuickJS（quickjs-ng） | — | MIT | © Fabrice Bellard、Charlie Gordon、Ben Noordhuis 及贡献者 | `entry/src/main/cpp/quickjs` |
| mbedTLS | 3.6.4 | Apache-2.0 | © Arm Limited | `entry/src/main/cpp/third_party/mbedtls`（预编译静态库） |
| libc++_shared.so | — | Apache-2.0 with LLVM Exception | © LLVM Project | 随 HarmonyOS NDK 链接进 HAP |

## 3. 内嵌 JVM（OpenJDK）

| 组件 | 许可 | 版权 / 来源 | 位置 |
|---|---|---|---|
| OpenJDK JRE（ARM64，17.0.19） | GPL-2.0 + Classpath Exception | © Oracle、OpenJDK 贡献者 | `entry/libs/arm64-v8a/jre`（各模块许可全文随 `jre/legal/*/LICENSE` 附带） |
| OpenJDK Zero VM 解释器补丁（ohos-zero） | Apache-2.0（补丁文件） | © ohos_netbeans 项目贡献者 · https://atomgit.com/OpenHarmonyPCDeveloper/ohos_netbeans | 用于构建 `jre/lib/server/libjvm.so`（Zero 解释器）；补丁基于 OpenJDK 17.0.19 源码 |
| libffi 3.4.8 | MIT | © 1996-2024 Anthony Green, Red Hat, Inc. and others | `entry/libs/arm64-v8a/jre/lib/libffi.so.8`（许可正文见 `licenses/libffi-LICENSE.txt`） |

> Classpath Exception 允许将 JRE 与独立程序链接并按其他许可分发；`jre/legal` 下保留原始许可文本。
> 内嵌 `libjvm.so` 由 OpenJDK 17.0.19 源码构建：HotSpot 版本用于支持 JIT 的机型；Zero VM 版本（应用 ohos-zero 补丁）用于无法申请可执行内存的机型。
> OpenJDK 源码可从 https://hg.openjdk.org/jdk17u 获取（tag `jdk-17.0.19-ga`），ohos-zero 补丁见上述 ohos_netbeans 仓库。

## 4. JVM 依赖 jar（`entry/src/main/resources/resfile/jvm-host/lib/`）

| jar | 组件 | 许可 | 版权 / 来源 |
|---|---|---|---|
| `dex-translator-v2.4.jar` / `dex-reader-v2.4.jar` / `dex-reader-api-v2.4.jar` / `dex-ir-v2.4.jar` | dexlib2 (smali) | Apache-2.0（jar 内 `META-INF 下的 LICENSE.txt`、`NOTICE.txt`） | © Google / smali 项目 |
| `asm-9.5.jar` 等 5 个 asm jar | ASM | BSD-3-Clause | © OW2 (asm.ow2.io) |
| `okhttp.jar` | OkHttp | Apache-2.0 | © Square, Inc. |
| `okio.jar` | Okio | Apache-2.0 | © Square, Inc. |
| `gson.jar` | Gson | Apache-2.0 | © Google |
| `kotlin-stdlib.jar` | Kotlin standard library | Apache-2.0 | © JetBrains |
| `json.jar` | JSON-java (org.json) | JSON License | © JSON.org |
| `rhino-1.7.13.jar` | Rhino（海阔规则 JS 引擎） | MPL-2.0（许可正文见 `licenses/MPL-2.0.txt`） | © Mozilla Foundation / Rhino contributors · 采用 HikerView 内置 Android 兼容版（class major 52） |
| `jsoup-1.9.2.jar` | jsoup（海阔规则 HTML 解析） | MIT（许可正文见 `licenses/MIT.txt`） | © Jonathan Hedley · 与 HikerView 同版本 |
| `lmw-classes.jar`（内含以下组件） | — | 见下 | — |
| └ `com.github.catvod.*` | catvod spider 接口 | 公开 TVBox 生态实现（未附许可文件） | catvod 项目及贡献者 |
| └ `com.google.protobuf` | Protocol Buffers | BSD-3-Clause | © Google |
| └ `com.squareup.picasso` | Picasso | Apache-2.0 | © Square, Inc. |
| └ `org.brotli.dec` | Brotli decoder | MIT | © Google |
| └ `org.slf4j` | SLF4J | MIT | © QOS.ch |
| └ `com.franmontiel.persistentcookiejar` | PersistentCookieJar | Apache-2.0 | © Francisco Montiel |
| └ `com.xunlei.downloadlib` / `com.base.model` | 迅雷下载库等 | 来自公开 TVBox 发行包，未附许可文件 | 原权利人 |

> 说明：`lmw-classes.jar` 为公开 TVBox 发行版中提取的重打包产物（`com.github.catvod` 内置 spider 集合），
> 内含的上述组件版权归各自权利人；若权利人认为需要调整，请联系仓库作者处理。
> 许可正本位置更正：只有 dexlib2 系列 4 个 jar 内带 `META-INF 下的 LICENSE.txt` / `NOTICE.txt`；
> 其余 jar 的许可正文以本仓库 `licenses/` 与根 `LICENSE` 为准，不能笼统写「随 jar 的 META-INF 附带」。
> `entry/src/main/resources/resfile/jvm-host/null/AiWex/libwexproxy.so` 曾作为运行时下载的二进制残留，
> 因文件不完整、许可未声明且源码未引用，已从工程与构建产物移除；运行时如需要会按上游逻辑重新下载。

## 5. QuickJS 运行时 JS 库（`entry/src/main/resources/rawfile/js/lib/`）

| 组件 | 许可 | 版权 / 来源 |
|---|---|---|
| drpy / drpy2（规则引擎脚本） | LGPL-3.0 | © hjdhnx · https://github.com/hjdhnx/dr_py |
| cheerio | MIT | © cheerio 贡献者 |
| crypto-js | MIT | © Jeff Mott |
| crypto-hiker.js（CryptoJS core 组件） | BSD-3-Clause | © Cédric Mesnil |
| jinja.js（jinja-js 0.1.8） | MIT | © sstur |
| cat.js（随 drpy2 打包的 cheerio / nunjucks 等依赖） | MIT | cheerio / nunjucks 各贡献者 |
| http.js、net.js、mod.js、spider.js、similarity.js、sortName.js、live2cms.js、utils.js | 与 drpy2 同源 | © hjdhnx 等 drpy2 作者 |
| dayjs | MIT | © iamkun |
| jsencrypt | MIT | © Travis Tidwell |
| json5 | MIT | © Aseem Kishore 等 |
| node-rsa | MIT | © rzcoder |
| pako | MIT AND Zlib | © pako 贡献者 |
| underscore | MIT | © Jeremy Ashkenas / DocumentCloud |
| URI.js | MIT | © Rodney Rehm |
| gbk.js、jinja.js、live2cms.js、模板.js、sortName.js、similarity.js、utils.js 等 | 与 drpy2 同源 | © hjdhnx 等 drpy2 作者 |

## 6. mpv 播放内核（可选依赖）

| 组件 | 许可 | 版权 / 来源 |
|---|---|---|
| `@mpv-ohos/mpv-arkts` | MIT | © 2026 ErBW_s · https://github.com/mpv-ohos/mpv-arkts |
| `libaki_jsbind.so` / `libmpv_wrapper.so` | MIT | © 2026 ErBW_s · 随 `@mpv-ohos/mpv-arkts` 分发的 nativeComponents |
| `libmpv.so` / FFmpeg n8.0（随 HAR 分发） | LGPL-3.0-or-later | © mpv / FFmpeg 贡献者 · https://mpv.io / https://ffmpeg.org |

> mpv-arkts 的 ArkTS 包装层为 MIT；其分发的 `libmpv.so` 内含 FFmpeg n8.0 组件，实测组件许可字符串为 LGPL version 3 or later。
> 分发时应保留本说明，并允许替换/重链接 `libmpv.so`。

## 7. 参考 / 兼容对象（未复制其源码）

- TVBox 协议（spider 四方法：`homeContent` / `categoryContent` / `detailContent` / `playerContent`）
  与 catvod 接口约定，用于兼容第三方 jar 源；协议参考公开 TVBox 项目。
- jsoup 的对外接口语义（MIT，© Jonathan Hedley）：本项目以其同类接口用 Rust 重写实现
  （`scripts/dexvm-poc/src/jsoup_shims.rs`、`scripts/dexvm-poc/vendor/dexvm/src/vm/native/jsoup`）。
- `danmaku-lite`（MIT，© wakanachan · https://github.com/wakanachan/danmaku-lite）：
  弹幕数据模型与轨道分配思路参考其公开文档；本项目未复制其源码，使用 ArkTS 独立实现
  （`entry/src/main/ets/components/DanmakuView.ets`、`utils/DanmakuService.ets`）。

## 8. 新增网盘接口实现依据（自研边界）

以下实现依据公开 HTTP 接口协议、字段命名与公开文档独立编写，未复制上游项目源码：

- `entry/src/main/ets/api/pan/GuangYaClient.ets`：光鸭公开分享接口协议（`get_share_access_token` /
  `get_share_page_files_list` / `get_share_download_url`），依据公开接口文档自研。
- `entry/src/main/ets/api/pan/S115Client.ets`：115 分享接口（`share/snap` / `share/downurl`），
  依据公开接口文档自研。
- `entry/src/main/ets/api/pan/UcTvAuth.ets` 与 `QuarkClient.ets` 中 UC TV 通道：
  `open-api-drive.uc.cn` 与 `api.extscreen.com/ucdrive` 的公开接口协议，依据公开文档自研。
- `entry/src/main/ets/api/pan/WopanClient.ets`：联通云盘 dispatcher 与加密参数，
  参考 MIT 许可项目 `Lumjiel/wocloud`（© 2026 Lumjiel）的公开协议说明，
  许可全文见 `licenses/MIT.txt`。

**协议不兼容、未采用其代码的候选（已评估并记录）**：

| 候选 | 许可证 | 结论 |
|---|---|---|
| `CYQawa/YunX` | AGPL-3.0 | 不采用：与 Apache-2.0 不兼容，未复制源码 |
| `tidain/YunX-Desktop` | AGPL-3.0 | 不采用：同上 |
| `AlistGo/alist` | AGPL-3.0 | 不采用：同上，仅参考公开接口协议 |
| `mtvpls/MoonTVPlus` | CC BY-NC-SA 4.0 | 不采用：非商用 + 相同方式共享，与 Apache-2.0 不兼容 |
| `StevenLi-codex/guangya-link-saver` | MIT | 仅参考公开文档，未复制源码 |
| `wujiyu115/JxPan` | Apache-2.0 | 仅参考公开文档，未复制源码 |

## 9. 许可全文位置

- Apache-2.0：仓库根 `LICENSE`（含本项目版权与修改声明）
- MIT：`licenses/MIT.txt`
- BSD-3-Clause：`licenses/BSD-3-Clause.txt`
- JSON License：`licenses/JSON-License.txt`
- MPL-2.0：`licenses/MPL-2.0.txt`（Rhino、certifi）
- dexvm：`scripts/dexvm-poc/vendor/dexvm/LICENSE`
- OpenJDK：`entry/libs/arm64-v8a/jre/legal/*/LICENSE`（含 `LICENSE`、`ADDITIONAL_LICENSE_INFO` 等）
- dexlib2 系列 jar：jar 内 `META-INF 下的 LICENSE.txt` / `META-INF 下的 NOTICE.txt`
- mpv-arkts：其 ohpm 包内自带 LICENSE（MIT）；仓库分发时以本节 `licenses/MIT.txt` 覆盖同一正文
- libffi 3.4.8：`licenses/libffi-LICENSE.txt`
- ohos-zero 补丁（Apache-2.0）：仓库根 `LICENSE` 同正文
- CPython 3.12（PSF-2.0）：`licenses/Python-PSF-2.0.txt`
- OpenSSL 3.0.15 / zlib：`licenses/OpenSSL-zlib-LICENSE.txt`
- Boost Software License 1.0（Boost 头文件）：`licenses/BSL-1.0.txt`
- libtorrent-rasterbar 2.0.11（BSD-3-Clause）：`licenses/BSD-3-Clause.txt` 与本文 §13
- requests：Apache-2.0（仓库根 `LICENSE`）；urllib3 / charset_normalizer：MIT（`licenses/MIT.txt`）；idna：BSD-3-Clause（`licenses/BSD-3-Clause.txt`）


## 10. 纯 Go dex2jar（原生转换，替代 Java dex2jar）

| 组件 | 许可 | 版权 | 位置 |
|---|---|---|---|
| `javajive`（dex2jar 的 Go 实现） | MIT | © 2026 VillanCh | 编译进 `entry/libs/arm64-v8a/libgo_dex2jar.so` |
| Go runtime（含 `openharmony-sig/ohos_golang_go` 的 `GOOS=openharmony` 适配） | BSD-3-Clause | © 2009 The Go Authors | 同上，静态链接进 `libgo_dex2jar.so` |

- 来源：`https://github.com/yaklang/javajive`（MIT，v0.1.x）与 `https://atomgit.com/openharmony-sig/ohos_golang_go`（`release-branch.go1.26`，Go 官方 BSD-3-Clause 许可 + OpenHarmony `GOOS=openharmony` 适配）。
- 用途：`classes.dex` → class jar 的原生转换，替代内嵌 JVM 中的 Java dex2jar。
- 许可全文：MIT 见 `licenses/MIT.txt`；BSD-3-Clause 见 `licenses/BSD-3-Clause.txt`。
- 转换失败时自动回退到内嵌 JVM 的 Java dex2jar，两条路径并存。


## 11. 内嵌 Node.js 运行时（猫源整包 / .js.md5）

| 组件 | 许可 | 版权 | 位置 |
|---|---|---|---|
| `@fellow99/node-runtime` 24.2.0（Node.js v24.2.0 `libnode.so`，含 V8 / libuv / OpenSSL / ICU） | MIT（Node.js 官方许可） | © Node.js contributors | `libs/arm64-v8a/libnode.so`，许可全文 `licenses/Node-JS-LICENSE.txt` |
| `@fellow99/node-bridge` 0.2.0（NAPI 引导 + 宿主桥） | MIT | © 2026 fellow99 | `libs/arm64-v8a/libnode_bridge.so`、`libnode_host_client.so` |

- 用途：仅在用户订阅 `.js.md5` 猫源整包入口时按需启动，运行用户自行提供的 `index.js`，不影响现有 TVBox / JS / jar 源。
- JIT 受 `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY` 限制；用户可在首次启动与「设置-通用-Node.js 模式」选择 JIT 模式或「无 JIT 模式」（`--jitless`），默认 JIT 模式。
- 猫源 bundle 本身由用户运行时下载到应用私有目录并校验 MD5，不随 HAP 分发，也不复制猫源生态代码。

## 12. 内嵌 CPython 运行时（TVBox py 类源）

| 组件 | 版本 | 许可 | 版权 / 来源 | 位置 |
|---|---|---|---|---|
| CPython（`libpython3.12.so`、标准库 `python312.zip` 及 `_json`/`_ssl`/`_socket`/`zlib` 等 C 扩展） | 3.12.15 | PSF-2.0 | © 2001 Python Software Foundation · https://www.python.org · 许可全文 `licenses/Python-PSF-2.0.txt` | `entry/libs/arm64-v8a/libpython3.12.so`、`*.cpython-312-aarch64-linux-gnu.so`、`entry/src/main/resources/rawfile/python/lib/python3.12/python312.zip` |
| OpenSSL（`libssl.so.3` / `libcrypto.so.3` / `_ssl`） | 3.0.15 | OpenSSL License | © 1998-2024 The OpenSSL Project · 许可全文 `licenses/OpenSSL-zlib-LICENSE.txt` | `entry/libs/arm64-v8a/` |
| zlib（`libz.so` / `zlib`） | — | zlib License | © Jean-loup Gailly & Mark Adler · 许可全文 `licenses/OpenSSL-zlib-LICENSE.txt` | `entry/libs/arm64-v8a/` |
| CPython `_lzma` 扩展（`Modules/_lzmamodule.c`） | 3.12.15 | PSF-2.0 | © 2001 Python Software Foundation · 许可全文 `licenses/Python-PSF-2.0.txt` | `entry/libs/arm64-v8a/_lzma.cpython-312-aarch64-linux-gnu.so` |
| liblzma（XZ Utils 5.6.3，静态链接进 `_lzma` 扩展） | 5.6.3 | 0BSD | © Lasse Collin · 许可全文 `licenses/XZ-0BSD.txt` | 同上 |
| requests | 2.34.2 | Apache-2.0 | © Kenneth Reitz & requests contributors | `entry/src/main/resources/rawfile/python/site-packages.zip` |
| urllib3 | — | MIT | © Andrey Petrov & urllib3 contributors | 同上 |
| certifi | — | MPL-2.0 | © Kenneth Reitz & certifi contributors | 同上（本应用以自带 CA bundle 覆盖 `certifi.where()`） |
| charset_normalizer | — | MIT | © Jamieson O'Reilly & contributors | 同上 |
| idna | — | BSD-3-Clause | © Kim Davies & contributors | 同上 |
| beautifulsoup4（bs4） | 4.15.0 | MIT | © Leonard Richardson & contributors | 同上 |
| soupsieve | 2.10 | MIT | © Isaac Muse | 同上 |
| typing_extensions | 4.16.0 | PSF-2.0 | © Python Software Foundation | 同上 |

- OpenHarmony ARM64 预编译产物来源于公开项目 Guncat-Work-for-hmos 的 CPython 3.12 构建；本项目未修改 CPython 源码，仅以 `dlopen`/`dlsym` 调用其稳定 ABI。
- 用途：仅在用户订阅包含 py 类源（`.py` 脚本，TVBox `type:3`）时按需懒加载解释器；不加载时不影响现有 TVBox / JS / JVM / 猫源。
- `base.spider.Spider` 为本项目按 TVBox 公开协议自研的最小兼容基类（`init`/`log`/`fetch`），未复制任何第三方 py 源代码；用户提供的 py 源在运行时下载到应用私有目录执行。
- `site-packages.zip` 中的 `Crypto.*`（AES / Padding / SHA256 / P-256 ECC / DSS）为本项目自研的纯 Python 兼容层，未复制 PyCryptodome 源码；`_lzma` 使用 CPython `Modules/_lzmamodule.c` 与 liblzma 5.6.3 静态链接编译的原生扩展（支持 7z/LZMA 解压）。
- bs4 / soupsieve 为 MIT（`licenses/MIT.txt`），typing_extensions 为 PSF-2.0（`licenses/Python-PSF-2.0.txt`）。
- PSF-2.0 与 Apache-2.0 兼容；分发时保留上述许可文本与本说明。

## 13. 磁力引擎（libtorrent native 模块）

「设置 → 磁力引擎」及本地 HTTP Range 边下边播能力由 `entry/src/main/cpp/torrent_napi.cpp`
与静态链接的以下上游开源库实现，全部为宽松许可，无 copyleft 传染：

| 组件 | 版本 | 许可 | 版权 / 来源 | 用途 |
|---|---|---|---|---|
| libtorrent-rasterbar | 2.0.11 | BSD-3-Clause | © 2003-2026 Arvid Norberg and contributors · https://github.com/arvidn/libtorrent/releases/tag/v2.0.11 | BT 会话、DHT、Tracker、元数据解析与分片调度 |
| Boost（仅头文件） | 1.86.0 | BSL-1.0 | © Boost contributors · https://archives.boost.io/release/1.86.0/source/boost_1_86_0.tar.gz | libtorrent 编译期依赖 |
| OpenSSL（静态 `libssl.a` / `libcrypto.a`） | 3.0.15 | Apache-2.0 | © 1998-2024 The OpenSSL Project Authors · https://www.openssl.org/source/openssl-3.0.15.tar.gz | libtorrent 加密传输（MSE/PE），与 §12 CPython 运行时使用的 `libssl.so.3` / `libcrypto.so.3` 为不同构建产物 |

- OHOS arm64-v8a 静态库由 `scripts/build-libtorrent-ohos.sh` 从上述官方源码独立交叉编译，
  产物位于 `entry/src/main/cpp/third_party/libtorrent/arm64-v8a/`（不纳入版本库），
  `libtorrent/Boost/OpenSSL` 版权与许可正文分别见 `licenses/BSD-3-Clause.txt`、
  `licenses/BSL-1.0.txt`、仓库根 `LICENSE`（Apache-2.0）与 `licenses/OpenSSL-zlib-LICENSE.txt`。
- libtorrent BSD-3-Clause 版权声明：Copyright (c) 2003-2026, Arvid Norberg and contributors.
  All rights reserved. 许可全文：<https://opensource.org/licenses/BSD-3-Clause>
- Boost Software License 1.0 全文见 `licenses/BSL-1.0.txt` 与 <https://www.boost.org/LICENSE_1_0.txt>。
- OpenSSL 3.0.15 按 Apache License 2.0 使用，许可全文：<https://www.openssl.org/source/license.html>
  与 <https://www.apache.org/licenses/LICENSE-2.0>。
- **合规边界**：磁力引擎仅为本地 BT 协议解析与播放工具，不内置任何资源索引、搜索、排行榜或推荐；
  诊断日志仅记录 `info_hash`，不记录完整磁力 URI（避免 tracker passkey 泄露）。
  未引入 GPL-2.0 的 aria2 / qBittorrent 等实现。请仅对已获合法授权的内容使用本功能，
  并遵守所在地区版权与网络法律法规。
## 14. 许可未声明的上游私有 native 资源（AMNS / awdm）

为兼容 TVBox 生态中的 `amns` 类源，HAP 随包内置以下上游 AMNS 私有 native 资源（见 `HANDOFF-STATE.md §2「打包依赖清单」`）：

| 文件 | 位置 | 许可状态 | 用途 |
|---|---|---|---|
| `aowunnn.amns` | `entry/libs/arm64-v8a/` | 许可未声明，版权归原权利人 | `SpiderRunner` 读取，兼容 amns 类源 |
| `libawdm-v8.so` | `entry/libs/arm64-v8a/` | 许可未声明，版权归原权利人 | `jvm_napi.cpp` 与 `com.tvbox.System` 加载，供 `NativeAmns` 使用 |

- 上述二进制为上游私有资源，仓库内无源码与重建脚本，仅随包内置；本项目未修改其内容，仅提供加载路径兼容 shim（`tools/jvm-host/src-amns/`、`tools/jvm-host/src/com/tvbox/System.java`）。
- 与 §4 中未附许可文件的随附 jar 一致：版权归各自权利人所有；若权利人认为需要调整，请联系仓库作者处理。
- 分发前请自行评估是否需要移除该组二进制；移除后 `amns` 类源将不可用，其余源解析与播放不受影响。
