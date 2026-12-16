# tvbox-harmony 全面代码审查报告（性能 / 内存 / 稳定性）

日期：2026-12-16
范围：`entry/src/main/ets`（~29K 行 ArkTS）+ `entry/src/main/cpp`（qjs_napi / jvm_napi / dexvm_napi）
方式：3 路并行只读审计（ArkUI 前端 / API·引擎·网络层 / native C++），关键条目已人工回读代码核验。
说明：纯静态审查，未真机 profiling；标「实测」的仅为代码路径确认。**本次只出建议，未改代码。**

---

## P0（必须优先修：崩溃 / 资源泄漏 / 界面卡死级）

### P0-1 「全源状态」聚合搜索 151 源无上限并发 + 不释放 spider + O(N²) 合并
- 位置：`entry/src/main/ets/pages/DetailPage.ets:266-312`
- 证据：`startAggregateSearch()` 对 `getSearchableSources()` 全部源直接 `tasks.push(searchOneSource)` 后 `Promise.all(tasks)`；`searchOneSource` 每源完成后 `this.searchResults.slice()` 全量复制再 push；全流程不调用 `clearSpider(key)`。
- 影响：152 源同时发起 HTTP + 创建大量 QuickJS 上下文 / JVM 调用；每源结果写回触发整页 `@State` 重建，O(N²) 拷贝；内存暴涨、主线程卡死。
- 建议：直接复用 `SourceViewModel.multiSearchStream`（已有 8 并发 + 10s 超时 + 每源 `clearSpider`），或抽通用有界 worker；结果批量/节流合并，key 用稳定 `sourceKey + '_' + id`。

### P0-2 LocalProxyServer 每个 HLS/DASH 分片请求泄漏 HTTP 客户端
- 位置：`entry/src/main/ets/util/LocalProxyServer.ets:329`、`:377`
- 证据：`const client = http.createHttp()` 后 `client.request(...)`，全文件无任何 `destroy()` 调用。
- 影响：播放期间每个 m4s 分片、每次 sidx 拉取泄漏一个 native `HttpRequest` 句柄与缓冲，长视频播放内存/句柄持续上涨。
- 建议：两处改 `let client: http.HttpRequest | null = null; try { ... } finally { if (client) try { client.destroy(); } catch {} }`，或复用有限客户端池。

### P0-3 同步 HTTP 无总截止时间 / 无响应体上限，且运行在 ArkTS 主 JS 线程
- 位置：`entry/src/main/cpp/qjs_napi.cpp:363-510`、`:524-569`；调用方 `QuickJsEngine.ets:208,234`、`DrpyEngine.ets:409,483`
- 证据：只有 `SO_RCVTIMEO/SO_SNDTIMEO = 15s`（单次 recv），读循环无总 deadline；`resp.append(buf,n)` / chunked 重组 / `escapeJson` / JSON 每次全量复制，无 `Content-Length` 或大小限制。QuickJS 的 eval/call 是 NAPI 同步调用，发生在 ArkTS 单 JS 线程。
- 影响：慢速响应（每 14s 一个字节）可永久阻塞；大响应有 5~6 倍峰值内存；任何 QuickJS 源慢请求会冻结 UI 整个事件循环（扫描时 8/12 个 async worker 实际串行）。
- 建议：加绝对 deadline（每次读写前检查剩余时间）+ body 上限（如 8MB）；限制复制的中间串；长期把 qjs HTTP 改 native 异步或放 worker；短期给 fetchUrl 硬超时。

### P0-4 QuickJS 无内存上限 / 无中断机制
- 位置：`entry/src/main/cpp/qjs_napi.cpp:574-577`（`JS_NewRuntime/JS_NewContext` 后无 `JS_SetMemoryLimit` / `JS_SetInterruptHandler` / `JS_SetMaxStackSize`）
- 影响：任意第三方书源脚本死循环或大内存分配 → 应用永久卡死或 native OOM 被杀；`Promise` 微任务循环仅 200000 次上限（`:682-688`），无时间预算。
- 建议：为每个 runtime 设 `JS_SetMemoryLimit`（64~128MB）+ `JS_SetInterruptHandler` 按单调时钟超时/取消标志；超时返回错误并销毁上下文；微任务循环加时间预算。

### P0-5 全源检测超时不取消底层请求，且可能销毁仍在执行的上下文
- 位置：`entry/src/main/ets/pages/SettingsPage.ets:1753-1785`、`:1817`；`ApiConfig.ets:953-1001`
- 证据：`Promise.race([getHomeContent, timeoutP])` 超时只 reject 并清定时器，底层 `httpGet`（默认 20s×3）与 QuickJS 调用继续跑；`:1817` 对每个源完成后调用 `clearSpider(key)`；超时源结果仍会回写诊断并污染 UI 状态。
- 影响：扫描结束后仍有大量后台请求/JS 执行；销毁可能正在被 native 使用的 QuickJS 上下文有崩溃风险；12 worker 易被慢源占满。
- 建议：给 HTTP/Spider 增加可取消 token（保存 `HttpRequest` 句柄并 destroy）；超时后标记代际丢弃结果而非立即 destroy，待底层 settle 再释放；`probeEmptySources` 旧入口补 `clearTimeout` + `clearSpider`。

