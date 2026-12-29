# 全源解析缺口诊断（2026-12-29）

数据来源：`D:/tmp/sync_all.json`（1814 站）+ `entry/src/main/resources/resfile/jvm-host/lib/lmw-classes.jar` + `entry/src/main/ets/api/GuardRulesData.ets`。

## 1. 引擎分布

| 引擎 | 站点数 |
|---|---:|
| csp_java | 922 |
| js_url | 392 |
| csp_guard | 181 |
| csp_xbpq | 180 |
| cms_http | 123 |
| python | 16 |

## 2. csp_Java 类覆盖

| 覆盖方式 | 站点数 |
|---|---:|
| 内置 JVM 类（lmw-classes.jar + 宿主自编译类） | 571 |
| 内置 Guard 规则兜底（含本轮合并 P2） | 3 |
| 公共共享 jar 池（缺类时按类名下载 dex2jar） | 258 |
| 站点根 URL 通用 MacCMS 兜底 | 51 |
| 仍缺内置类（无内置类/规则/明确站点根） | 39 |

其中 **3 站自带 `jar`**，由 `JvmSpider` 下载 + dex2jar 转换后按 TVBox 原生方式执行；其余 **36 站**既无内置类、也无站点 jar，属于真正无法运行的缺类。

缺类总数 **37 个不同类名**。

### 高频缺类 Top 20

| 类名 | 站点数 | 示例 |
|---|---:|---|
| `Czzy` | 2 | 🎦厂长｜资源 |
| `Bilimd` | 2 | 🅱哔哩｜弹幕 |
| `Nmyswv` | 1 | 🍓┃糯米┃秒播 |
| `Ikan` | 1 | 💕┃爱看┃影视 |
| `FengGo` | 1 | 🐕┃疯狗┃影视 |
| `Netfixtv` | 1 | 💌┃至臻┃影视 |
| `HanXiaoQuan` | 1 | 🎦韩小｜影视 |
| `YDjisu` | 1 | 🎦移动｜影视 |
| `WebNK` | 1 | 🎦耐看｜影视 |
| `WebGZ` | 1 | 🎦真心｜影视 |
| `AmuXiguaV2` | 1 | 🎦西瓜｜影视 |
| `MiTuApp` | 1 | 🎦米兔｜影视 |
| `MaHuaApp` | 1 | 🎦麻花｜影视 |
| `MovieApp` | 1 | 🎦电影｜影视 |
| `XiaoMaoApp` | 1 | 🎦小猫｜影视 |
| `QuPanSou` | 1 | 🤓趣盘搜┃搜索 |
| `Qkpanso` | 1 | 🐚夸克盘搜┃搜索 |
| `Qkso` | 1 | 🚢夸搜┃搜索 |
| `Yunpan4k` | 1 | 🤖云盘4K┃搜索 |
| `Yingso` | 1 | 🌸影搜┃搜索 |

## 3. 已后置的低收益高难度项

- **Park 协议（`park:`）**：meow-sources-hub 85 个脚本均为成人/小众站，以 `Park.register({...})` 注册插件并携带自定义 async 方法，依赖 `Park.html.parse` / DOM `querySelector` / `this.http.get` / `Park.createDomainResolver` / `Park.error` 等完整运行时；当前 `ApiConfig` 只保存 `parkSources` 而 `isSupportedSource` 返回 `PARK_UNSUPPORTED`，QuickJS 侧已有 `JS_ExecutePendingJob` 驱动 Promise 与同步 `__napiHttpFull`，但缺少 Park 运行时与 DOM 解析层，改造成本高、收益低。
- **HGX inline quickjs（`hgx:`）**：实际生态仅 18no 子仓 1 个成人站清单，主聚合配置 1814 站中为 0；`ApiConfig` 已读取 `hgxSources`，inline 代码为纯同步 JS，仅依赖 `host.fetch` / `host.storage` / `module.exports`，技术上单点可补。

