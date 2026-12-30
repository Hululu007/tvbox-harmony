# 海阔规则接入 · API 覆盖矩阵（C10）

> 清单来源：HikerView `service/parser/JSEngine.java` 的 **100 个 `@JSAnnotation` 方法** + `assets/help_js.json`。
> 对应计划 §C10：100 项均有状态记录；核心视频解析流程 API 100% 覆盖；UI-only 明确标注降级/未实现。
> 基线：0.10.1，不升版本、不 push；已随 C11/C12（真实样本验证）回填。
> **2026-12-26 更新**：按 `hjdhnx/hiker-miniapp-spec` 官方 8.83 口径完成 175 个 JS 可见名对齐（175/175，缺失 0），详见文末「官方 8.83 · 175 可见名对齐」；下方 100 项历史矩阵保留编号与状态语义以维持既有不变量，个别已纠偏项在备注中标明。

## 统计

| 状态 | 数量 | 含义 |
|---|---|---|
| 已实现 | 80 | 纯 JVM 实现，含离线测试断言 |
| 已降级 | 19 | 无 UI 宿主下安全空操作/记录会话状态，不崩溃、不静默破坏解析 |
| 未实现 | 0 | 100 项历史矩阵均已实现或安全降级；官方 175 可见名亦已 175/175 覆盖 |
| 安全禁用 | 1 | 按 D3 安全要求明确禁止（`loadJavaClass`） |

核心视频解析流程（`setResult/setHomeResult/setSearchResult/setStrResult/setLastChapterResult/setError/getResCode/getUrl/getParam/getRule/fetch/request/post/postRequest/batchFetch/getMyVar/putMyVar/clearMyVar/getVar/putVar/getItem/setItem/clearItem/log/toast/getCryptoJS/aes/base64/md5/rsa/getPrivateJS/evalPrivateJS/require/hexToBytes/fileExist/readFile/writeFile/saveFile/deleteFile/getPath/getHome/updateItem/deleteItem/deleteItemByCls/addItemBefore/addItemAfter/findItem/findItemsByCls/pdfh/pdfa/pd`）**全部已实现**。

## 明细（100 项）