### P0-6 `loadConfigs` 无互斥锁，可与 `loadConfig` 并发销毁正在使用的 spider
- 位置：`entry/src/main/ets/api/ApiConfig.ets:222-227`（`loadConfig` 有 `configLoading` 保护）对比 `:332-526`（`loadConfigs` 完全未检查/置位）；调用点 `HomePage.ets:379`、`SettingsPage.ets:932`
- 影响：后台刷新配置与用户操作并发时，`resetConfigData` 对所有 `spiders/jsSpiders` 调用 `destroy()`，可能释放首页/检测正在使用的 QuickJS/Drpy 上下文 → native 崩溃；两路 Preferences 写互相覆盖。
- 建议：统一配置加载锁（single-flight），`loadConfigs` 与 `loadConfig` 共用 `configLoading` 或独立互斥；加载前等待/串行化，加超时和代际号。

---

## P1（明显性能退化 / 内存增长 / 卡顿，应尽快修）

### P1-1 QuickJS/Drpy 上下文与 spider 缓存无上限、无 TTL
- 位置：`QuickJsEngine.ets:24`（`contexts` Map）、`DrpyEngine.ets:33`（`engines` Map）、`ApiConfig.ets:92-93`（`spiders/jsSpiders`）；清理点仅 `clearSpider` 的 5 处调用。
- 影响：每访问一个 JS/drpy 源常驻一个 QuickJS runtime（含源码/堆，drpy 引擎约 1MB/份）；换源/搜索/详情聚合后内存只增不减。
- 建议：给 spider/上下文加 LRU + 空闲 TTL（如 4~8 个 / 60s），淘汰时 `destroy()`；批量操作统一 `finally { clearSpider(key) }`；`JsSpider.engineCache`、`GuardDexEngine.vmCache`、`JvmSpider.jarTasks`（失败也永久缓存）纳入清理/上限。

### P1-2 大量长列表未虚拟化（Scroll/Grid + ForEach）
- 位置：`HomePage.ets:1147-1228`（`cachedRows/ItemRows` 每行 ForEach）、`SearchPage.ets:398-404`、`DetailPage.ets:457-476`、`SettingsPage.ets:1989-2031`（全源状态 151 行）、`LivePlayPage.ets:1536-1567`（频道列表）
- 影响：首页翻页全量 `videoList.concat` 让历史卡片常驻节点树；搜索/状态每批新结果都全量 diff；key 含 index/易变字段导致整表重建。低端盒子滚动掉帧、内存高。
- 建议：统一 `List/Grid + LazyForEach` + `IDataSource`，增量 `notifyDataAdd/notifyDataChange`；key 用稳定业务 id；`ItemRows` 不在 build 中重分组。

### P1-3 豆瓣推荐 6 个 HTTP 串行、无 in-flight 去重、每次读写整份 Preferences
- 位置：`DoubanRecommend.ets:76-124`、`HttpUtil.ets:8-9,295-321`；调用点 `HomePage.ets:559`
- 影响：冷启动/缓存过期时 6 个请求顺序等待（单请求最坏 20s×3 重试），阻塞首页 loading 结束；`loadHomeContent` 重入（JVM 就绪重试 / onPageShow / 后台刷新）可能并发多轮；每次命中缓存也两次异步偏好读 + 全量 JSON.parse。
- 建议：`Promise.allSettled` 并发（或并发 2-3）+ 8s 超时；模块级 inflight Promise 去重；内存缓存解析结果（TTL 6h）；时间戳并入同一缓存对象一次读写；stale-while-revalidate，别阻塞首页主内容。

### P1-4 图片一次性全量预加载 + 全分辨率解码 + FIFO 缓存清理风险
- 位置：`NetworkImage.ets:16-21,45-59,165-194,270-330`；调用 `HomePage.ets:534,627`
- 影响：每次 `loadHomeContent`/翻页把整批 `videoList` URL 全部入队下载并 `createPixelMap()`（未指定 desiredSize，按原图解码）；缓存满 300 个按 FIFO `release()` 可能释放仍显示的 PixelMap；`syncLoad(true)` 在主线程同步解码。首页刚打开 CPU/内存峰值高、滚动抖；而且 line 534 预加载的是马上被豆瓣列表覆盖的源列表，豆瓣列表反而没预加载。
- 建议：仅预加载首屏/可视区附近；`desiredSize` 按卡片尺寸；LRU + 引用计数/延迟 release；去掉 `syncLoad(true)`；只预加载最终展示的数据源。