## 4. 诊断与后续

1. 新增的 `GuardSiteFallback` 只在 JVM 明确报 `ClassNotFoundException` 时启用，且 `ext` 必须是干净的公开站点根，避免误伤网盘/API/代理类源。
2. 自带 jar 的 `csp_*` 源由 `JvmSpider` 下载 + dex2jar 转换执行；站点根 URL 兜底仅在 JVM 明确缺类后接管，不会抢走正常 JVM 执行链。
3. 完整缺类明细见 `docs/source-gap-report.json`，可按类名评估是否补入内置类库。
4. 本轮在 `tools/jvm-host/src/com/github/catvod/spider/XBiubiu.java` 补齐头号高频缺类 `XBiubiu`（14 站，明文 JSONC 规则 URL），覆盖率 557 → 571 站、硬缺类 311 → 297 站；同时修正了统计口径：此前误用 4011 类的旧 `tools/jvm-host/lib/lmw-classes.jar`，实际运行 classpath 为 8147 类的 `resfile/jvm-host/lib/lmw-classes.jar`（`XYQHiker`/`XPath`/`XPathFilter` 等早已内置）。
5. `PublicJarPool.ets` 从 13 个公开共享 dex jar（含 PNG 伪装的 Amns jar）的 `class_defs` 实测提取 72 个缺类名（大小写不敏感），覆盖 121 站；同时打通 `JvmSpider.fallback()` → `findGuardRule()`，让内置/外部 Guard 规则先于站点根通用 MacCMS 模板接管缺类源，且站点根提取已支持 base64 `site` 字段、裸 base64 URL 与 gh-proxy 解包。
6. 剩余高频缺类以加密 `ext`（`App88`/`NiuLai`/`AppV7Amns` 等 base64 或 `publicKey` 字典）和依赖本地 token 文件/失效外部 jar 的 App 类为主，难度高、收益分散。

## 5. 剩余 39 站 / 37 类最终归因（已穷尽可获取数据）

对 `docs/source-gap-report.json` 的 37 个缺类名逐类下载/解析全部可获取的公开共享 jar（`D:/tmp/common_jars/` 共 30+ 个 dex/class jar，含 `Panda.jar` 774 个 spider 类、`ctyl.jar`、`fish.jar`、`candymuj.jar`、`cfgspider.png`、`last_e7cfb.jar`），与 37 类交集为 **0**；再按 `ext` / `jar` 形态归因：

| 归因 | 类数 | 站数 | 代表类 | 为什么无法补齐 |
|---|---:|---:|---|---|
| A. 自带 `Panda.jar` + 本地凭据 | 3 | 3 | `Ikan`、`FengGo`、`Netfixtv` | `Panda.jar` 实测 774 个 spider 类中不含这 3 类；上游配置中这些源实际委派 `csp_Duopan` 并依赖 `127.0.0.1:9978` 的 token/cookie 文件（本机无该服务） |
| B. 本地 9978 凭据型网盘/弹幕 | 9 | 11 | `Bilimd`、`Qkpanso`、`QuPanSou`、`Qkso`、`Yunpan4k`、`Yingso`、`MyAli`、`MyQuark`、`MyUc` | `ext` 明确指向 `http://127.0.0.1:9978/file/...` 的 cookie/token 文件；无本地助手服务即无法鉴权，属于环境依赖而非解析能力缺口 |
| C. 加密 `ext` | 1 | 1 | `WebNK` | `ext` 为混合编码/加密串，多重 UTF-8/Latin-1/GB18030 解码均未得到公开站点根；无法安全推断域名 |
| D. 私有/停更 jar 且无 `ext` | 24 | 24 | `Czzy`、`HanXiaoQuan`、`YDjisu`、`WebGZ`、`AmuXiguaV2`、`MiTuApp`、`MaHuaApp`、`MovieApp`、`XiaoMaoApp`、`CZSPP`、`Bttoo`、`DY1990`、`Mjxq`、`Nbys`、`If101`、`Xiaoh`、`DiDuan`、`AliPanSou`、`IKan`、`CandyMuj_sstv` 等 | 配置中既无 `jar` 也无 `ext`；`ttkx_` 前缀的 `Czzy`/`YDjisu` 在公开 `ttkx.jar` 中也不存在；`CandyMuj_sstv` 在旧版 CandyMuj jar 镜像中不可达（502/非 zip）。属于私有定制 jar |

