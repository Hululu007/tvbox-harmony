# tvbox-harmony 全面代码审查报告（2026-12-19）

基线 commit：`f3a453e`（搜索全量机型并发版）。
审查维度：错误 / 性能 / 稳定性 / UI 规范。方法：3 个并行 subagent（后端引擎 / 前端 UI / native C++）+ 主 agent 独立 grep 与逐条 file:line 回读验证。
**所有 P0/P1 均已回读代码确认，不是凭符号名推断；虚报与低价值项已剔除。**

## 结论摘要

| 级别 | 数量 | 最需要优先处理 |
|---|---|---|
| P0 | 2 | qjs_napi 跨线程使用主线程 napi_env（会崩）；搜索 worker unhandled rejection（会杀进程） |
| P1 | 13 | 收藏并发丢数据、规则非原子写、native 引擎无锁重入、顶栏门控漏改 |
| P2 | 12 | 静态缓存无上限、JNI 异常吞、颜色 token 硬编码、长列表懒加载 |

---

## 🔴 P0

### P0-1 [native] QuickJS 异步桥在 worker 线程跨线程调用主线程 napi_env
- **文件**：`entry/src/main/cpp/qjs_napi.cpp:695,702,211,283`
- **问题**：`JS_NewRuntime()` 创建 VM 时，702 行把创建时的**主线程 napi_env** 经 `registerQuickJsBridge` 存入 runtime opaque；`evalAsync/callAsync` 在 libuv worker 线程执行（JsWorkExecute 856 行），脚本一旦调用 `__napiBridge`（pdfh/md5/java.ajax 等），211 行从 opaque 取出主线程 env，283 行 `napi_call_function(env, ...)` 在 worker 线程触碰主线程 env = 未定义行为，会崩溃。这是"运行一段时间随机 SIGSEGV"的高危源。
- **修法**：桥函数不应回到 JS 主线程 env——把 md5/sha/http 等桥改为纯 native 实现（不碰 napi），或用 `napi_threadsafe_function` 把回调切回主线程；严禁 worker 线程调用 `napi_call_function`。
- **验证**：已回读 695/702/211/283/856 行，链路成立。

### P0-2 [搜索] worker 存在 try/catch 外的抛点 + fire-and-forget 无 catch
- **文件**：`entry/src/main/ets/viewmodel/SourceViewModel.ets:310,315`
- **问题**：`config.clearSpider(key)` 在 try/catch 之外（310 行），`void worker()` 无 catch（315 行）而 worker 是 async。clearSpider 抛异常 → Promise reject 无人接 → unhandled rejection → 进程直接退出。搜索/检测并发量大时命中概率高。
- **修法**：`worker` 整体包一层 try/catch，异常也要 `finishOne()`；或把 clearSpider 移进 try，并在 `void worker()` 后挂 `.catch()`。
- **验证**：已回读 303-315 行。

---

## 🟠 P1

### P1-1 [数据] 收藏 add 的 update→insert 竞态无唯一键兜底
- `entry/src/main/ets/data/Database.ets:317`：`CollectRepository.add` 在 `update` 返 0 后直接 `insert`，并发收藏同源时第二路撞 `UNIQUE(vodId,sourceKey)` 抛异常丢收藏。同文件 `HistoryRepository.save:134-139` 已用 try/catch 兜底，此处漏改。
- 修法：照抄 HistoryRepository.save 的写法，insert 加 try/catch，撞唯一键改走 update 覆盖。

### P1-2 [配置] 用户规则文件非原子写
- `entry/src/main/ets/api/GuardRuleStore.ets:122,384`：`writeText` 用 `CREATE|WRITE_ONLY|TRUNC` 直接写最终文件，进程被杀留半截 JSON，下次 `loadUserRules` 解析失败、用户规则全丢。
- 修法：先写同目录 `.tmp` 再 `fs.renameSync` 原子替换（与 `GuardAutoRule.persistRules` 同口径）。

### P1-3 [引擎] QuickJsEngine 同 handle 并发无锁重入
- `entry/src/main/ets/api/QuickJsEngine.ets:252`：`callSpider` 对 `contexts` 缓存的同一 handle 直接并发 `qjs.callAsync`，检测与播放/搜索同源并发会重入同一 QuickJS 上下文，状态错乱或触发 P0-1 的 native 崩溃。
- 修法：按 key 维护 Promise 串行队列/互斥锁，同一 handle 的 eval/call 排队执行。