### P1-5 全源状态面板：每阶段回调整数组 slice + ForEach key 含易变字段
- 位置：`SettingsPage.ets:1375-1434`、`:2020-2031`
- 影响：每源完成/每阶段更新都 `findIndex + slice()` O(N) 复制数组、赋新 `@State`；ForEach key 拼接 `status/costMs/stage/message`，任意字段变化整行销毁重建。
- 建议：行状态存 `IDataSource`，按 key 维护 index，只 `notifyDataChange(index)`；key 固定 `item.key`；阶段更新按 16ms 帧合并，`statusDone/Ok/Fail` 合并成一次写。

### P1-6 设置页退页不停止全源扫描
- 位置：`SettingsPage.ets:232-250`（`aboutToDisappear` 未清 `scanTimerId`、未 `scanGeneration++`）
- 影响：离开设置页后 12 个 worker 继续请求/JS 执行并持续写已不可见页面的 `@State`，页面被闭包钉住；返回设置页可能叠加新一轮扫描。
- 建议：退页时 `scanGeneration++`、清 `scanTimerId`；给扫描加取消句柄；若需后台跑，移到全局 service 并限制生命周期。

### P1-7 LiveParser 去重 O(N²) + UI 线程同步解析大直播源
- 位置：`LiveParser.ets:44-77`、`LivePlayPage.ets:668-669`
- 影响：数千~上万频道逐行对组内已有频道线性查重、多次 `urls.includes`；解析在 `await httpGet` 后主线程直接跑，打开大源卡顿数秒。
- 建议：`Map<groupName, group>` + `Map<group+'\0'+name, channel>` + `Set` 去重 O(N)；解析移到 taskpool/worker 或分片让出主线程。

### P1-8 GuardRuleSpider 详情页重复整页解析（HTML ×9 / JSON ×24 次 parse+stringify）
- 位置：`GuardRuleSpider.ets:329-349`（8 次 `pickHtmlField` 每次内部 `parseHtml(html)` `:375-381`，`parsePlayList` 再 parse）、`:336-343` + `postProcessJson` `:393-404`（每字段 `JSON.parse + JSON.stringify + parseJsonList 再 parse`）
- 建议：`parseHtml(html)` 一次，传 root 给所有 `pickField`/`parsePlayList`；JSON 分支 `JSON.parse(body)` 一次，直接对 root 按 `detail.*.sel` 取值，去掉 `'[' + JSON.stringify(root) + ']'` 包装。

### P1-9 XmlParser 每个字段重复 `new RegExp`
- 位置：`XmlParser.ets:159,163,170`，每个 `<video>` 调用 `getTagContent` 约 16 次
- 建议：模块级 `Map<string, RegExp>` 缓存或一次遍历抽标签；`decodeXml` 合并替换。

### P1-10 HTTP 默认 20s × 3 次重试（最坏 60s），超时不取消
- 位置：`HttpUtil.ets:8-9,295-321`
- 影响：检测/搜索在高延迟源上放大 3 倍；JS 源还存在 `homeContent + homeVideoContent + categoryContent` 放大；超时后 `Promise.race` 不取消底层。
- 建议：按场景参数化：检测/搜索短超时 + 0~1 重试，普通加载默认；暴露取消句柄；对幂等 GET 才重试；评估复用 HTTP 客户端。

### P1-11 每次 `getHomeContent/getCategoryContent/getPlayContent` 都同步网盘和 B 站凭证到 JVM
- 位置：`SourceViewModel.ets:20,120,331` → `PanCredentialBridge.ets:28-55`（5 个 `PanConfig.get` + `BiliConfig.get`（每次 `PreferencesUtil.get`）+ JSON.stringify）
- 影响：151 源检测每源多 6 次异步调度；即便非 JVM 源也一样。
- 建议：加脏标记/内存快照版本号，无变更直接短路；只在凭证保存/ JVM 启动后同步；`BiliConfig.get` 加内存缓存；仅 csp_/jar 源调用。

### P1-12 `ensureGuardRules` 每次重读磁盘全部规则并多次重建索引，无 single-flight
- 位置：`ApiConfig.ets:854-870`、`GuardAutoRule.ets:654-691`、`GuardRuleStore.ets:320-367`、`GuardRuleSpider.ets:108-116`
- 影响：每次打开检测/配置加载读盘 + 解码 + 解析 96KB 内置规则并重建 Map（一次可能重复 2~3 次）；并发调用可能重复下载/解密 jar。
- 建议：按文件 mtime/size 缓存；`register*Rules` 增量更新而非全量清空重建；`ensureGuardRules` 加 single-flight Promise。