另有 `Qkpanso` 的 1 条站点记录因 `ext` 带明确的 `site: https://www.misou.fun`，已被站点根通用 MacCMS 兜底接管（即原始 40 站 / 37 类中的 1 站计入 `site_fallback`，剩 39 站硬缺）。

**结论**：剩余 39 站 / 37 类不是可继续通过「找共享 jar」或「补通用规则」关闭的解析缺口，而是**私有 jar / 本地凭据服务 / 加密 ext** 三类外部依赖。运行时已保证：内置类、站点 jar、公共 jar 池、精确 Guard 规则、站点根兜底依次尝试后仍缺类时明确抛出 `ClassNotFoundException` 并交由 `SourceViewModel.recordFail` 显示真实原因，不崩溃、不静默造假内容。

## 6. 真实源端到端回归（2026-12-29）

用与 App 相同的 `SpiderRunner.call` / `SpiderRunner.callJar`（JVM 宿主 + child-first 类加载器）对 42 条真实源用例执行 `homeContent`，并同时用「Android stub 接口化前」的对照宿主跑同一批用例做 A/B 对比：

| 分组 | 样本 | 结果 | 说明 |
|---|---:|---|---|
| 对照组 `ctrl_builtin`（内置 JVM 类） | 17 | 1 例有效数据（`csp_Douban` 20 条）；其余 16 例为既有离线宿主限制 | 缺站点自带 jar（`XYQHiker`→`XYQH.jar`、`XBPQ`→`HCCX.jar`）、上游失效/反爬（`AppYsV2` 非 JSON）、`lmw-classes.jar` 旧 dex2jar 的 stackmap `VerifyError`（`Bili`/`Wogg`）。**A/B 对照：42 例中 38 例完全一致，4 例差异全部为失败原因从 `IncompatibleClassChangeError` 推进到更深层错误（改善），0 例回归** |
| 新增内置类 `XBiubiu` | 14 | 14/14 无异常返回 JSON；2 站有有效数据（大米星球 137 条、哔嘀影视 208 条） | 其余 12 站实测上游规则域失效/拦截：`qianoo.cn` HTTP 530、`ysgc.tv` 返回 5141 字节反爬页、`tgys.json` 404、`LIBVIO.json`/`555dy.json` 空响应。新增代码本身无崩溃/无回归 |
| 公共池 `cfgspider.png` | 3 | `AppDrama2`、`Alllive` 加载调用成功（0 条）；`PanMarket` `VerifyError` | `PanMarket` 的 dex2jar stackmap 缺陷，A/B 对比中由原来的 `IncompatibleClassChangeError` 改善为此错误 |
| 公共池 `candymuj.jar` | 1 | `Live2Vod` 加载调用成功（0 条） | 上游站点无首页数据 |
| 公共池 `ctyl.jar` | 1 | `Xpg` 修复前 `ClassFormatError`，修复后推进到 `VerifyError`（stackmap） | 见第 7 节：d2j 常量池多出 1 字节导致 49/63 类集体 `ClassFormatError`，已通过 `FixJarUtf8` 通用修复 |
| 公共池 `fish.jar` | 5 | `AppUn`/`NiuLai` 加载成功但上游非 JSON；`Music24bit`/`PianDan` `FishCrypto` 初始化失败；`App88` `NPE` | `fish.jar` 加固/反射问题；A/B 对比中 `AppUn` 从 `IncompatibleClassChangeError` 改善为 `NoClassDefFoundError` |
| 剩余硬缺类 | 1 | `WebNK` 明确 `ClassNotFoundException` | 按预期进入 Guard/站点根兜底判定链，无崩溃 |
| 站点根兜底 `GuardSiteFallback` 真实 HTML 选择器 | 51 | 12/51 命中 MacCMS 选择器（`module-item` / `module-poster-item` 等） | 其余为网盘/API/非 MacCMS 页面或失效站（502/520/404/超时）。兜底只在 JVM 明确缺类后接管，不会抢走正常链路 |
| 离线解析单测 | 28 | 27 PASS / 1 FAIL | 与改动前基线一致，唯一失败为 `download-validate.test.js` 的既有 drpy 校验项 |
| 构建与 HAP 校验 | — | `BUILD SUCCESSFUL`；`verify_hap.py` 9 PASS / 0 FAIL | `entries=888, so=78, size=342.9 MiB` |