### P1-4 [引擎] DrpyEngine 同 handle 并发无锁重入
- `entry/src/main/ets/api/DrpyEngine.ets:484`：与 P1-3 同类，drpy 源并发互相污染引擎实例。
- 修法：与 QuickJsEngine 共用按 key 串行队列。

### P1-5 [引擎] 共享 spider 实例被并发写超时/重试字段
- `entry/src/main/ets/viewmodel/SourceViewModel.ets:26,130,176,225`：`getSpider` 返回共享实例，逐次写 `requestTimeoutMs/requestRetries`。同源并发（预取+搜索/详情）互相覆盖，请求行为不可预测。
- 修法：timeout/retries 作为参数随请求透传，不写共享实例字段；或 per-key 锁串行化。

### P1-6 [native] napi_create_async_work / queue_async_work 返回值未检查
- `entry/src/main/cpp/qjs_napi.cpp:894-895`：创建失败时 `d->work` 为 null 仍入队，崩溃或 Promise 永不兑现且 `d` 泄漏。
- 修法：检查两个调用状态，失败时 reject deferred、delete async work 与 d。

### P1-7 [native] jreStart 同步重活阻塞主线程
- `entry/src/main/ets/api/JvmBoot.ets:59`（及首次失败重试路径）：`setTimeout` 回调里同步执行 dlopen 全部 JRE 依赖 + JNI_CreateJavaVM，阻塞 UI 数秒触发 THREAD_BLOCK/ANR。
- 修法：走 Worker/TaskPool 或把 jreStart 包成异步 NAPI 在 worker 线程启动。

### P1-8 [UI] 两个页面顶栏自动隐藏漏了 navTouching 门控
- `entry/src/main/ets/pages/PanConfigPage.ets:382`、`BackupRestorePage.ets:48`：开了 `autoHideTopBar: true`，但 onDidScroll 只写 `scrollY` 无 navTouching 门控——松手回弹让顶栏"滚一下又冒出来"，与已修的 History/Favorite/Settings 同问题。
- 修法：补 `navTouching` 状态 + onTouch，onDidScroll 只在 touching 时写 scrollY（照抄 HistoryPage）。

### P1-9 [性能] 首页滚动回调每帧同步布局查询
- `entry/src/main/ets/pages/HomePage.ets:250,277`：注释明写"不用再同步查 scroller"，下一行就 `this.scroller.currentOffset().yOffset`，`onContentScroll`/`onHeaderScroll` 各一次 = 每帧两次同步布局查询。
- 修法：直接用回调传入的 yOffset 计算方向，删掉 currentOffset()。

### P1-10 [UI] 长列表用 ForEach 无懒加载
- `FavoritePage.ets:175`、`HistoryPage.ets:228`、`PanBrowsePage.ets:139`、`WebDavBrowsePage.ets:139`：列表数据量大时一次性建全部节点，首帧卡/内存高。
- 修法：改 Grid/List + LazyForEach + IDataSource。收藏/历史通常几十条，优先级可后置；网盘目录文件多时命中明显。

### P1-11 [UI] 胶囊底栏主题色硬编码，与首页自绘底栏两套逻辑
- `entry/src/main/ets/components/FloatingTabBar.ets:27`、`HomePage.ets:1121`：深色 `#F01C1C1E`/浅色 `#9FFFFFFF` 写死在两处，改主题要改两遍易失步。
- 修法：定义 `$r('app.color.glass_floating')` token（dark/element/color.json 两档），两处统一引用。

---

## 🟢 P2