### P1-13 原生 HTTPS：握手/setup 失败泄漏 `mbedtls_ssl_context`；每次请求重建整套 TLS/CA
- 位置：`qjs_napi.cpp:440-444,500`（`if (tlsReady) mbedtls_ssl_free`，setup/handshake 失败时 tlsReady=false）；`:372,392-444` 每次 `getaddrinfo` + `entropy/ctr_drbg/config` + 重新解析 216KB CA bundle + 每次新建 socket/`Connection: close`
- 建议：`tls` 分支只要初始化过就无条件 free ssl；全局缓存解析后的 `mbedtls_x509_crt` + `mbedtls_ssl_config` + DRBG（加锁），至少减少每次 CA 解析；考虑 keep-alive/DNS 短缓存。

### P1-14 JVM 同步调用阻塞 JS 事件循环；JNI 全局 `JNIEnv*` 线程绑定
- 位置：`jvm_napi.cpp:47`（全局 `g_env`，多处同步 JNI 调用使用）、`:508-547`（`guardWarmup` 同步最长 15s）；调用 `JvmSpider.ets:333`、`LocalProxyServer.ets:269,482`、`PanCredentialBridge.ets:46`
- 影响：`guardWarmup` / `callProxy` 代理分片在播放期间同步跑在主线程 → UI 卡死/掉帧；若未来调用迁到 worker 用 `g_env` 直接崩。
- 建议：为 `guardWarmup/callProxy/setPanCredentials` 提供 async_work 版本；JNI 入口统一 `GetEnv + AttachCurrentThread/DetachCurrentThread`，不要长期保存主线程 `JNIEnv*`。

### P1-15 JVM 日志钩子无锁改 `std::string` + 每条日志 `fopen/fclose`
- 位置：`jvm_napi.cpp:82-107`
- 建议：加锁或改 `write(2)`/固定缓冲直接追加（fatal 路径尽量 async-signal-safe）；保持文件句柄/降低写盘频率；限制单行长度。

### P1-16 PlayerPage / LivePlayPage 定时器与生命周期清理不完整
- 位置：`PlayerPage.ets:621-632`（局部 `surfaceTimer` 未存字段）、`:1059-1066`（每 5s 全量序列化保存进度）、`LivePlayPage.ets:352,533,289`（`surfaceTimer`、`gestureHudTimer`、`loadTimeoutId` 等退页/后台未全清）
- 影响：退页后最多残留 3s 轮询与超时回调（可能在后台触发切源/准备播放）；每秒 `sysTime/netSpeed` 写 `@State`；每 5s 复制整个 `epProgress` Map + JSON + DB 写。
- 建议：所有 timer 存字段并在 `aboutToDisappear/onPageHide` 清理；进度保存 15~30s 或暂停/退页时增量写；秒级 UI 状态合并/仅变化时赋值。

### P1-17 设置页源状态刷新 O(keys × records) 扫描
- 位置：`SettingsPage.ets:1331-1350`（`refreshSourceStatus` 每源 `getSourceRecords(key,1)` 倒序扫全 2000 条 `records`）、`ParseDiagnostic.ets:88-122`（`splice(0,n)` 每次 push 移位、`summarize` 全表扫）
- 建议：`latestBySource` 足够支撑每源最新结果；`summarize` 改为按源维护聚合计数（ok/fail/lastErr）或环形缓冲；刷新时从缓存取数一次。

### P1-18 直播页每行 `.animation()` + 频道列表共享大量 `@State`，切组/选台重建整表
- 位置：`LivePlayPage.ets:1536-1567`、`:906-941`（每次上/下一台重建二维排序数组 + `localeCompare` 全量排序）
- 建议：缓存排序结果（源变更才失效）；列表 `LazyForEach`；去掉逐行隐式动画，用状态样式。

---

## P2（可随版本迭代清理 / 局部优化）