**回归结论**：本轮新增代码（`XBiubiu.java`、27 个 Android 回调 stub 接口化、公共 jar 池与兜底链）未引入任何真实源回归；stub 接口化反而解除了 3 类 `IncompatibleClassChangeError`。剩余失败项均已逐条归因到上游站点失效或第三方 jar 自身转换质量。

## 7. ctyl.jar UTF8 类转换修复（2026-12-29）

**归因**：`ctyl.jar` 的 63 个池内 spider 类原本只有 13/63 可加载（`ClassFormatError=49`、`NoClassDefFoundError=1`）。根因不是 DEX 里的非法 UTF-8 字符串，而是 dex2jar（`FailureRecover`）在 `com/github/catvod/js/ۢۦۣۦ.class` 的 `CONSTANT_Utf8` 前多写了 1 个孤立 `0x01` 标签字节，使长度字段被读成 `0x0100(256)`、后续常量池整体错位，JVM 报 `Illegal UTF8 string in constant pool in class file com/github/catvod/js/????`。49 个 spider 类均继承/引用该类，因此集体失败。

**修复**：新增 `tools/jvm-host/src/FixJarUtf8.java`， `SpiderRunner.convert()` 与 NAPI `fixJarUtf8(jarPath)` 共用。先只读扫描 class 常量池与 MUTF-8 合法性（允许 CESU-8 代理对，禁裸 0x00 / 4 字节 UTF-8 / 超长编码），仅在发现损坏时尝试「删除 1 个错位字节」并复核整份 class 的常量池、字段/方法/属性完全对齐，确认安全才写回；健康 jar 不重写。

| 验证项 | 修复前 | 修复后 |
|---|---|---|
| `ctyl.jar` 63 池内类纯加载（JDK17 `-noverify`，按 App child-first + 宿主 classpath） | `OK=13, ClassFormatError=49, NoClassDefFoundError=1` | **`OK=63`** |
| `FixJarUtf8.repair` 扫描 471 个 class | — | `fixed=1, left=0, ms≈530` |
| 其余公共池 jar（`candymuj-classes.jar` / `cfgspider-classes.jar` / `fish.jar`） | — | 0 个坏 class，跳过重写 |
| `SpiderRunner.convert(ctyl.jar)` 端到端 | `Cannot convert Lcom/github/catvod/js/????;` | 转换成功并自动修复，63/63 可加载 |
| 42 条真实源回归 A/B | 基线 | 38 完全一致、4 例既有改善、0 回归；`Xpg` 由 `ClassFormatError` 推进到 `VerifyError`（stackmap，与 `fish.jar` / `cfgspider.png` 同类已知限制） |

**接入链路**：`SpiderRunner.convert()`（Java dex2jar 回退链路）自动调用；Go dex2jar 主链路由 `JvmSpider.convertWithWatchdog()` 在转换成功后调用 NAPI `jvm.fixJarUtf8(output)`，两条链路统一覆盖。

