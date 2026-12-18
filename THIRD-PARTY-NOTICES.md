# 第三方组件与许可声明 (Third-Party Notices)

本项目（鸿视 / TvBoxHarmony）自身以 [Apache License 2.0](LICENSE) 发布。

本项目基于 **yuppiesnotzhuhao/TvBoxHarmony**（Apache-2.0，基线提交 `3914aae`）移植 / 二次开发，
版权归上游与本项目各自作者及贡献者所有。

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

## 3. 内嵌 JVM（OpenJDK）

| 组件 | 许可 | 版权 / 来源 | 位置 |
|---|---|---|---|
| OpenJDK JRE（ARM64） | GPL-2.0 + Classpath Exception | © Oracle、OpenJDK 贡献者 | `entry/libs/arm64-v8a/jre`（各模块许可全文随 `jre/legal/*/LICENSE` 附带） |

> Classpath Exception 允许将 JRE 与独立程序链接并按其他许可分发；`jre/legal` 下保留原始许可文本。

## 4. JVM 依赖 jar（`entry/src/main/resources/resfile/jvm-host/lib/`）

| jar | 组件 | 许可 | 版权 / 来源 |
|---|---|---|---|
| `dex-translator-v2.4.jar` / `dex-reader-v2.4.jar` / `dex-reader-api-v2.4.jar` / `dex-ir-v2.4.jar` | dexlib2 (smali) | Apache-2.0（jar 内 `META-INF/LICENSE.txt`、`NOTICE.txt`） | © Google / smali 项目 |
| `asm-9.5.jar` 等 5 个 asm jar | ASM | BSD-3-Clause | © OW2 (asm.ow2.io) |
| `okhttp.jar` | OkHttp | Apache-2.0 | © Square, Inc. |
| `okio.jar` | Okio | Apache-2.0 | © Square, Inc. |
| `gson.jar` | Gson | Apache-2.0 | © Google |
| `kotlin-stdlib.jar` | Kotlin standard library | Apache-2.0 | © JetBrains |
| `json.jar` | JSON-java (org.json) | JSON License | © JSON.org |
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

## 8. 许可全文位置

- Apache-2.0：仓库根 `LICENSE`
- dexvm：`scripts/dexvm-poc/vendor/dexvm/LICENSE`
- OpenJDK：`entry/libs/arm64-v8a/jre/legal/*/LICENSE`（含 `LICENSE`、`ADDITIONAL_LICENSE_INFO` 等）
- dexlib2 等随包 jar：jar 内 `META-INF/LICENSE.txt` / `META-INF/NOTICE.txt`