1. `LocalProxyServer.ets`：`siteJars` 换配置不清理；`hlsCache` 12 条粗暴 clear；每请求新建 `TextEncoder/Base64Helper`；`xmlAttr` 每次 `new RegExp`；跨 TCP 分包用 `String.fromCharCode(...bytes)` 拼接可能截断/栈溢出。
2. `GuardRuleSpider.homeCache` 仅 size>=50 FIFO 淘汰，不按 TTL 清理过期项；`resolvedBase` 无上限。
3. `JsSpider.clearEngineCache` 无调用；`JvmSpider.jarTasks` 失败结果永久缓存，`guardWarmed` 无随配置清理。
4. `GuardDexEngine.vmCache` 无上限且 `clearCache()` 全仓 0 调用（若启用实验路径每个 jar 常驻一个 VM）。
5. `GuardAutoRule` 中间产物 `src_*.jar/jar/payload` 不清理，长期占磁盘。
6. `VideoParseRuler.resolveVideoUrlAuto` 每个解析接口 5s `setTimeout` 成功后不清理。
7. `PanConfigPage` 首次进入 `aboutToAppear + onPageShow` 两次全量 `reload()`（12 个串行读取）；每次击键赋根 `@State` 对象导致整页 build。
8. `HomePage` 推荐面板切筛选 `filterVersion` 参与 ForEach key 导致整个筛选面板重建；`ForEach(getSources())` 每次 build 重算过滤 + `PreferencesUtil.getSync`。
9. `VodCard` `@Prop item: VodItem` 深拷贝整对象，只用到 5 个字段；可改只传基本字段或 `@ObjectLink`。
10. `SearchPage` `refreshFiltered` 在一个 `animateTo` 内重复调用 + 非动画状态也包 animateTo（`:185-194`）；退页不取消 `multiSearchStream`。
11. `DetailPage` `getCurrentSeries()` 每次调用 slice+reverse，在 LazyForEach 单元格 build 内多次调用；Grid 高度随集数增长削弱虚拟化；`aboutToAppear` 与 `onPageShow` 首次 `loadWatched()` 重复。
12. `ParseDiagnostic` 2000 条 `splice(0,n)` 每次 push O(n)。
13. `qjs_napi.cpp` `Create` 持全局 `g_mutex` 执行 boot eval；响应体多次全量 copy（`resp→body→escapeJson→JSON→JS string`）；`jsonHeaders` 逐字符 `+=` 无 reserve；`JS_ParseJSON` 异常未清理。
14. `jvm_napi.cpp` 每次 JNI 调用重新 `FindClass/GetStaticMethodID`；每个 async job `Attach/Detach`（可用少量常驻 worker 或线程局部缓存）；`napi_create_async_work` 失败未检查；`sigsetjmp` JVM 启动崩溃保护是死代码（`g_inJvmStart` 从未置 1）。
15. `dexvm_napi.cpp` / `GuardDexEngine`：`dexvm_load` 同步解析大 dex 在主线程；Rust 全局 `static mut CTXS` 无锁（当前单线程安全，未来迁移会 UB）。
16. CMake 未显式设 `-O2`/Release；当前 debug 构建产物实测 `-O0 -g`，含 QuickJS 33 万行解释器（需确认 release 是否由 hvigor 注入优化，建议显式设置并验证）。
17. `ApiConfig.loadConfig/loadConfigs` 整份配置 JSON 写盘（多 URL 串行拉取可 `Promise.allSettled`）。
18. `DoubanRecommend` 每次命中缓存仍两次 `PreferencesUtil.get` + 全量 parse（已在 P1-3）；
19. `AppStorage`/`@StorageProp` 5 个探测进度字段频繁写，驱动设置页/首页重绘；合并为一个进度对象并按帧节流。
20. 搜索/详情聚合退页不取消：`multiSearchStream` 无取消参数，旧 worker 继续跑完并写已销毁页面状态。

---

## 建议修复顺序（按 ROI）

1. **立即修（1~2 小时级）**
   - P0-2 `LocalProxyServer` 两处 `client.destroy()`（播放内存泄漏，改动 10 行）。
   - P0-1 `DetailPage` 聚合搜索改 `multiSearchStream`（避免 151 并发风暴）。
   - P0-6 `loadConfigs` 加互斥（防并发销毁上下文崩溃）。
   - P1-13 原生 `ssl_free` 泄漏 + CA 配置缓存（HTTPS 稳定性/性能）。
2. **本轮性能主轴**
   - P0-3/P0-4/P0-5：同步 HTTP 加 deadline/size 上限、QuickJS 内存上限+中断、检测超时可取消且不提前 destroy。
   - P1-1 上下文 LRU/TTL、P1-2 列表虚拟化、P1-3 豆瓣并发+去重、P1-4 图片预加载/解码收敛。
   - P1-8/P1-9/P1-7 解析器单次解析 + O(N) 去重 + 正则缓存。
3. **随后**
   - P1-10~P1-18、P2 批量清理。

## 核验过的“不是问题 / 已有防护”（避免误改）
- `PreferencesUtil` 有 `prefStore` 内存缓存，不是每次读盘（`PreferencesUtil.ets:9-28`）。
- `scanAllSources` 本身有 12 并发上限、每源 `finally` 清超时定时器、完成后 `clearSpider`（`SettingsPage.ets:1726,1771-1772,1817`）。
- `HttpUtil` 4xx 不重试（`fatal` 标志，`:307-316`）；`JvmSpider`/`CspSpider` 的 HTTP client 有 `finally destroy`。
- `GuardRule` 正则已有 200 上限缓存（`GuardRule.ets:159-173`）。
- `Ctx` UAF 已于 `be39d50` 修复（禁拷贝 + 直接构造）；`shared_ptr` 保活正确，JNI 局部/全局引用未见常规泄漏。


---

## 修复进度（2026-12-16 当日）