### 7.1 真机验证（2026-12-29，设备 `4DT0224C18033421`）

安装 `entry-default-signed.hap` 后，临时切到单源 `csp_Xpg`（`cy_xpg`）触发 `ctyl.jar` 的完整转换链路，验证后已恢复设备原配置（`config_url=https://9280.kstore.space/ceshi/index.js.md5`，96 源，`savedKey=nodejs_musicaikg`）。

| 验证项 | 真机结果 |
|---|---|
| 应用/JVM 启动 | `[JvmBoot] 使用已记录模式: jit`、`JIT 启动成功`、`boot result=true startError=` |
| Go dex2jar 主链路 | `[JvmSpider] dex2jar key=jvmjar3_8fa1b46a_24 ms=8860 r={"ok":true,"ms":8858}`，产物 `jvmjar3_8fa1b46a_24.jar` 2.3 MB / 471 个 class |
| `fixJarUtf8` 校验（NAPI 真实调用） | `{"ok":true,"total":471,"fixed":0,"left":0,"ms":78}`；设备端 Go dex2jar 产物本身无 UTF8 错位，修复器只读扫描后跳过重写 |
| `csp_Xpg` 真实源加载 | `loadHomeContent result: sortList=11 videoList=21`，DataCache 写入 `11106 + 4610` 字节；无 `ClassFormatError`、无 `VerifyError` |
| 桌面 JDK17 严格校验对照 | 同一设备 jar 用 `-Xverify` 严格模式加载仍报 `VerifyError: Expecting a stackmap frame at branch target 16`（`com/github/catvod/js/ۢۦۣۦ`）；真机 JVM 以 `-noverify` 启动，因此 `Xpg` 在设备侧可正常运行 |
| 稳定性观察 | 转换期间出现一次 `MUSL-SIGCHAIN signal 11` 与 `DfxFaultLogger` 报告（调用栈含 `convertWithWatchdog` / `JVM_IHashCode`），信号被 sigchain 接管，进程未退出且随后首页加载成功；建议后续持续观察该 JVM 原生线程信号 |

结论：**真机 `ctyl.jar` 转换与 `csp_Xpg` 解析链路正常**，修复器在两条转换链路均已接通且不会误伤健康产物；桌面严格校验下的 stackmap `VerifyError` 属 JDK17 校验口径差异，不影响真机运行。

## 8. 公共池 jar stackmap 兼容策略（固化）

**现象**：`ctyl.jar`、`fish.jar`、`cfgspider.png` 等第三方 dex2jar 产物在桌面 JDK17 严格校验下加载报 `VerifyError: Expecting a stackmap frame at branch target N`；而真机加载同一 jar 并跑通 `csp_Xpg`（`sortList=11 videoList=21`）。

**归因**：`tools/go-dex2jar`（`javajive/dex2jar`，`FailureRecover`）与 Java `d2j` 回退链路对混淆 DEX 生成的 StackMapTable 不完整；该问题属于第三方 jar 转换质量，不是解析代码缺陷，也无法通过 `FixJarUtf8` 修复（后者只修常量池 UTF8 错位）。

**策略**：
1. 真机 JVM 启动参数硬编码 `-Xverify:none`（`entry/src/main/cpp/jvm_napi.cpp` 的 `JreStart`），不接受用户配置覆盖；这是 dex2jar stackmap 缺陷的运行时兼容基线，与 JVM 沙箱无关。
2. 常量池 UTF8 错位仍由 `FixJarUtf8` 在两条转换链路修复；`FixJarUtf8` 只读扫描健康产物，不重写。
3. 桌面 JDK17 严格校验仅作对照诊断（`VerifyError` 属已知限制，不作为真机失败判定）；真机验收以 `-Xverify:none` 口径执行。
4. 该策略由 `scripts/parse-tests/jvm-stackmap-compat.test.js` 锁定：断言 `-Xverify:none` 硬编码、JVM 代际/JNIEnv 防护存在、两条转换链路均接入 `FixJarUtf8`。