| # | API | 别名 | Java 实现 | 测试 | 状态 | 说明 |
|---|---|---|---|---|---|---|
| 1 | `getResCode` | `getCode` | HikerApi.getResCode | RuntimeTest | 已实现 | 回调结果/输入文本，别名 getCode |
| 2 | `getUrl` | — | HikerApi.getUrl | RuntimeTest | 已实现 | 返回 MY_URL 或指定 urlKey |
| 3 | `getParam` | — | HikerApi.getParam | RuntimeTest/ParserTest | 已实现 | 解析 URL query，冲突字符解码 |
| 4 | `getJsPlugin` | — | HikerApi.loadJsPluginResource | SpecApi175Test | 已实现 | 返回 `hiker/Hikerurl.js` 全文并缓存；已由运行时自动注入 |
| 5 | `getJsLazyPlugin` | — | HikerApi | SpecApi175Test | 已降级 | plugin.js 已内联注入，返回空串避免重复定义 |
| 6 | `getVar` | — | HikerApi.getVar | StoreTest | 已实现 | 单次执行会话隔离 |
| 7 | `getMyVar` | — | HikerApi.getMyVar | StoreTest/ModuleTest | 已实现 | 进程级、按规则标题隔离、跨执行保留 |
| 8 | `putMyVar` | — | HikerApi.putMyVar | StoreTest/ModuleTest | 已实现 | 非字符串 JSON 序列化 |
| 9 | `clearMyVar` | — | HikerApi.clearMyVar | StoreTest/ModuleTest | 已实现 |  |
| 10 | `putVar` | — | HikerApi.putVar | StoreTest | 已实现 | 支持 (k,v) 与 {key,value} |
| 11 | `clearVar` | — | HikerApi.clearVar | StoreTest | 已实现 |  |
| 12 | `showLoading` | — | HikerApi no-op | ModuleTest | 已降级 | 无 UI 宿主，记录为空操作 |
| 13 | `hideLoading` | — | HikerApi no-op | ModuleTest | 已降级 | 无 UI 宿主，空操作 |
| 14 | `putVar2` | — | HikerApi.doPutVar | SpecApi175Test | 已实现 | 独立注册；(key,value) 且非字符串 JSON 化，空 key 忽略 |
| 15 | `decodeStr` | — | HikerCrypto.decodeStr | CryptoTest | 已实现 | URLDecoder + % 修正 + 保留 + |
| 16 | `encodeStr` | — | HikerCrypto.encodeStr | CryptoTest | 已实现 | UTF-8/*/空 原样，其余 URLEncoder |
| 17 | `base64Decode` | — | HikerCrypto.base64Decode | CryptoTest | 已实现 | 容错 MIME 解码 |
| 18 | `base64Encode` | — | HikerCrypto.base64Encode | CryptoTest | 已实现 |  |
| 19 | `aesDecode` | — | HikerCrypto.aesDecode | CryptoTest | 已实现 | AES/ECB/PKCS5Padding，密钥补 0 至 32 |
| 20 | `getCryptoJS` | — | HikerCrypto.getCryptoJS | CryptoTest | 已实现 | 内嵌 assets/aes.js（184KB） |
| 21 | `aesEncode` | — | HikerCrypto.aesEncode | CryptoTest | 已实现 |  |
| 22 | `rsaEncrypt` | — | HikerCrypto.rsaEncrypt | CryptoTest | 已实现 | X509/PKCS8，type/long/block 分段 |
| 23 | `rsaDecrypt` | — | HikerCrypto.rsaDecrypt | CryptoTest | 已实现 |  |
| 24 | `getRule` | — | HikerApi.getRule | RuntimeTest | 已实现 | 返回 my_rule 原文 |
| 25 | `refreshX5WebView` | — | HikerApi no-op | SpecApi175Test | 已降级 | 无 UI/宿主平台能力，安全空操作或返回空值，不崩溃
| 26 | `refreshX5Desc` | — | HikerApi no-op | SpecApi175Test | 已降级 | 无 UI/宿主平台能力，安全空操作或返回空值，不崩溃
| 27 | `refreshPage` | `refresh` | HikerApi.refreshPage / setPageReverse | ModuleTest/SpecApi175Test | 已降级 | 记录 session.refreshRequested；`refresh` 按官方兼容取向绑定 `setPageReverse` |
| 28 | `toast` | — | HikerApi.toast | RuntimeTest | 已实现 | 记录 session.toasts |
| 29 | `back` | — | HikerApi.back | RuntimeTest | 已实现 | 空操作 |
| 30 | `setStrResult` | — | HikerApi.setStrResult | RuntimeTest/ParserTest | 已实现 | 仅接受字符串 |
| 31 | `log` | — | HikerApi.log | RuntimeTest | 已实现 | 按规则标题前缀记录日志 |
| 32 | `setLastChapterResult` | — | HikerApi.setStrResult | RuntimeTest/ParserTest | 已实现 | 与海阔一致复用字符串结果 |
| 33 | `setResult` | — | HikerApi.setResult | RuntimeTest/ParserTest | 已实现 | 按 MY_TYPE 分发 home/search/lastChapter |
| 34 | `addListener` | `listen` | HikerApi no-op | ModuleTest | 已降级 | 无 UI 生命周期，空操作 |
| 35 | `setHomeResult` | — | HikerApi.setHomeResult | RuntimeTest/ParserTest | 已实现 |  |
| 36 | `setSearchResult` | — | HikerApi.setSearchResult | RuntimeTest/ParserTest | 已实现 |  |
| 37 | `updateItem` | — | HikerApi/HikerSession.updateItem | ModuleTest/RuleTest | 已实现 | 可变结果列表，支持 `(id, patch)` 与 `(item)` |
| 38 | `addItemAfter` | — | HikerApi/HikerSession.addItemAfter | ModuleTest/RuleTest | 已实现 | 锚点不存在时追加末尾 |
| 39 | `addItemBefore` | — | HikerApi/HikerSession.addItemBefore | ModuleTest | 已实现 | 锚点不存在时追加末尾 |
| 40 | `deleteItem` | — | HikerApi/HikerSession.deleteItem | ModuleTest/RuleTest | 已实现 |  |
| 41 | `deleteItemByCls` | — | HikerApi/HikerSession.deleteItemByCls | ModuleTest | 已实现 | 按空格分隔 cls token 命中删除 |
| 42 | `_findItem` | `findItem` | HikerApi/HikerSession.findItem | ModuleTest | 已实现 | 返回 JS 原生对象或 null |
| 43 | `_findItemsByCls` | `findItemsByCls` | HikerApi/HikerSession.findItemsByCls | ModuleTest | 已实现 | 返回 JS 原生数组 |
| 44 | `setError` | `error` | HikerApi.setError | RuntimeTest | 已实现 | 带规则标题前缀 |
| 45 | `copy` | — | HikerApi no-op | ModuleTest | 已降级 | 剪贴板写入空操作 |
| 46 | `saveImage` | — | HikerHandbook.saveImage | CryptoTest | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 47 | `fileExist` | `exist` | HikerStore.fileExist | StoreTest | 已实现 | 公开/私有路径，受限后缀拦截 |
| 48 | `batchFetch` | `bf` | HikerHttp.batchFetch | HttpTest | 已实现 | 并发上限 16，返回 JSON 数组 |
| 49 | `batchExecute` | `be` | HikerRuntime PRELUDE | SpecApi175Test | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 50 | `confirm` | — | HikerApi no-op | ModuleTest | 已降级 | 不自动执行确认回调，空操作 |
| 51 | `request` | — | HikerApi.doFetch/HikerHttp.request | HttpTest/ModuleTest | 已实现 | 支持 hiker://page/ 子页面解析；默认移动 UA |
| 52 | `cacheM3u8` | — | HikerHandbook.cacheM3u8 | SpecApi175Test | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 53 | `fixM3u8` | — | HikerApi.fixM3u8Text | SpecApi175Test | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 54 | `batchCacheM3u8` | `bcm` | HikerApi/HikerHandbook | SpecApi175Test | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 55 | `post` | — | HikerHttp.post | HttpTest | 已实现 |  |
| 56 | `postRequest` | — | HikerHttp.post | HttpTest | 已实现 |  |
| 57 | `buildUrl` | — | HikerRuntime PRELUDE | SpecApi175Test | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 58 | `fetch` | — | HikerApi.doFetch/HikerHttp.fetch | HttpTest/ModuleTest | 已实现 | 支持 hiker://files/、hiker://page/ |
| 59 | `fetchCookie` | — | HikerHttp.fetchCookie | HttpTest | 已实现 | 返回 set-cookie JSON |
| 60 | `fetchCodeByWebView` | `fcbw` | HikerApi 降级 | SpecApi175Test | 已降级 | 依赖 WebView，无 UI 宿主不支持；alias `fcbw` 已注册 |
| 61 | `writeFile` | — | HikerStore.writeFile | StoreTest | 已实现 | 仅公开根，路径穿越/受限后缀拦截 |
| 62 | `getPath` | — | HikerStore.getPath | StoreTest | 已实现 | 返回 file:// 且统一 / 分隔 |
| 63 | `saveFile` | — | HikerStore.saveFile | StoreTest | 已实现 | hiker://files/ 写公开，否则写规则私有 |
| 64 | `readFile` | — | HikerStore.readFile | StoreTest | 已实现 | 含分隔符读公开，否则读私有 |
| 65 | `deleteFile` | — | HikerStore.deleteFile | StoreTest | 已实现 | 同时清理公开与私有 |
| 66 | `setPageTitle` | — | HikerApi.setPageTitle | ModuleTest | 已实现 | 写入 session.pageTitle |
| 67 | `setPagePicUrl` | — | HikerApi.setPagePicUrl | ModuleTest | 已实现 | 写入 session.pagePicUrl |
| 68 | `setLastChapterRule` | — | HikerApi no-op | SpecApi175Test | 已降级 | 无 UI/宿主平台能力，安全空操作或返回空值，不崩溃
| 69 | `parseDomForHtml` | `pdfh` | HikerApi.doPdfh + HikerRuntime PRELUDE | RealSampleTest | 已实现 | 安全 DOM 辅助，仅暴露 JS 原生结果 |
| 70 | `parseDomForArray` | `pdfa` | HikerApi.doPdfa + HikerRuntime PRELUDE | RealSampleTest | 已实现 | 支持 `&&` 链式选择，返回 `__hikerDom` 整数句柄 |
| 71 | `parseDom` | `pd` | HikerApi.doPd + HikerRuntime PRELUDE | RealSampleTest | 已实现 | 属性/文本提取，配合 `pdfa`/`pdfla` |
| 72 | `getUaObject` | — | HikerApi | SpecApi175Test | 已实现 | 返回 `JSON.stringify({mobileUa, pcUa})` |
| 73 | `hasHomeSub` | — | HikerApi 降级 | SpecApi175Test | 已降级 | 无 UI/宿主平台能力，安全空操作或返回空值，不崩溃
| 74 | `getHomeSub` | — | HikerApi 降级 | SpecApi175Test | 已降级 | 无 UI/宿主平台能力，安全空操作或返回空值，不崩溃
| 75 | `getPastes` | — | HikerApi 降级 | SpecApi175Test | 已降级 | 无 UI/宿主平台能力，安全空操作或返回空值，不崩溃
| 76 | `parsePaste` | — | HikerApi 降级 | SpecApi175Test | 已降级 | 无 UI/宿主平台能力，安全空操作或返回空值，不崩溃
| 77 | `sharePaste` | — | HikerApi 降级 | SpecApi175Test | 已降级 | 无 UI/宿主平台能力，安全空操作或返回空值，不崩溃
| 78 | `getLastRules` | — | HikerApi 降级 | SpecApi175Test | 已降级 | 无 UI/宿主平台能力，安全空操作或返回空值，不崩溃
| 79 | `getRuleCount` | — | HikerApi 降级 | SpecApi175Test | 已降级 | 无 UI/宿主平台能力，安全空操作或返回空值，不崩溃
| 80 | `getItem` | — | HikerStore.getItem | StoreTest/ModuleTest | 已实现 | 按规则标题持久化 JSON |
| 81 | `clearItem` | — | HikerStore.clearItem | StoreTest | 已实现 |  |
| 82 | `setItem` | — | HikerStore.setItem | StoreTest | 已实现 | 仅接受字符串，否则报错 |
| 83 | `getAppVersion` | — | HikerApi.getAppVersion | ModuleTest/SpecApi175Test | 已实现 | 数值 `883`（8.83 versionCode 兼容基线） |
| 84 | `getColTypes` | — | HikerHandbook.COL_TYPES | SpecApi175Test | 已实现 | 55 项官方导出清单（含 `big_blank_block` 等） |
| 85 | `isLogin` | — | HikerApi 降级 | SpecApi175Test | 已降级 | 无登录宿主，恒返回 `'true'` |
| 86 | `requireDownload` | — | HikerHandbook.downloadFile | SpecApi175Test | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 87 | `downloadFile` | — | HikerHandbook.downloadFile | SpecApi175Test | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 88 | `loadJavaClass` | — | — | — | 安全禁用 | 按 D3 安全要求禁止任意类加载/反射 |
| 89 | `evalPrivateJS` | — | HikerCrypto.evalPrivateJS | CryptoTest | 已实现 | AES 默认密钥解密后执行 |
| 90 | `hexToBytes` | — | HikerRuntime PRELUDE | CryptoTest | 已实现 | 返回 Uint8Array |
| 91 | `require` | — | PLUGIN_EXT $.require / require | ModuleTest | 已实现 | 支持 hiker://page/、页面名、文件、http(s) |
| 92 | `deleteCache` | — | HikerRuntime PRELUDE | HikerCacheFixTest | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 93 | `requireCache` | `rc` | HikerRuntime PRELUDE | HikerCacheFixTest | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 94 | `fetchCache` | `fc` | HikerRuntime PRELUDE | HikerCacheFixTest | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 95 | `getIP` | — | HikerHandbook.getIP | SpecApi175Test | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 96 | `md5` | — | HikerCrypto.md5 | CryptoTest | 已实现 | 支持字符串与 hiker://files/ 文件 |
| 97 | `getPrivateJS` | — | HikerCrypto.getPrivateJS | CryptoTest | 已实现 | AES 默认密钥加密 |
| 98 | `xpath` | — | HikerHandbook.xpath | SpecApi175Test | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 99 | `xpathArray` | `xpa` | HikerHandbook.xpathArray | SpecApi175Test | 已实现 | 按官方 8.83 规格补齐/对齐，详见 §7 与 HikerCacheFixTest
| 100 | `getHome` | — | HikerApi.getHome | RuntimeTest | 已实现 | 返回协议://host/ |

## 额外能力（非 `@JSAnnotation` 清单，但规则实际依赖）

| 能力 | 实现位置 | 测试 | 说明 |
|---|---|---|---|
| `$()` / `$.toString` / `.rule` / `.lazyRule` / `.param` / `.x5Rule` | `entry/src/main/resources/resfile/jvm-host/hiker/Hikerurl.js` + `HikerRuntime` | ModuleTest | 与 HikerView 资产同源，运行时自动注入 |
| `$.exports` / `$.require(path, importParam)` | `HikerRuntime.PLUGIN_EXT` | ModuleTest | 支持 `hiker://page/<path>`、页面名、`hiker://files/`、`file://`、`http(s)`；占位缓存防自引用递归；`?rule=` 跨规则查找 |
| 全局 `require(url, options, version)` | `HikerRuntime.PLUGIN_EXT` | ModuleTest | 远程代码抓取后在全局作用域执行 |
| `storage0.*`（官方 8 方法）+ `_globalMap` / `globalMap0.*`（8 方法，进程级共享） | `HikerRuntime.PLUGIN_EXT` + `HikerSession.GLOBAL_MAP` | ModuleTest/P1P2SpecTest | `storage0` 仅 get/put/set 8 方法；`globalMap0` 独立后端 LRU 4000，含 `has/clear` 4 方法 |
| `setPublicItem/getPublicItem/clearPublicItem` | `HikerApi` + `HikerStore` | ModuleTest | 跨规则公开存储（`storage/public.json`） |
| `request("hiker://page/xxx")` | `HikerApi.doFetch` + `HikerRuleParser.parsePage` | ModuleTest | 返回页面规则 JSON（含 `path/name/rule` 原始字段） |
| `refreshPage/setPageTitle/setPagePicUrl/setTextColor/addListener/showLoading/hideLoading/confirm/showSelectOptions/getAppVersion/openWeb/copy` | `HikerApi`（降级）+ `HikerRuntime.PRELUDE` | ModuleTest | 无 UI 宿主下安全 no-op 或记录 session 状态；结果列表变更类 API 已实现真实内存列表操作 |
| 别名 `error`、`listen`、`exist`、`getCode`、`bf` | `HikerRuntime.PRELUDE` | RuntimeTest/StoreTest/ModuleTest | 与 JSEngine alias 对齐 |
| 安全 DOM 辅助 `pdfa/pdfh/pd/pdfla/joinUrl/defaultParser` | `HikerApi` + `HikerRuntime.PRELUDE` | RealSampleTest | JS 侧仅持有 `__hikerDom` 整数句柄，底层复用 `HikerSelector`，避免 Java DOM 对象泄漏到 Rhino |

## 已知缺口与影响（C12-4 快照）

1. **UI 组件型页面无法渲染**：聚合影视 `CommentAvatar`/`NativeCarousel`/`FloatingCategories`/`ExpandableIntro`/`BannerCarousel`/`MovieDetailHeader` 依赖 `Packages.androidx.*`、`java.lang.Runnable`、`Context.enter/exit`（沙箱禁止 Java 互操作）。运行时表现为该页面 `$.require` 抛错 → 被规则自身 `try/catch` 吞掉并 `log` → 列表/详情主体仍可生成，仅缺失这些装饰性组件；详情元数据由 `HikerRule.toDetailVod` 从 `nativeView.item` 兜底提取。
2. **数据层 Java 互操作缺口**：聚合影视 `Mino`/`dsx`/`dxdata`/`VQ41`/`dmhdata` 使用 `java.net.URL`、`java.io.*`、`javax.crypto.Cipher`、`MessageDigest`、`GZIPInputStream`、`BigInteger`、`java.lang.reflect.Array`。沙箱 ClassShutter 仅放行 `org.mozilla.javascript.*` 与 `hiker.*`，这些页面会失败并被上层降级（如 `jzdata` 中 `try/catch` 后走兜底频道）。后续 C12 逐样本记录实际影响；若确需，可在 C10 后续迭代提供等价的纯 JS/内置 API（如 `fetch`/`base64`/`aes`/`md5`/`gzip`）而非放开 Java 互操作。
3. **`pdfh/pdfa/pd/pdfla/joinUrl` 已通过安全整数句柄实现；`xpath/xpa` 已提供轻量子集**：C12-4 已补齐 DOM 辅助 API（见 `RealSampleTest` 400.js 风格样本），`HikerApi.invoke` 统一经 `HikerJs.toJs` 转换返回，避免 Java 集合/DOM 对象泄漏到 Rhino；`xpath/xpathArray` 转发 `HikerHandbook.xpath/xpathArray`（见 `SpecApi175Test`）。
4. **远程模块缓存（`requireCache/fetchCache/deleteCache`）已实现并修复**：`HikerRuntime.PRELUDE` 提供 `rc/fc` 与按规则存储的键清理；修复 `requireCache` 未定义 `options` 与 `deleteCache` 误清 `MyVar` 的问题，配套 `HikerStore.listItemKeys` 与 `HikerApi.listItemKeys`（见 `HikerCacheFixTest`）。
5. **X5/WebView/云剪贴板/下载/登录态/宿主列表类 API 已安全降级**：属 UI 或平台能力，非 TVBox 解析链路必需；相关 JS 可见名均不抛 ReferenceError，返回空值或空操作。

## 官方 8.83 · 175 可见名对齐（2026-12-26）

对照 `hjdhnx/hiker-miniapp-spec` §7（159 个 `@JSAnnotation` Java 名 + 16 个净新增 alias = 175 个 JS 可见名），实现状态：**175 / 175 覆盖，缺失 0**。审计与落地详情见 `docs/hiker/spec-gap-audit.md` §7。

| 类别 | 新增/纠偏内容 | 实现位置 |
|---|---|---|
| 第二套选择器 | `_pdfh` / `_pd` / `_pdfa` / `_pdfl`（`HtmlParser`，与 `pdfh/pdfa/pd` 的 `CommonParser` 语法不同） | `HikerHtmlParser.java`、`HikerApi.java`、`HikerRuntime.java` |
| 文本与 UA | `toCorrectJSONString`（只接受对象，失败返回字面量 `'null'`）、`getUaObject` | `HikerHandbook.java`、`HikerApi.java` |
| 变量与代码缓存 | `putVar2`、`cacheCode0`、`cacheCode`、`closeMe` 空操作 | `HikerApi.java`、`HikerRuntime.java` |
| 别名与语义纠偏 | `ewr`、`fcbw`；`refresh` 绑定 `setPageReverse`；`getAppVersion()` 改数值 `883`；`getColTypes()` 55 项 | `HikerRuntime.java`、`HikerApi.java`、`HikerHandbook.java` |
| 阅读/代理/脚本 | `getEpubContent0`、`proxyClearM3u8`、`getJsPlugin`、`getJsLazyPlugin` | `HikerApi.java`、`HikerRuntime.java` |
| 宿主/UI/安全降级 | `addWebProxyRule`/`removeWebProxyRule`/`refreshWebProxyRule`/`png2Ts`/`refreshReadData`/`refreshVideoSource`/`findJavaClass`/`getCurrentActivity`/`checkPrivacyPassword`/`getPrivacyPasswordLen`/`isLogin`/`justTestSign`/`copyFiles`；`loadJavaClass` 保持安全禁用 | `HikerApi.java`、`HikerRuntime.java` |

离线验收：`tools/jvm-host/test/SpecApi175Test.java`（已纳入 `scripts/hiker-verify/run_offline_regression.sh`），回归结果 **12 PASS, 1 KNOWN, 0 FAIL**。

## P1/P2 规格对齐落地（2026-12-26）

在 175 可见名全覆盖基础上，继续对齐官方语义与运行时细节（详见 `docs/hiker/spec-gap-audit.md` §8）：

| 类别 | 纠偏/补齐内容 | 实现位置 |
|---|---|---|
| 文件存储 | `readFile(filePath, mode=1)` / `saveFile(filePath, content, mode=1)`：`mode` 为 AES 加解密开关（非追加/覆盖），仅纯文件名生效；规则密钥存规则 storage `'i--'` 键自动生成 | `HikerRuntime.java`、`HikerApi.java`、`HikerStore.java` |
| 作用域存储 | `storage0` 收敛为 8 个 get/put/set 方法；新增 `_globalMap` 与 `globalMap0`（8 方法，进程级共享，LRU 4000） | `HikerRuntime.java`、`HikerApi.java`、`HikerSession.java` |
| `plugin.js` | 补齐 `console`/`config0`/`config`/`isFromHistoryPage`/`uneval`/`cacheCode`/`getEpubContent`/`$.extend`；`addListener`/`confirm`/`requirejs`/`require` 4 处绑定改写 | `HikerRuntime.java` |
| 注入键与错误行号 | `showSelectOptions` 回调注入 `MY_INDEX` 与 `input`；`MY_PRE_LINE` 仅统计开头连续前导行，`setError` 按 `N - MY_PRE_LINE - 1` 换算行号并截断 2000 字符 | `HikerRuntime.java`、`HikerApi.java`、`HikerSession.java` |
| 资源白名单 | `hiker://assets/` 仅放行 `home.js`、`beautify.js`、`crypto-java.js`、`wasm.js`、`translate/`、`localmanager.txt` | `HikerStore.java` |

离线验收：`tools/jvm-host/test/P1P2SpecTest.java`（已纳入 `scripts/hiker-verify/run_offline_regression.sh` 与 `scripts/hiker-verify/check_invariants.py`），当前回归结果 **13 PASS, 1 KNOWN（RuleTest 既有）, 0 FAIL**，不变量 **9 PASS, 0 FAIL**。

## 离线测试映射

| 测试 | 覆盖 |
|---|---|
| `tools/jvm-host/test/RuntimeTest.java` | 结果回调、helper API、错误与 preResult、沙箱拦截、evalJs、超时 |
| `tools/jvm-host/test/SelectorTest.java` | `HikerSelector` 选择器语法与 js 后处理 |
| `tools/jvm-host/test/HttpTest.java` | fetch/request/post/batchFetch、URL 增强、gzip、响应上限 |
| `tools/jvm-host/test/ParserTest.java` | 列表/搜索/详情/子页面/lazyRule/preRule/最新章节 |
| `tools/jvm-host/test/StoreTest.java` | 变量/规则存储/虚拟文件/私有文件/路径穿越 |
| `tools/jvm-host/test/CryptoTest.java` | base64/URL/AES/RSA/RC4/md5/CryptoJS/私有 JS |
| `tools/jvm-host/test/ModuleTest.java` | $.require/$.exports/Hikerurl/storage0/页面请求/UI 降级/公共存储/协议分类/结果列表变更 |
| `tools/jvm-host/test/CompatTest.java` | C12-2 Rhino ES6 兼容预处理（对象简写/模板字符串/动态 eval） |
| `tools/jvm-host/test/RealSampleTest.java` | C12-4 真实 400.js 风格样本：pdfa/pdfh/pd/lazyRule/const/箭头/数组解构/home/category/search/detail/play |
| `tools/jvm-host/test/JuheProbe.java` | C12 样本 2 真实聚合影视规则离线诊断（不依赖外网） |
| `tools/jvm-host/test/SpecApi175Test.java` | 官方 175 可见名对齐：`_pdfh/_pdf/_pdfa/_pdfl`、`toCorrectJSONString`/`getUaObject`/`getColTypes`/`putVar2`/`cacheCode`/`getJsPlugin`、`ewr`/`fcbw`/`getAppVersion()===883`/`refresh` 语义、宿主/UI/安全降级 |
| `tools/jvm-host/test/P1P2SpecTest.java` | P1/P2 规格对齐：`readFile/saveFile` AES `mode`、`storage0`/`globalMap0`/`_globalMap` 拆分、`plugin.js` 导出与 4 处绑定改写、`MY_INDEX` 回调、`hiker://assets/` 白名单、`MY_PRE_LINE` 行号换算 |
| `tools/jvm-host/test/RuleTest.java` | C11/D1 HikerRule → TVBox Spider 全链路与 UI 控件过滤 |