已按报告逐项修复并独立提交（34 个 commit，从 `480b760` 到 `13f0026`），每批都通过 `hvigorw assembleHap --no-daemon` 编译验证。
- P0：6/6 全部修复。
- P1：已修 14/18（上下文 TTL/LRU、搜索/详情/状态列表虚拟化、豆瓣并发去重、图片预加载收敛、退页取消扫描、LiveParser O(N)、规则解析一次、正则缓存、HTTP 参数化、凭证同步短路、single-flight、TLS/CA 缓存、JVM 日志锁、定时器清理、剧集缓存、增量状态刷新、排序缓存）。
- P2：已修 10/20（native 优化/锁、缓存清理、TTL、定时器、重复 reload 等）。

**未做（避免影响功能的风险项，需专项验证后再动）**：
1. HomePage 内容区 `Scroll + ForEach(cachedRows)` 改 LazyForEach（涉及首页翻页/行分组结构，改动面大）。
2. LivePlayPage 频道列表 LazyForEach（分组切换逻辑耦合）。
3. JVM 同步调用改异步：`guardWarmup` 最长 15s、`callProxy` 走主线程、全局 `g_env` 线程绑定（需配套 native async_work 与调用方 await）。
4. PanConfigPage 输入框逐键触发整页刷新的组件拆分。
5. LocalProxyServer 剩余项（hlsCache TTL、`siteJars` 配置清理、TextEncoder 复用、分包 HTTP 解析）。
6. ApiConfig 多配置串行拉取/整份 JSON 写盘去抖。
7. JNI `FindClass/GetStaticMethodID` 缓存、async_work 失败处理、JVM 启动崩溃保护死代码、dexvm 同步加载。
8. `VodCard` 的 `@Prop VodItem` 深拷贝优化。


---

## 第二轮继续修复（2026-12-16）

继续按风险从低到高处理上一节剩余项，均独立 commit 并逐批 `hvigorw assembleHap` 通过：
- `fix(P2): 多配置地址并行拉取并保持顺序合并;配置JSON内容未变时跳过重复写盘`（ApiConfig）+ ArkTS 对象字面量类型改接口
- `fix(P2): 网盘Cookie输入改为就地编辑草稿,避免逐键重赋@State触发整页重建`（PanConfigPage）
- `fix(P1): JNIEnv改为按线程GetEnv/Attach并线程局部缓存,消除跨线程使用启动env的UB` + `缓存SpiderRunner静态方法ID` + `async_work失败reject清理`
- `fix(P1): guardWarmup调度到native worker线程(guardWarmupAsync),callProxy改异步(callProxyAsync),避免主线程阻塞`（JvmSpider / LocalProxyServer）
- `fix(P1): 首页长列表改可视窗口渲染(前后等高占位保持滚动高度)`（HomePage）
- `fix(P2): HLS缓存加30分钟TTL,复用TextEncoder/Base64Helper`（LocalProxyServer）
- `fix(P2): Guard规则生成后清理jar/payload解压中间产物`（GuardAutoRule）
- `fix(P2): VodCard改用轻量@Prop(pic/note/title)展示,避免整个VodItem深拷贝`
- `fix(P1): 直播频道列表改可视窗口渲染(上下等高占位)`（LivePlayPage）
- `fix(P2): 移除未安装的JVM崩溃sigsetjmp死代码`

**仍保留未动（原因）**：
1. `dexvm_napi.cpp` loadDex 同步加载 + Rust `libdexvm` 的 CTXS 全局锁：dexvm 是预编译 Rust 静态库/Go 桥，同步改异步需要新增 NAPI async 并改 GuardDexEngine/CspSpider 的同步 API 签名（实验路径），且 CTXS 锁需重编 Rust 库；保留现状并在此记录。
2. LocalProxyServer `siteJars` 在配置切换时的清理：`registerProxyJar` 为按次注册、无配置版本钩子，清理会涉及代理请求并发时序；保留现有按需注册。

## 真机验证（2026-12-16，192.168.1.62:29694）
安装 `com.wyf.tvbox-0.1.0-20261216-125703-perf.hap`（SHA256 297e315e...）后：
- 冷启动首页：`loadHomeContent finished seq=1` + 推荐页豆瓣「热门电影 10 部」正常显示（无需切换 Tab）。
- 推荐页点击豆瓣条目：进入搜索页自动跨源搜索，左侧来源计数（咕噜 2 / 木偶 1 / 虎斑 2…）与右侧卡片正常；切换来源后右侧结果同步刷新。
- 设置→数据→全源解析状态：四按钮两行等宽排布（检测全部源/关闭、仅看失败/仅看成功），无溢出；点「仅看成功」过滤生效（按钮变为「显示全部」，列表只剩成功项），状态列表正常渲染。
- 全源检测：142 个源全部跑完（成功 64 / 失败 78），进度文本与按钮「检测中…→检测全部源」正常切换，进程存活无闪退。