**回归基线**：
| 检查项 | 口径 | 结果 |
|---|---|---|
| 桌面 JDK17 `-Xverify` 加载设备端 `ctyl.jar` | 对照诊断 | `VerifyError: Expecting a stackmap frame`（已知限制） |
| 真机 `-Xverify:none` 加载 `ctyl.jar` 并跑 `csp_Xpg` | 真机验收 | `sortList=11 videoList=21`，无异常 |
| `scripts/parse-tests/*.test.js` | 离线回归 | 31 PASS / 0 FAIL（含新增 stackmap 策略回归） |
| `scripts/hiker-verify/run_offline_regression.sh` | 离线回归 | 17 PASS, 1 KNOWN, 0 FAIL；`SearchRelevanceTest` 16/16 PASS |

## 9. 「全做」四项收尾（2026-12-29）

### 9.1 P0：dex2jar 期间 JVM signal 11 防护（#277）

**归因补充**：OHOS musl sigchain 会先报告 HotSpot 自己接管的 SIGSEGV（隐式空指针检查/安全点轮询），但真正的悬空风险在于 Node/TVBox 切换会 `DestroyJavaVM` 后重新 `JNI_CreateJavaVM`，而常驻 worker 的 `thread_local JNIEnv` 与 `g_methodCache` 可能跨 VM 复用。

**修复**（`entry/src/main/cpp/jvm_napi.cpp`）：
* 新增 `std::atomic<uint64_t> g_jvmGen`；`JniEnvHolder` 带 `owner`/`gen`，析构仅对仍存活且代际一致的 VM 调 `DetachCurrentThread`。
* `getJniEnv()` 每次校验 `owner == vm && gen == g_jvmGen`，不一致即丢弃旧 env 重新附着。
* `cachedMethod()` 按代际清空 `g_methodCache`；`JreStart` 成功后保存 `g_runnerClass` 全局引用并递增代际，`JreStop` 销毁前清理并递增代际。

**验证**（2026-12-29，真机 `4DT0224C18033421`，安装新 HAP 后临时切单源压测并已恢复原配置）：
* 宿主编译通过、HAP `BUILD SUCCESSFUL`、`verify_hap.py` 9 PASS / 0 FAIL。
* 以 `ctyl.jar?stress=N` 变更缓存 key，触发 3 轮真实 Java dex2jar 转换（`ms=8920 / 8597`）：两轮 JIT 模式下 `SIGSEGV(SEGV_ACCERR)@0x0000005bd7fbe000 / 0x0000005bd7f3e000` 均被 OHOS sigchain 记为 faultlog，但**进程 41934 / 42240 均未退出**，同一进程内转换返回 `{"ok":true}` 且首页解析成功 `sortList=11`。
* DfxFaultLogger 完整栈显示信号发生在 `libjvm_napi.so(JNIEnv_::CallStaticObjectMethod)` → `libjvm.so` 内部 JIT 代码帧（`NativeAsyncWork::AsyncWorkCallback` 线程），属于 HotSpot 使用受保护页做隐式空指针检查/安全点轮询时触发、由 JVM 自身信号处理器接管的 SIGSEGV，并被 OHOS sigchain 先一步记录；**不是 `DestroyJavaVM` 后复用旧 `JNIEnv` 的悬空访问**。代际防护仍保留作为跨 VM 生命周期的防御性加固。
* 解释模式对照：`ctyl.jar?stress=5` 在 `interp` 下 Java dex2jar 解释执行 >80s 未完成（未触发 sigchain 信号），说明该信号与 JIT 代码路径相关；由于速度过慢不做长等。
* 恢复设备原配置后验证：`savedKey=WexAiReBo totalSources=97 usableCount=97`、`[JvmBoot] JIT 启动成功`、`loadHomeContent result: sortList=10`，无 faultlog。