1. `util/EpgUtil.ets:19` 静态 `epgCache` 按 epgId+date 只增不减，无淘汰 → 加 TTL/容量上限。
2. `utils/DoubanRating.ets:40` 静态 `cache` 按片名+年份只增不减 → 加 LRU 或上限。
3. `cpp/qjs_napi.cpp:65` JSON.stringify 异常串原样当成功结果返回，未转义未包 error → 返回 `{"error":"<escapeJson(msg)>"}`。
4. `cpp/qjs_napi.cpp:750` 函数名直接拼进 JSON 未转义 → escapeJson。
5. `cpp/qjs_napi.cpp:271` `g_bridgeRef` 无锁读写，worker 回调与主线程注册数据竞争 → mutex 或只读快照。
6. `cpp/qjs_napi.cpp:956` `g_caBundlePath` 无锁写 vs `g_tlsMutex` 下读 → 统一加锁。
7. `cpp/jvm_napi.cpp:222` `g_jvm` 判空与 create 无锁，并发调用重复 JNI_CreateJavaVM → double-checked locking。
8. `cpp/jvm_napi.cpp:466` JNI 异常只 ExceptionDescribe 到 stderr，真实消息未传回 ArkTS → Throwable.getMessage + JSON 转义。
9. `cpp/jvm_napi.cpp:335` 默认 `-Xshare:off` 走 JIT，无 RWX 权限时启动失败无降级 → 结合 probeExecMem 自动 `-Xint` 重试。
10. `FloatingTabBar.ets:32,37`、`HomePage.ets:1090,1123,1124,1152,1154,1155` 描边/选中/阴影色硬编码 → 统一改 token。
11. `DetailPage.ets:1653,1795` 豆瓣绿色/星级色写死，星级对白底约 2.15:1 对比度不足 → 定义高对比 token。
12. `SettingsPage.ets:1796,1811` 对话框按钮色 `#888888`/`#3370FF` 对比度 3.54/4.28 未达 4.5:1 → 改达标语义 token。

## 核实为非缺陷（不进修复队列）

- `HomePage.ets` 的 `onContentScroll`/`onHeaderScroll` 用 scroller.currentOffset 虽是同步查询，但用于方向判断的 dy 另有来源，功能正确，仅属性能冗余（已列 P1-9）。
- `ForEach` 在 57 处命中里绝大多数是分类标签、热词、按钮组等短列表，只有 P1-10 的 4 处是真长列表。
- `JSON.parse` 167 处多数在已有 try/catch 的网络响应解析内，未逐条误报为缺陷。

## 修复建议顺序

1. 先修 P0-1（跨线程 env）——这是崩溃根因，可用 threadsafe_function 或纯 native 桥。
2. P0-2 + P1-1/P1-2（进程退出与数据丢失）——改动小、收益直接。
3. P1-3/P1-4（引擎串行化）——需要设计 per-key 队列，单独一次提交。
4. P1-8（顶栏门控漏改）——照抄现成模式，几分钟。
5. P1-9/P1-10/P1-11 + P2 按批走。


---

## 修复状态（2026-12-20）

| 项 | 状态 | commit |
|---|---|---|
| P0-1 QuickJS 异步桥跨线程 env | 已修（threadsafe_function + 条件变量） | 9ab7e6d |
| P0-2 搜索 worker unhandled rejection | 已修 | b77afd0 |
| P1-1 收藏并发唯一键 | 已修 | b77afd0 |
| P1-2 用户规则非原子写 | 已修（.tmp + rename） | b77afd0 |
| P1-3/P1-4 引擎同 handle 无锁重入 | 已修（KeyedMutex） | 49a78fb |
| P1-5 共享 spider 字段覆盖 | 核实为虚报（JS 单线程同步读字段） | — |
| P1-6 async_work 返回值未检 | 已修 | 2b726d1 |
| P1-7 jreStart 同步阻塞主线程 | 暂缓（异步化 JVM 启动风险过高） | — |
| P1-8 PanConfig/Backup 顶栏门控漏改 | 已修 | 946c227 |
| P1-9 首页每帧同步 currentOffset | 已修 | 946c227 |
| P1-10 长列表懒加载 | 部分修（网盘目录 2 页 LazyForEach；收藏/历史量小保留） | a3f9150 |
| P1-11 底栏硬编码色 | 已修（token） | 946c227 |
| P2 缓存上限/JSON转义/锁/JIT降级 | 已修 | ee61aba / c774116 / ab672fd |

后续追加修复：
- `c774116` md5/sha1/sha256 桥调用改 native(mbedtls) 本地计算，绕过 tsfn 往返（恢复搜索速度）
- `eadf33c` 多轮搜索越搜越慢：load/call/destroy 三路径同锁串行化，杜绝异步 destroy 误删新 handle；综合搜索页顶部避开标题栏 56vp 遮挡
- `a3f9150` BridgeRegistry.localStore 加 500 上限；PanBrowse/WebDavBrowse 目录列表改 LazyForEach
- `ab672fd` JNI 异常真实消息回传（err 转义 + takeJniException）；g_caBundlePath 加锁；星级/豆瓣绿/对话框按钮色改达标对比度 token