### 关闭飞书后的补充真机测试
- 首页推荐：豆瓣「热门电影 10 部」正常显示；点「电影」Tab 正常加载该源分类（fyyy 返回占位内容，非页面崩溃）。
- 搜索：豆瓣条目 → 搜索页自动跨源搜索；搜索「巨兽！」时 全部来源 7 条（快映 5 / 爱看 1 / 影视非凡 1），点「快映」右侧同步为 5 条。
- 详情聚合：点搜索结果进入详情聚合，51 源流式搜索（进度 46/51 → 完成 61 条可播放资源），无闪退。
- 无播放线路详情页：显示「该源暂无播放线路 / 跨源搜索可播版本」，点击后正常再次聚合。
- 关于页：运行时诊断显示 版本0.1.0 / 源142（可用64）/ 解析9个 / 方向跟随系统 / 数据目录；JVM 诊断页 JRE 探测 `libs/arm64/jre modules OK, libjvm OK`。
- 直播页：成功加载频道（线路 1/60），当前默认直播源 `epg.pw/test_channels.m3u` 播放时 AVPlayer 报 `HLS download m3u8 fail NET_ERR`（源不可达），显示「直播加载失败 / 重试」错误态，进程未崩溃。
- 未覆盖：视频/VOD 实际播放页（本次未点进有播放线路的结果）、直播频道列表窗口滚动的观感验证（直播源不可用，频道列表未展开）。


---

## 第三轮推进（2026-12-16 下午，按建议优先级）

### P1-4 图片剩余三项（commit `338d739`）
- `NetworkImage` 解码改 `createPixelMap({desiredSize})`：先 `getImageInfo()` 按 `<=480x720` 等比降采样；`ImageSource.release()` 及时释放。
- 缓存改 LRU（命中移到队尾）+ `PixelMap` 活跃引用计数 `activeRefs`/`pendingRelease`：被组件持有的图片淘汰时不立即 `release`，等最后引用释放再释放；组件 `aboutToDisappear`/换 URL 释放引用。
- `Image(pixel)` 去掉 `.syncLoad(true)`（改 false）。
- `HomePage` 去掉会被豆瓣推荐覆盖的源列表预加载，改为豆瓣最终列表首屏 20 张预加载。

### P1-10 检测/搜索短超时（commit `ee7068b`）
- `Spider` 增加 `requestTimeoutMs/requestRetries` 与 `protected req()`；`Spider/T2/T4/Xbpq/Js/GuardRule` 的 `httpGet` 统一走 `this.req()`。
- `SourceViewModel.getHomeContent/getCategoryContent/searchContent` 支持可选 `(timeoutMs, retries)` 并在取到 spider 后设置；全源检测传 `10000ms/0 retry`；搜索流底层 `max(3000, timeoutMs-1000)ms/0 retry`。
- 真机全源检测 142 源结果仍为成功 64 / 失败 78，与之前一致；搜索正常。

### qjs / LocalProxy 剩余项（commit `029edbb`）
- `LocalProxyServer`：`xmlAttr` 正则缓存；socket 大包改 `bytesToLatin1` 分块（避免 `String.fromCharCode(...bytes)` 栈溢出）；HLS 缓存改 LRU + TTL 清理（不再 `size>12` 整表 clear）；复用 `TextEncoder/TextDecoder`；`JvmSpider.destroy()` 调用 `unregisterProxyJar`。
- `qjs_napi.cpp`：`jsonHeaders` 预分配 reserve；`fetchUrl` 非 chunked 原地 `erase` + `move`、chunked 直接写 `hr.body`；`doHttpFullJson` 预分配拼接；`JS_ParseJSON` 异常时清理挂起异常。

### 额外发现并修复（commit `a7e2a69`）
- 搜索流式聚合多线程并发进入 `cachedMethod` 时，`g_methodCache`（`std::map`）无锁读写；已加 `g_methodCacheMutex`，避免多 FFRT 线程并发搜索时的数据竞争。
- 真机观察：部分 JVM 源（觅盘/酷乐/百酷/趣盘）脚本自身抛 `java.lang.StackOverflowError`，Hitrace/DFX 记录 SIGSEGV（HotSpot 信号式检测）但主进程存活、搜索继续返回；非本次改动新增，属源脚本自身递归问题。

### 后续小项（commit `3716564` / `e422f4c` / `24ef1cf`）
- `ParseDiagnostic` 诊断记录攒 200 条再截断，避免每次 push 都 `splice` 前移 2000 项。
- `jvm_napi.cpp` JVM 日志钩子复用常驻 `FILE*` + 每行 `fflush`，不再逐行 `fopen/fclose`；路径切换统一关旧句柄。
- `ApiConfig` 空源探测 4 个 AppStorage 进度字段按 150ms 节流合并，探测结束立即 flush。

### 真机验证（安装各阶段 HAP）
- `338d739`：首页/推荐海报全部正常加载，切「电影」再切回推荐无裂图/空白/崩溃。
- `ee7068b`：搜索「以他人之名」正常并流式返回；全源检测 142 源完整跑完（64 成功/78 失败）。
- `029edbb`/`a7e2a69`：搜索聚合正常，进程存活；JVM 源 StackOverflow 属源脚本自身。
- 批 3（日志/诊断/进度节流）：冷启动首页正常（JVM 启动竞态后自动重载 `loadHomeContent result sortList=4 videoList=24`），进程存活。