### 9.2 P1：GuardSiteFallback 命中率提升（#278）

**改动**：
* `GuardSiteFallback.ets`：`ITEM_SEL` / `NAME_SEL` / `REM_SEL` 覆盖 `stui-vodlist__box`、`stui-vodlist__item`、`video-card`、`.pic-text`、`.video-episode`、`.stui-vodlist__title`；`CAT_ITEM` 补 `a[href*=/vodtype/]`、`a[href*=/vodshow/]`，`catIdF` 支持 `vodshow`，`catNameF` 改为节点文本（兼容无 `title` 属性的 module/stui 导航）；`CAT_URLS` / `SEARCH_URLS` 改为多模板（`||` 分隔）。
* `GuardRuleSpider.ets`：新增 `fetchListWithTemplates()` 逐模板尝试，返回首个解析出条目的结果。

**51 站真实 HTML 回归**（`D:/tmp/probe_guard_hit.py`，按 `parseCssList` 同口径抽取 id+name）：

| 指标 | 改动前 | 改动后 |
|---|---|---|
| 命中站点数 | 12 / 51 | **14 / 51**（+2：`www.91qkw.com`、`wn4k.com`） |
| 有效条目总数 | 2254 | **2374**（+120） |
| 不可达/非 HTML 站 | 17 | 17（无变化） |

**多模板 URL 实测**（`https://www.zxzj.run` / `https://wn4k.com`）：
* `/vodtype/1.html`：200，分别解析出 12 / 36 个 `stui-vodlist__box` 条目。
* `/vodsearch/{wd}-------------.html`（`fillUrl` 使用 `encodeURIComponent`）：200，`zxzj.run` 搜「铁血战士」解析出 3 条；首个 `/index.php/vod/search.html` 模板 404 时 `fetchListWithTemplates()` 自动回退到该模板。
* 新增 `scripts/parse-tests/guard-site-fallback.test.js` 锁定三套主题选择器、分类链接与多模板链路。

### 9.3 P1：公共池 jar stackmap 兼容策略固化（#279）

见第 8 节；新增 `scripts/parse-tests/jvm-stackmap-compat.test.js`，离线 34/34 PASS。

### 9.4 P2：两条既有离线基线失败清理（#280）

| 基线 | 修复前 | 修复后 |
|---|---|---|
| `node --test scripts/parse-tests/*.test.js` | 28 tests, 27 PASS / 1 FAIL（`download-validate.test.js` 过时 drpy 接线检查） | **34 tests, 34 PASS / 0 FAIL**（含新增 2 个回归文件） |
| `scripts/hiker-verify/run_offline_regression.sh` | 16 PASS, 1 KNOWN, 1 FAIL（`P1P2SpecTest` 硬编码 `lineNumber: 2000` 低于宿主 `preLine=2005`） | **17 PASS, 1 KNOWN, 0 FAIL**；`SearchRelevanceTest` **16/16 PASS** |

`P1P2SpecTest` 改用真实 Rhino 异常 `e.lineNumber` 验证行号换算，避免宿主前导代码增长再次使硬编码常量失效；`search-relevance-test.mjs` 补通用 TS `export`/类型标注剥离，匹配 `SearchRelevance.ets` 当前源码。

### 9.5 构建与真机基线

| 项 | 结果 |
|---|---|
| `tools/jvm-host/build-host.sh` | `jvm-host compiled` |
| `hvigorw assembleHap` | `BUILD SUCCESSFUL`（解决 `ProcessLibs` 缓存删除失败：移走 `entry/build/default/intermediates/libs/default` 后重编） |
| `python scripts/verify_hap.py` | `9 PASS, 0 FAIL`，`entries=889, so=78, size=342.9 MiB` |
| 真机安装 `4DT0224C18033421` | `install bundle successfully`；新 HAP `[JvmBoot] JIT 启动成功`，无 `DfxFaultLogger` / `signal 11` |