## 第四轮继续修复（2026-12-16 下午）

- `03c7e9d` fix(P2): 详情页首次进入去掉 `aboutToAppear.loadWatched()` 重复读取，统一由 `onPageShow` 加载已看进度。
- `6122f63` fix(P2): 搜索开始时清空结果/loading 状态直接赋值，不再包在 `animateTo` 里驱动整个 Grid 动画。
- `c2de9a9` fix(P1): JVM async worker 改用 `getJniEnv()` 线程局部缓存（首次 Attach，线程退出由 `JniEnvHolder` 析构 Detach），不再每个 `napi_create_async_work` 任务 Attach/Detach。

**真机验证（20261216-135708-batch4.hap，SHA256 28f22276…）**：冷启动首页正常，豆瓣条目 → 搜索页流式返回 7 条（咕噜2/虎斑2/木偶1/花卷1/爱看1…）；点击结果进入详情页正常显示片名/来源/立即播放/该源暂无播放线路/跨源搜索可播版本；进程存活。JVM 相关搜索正常（仍有部分 JS 源 `dual is not defined` 属源脚本自身）。


## 第五轮继续修复（2026-12-16 下午）

- `63b5575` fix(P2): 搜索页左侧切换来源时直接更新 selectedSourceKey + refreshFiltered，不再把整个 Grid 包在 animateTo 中。
- `695de2e` fix(P2): 配置切换时调用 `clearJvmCaches()` 清空 JVM 预热标记 guardWarmed 与在途转换任务 jarTasks。
- `ddefbcb` fix(P1): 网盘凭证同步改异步 NAPI `setPanCredentialsAsync`（kind=5 worker 线程），`PanCredentialBridge` 改为 await；不再在主线程同步 JNI。

**真机验证（20261216-142314-batch5.hap，SHA256 4fc2f70a…）**：冷启动后日志 `PanCredentialBridge -> JVM {"ok":true,"n":7}`，首页 `loadHomeContent result: sortList=4 videoList=24` 正常，进程存活。


## 第六轮继续修复（2026-12-16 下午）

- `745e210` fix(P1): QuickJS 原生 HTTP 总截止时间由 25s 缩短为 12s，检测/搜索超时后底层请求不再长时间挂起。
- `6e17777` fix(P1): `LiveParser` 新增 `parseLiveContentAsync`（m3u/txt 每 64 行且耗时 >=8ms 让出事件循环），`LivePlayPage.loadLiveContent` 改用异步解析，避免大直播源阻塞 UI 主线程。

**真机验证（20261216-142651-batch6.hap，SHA256 a8ec01f9…）**：冷启动首页正常，点击直播进入 LivePlayPage（异步解析后进入播放/失败错误态，进程存活）。


## 第七轮继续修复（2026-12-16 傍晚）

- `88b3496` fix(P1/P2): dexvm 新增异步 NAPI `loadDexAsync`/`callAsync`（worker 线程），`DexVmEngine` 新增 `loadAsync`/`callAsync`，`CspSpider` 的 classes.dex 加载/init/dexCall 全部改异步；dexvm_napi 所有原生访问加 `g_dexMutex` 串行化，规避 Rust 全局 CTXS 并发风险。

**真机验证（20261216-162605-batch7.hap，SHA256 64ea15d9…）**：安装启动、搜索「泥面人」流式返回 4 条，进程存活。dexvm 路径本身当前配置下未触发加载（属条件分支），本次为编译链接+启动验证。日志中部分 JVM 源的 NullPointerException/StackOverflowError 由 HotSpot 信号处理捕获（DFX 仍记 faultlog），应用不退出，属源脚本自身问题。


## 第八轮收尾（2026-12-16 傍晚）

- `cf75f18` fix(P1): QuickJS 原生 HTTP 增加 DNS 短缓存（60s、只缓存公网地址），连接全部失败时失效缓存；仍保留 `Connection: close`（未做 mbedtls 连接池，避免长连接响应体解析风险）。
- `a0e89d5` fix(P2): 首页订阅源下拉菜单缓存 `getSources()` 结果（`sourceMenuList`），页面出现/配置恢复后刷新；`ForEach` key 改稳定 `bean.key`。
- `feda669` fix(P1): 详情剧集 Grid 限制视口高度（手机 300vp / 其他 420vp）+ 内部滚动，使 `LazyForEach` 真正只挂载可见集，不再随集数无限增高。

**真机验证（20261216-163026-batch8.hap，SHA256 e13f2a07…）**：启动首页正常；点源切换胶囊弹出源菜单（列表正常渲染）；点卡片进入详情页正常显示海报/信息/线路标签/剧集 Grid，进程存活无崩溃。
