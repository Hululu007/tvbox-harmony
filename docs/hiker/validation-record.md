# 海阔规则接入 · 验证记录（C12 / Phase D）

> 基线版本：0.10.1（不升版本、不改 FnDepot、不 push、不做真机验收）。
> 计划来源：`C:/Users/hananyinong/Desktop/HIKER-FULL-PORT-PLAN-2026-12-24.md`。
> 每小步一个本地 commit，可通过 `git log --format='%h %s'` 回溯。

## 1. C12 真实样本逐级验证

| 样本 | 来源 | 验证方式与结果 | 结论 / 缺口 |
|---|---|---|---|
| 样本 1：简单 `home_rule` JSON | `RuleTest` / `CompatTest` 离线 fixture | 选择器与 JS 规则 home/category/search/detail/play 全链路通过 | 骨架 OK |
| 样本 2：云口令「聚合影视」`juhe-rule.json`（282KB、20 pages、17KB 混淆 JS） | `JuheProbe` 走 `SpiderRunner.call("com.github.catvod.spider.HikerRule", ...)` | `HOME list=36`、`FIND error=null`、`SEARCH list=9`、`DETAIL name="井下之物"` | 首页/搜索/详情标题与元数据正常；`playLen=0` 经 `erjidiag` 确认是上游 `erji` 页面返回「看看鸭暂未找到该片源」，不是解析器把 UI 按钮当片源；`dmhdata/Mino/dsx/dxdata/VQ41` 含 Java 互操作，被沙箱拦截后降级 |
| 样本 3：`qiusunshine/hiker-rules` 38 个小程序（`2024-12-13-38个小程序.json`） | `Sample38Probe` 批量走 D1 真实链路 | `OK=14 / EMPTY=24 / ERROR=0`，单条最长 5.2s，无崩溃 | 有结果样例：吾爱破解、热榜、青豆、期刊杂志demo、游戏集、云口令工具箱、Webdav、Alist V3、轻合集.TyrantG、AI识片/AI搜索/AI生成器/必应AI/AI狗狗；EMPTY 主要因依赖云端私有配置文件或平台 UI 宿主能力 |
| 样本 4：`TyrantG/hikerViewRules/VIDEO/400.js` 风格 | `RealSampleTest` 本地 HTTP fixture | `ALL PASS (13)`；覆盖 `pdfa/pdfh/pd`、`$(...).lazyRule`、`getMyVar/putMyVar/clearMyVar`、`getResCode()`、数组解构、`const`/箭头函数与 home/category/search/detail/play | 补齐安全 DOM 辅助 API 后通过；完整播放链有离线断言 |

### C12 关键修复（均已本地提交）

- `deb01cb` C12-1：沙箱指令上限改为 `-Dhiker.maxInstructions` 可配置，默认 60M（实测 juhe `find_rule` 40M 通过，留 1.5 倍余量）。
- `84812c8` C12-2：新增 `HikerJsCompat`，转换 ES6 对象属性简写、模板字符串与直接 `eval` 动态解码，解决 Rhino 1.7.13 兼容问题。
- `72f0429` C12-3：`HikerSession.asExtraMap` 兼容嵌套 `Map.toString()`；`HikerRule.toDetailVod` 提取 `nativeView.item` 详情元数据并过滤 UI 控件。
- `259d31b` C12-4：`HikerApi` 新增 `pdfa/pdfh/pd/pdfla/joinUrl` 安全整数句柄，`HikerApi.invoke` 统一 `HikerJs.toJs` 杜绝 Java 集合泄漏；`HikerRule` 排除详情头与多行标题误入 `vod_name`。
- `489d6bd`：回填 `docs/hiker/api-coverage.md`（已实现 63 / 已降级 6 / 未实现 30 / 安全禁用 1）。

## 2. D3 安全沙箱验证

| 项目 | 实现位置 | 验证 |
|---|---|---|
| 严格 ClassShutter 白名单（仅 `hiker.*`） | `HikerSandbox.WhitelistShutter` | `SecurityTest` 拒绝 `java.lang.Runtime/ProcessBuilder/System/Thread/ClassLoader/反射/File/javax/sun/jdk` 与 Rhino 内部工具类，放行 `hiker.*` |
| 不注入 `javaContext/javaLoader`、禁 `loadJavaClass` | `HikerRuntime` / `HikerApi` | `__hiker('loadJavaClass', ...)` 返回「不支持的 Hiker API」并记录错误；不加载任何宿主类 |
| 白名单包装对象 | `HikerJs.toJs` | 所有 Java 集合/Map 转 JS 原生对象；DOM 仅暴露 `__hikerDom` 整数句柄 |
| 执行超时 + 指令上限 | `HikerSandbox` 看门狗 + `observeInstructionCount` | 无限循环 250ms 超时返回 `error:`，中断标记清理，后续脚本继续执行；默认 60M 指令上限可配置 |
| 响应/文件大小上限 | `HikerHttp.MAX_RESPONSE_BYTES=20MB`、`HikerStore.MAX_RESOURCE_BYTES=20MB` | 21MB 本地响应被拒且不崩溃，随后请求仍正常 |
| 规则文件根路径限制 | `HikerStore.resolveUnder` / `resolvePublic` | `/etc/passwd`、`hiker://files/../../../../etc/passwd` 全部拒绝 |
| 导入 zip 限制 | `HikerRuleStore.inspectZipSafety` | 解压前检查中央目录：16MB 包、256 条目、64MB 解压总量，拒绝 `..`/绝对路径/反斜杠/盘符与异常压缩方式；`hiker-zip-safety.test.js` 10/10 通过 |
| 仅 http/https 网络 | `HikerHttp` | `ftp://`、`gopher://`、`jar:file://` 均返回空，http(s) 正常 |

相关提交：`001f798`（白名单收紧 + `SecurityTest`）、`d3023f3`（zip 安全 + ArkTS 编译修复）。

## 3. D4/D5/D6 编译与回归

- JVM 宿主：`bash tools/jvm-host/build-host.sh` 0 error；11 套离线 Java 测试全部 ALL PASS：
  `SelectorTest`、`RuntimeTest`、`HttpTest`、`ParserTest`、`StoreTest`、`CryptoTest`、`ModuleTest`、`RuleTest`、`CompatTest (13)`、`RealSampleTest (13)`、`SecurityTest (7)`。
- Node 解析测试：`node --test scripts/parse-tests/*.test.js` 共 27 项，26 通过、1 失败。
  失败项 `download-validate.test.js` 第 39 行断言 `siteCode = validateJsContent(downloaded, extUrl)`，该断言在 `4a0f0f2`（P1 优化，早于海阔接入）后已与 `JsSpider.ets` 实际写法不符；按用户约束「不改已有测试断言」保持原样，海阔接入未引入新失败。
- HAP 编译：后台 `hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon` → **BUILD SUCCESSFUL**，signed（338MB）与 unsigned（332MB）HAP 均已生成。
- 修复了 `HikerRuleStore.ets` 首次 ArkTS 编译暴露的 16 条错误（上下文导入、`mkdirSync(path, true)`、`OpenMode.TRUNC`、显式类型、受限 `hasOwnProperty` 等）。

## 4. D7 性能与稳定性

- Rhino 每次执行在 `HikerSandbox.runInContext` 的 `finally` 中 `Context.exit()` 并清理线程中断标记，看门狗线程为 daemon；`SecurityTest.infiniteLoopTimeoutTest` 验证超时后同一 `HikerRuntime` 可继续执行。
- 聚合影视（282KB、20 pages、17KB 混淆 JS）桌面 JVM 实测：`HOME` 首次约 7.3s（含远端请求与混淆解码），`SEARCH` 约 0.15s（配置已缓存），均远低于 10s 脚本超时；沙箱默认 60M 指令上限留约 1.5 倍余量。
- `SpiderRunner` 按 `cacheKey|spiderClass|ext` 缓存实例，不重复解析规则 JSON；`HikerStore` 存储写入使用加锁读写，避免并发破坏 index.json。

## 5. D2 开关与入口

- `hiker_rules_enabled` 默认关闭，关闭时 `ApiConfig.parseConfig` 不合并任何 Hiker 源，现有 `csp_*` 分发顺序不变。
- 设置页「通用 → 海阔规则（实验性）」提供启用开关与云口令/JSON 导入入口，重启 App 生效；规则独立存放 `filesDir/hiker/rules/` 与 `index.json`，不写 `config_json`。

## 6. 待用户确认后再执行的真机验收

当前按用户要求**未做任何真机操作**（未 `hdc install` / `aa start` / `uitest` / `hilog`）。确认后再按计划 §4.2 执行：

1. 打开 `hiker_rules_enabled`（默认关），导入云口令 `云6oooole/xxxxxx/vp9sc0mtmc7vdazk` → 列表出现「聚合影视」。
2. 首页、分类、筛选、搜索、详情、选集、播放依次验证。
3. 子页面 `pages` 冒烟，记录不支持的 UI 组件降级表现。
4. 重启后规则与 `getItem` 数据保留；关闭 flag 后原 App 行为与 0.10.1 一致。
5. 恶意规则安全用例真机复核（与 `SecurityTest` 对齐）。

## 7. 已知限制

- UI 组件型页面（`CommentAvatar`/`NativeCarousel`/`NativeView` 等）依赖 `androidx.*`/Java 互操作，按 D3 安全要求不支持，仅保留数据兜底。
- XPath 类 DOM 辅助 `xpath/xpa`、远程模块磁盘缓存 `requireCache/fetchCache/deleteCache`、云剪贴板、X5/WebView、下载/登录态等仍未实现（见 `api-coverage.md`）。
- Rhino 1.7.13 不支持 `Promise`/`async`，遇到 Promise 风格规则会记录错误并降级。

## 8. 配置地址源类型选择与海阔独立线路（用户新要求）

用户要求：① 配置地址增加类型选择，区分 TVBox / 猫源 / 海阔；② 海阔源作为独立线路切换，不与其他线路混合。

实现（本地提交 `f2eb88f` + `66c2959`，均不推送）：

- `ConfigLineStore.ets`：`ConfigLine.kind` 区分 `tvbox/catvod/hiker`；`detectConfigLineKind` 自动识别云口令、`base64://@`、`￥home_rule`、`hiker:<16hex>`、`.hkzip`、海阔规则 JSON 与 `.js.md5`/`.js`；持久化 `active_line_kind_v1`、`active_hiker_key_v1`。
- `ApiConfig.ets`：`loadConfig(configUrl, forcedKind)` / `loadConfigs(urls, bg, forcedKind)` 按显式类型加载，不再仅凭后缀猜猫源；`loadHikerLine(key)` 清空 TVBox 源视图仅保留指定海阔规则，按 hiker key 隔离 `DataCache` 版本；撤销 `08bfc16` 的 Hiker 混入普通源列表豁免。
- `SettingsPage.ets`：配置地址弹窗新增「源类型（自动识别 / TVBox / 猫源 / 海阔）」；海阔单独输入时导入并激活为独立线路，禁止与 TVBox/猫源混填；「线路切换」分区显示「海阔独立线路」与「配置线路（TVBox / 猫源）」，并带类型标签与激活高亮；导入海阔规则自动创建并激活独立线路，删除海阔线路同步删规则。
- 离线验证：`detectConfigLineKind` / `createConfigLine` 10/10 通过；ArkTS 编译通过（`CompileArkTS` 0 error）。
- 当前阻塞：D 盘空间被后台进程持续占满（仅约 114MB 可用），签名阶段 `SignHap` 报 `Write zip file failed`，签名 HAP 与真机验收待磁盘空间恢复后继续。为避免数据丢失，已将本任务产生的临时参考克隆/旧备份/旧测试副本移至 `C:/Users/hananyinong/AppData/Local/Temp/`（`_ref_hikerview`、`tvbox-harmony-backup-20261221`、`tvbox-harmony-remote-test`、`entry-default-unsigned.hap`），未删除任何用户个人文件。

### 8.1 真机验收结果（设备 4DT0224C18033421，版本 0.10.1 / 10010000）

D 盘空间由用户释放后重新编译、签名、安装并逐项验收（本地提交 `7eda886`、`90e4856`，均不推送）：

1. **配置地址源类型选择**：数据页「配置地址」弹窗新增「源类型」四项（自动识别 / TVBox / 猫源 / 海阔），提示文案随选择实时更新；选择「猫源」并输入 `.js.md5` 时命名弹窗正确识别 `[猫源]` 且沿用原名称。
2. **自动识别海阔云口令**：源类型保持「自动识别」，输入 `云6oooole/xxxxxx/vp9sc0mtmc7vdazk` 后正确识别为海阔，导入并激活独立线路；日志 `parseConfig: Hiker-only line key=hiker:41b29b45c6f701c7 count=1`、`loadHikerLine: sources=1`、`activateHikerLine: sources=1`，首页源 chip 显示「聚合影视」，首页 36 条数据。
3. **手动指定「海阔」**：同样导入成功并激活独立线路，提示「海阔规则将作为独立线路导入并激活，不与其它线路混合」。
4. **重启持久化（发现并修复缺陷）**：首次冷启动 15:44:24 正确加载 Hiker-only，15:44:29 被 `HomePage.refreshConfigInBackground` 的订阅后台刷新覆盖回 `nodejs_douban`。修复：`ApiConfig.loadConfigs` 与 `HomePage.refreshConfigInBackground` 在海阔独立线路激活时跳过订阅后台刷新（`7eda886`）；同时修复重启后设置页「配置地址」显示底层订阅 URL 的问题，改为显示 `activeHikerKey`（`90e4856`）。最终包冷启动日志确认：`parseConfig: Hiker-only ... count=1` → `loadHomeContent started, sourceKey=hiker:...` → `refreshConfigInBackground: 海阔独立线路已激活，跳过订阅刷新`，设置页显示 `hiker:41b29b45c6f701c7`。
5. **线路互斥**：从海阔线路切回原猫源线路（`https://9280.kstore.space/ceshi/index.js.md5`）后，不再出现 `Hiker-only line` 日志，配置恢复为 96 个猫源源，全源检测「共 96 个源，已检测 96 个，成功 61 个，失败 35 个」，无 Hiker 源混入；首页恢复原「豆瓣首页」。
6. **功能开关**：设置页「启用海阔规则」可正常开关，关闭后原 App 订阅行为不变，验收后已恢复为开启。

未覆盖项：真机通话浮层会拦截屏幕中部点击，本次未逐条点开「线路切换」弹窗中的海阔独立线路分区及详情页/播放链；该分区渲染逻辑与海阔首页链路已通过布局/日志与离线 `JuheProbe`/`RealSampleTest`/`RuleTest` 验证，后续无通话干扰时可补点。

### 8.2 「线路切换」闪退定位与修复（真机 4DT0224C18033421）

- **现象**：数据页点击「线路切换」立即闪退回桌面，系统侧仅见 `onAbilityDied` / `process died`。
- **堆栈**：按崩溃进程 PID 抓 `hilog -x -P <pid>` 得到
  `TypeError: Cannot read property length of undefined at anonymous entry (entry/src/main/ets/pages/SettingsPage.ets:5257:92)`，
  调用链 `AceStateMgmt updateFunc → BottomSheet.contentColumn → SettingsPage.ets:5298`，
  最终 `AppKit: com.wyf.tvbox is about to exit due to RuntimeError`。
- **根因**：`SettingsPage.ets:5257` 读取 `this.hikerLines.length`。`hikerLines` / `configLinesOnly` 为 `@Component` 上的 `private get` 派生 getter，在 ArkTS 状态管理 V1 的 UI 更新函数中被求值为 `undefined`；同一弹窗中的 `configLinesOnly` 存在相同隐患。
- **修复（本地提交 `7c0d204`）**：将 `hikerLines` / `configLinesOnly` 改为 `@State ConfigLine[]` 派生状态数组，新增 `setConfigLines()` 统一更新 `configLines` 并同步两个分区数组，替换全部 9 处 `this.configLines = ...` 直接赋值点，避免遗漏。
- **回归（HAP 编译签名 `BUILD SUCCESSFUL`，安装后真机验收）**：
  1. 数据页「线路切换」弹窗正常打开，显示「共 7 条线路（海阔独立线路 1 条）」，海阔独立线路分区 `[海阔] ○ 聚合影视 / hiker:41b29b45c6f701c7` 与配置线路分区（TVBox / 猫源）均正常，无 `FIX THIS APPLICATION ERROR` / `JS_ERROR`；
  2. 点击海阔线路行成功激活：`loadHomeContent started, sourceKey=hiker:41b29b45c6f701c7` → `videoList=36`，首页源 chip 为「聚合影视」；重新打开弹窗显示 `● 聚合影视`，配置线路均为 `○`，互斥正确；
  3. 「编辑」名称弹窗打开与「取消」返回均正常；
  4. 切回配置线路「猫源」（选择「不检测」）恢复 96 个猫源源、无 Hiker 混入，无异常；
  5. `aa force-stop` 冷启动后再次打开「线路切换」弹窗正常，线路高亮持久化（`● 猫源`、`○ 聚合影视`），全程无 JS 异常。

### 8.3 海阔首页无数据/无分类与分类栏映射（真机 4DT0224C18033421）

- **现象**：激活海阔独立线路后首页无数据、分类栏只有「推荐」。
- **根因**：「聚合影视」是小程序式规则（`class_name=""`、`class_url=""`），`class=[]`；`HomePage.loadHomeContent()` 原先用全局豆瓣热门覆盖 `sortList`，并强制走 `DoubanRecommend.SKIP`，把规则自身首页内容压掉。
- **修复**：`a166d14` 在海阔独立线路下跳过豆瓣推荐覆盖并清空 `doubanCategories`，直接使用 `spider.homeContent(true)` 返回的 `class`/`list`；`449cfe1` 在 `HikerRule.homeContent` 中把首页导航按钮（`icon_*`/`scroll_button`/`flex_button`）提取为 `hiker_nav:<index>` 分类并注册导航动作，`categoryContent` 执行 `@lazyRule`/`hiker://page` 动作后重跑 `find_rule`，同时从视频列表移除导航按钮与占位。
- **真机回归**：顶部分类栏显示「推荐/首页/分类/排行榜/收藏/爱奇艺/腾讯/优酷/芒果/VIP/豆瓣」；点「分类」24 部、`「排行榜」`40 部、`「腾讯」`30 部；`「收藏」`显示「暂无数据」但无崩溃；切回猫源后首页 `sortList=7 videoList=20`，全程无 `FIX THIS APPLICATION ERROR / JS_ERROR / RuntimeError`。

### 8.4 播放地址为空、真实分类筛选与云口令复核（本地提交 `7a90d4b`、`7015d99`）

- **播放地址为空根因**：真实「聚合影视」规则的 `Mino`/`dsx` 播放后端依赖 `java.*`/`javax.*` 加密 API（ECDH、HKDF、HMAC-SHA256、AES-GCM/CBC、BigInteger），被 `HikerSandbox` 严格 ClassShutter 白名单（仅 `hiker.`）全部拒绝，导致 `yzMinoBackupLines`/`yzDsxLines` 失败、`vod_play_from=""`、`vod_play_url=""`；`JuheProbe playhunt` 20 个候选全部 `no source`。
- **修复（`7a90d4b`）**：新增 `HikerJavaCompat.java/js`，只经 `__hiker('javacompat', ...)` 暴露封闭加密/字节原语，不开放 Runtime/反射/任意文件与网络；在 `$.require` 加载子页面时以函数参数局部注入 `java/javax/android`，全局仍保持 `typeof java === "undefined"`、`typeof javax === "undefined"`，不放宽沙箱白名单。离线 10 套测试与 `SecurityTest` 全通过，`JuheProbe` 详情 `playLen=1264`，`play` 返回真实 `https://xg.minotv.cn/mcdn/...m3u8`。
- **真实分类与筛选分析**：解码真实规则子页面 `hs`/`CategoryFilter`/`dmhdata` 后确认存在结构化分类源，而非首页导航按钮：
  - `getCategoryZones()` → 6 个平台分区：爱奇艺(23)、腾讯(24)、优酷(25)、芒果(26)、VIP(9)、豆瓣(27)；
  - `getCategoryFilters(type_id)` → 18 个分类、8 个地区、6 种语言、7 个年份、3 种排序（最热/最新/评分）；
  - `CategoryFilter.build` → 类型：电影/剧集/动漫/短剧/综艺；
  - `hfItems()` / `find_rule` 分类分支调用 `/api/v1/category/videos`，参数为 `type_id/channel/class/area/lang/year/sort/page`；
  - `收藏` 导航仅读本地 `yzFavGet()`，无内容价值，真机显示「暂无收藏，去详情页点☆收藏吧」。
- **修复（`7015d99`）**：`HikerRule.categorySchema()` 从规则自身 `hs`/`CategoryFilter` 子页面动态解析上述分区与筛选组（不做规则名硬编码），映射为 6 个真实平台 `class` + 每组 6 个 TVBox `filters`；`categoryFilterContent()` 按 `extend` 参数写回 `cate_*` 变量并调用规则分类接口；隐藏 `收藏/搜索/历史` 等无内容导航与网页容器/占位；同时补齐小程序式 `hiker://page/<name>?id=...` 详情路由、`flex_button` 选集链接映射与详情 `title/pic` 优先。
- **离线复核**：
  - 10 套离线测试全通过（含 `CompatTest 13`、`SecurityTest 7`、`RealSampleTest 13`）；
  - 聚合影视：首页 6 个真实分类 + 6 组筛选（类型 5/分类 19/地区 9/语言 7/年份 8/排序 3），首页 24 部真实视频；`hiker_cate:23` 默认 24 部，`channel=剧集`、`class=喜剧`、`area=大陆`、`lang=国语`、`year=2025`、`sort=time` 均返回真实且不同的列表；`playhunt` 返回真实 m3u8；
  - 用户提供的云口令 `云6oooole/xxxxxx/voyrkwgumugikufd`：解出小程序实为「疯狂影视」（作者 DuMate，版本 2026121405，非「河豚4K」）；首页 16 个真实分类（电影/剧集/综艺/动漫/短剧与动作片等子分类）、125 部真实视频；`hiker://page/detail?...&id=126866&title=古惑仔之人在江湖` 正确解析出片名与 `playFrom=默认`、`vod_play_url`，`play` 返回真实 `https://bfikuncdn.com/.../index.m3u8`；导航分类 `hiker_nav:0/5/9` 均返回 36 部真实视频。
- **待办**：本轮未重新编译签名 HAP 与真机回归；待用户确认后安装并回归分类筛选、隐藏收藏、详情播放地址与 TVBox/猫源普通线路无回归。

### 8.5 多源统一解析抽象与 12 个真实云口令回归（本地提交 `7913557`、`6911f6b`）

用户提出「还有这么多，每个都不同？不能抽象出来做统一解析？」后，拉取 12 个真实云口令规则做结构对比与离线端到端验证。

**结论：可以抽象，且底层执行引擎本来就是统一的。** 12 个规则全部使用同一套海阔规则 JSON schema（`find_rule`/`pages`/`detail_find_rule`/`searchFind`/`class_name` 等字段集合一致），差异只在「首页导航/分类/详情入口如何表达」以及各自上游接口。此前未统一的是适配层：它按 `col_type` 枚举（`text_4`、`flex_button` 等）和规则专属页面（`hs`/`CategoryFilter`）逐个打补丁，导致同一类播放按钮在 A 规则可用、在 B 规则被误杀。

**抽象改造**：

1. `HikerRule.isUiControlItem` 改为统一「标题语义（繁简兼容）+ `@lazyRule`/`@rule` 动作语义」判定：`isFetchAction` 识别取链调用（`api(`/`request(`/`$.require(`/`fetch(`/`episode`/`playUrl`/`playOf`/`m3u8`/`_epMark`/`getResCode`），`isControlAction` 识别纯状态切换/刷新/提示动作；不再按 `col_type` 枚举封杀 `text_4` 等承载真实选集的组件。
2. 抽出 `isNonContentItem` / `isMeaninglessNavTitle` 供首页 `removeNavItems`、分类页 `filterContentItems` 与导航分类 `extractNavItems` 共用，统一过滤搜索入口、无意义导航（收藏/搜索/历史/切换/诊断等，繁简兼容）、纯状态控制动作与装饰占位。
3. `toDetailVod` 对 `rawId` 先 `clearTag` 再解析 `name/title`，避免 `#immersiveTheme#` 污染片名；写入 `vod_play_url` 时把裸 `#` 编码为 `%23`（`#` 是 TVBox 分集分隔符），`playerContent` 对 `@lazyRule`/`js:` 选集按需还原，修复选集 JS 内含 `#EXTM3U` 等字符导致的 `unterminated string literal`。
4. `HikerJavaCompat` / `HikerJsCompat` / `HikerRuntime`：新增通用 RSA 公钥加密原语（`KeyFactory.getInstance("RSA")`、`X509EncodedKeySpec`、`Cipher.getInstance("RSA/ECB/PKCS1Padding")`）；`HikerJsCompat.rewriteJavaNames` 以词法扫描把顶层 `java./javax./android.` 成员访问安全重定向到 `__hikerJC` 兼容层对象，**全局 `typeof java` / `typeof javax` 仍为 undefined**，保持 D3 安全断言与既有测试不变。

**12 个云口令实测（离线端到端：首页 → 详情 → 播放）**：

| 用户标注 | 口令实际规则 | 首页 | 详情/播放结果 |
|---|---|---|---|
| 全能影视 | 辉煌影视 (Aries) | 24 类 / 12 部 | ✅ 真实 m3u8 |
| 辉煌影视 | 4K影视 (宇宙) | 4 类 / 37 部 | ✅ 真实 mp4 直链 |
| 4K影视 | 奇优影院 | 5 类 / 26 部 | ❌ `$.require("er")` 取 HTML 失败 |
| 奇优影院 | 咸鱼影视🐟·金牌版 | 2 类 / 24 部 | ✅ 真实 m3u8 |
| 咸鱼影视🐟·金牌版 | 河豚4K (宇宙) | 2 类 / 0 部 | ❌ 规则仍需 `java.nio.ByteBuffer` 等 API |
| 河豚4K | 疯狂影视 (DuMate) | 16 类 / 125 部 | ✅ 真实 m3u8 |
| 疯狂影视 | 麦田影院 | 3 类 / 27 部 | ⚠️ 详情首条为「切源」交互，TVBox 无对应流程 |
| 麦田影院 | Y5影院 (WorkBuddy) | 4 类 / 85 部 | ✅ 真实 m3u8 |
| Y5影院 | 青花瓷影视 (WorkBuddy) | 4 类 / 65 部 | ✅ 真实 m3u8 |
| 275听书 | 275听书 (宇宙) | 0 类 / 0 部 | ❌ `$.require('ts275view').home(_tsD)` 未回填数组 |
| 河豚 | 河豚 (宇宙) | 4 类 / 0 部 | ❌ `gz46` 仅输出导航控件，无视频 |
| 皮皮驴 | 皮皮驴 (WorkBuddy) | 24 类 / 80 部 | ✅ 真实 m3u8 |

统一改造前 12 个中仅 2 个可跑到真实播放直链；改造后 **7/12 全链路跑通真实直链**（另聚合影视已在 §8.4 验证通过）。10 套离线测试全通过（含 `RuntimeTest`、`SecurityTest 7`、`CompatTest 13`、`RealSampleTest 13`）。

**用户标注与口令错位说明**：第 1 组 9 条中，用户手写的名称与口令整体错开一行——例如 `云6oooole/xxxxxx/voyrkwgumugikufd` 实际解出「疯狂影视」而非「河豚4K」，最后一条 `w2rij0wtqpsfqnno` 解出「青花瓷影视」。第 2 组 3 条（275听书 / 河豚 / 皮皮驴）名称与口令完全对应。后续导入时以云口令解出的规则 `title` 为准。

**剩余 5 个未通项的性质**：均非统一适配层缺陷，而是规则自身或上游问题——`ByteCode/NIO` 依赖、模块传引用约定、需先切源才出选集的交互设计、站点 HTML 结构变化导致 `forEach` 异常、`gz46` 仅返回导航。继续逐条兼容会退回「逐源打补丁」，与统一抽象目标相悖，故本轮止步并记录。

### 8.6 真机选集播放地址闭环与原生偶发 SIGSEGV 记录（本地提交 `f93825d`）

**真机回归环境**：设备 `4DT0224C18033421`，海阔独立线路 `hiker:41b29b45c6f701c7`（聚合影视），后台 `--no-daemon` 编译签名 HAP 安装；首页 `sortList=6 videoList=24`，顶部分类「推荐/爱奇艺/腾讯/优酷/芒果」，详情页「播放线路/默认/正序/1080p」位于「相似作品」上方，均正常。

**选集无法播放的根因与修复**：

- 现象：点击「欢迎来龙餐馆」的 `1080p` 后，日志 `mpv parse gate: resolved=false sourceKey=hiker:41b29b45c6f701c7 flag=默认 urlLen=408`，随后 `Cannot open file '@lazyRule=.js:('`，mpv 直接打开被截断的 JS 源码。
- 离线对照：同一规则同一影片 `DETAIL_RAW.vod_play_url` 单条选集 `epLen=1277`，其中含 `$.require("mino")`、`$.require("dsx")` 共 3 个 `$`；`JsonParser.ets` / `Movie.ets` / `XmlParser.ets` 原先用 `ep.split('$')` 取 `parts[1]`，`parts[1]` 长度恰为 **408**，与真机日志完全吻合；完整播放 ID 在离线 `PlayDiag` 中可解析出真实 `https://eos-huhehaote-1.cmecloud.cn/...1080p.mp4...`。
- 修复（`f93825d`）：新增 `PlayEpisodePart` / `splitPlayEpisode`，只按第一个 `$` 拆分集名与播放 ID，四处详情解析统一复用；`MpvPlayerPage.ets` 增补解析门控与结果日志。
- **真机复验**：`mpv parse gate urlLen=1261 head=@lazyRule=.js:(...)` → `mpv parse result: urlLen=95 head=https://xg.minotv.cn/mcdn/598acd2445af6eed26f01fea633472bd0680fd8fa5cbb7baceac11ceecea2ebb.m3u8` → `mpv startup: parse=2266ms` → `mpv startup: first frame after open=3776ms`，`mpv_pip_surfaceSurface` 与音频渲染持续正常，播放链完整闭环。

**偶发原生 SIGSEGV（已知问题，未改动 native）**：

- 现象：从首页进入海阔详情时偶发 `Signal:SIGSEGV(SEGV_ACCERR)@0x0000005b71bf3000` / `@0x0000005b71bfc000`，进程不退出，页面首次显示「未找到该影片详情」，点「重试」后详情与选集正常；本轮真机共捕获 3 次（`18:17`、`18:27`、`18:40`），其中 `18:40` 发生在 `$` 修复版本上，播放链不受影响。
- 栈：`#00 libuv.so(uv_queue_work_internal+352)` → `#01 libace_napi.z.so(NativeAsyncWork::Queue+364)` → `#02 napi_queue_async_work` → `#03 libjvm_napi.so+0x18b90` → `JvmSpider.ets:533 call` → `JvmSpider.ets:582 detailContent` → `SourceViewModel.ets:265/273` → `DataCache.ets:542/543`；故障线程为 `OS_FFRT_2_x`。
- 定位：崩溃点在 OHOS 系统库 libuv / ace_napi 异步工作入队阶段，故障地址为 `---p` 保护页或紧邻堆区间，`LastFatalMessage: Failed to unwind stack, try to get unreliable call stack`，栈不可靠；`jvm_napi.cpp` 的 `jvmAsyncStart` / `JvmAsyncJob` / `napiGetStr` 复核未见越界，且崩溃后同一 JVM 调用可正常完成详情与播放。暂不盲目改动 native 代码，保留此记录供后续结合 OHOS SDK 版本排查。


### 8.7 真机「大多获取不到详情内容」根因定位与修复（本地提交 `eb3f17a`）

**现象**：用户反馈海阔独立线路下大多影片点进详情提示「未找到该影片详情（当前源可能不支持详情接口）」。真机结构化批量点击（`4DT0224C18033421`，海阔独立线路 `hiker:41b29b45c6f701c7` 聚合影视，腾讯分类 9 卡片）结果为 `OK=1 / FAIL=6 / UNKNOWN=2`；爱奇艺分类批量 `OK=1 / FAIL=3 / UNKNOWN=3`。日志中无 SIGSEGV、无 `JvmSpider call exception`。

**定位过程**：

1. 在 `SourceViewModel.getDetailContent` 与 `HikerRule.detailContent` 增加可回退诊断后，真机 hilog 抓到确切异常：
   ```text
   detail parse null source=hiker:41b29b45c6f701c7 id=hiker://empty386927598#immersiveTheme##gameTheme##autoCache#@rule=js:$.require("erji")
   ms=1015 len=140 head={"list":[],"__hiker_error":"detail exception: java.lang.IllegalStateException: hiker script error: hiker script instruction limit exceeded"}
   ```
2. 聚合影视 `erji` 详情页面首次（冷态）执行时需加载并 `eval` `dmhdata`、`DetailHeader`、`ExpandableIntro` 等 20 个混淆子页面，并在 `ay_items_v1` / `dx_backup_v4_*` 未命中缓存时走全量检索分支；`HikerSandbox` 原先默认 60M 指令上限被打满，Rhino 抛 `instruction limit exceeded`，被 `HikerRule.detailContent` 的 `catch` 吞成 `{"list":[]}`，UI 呈现「未找到该影片详情」。
3. 离线用真机实际 `hiker/storage/_____1d4ae263ead2.json`（232KB，264 条 `ay_items_v1`）复现：默认 60M 时同批 24 条详情 `OK=9 / EMPTY=15`，失败项全部为 `hiker script instruction limit exceeded`；`80M / 100M / 150M / 250M` 均 `OK=24 / FAIL=0`。这也解释了「首次失败、重试后部分恢复」——首次失败时规则已把 `dx_backup_v4_*` / `ay_dsxlines_v3_*` 等缓存写盘，二次调用指令数下降即可通过。

**修复**：

- `HikerSandbox.java`：默认 `MAX_INSTRUCTIONS` 由 60M 提升至 **120M**（80M 实测通过，留 1.5 倍余量），仍可由 `-Dhiker.maxInstructions` 覆盖；10s 看门狗线程中断仍是死循环硬保护，D3 白名单与沙箱隔离不变。
- `HikerRule.java`：`detailContent` 的 `catch` 与空 items 分支返回 `__hiker_error` 诊断字段（不影响 `parseJsonDetail` 与 UI 展示），不再静默吞异常；`DataCache.put` 拒绝对含 `__hiker_error` 的占位结果写缓存，避免 90s 内重复失败。
- `SourceViewModel.ets`：详情内容为空或 `parseJsonDetail` 返回 null 时输出 `hilog.warn`，携带源、id、耗时与响应头部，便于后续定位。

**验证**：

- 10 套离线测试全通过：`RuntimeTest / SecurityTest(7) / ParserTest / RuleTest / CompatTest(13) / CryptoTest / ModuleTest / RealSampleTest(13) / SelectorTest / StoreTest`；
- 真机恢复冷态 `hiker/storage` 快照后安装修复版 HAP，爱奇艺分类 6 条真实详情缓存全部含 `vod_play_from=默认` 与 `playUrlLen=1264~1273`；腾讯分类 5 条长剧详情缓存全部含 `vod_play_from=默认` 与 `playUrlLen=30316~59388`；单卡点击「古乐风华录」详情页完整展示剧情简介、评分、演员、团队与播放按钮；
- 全程 `SourceViewModel` 错误日志 0 条、SIGSEGV 0 次、`JvmSpider` 异常 0 条。

### 8.8 播放链两类故障闭环与官方手册对照增强（本地提交 `65d262b`、`1b48738`、`dd12490`、`c0d3b67`、`4baf425`、`425b79a`、`9daef4c`）

**用户反馈**：「继续查海阔源，很多获取到播放地址无法播放，也有一些提示启动MPV失败」，随后要求「分析完后学习 https://github.com/TTimika/hiker-handbook，完善海阔源解析能力」。

#### A. 「获取到播放地址无法播放」——伪规则 ID 流向播放器

- 真机日志证据：
  ```text
  19:30:48.540 mpv parse gate: resolved=false sourceKey=hiker:41b29b45c6f701c7 flag=默认 urlLen=1257 head=@lazyRule=.js:(
  19:30:51.431 mpv parse result: urlLen=1257 head=@lazyRule=.js:(
  19:30:51.477 MpvNative: [file/error] Cannot open file '@lazyRule=.js:(
  ```
- 根因：`HikerRule.errorPlay` 返回 `{"parse":0,"url":"","error":...}` 不带 `"ok":false`，`JvmSpider.call` 不抛错；`JvmSpider.playerContent` 在 `url` 为空时回退 `super.playerContent(flag,id)`，把原始 `@lazyRule` 原样交给 mpv 当本地文件打开。
- 修复（`c0d3b67`）：`errorPlay` 补 `"ok":false` 与错误截断；`JvmSpider.playerContent` 优先透传 `error`、空 url 且为海阔伪规则 ID 时直接抛错；`isHikerRulePlayId` 覆盖 `@lazyRule=` / `@rule=` / `hiker://` / `.js:` / `js:` / `toast://` / `x5Rule://` / `webRule://`；`SourceViewModel` 与 `MpvPlayerPage` 增加解析后与 `openMedia` 两道防线。
- 离线对照：`PlayDiag` 使用真机规则 `rule_juhe.json` + 真机 `hiker/storage` 快照，可解析出真实 `https://xg.minotv.cn/mcdn/...m3u8`，证明播放链本身可用，问题在错误回退路径。

#### B. 「启动 MPV 失败」——Want parcel 容量超限

- 真机日志证据：
  ```text
  W C03D00/utils_base: Failed to ensure parcel capacity, newCapacity = 524288, dataCapacity_ = 512000, minNewCapacity = 538304
  E C01336/com.wyf.tvbox/AMS: [ability_manager_proxy.cpp242]want write fail
  W A00001/com.wyf.tvbox/MpvLaunch: start mpv failed code=16000050 msg=Internal error. IPC failed. Try again later. retry=0/1
  ```
- 根因：`DetailPage.goPlayer` 与 `PlayerPage.openMpvPage` 在 `Want.parameters.episodes` 中全量携带海阔超长 `@lazyRule` URL，Want parcel 约 512KB 上限被超过；`16000050` 属系统 IPC 写入失败，不能靠启动重试解决。
- 修复（`4baf425`）：新增 `MpvLaunchPayload.ets`，`episodes` 序列化超过 48KB 时落盘到 `filesDir/mpv_episodes_*.json`，Want 只传 `episodesFile`；`MpvPlayerPage.applyParams` 读取并清理落盘文件；`MpvLaunchHelper.wantSignature` 合并键避免重复 `JSON.stringify`。

#### C. 官方手册对照增强

克隆 `https://github.com/TTimika/hiker-handbook` 后对照 `references/01～07` 核对实现缺口，分两批补齐：

1. `425b79a`：
   - `HikerUrl.clearTag` 补齐 `#originalSize#`、`#memoryPage#`、`#concat#`、`#fastPlayMode#`、`#checkMetadata=false#`、`#noCookie#` 与 `#threads=\d+#`，重复标签循环清理；
   - `HikerRuleParser.resolveLazyRule` 规范化中文 `＆＆＆＆` / `；；` 选择器分隔符并清理页面标识；
   - `HikerRule.playJson` 拒绝 `webRule://` / `x5Rule://` / `javascript:` 网页嗅探伪地址进入播放器；
   - `HikerSession.listProcessVarKeys` 对齐手册 `listMyVarKeys`；
   - `HikerApi` 新增 `parseLazyRule` / `listMyVarKeys` / `isVideoOrMusic` / `getUa` / `clearM3u8Ad` / `fixM3u8`，其中 M3U8 广告清理会移除 `#EXT-X-DISCONTINUITY` 包裹片段并将相对 URI 补全为绝对地址，不把伪地址交给 mpv。
2. `9daef4c`：
   - JS 环境新增 `parseDom` / `parseDomForHtml` / `parseDomForArray`、`fetchPC` / `postPC`、`buildUrl`、`listMyVarKeys`、`parseLazyRule`、`isVideoOrMusic`、`getUa`、`clearM3u8Ad`、`fixM3u8`、`batchExecute(be)` / `syncExecute`（同步沙箱内串行确定性执行）；
   - `storage0` 补齐 `clearVar` / `hasVar` / `clearMyVar` / `hasMyVar`，别名 `globalMap0`；提供 `fy_bridge_app` / `fba` 网页桥等价外观，UI 类能力安全降级；
   - `HikerSandbox.runInContext` 支持同线程嵌套 eval（复用外层 ClassShutter 与累计指令预算、跳过重复 watchdog），修复 `parseLazyRule` 内部再起 `HikerRuntime` 时 Rhino 报 `"Cannot overwrite existing ClassShutter object"`。

#### D. 全源检测 P0 优化（待真机验收）

- `65d262b`：`deviceScanCapacity` 按机型性能分级且检测期上限 14；
- `1b48738`：快慢两轮，`csp_` / py 长尾源延后到第二轮，第一轮结束即落白名单与最快源；
- `dd12490`：同源分类补测最多 2 个分类，普通源 6s/3.5s、py 源 12s/6s。

#### E. 验证与已知事项

- `build-host.sh`、`hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon` 均 BUILD SUCCESSFUL；
- 离线 10 套测试：`CompatTest(13) / CryptoTest / HttpTest / ModuleTest / ParserTest / RealSampleTest(13) / RuntimeTest / SecurityTest(7) / SelectorTest / StoreTest` 全通过；新增 `HandbookProbe` 烟测新增 JS API 全通过（含嵌套 `parseLazyRule`）；
- **已知过期断言**：`RuleTest.checkNoOkFalse("js play toast", err)` 仍要求 play 错误 JSON 不含 `"ok":false`，与 `c0d3b67` 有意引入的 `ok:false` 修复冲突，该条断言失败属预期；按既有约束未改动测试断言，其余断言全通过。
- **待真机回归**：安装最新 HAP 后重点确认 `mpv parse result` 为真实直链、无 `Cannot open file '@lazyRule='`、无 `16000050 want write fail`、超大选集出现 `MpvLaunch: episodes offloaded bytes=...` 且选集切换正常；并核对 `scanKeys capacity:` / 快慢两轮 / 分类补测预算收紧效果。

### 8.9 视频地址解析链路手册核对与真实可达性验证（本地提交 `81e7348`）

**用户要求**：「再对照手册核对视频地址解析链路，确保解析视频地址真实有效」。

#### A. 手册对照发现的缺口

对照 `hiker-handbook` 的 `references/02-secondary-and-nesting.md`、`04-link-routes.md`、`05-page-tags.md`、`06-js-api.md`、`07-web-bridge.md` 及 §21 / §43 逐段核对 `vod_play_url → splitPlayEpisode → SourceViewModel.getPlayContentRaw → JvmSpider.playerContent → SpiderRunner.call("play") → HikerRule.playerContent → HikerRuleParser.resolveLazyRule → HikerRule.playJson → isUnsafePlaybackUrl/resolvePlaybackUrl → MpvPlayerPage` 后，发现并修复：

1. **`#concat#` 被误当页面标识删除**：`425b79a` 将手册 §21 的分段视频分隔符 `#concat#` 误列入 `HikerUrl.TAGS`，导致 `clearTag` 抹掉分段边界。现从 `TAGS` 移除并新增 `CONCAT_DELIM` 常量；`playerContent` 还原 `toDetailVod` 编码产生的 `%23concat%23`；`playJson/playConcat` 将其写为 `#EXTM3U` 分段索引并落到 `hiker://files/cache/concat_*.m3u8`，返回 `file://` 可播路径。
2. **`@lazyRule` 选择器混合形式未支持**：手册 §5 约定 `a&&href.js:input+'@lazyRule=...'`，`resolveLazyRule` 原先只识别整条选择器或整条 JS。现按 `.js:` 拆分选择器链与 JS 尾段，选择器结果通过 `input` 传入 JS 继续执行。
3. **`playJson` 缺少严格可播地址校验**：原先只剥离 `video://` 前缀，可能把 `hiker://` / 相对路径 / 网页地址交给 mpv。现严格限制最终 URL 为 `http(s)://` / `rtmp://` / `rtsp://` / `file://`，并按手册补齐：
   - `x5Play://` 剥离前缀得到真实直链；
   - `url;method;charset;{Key@Value&&...}` 增强格式解析并透传 header；
   - JSON `{urls/headers}` 与 `{url/header}` 多线路/单地址形式；
   - `hiker://files/...` 映射真实本地文件并检查存在性；
   - `file://...##http://...`（`cacheM3u8` 形式）剥离 `##` 之后标记；
   - `video://网页` 尝试从页面源码嗅探首个音视频直链，失败则明确报错；
   - `webRule://` / `x5Rule://` / `javascript:` / `toast://` / `hiker://empty` 均返回 `ok:false` 错误原因，不把伪地址流向播放器。

#### B. 真实规则批量审计与 HTTP 可达性验证

离线使用 `/tmp/hiker-survey/*.json` 共 14 条真实海阔规则 + 真机 `hiker/storage` 快照（`dev_juhe.json`、`dev_pipi.json`），逐条执行 `home → detail → play`：

```text
SUMMARY {NO_EP=1, DETAIL_EMPTY=1, OK_HTTP=17, NO_PICK=4, ERR=1}
```

对 17 条 `OK_HTTP` 结果带解析出的 headers 发起 `Range: bytes=0-255` 请求，检查状态码 200/206 且响应体非 HTML：

```text
REACH_SUMMARY ok=16 bad=1
```

- 16 条真实可达（`application/x-mpegURL` / `application/vnd.apple.mpegurl` / `binary/octet-stream`），含 `xg.minotv.cn`、`ppvod011.blbtgg.com`、`v.fengbao15.com`、`vod1.maowushi.com`、`bfikuncdn.com`、`play.hhuus.com`、`eos-huhehaote-1.cmecloud.cn`、`sign.site.zshtys888.com` 等；
- 唯一 403 为 `麦田影院.json` 的 `ppvod01.kqgfbs.com/...?whip=139.215.45.21&sign=...`，签名 URL 绑定上游出口 IP，与本机出口 IP 不一致所致，非解析链路缺陷；
- `ERR` 为 `rule_juhe.json` 的 MINO 握手 `fresh:同/无` 上游签名错误，规则侧已返回 `ok:false`，不会把伪规则交给 mpv；
- `NO_PICK=4` 为 4 个云口令规则首页需交互式小程序入口，属规则自身首页结构，非播放地址解析问题。

#### C. 定向探针与回归验证

新增 19 项播放链定向探针（`PlayChainProbe`），覆盖 `x5Play://`、`url;{headers}`、`#concat#`、`%23concat%23` 直接选集、JSON `{urls/headers}` / `{url/header}`、`hiker://files/` 存在与缺失、`file://##` 标记、`webRule://` / `x5Rule://` / `javascript:` / `toast://` / `hiker://empty` / `video://` 拒绝、`选择器.js:` 混合形式（本地 HTTP 服务）等：`PROBE_SUMMARY pass=19 fail=0`。

- `build-host.sh`、`hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon` 均 BUILD SUCCESSFUL；
- 离线 10 套测试全通过；`RuleTest.checkNoOkFalse("js play toast", ...)` 仍为 §8.8 记录的已知过期断言；
- 真机回归待用户在确认后安装最新 HAP 执行，重点确认 `mpv parse result` 为真实直接可播地址。

### 8.10 按官方手册全链路补齐解析能力与全功能验证（本地提交 `45bb0f8` → `9a3b706`）

**用户要求**：「按照手册全链路补齐解析能力，验证实现手册明确的全部功能」。

以 `https://github.com/TTimika/hiker-handbook` 的 `SKILL.md`、`references/01`–`11` 及 `assets/raw/help_*.json` 为基准逐项核对并补齐，所有改动小步本地提交、不推送、不打 tag、不建 Release、不改版本号、不越过 D3 安全沙箱边界。

#### A. 本地提交清单

| 提交 | 补齐内容 |
| --- | --- |
| `45bb0f8` | 链接增强与自定义 DNS：参数/header `.js:` 求值、POST `JsonBody`、`;POST;GBK;{...}`、`？？/＆＆/；；` 冲突解码、`#noCookie#`、`dns` 与 `registerDNS` 半匹配/DoH/IP 列表、HTTPS SNI Host 覆盖 |
| `d7f2081` | 86 条 JS API 外观与手册变量注入：`HANDBOOK_EXT` + `HikerHandbook` + `HikerApi` 分发，进程级搜索模式与倒序模式，`requireCache` 改为全局脚本执行 |
| `d2d2a8d` | 47 条链接路由分类、动作/嗅探路由不可播防线、17 类导入协议、`hkshell` COPY 安全白名单、合集包 `.hk合集.zip/.hkpkg` |
| `d7c36bd` | 首页/二级/嵌套统一第 6 段 `col_type`、`searchFind ==>` / `@rule=*` 继承首页二级规则、`class_url` 独立分类地址、数字 tid 兼容、`hiker_col_type/hiker_extra` 保留、`@headers=/@js=` 图片解析 |
| `5bba6b3` | 网页桥 `fy_bridge_app/fba` 33 项方法与全局 `requestAsync/request00/getHeaderUrl/getRequestHeaders`、请求 header 记录与 `url;{Authorization@...}` 回传、`parseDomForArray` 去内部标记 |
| `063a903` | 开放接口 `buildWebDav`（PROPFIND/GET/PUT/DELETE/MKCOL，原生受限 Socket）与 `getEpubChapters/getEpubContent/getEpubMetadata`；`initChaquopy`（Python）按 D3 明确拒绝 |
| `9a3b706` | `danmu#` 前缀与 `intent#js#` 子页面标识（path/name 匹配）及 `input` 注入 |

#### B. 手册覆盖矩阵与探针结果

| 手册范围 | 实现/验证方式 | 结果 |
| --- | --- | --- |
| 首页/搜索/分类/二级/深层嵌套/`@rule=`/`@lazyRule=`/`选择器.js:` | `HandbookFullChainProbe` 全链路离线规则 | 26/26 PASS |
| 选择器语法、替换词、分页、POST、`JsonBody`、URL/header `.js:`、自定义 DNS | `SelectorTest` + `HttpEnhanceProbe` | 全通过 |
| `col_type` 53 项显示样式与 `extra` 语义 | `HikerHandbook.COL_TYPES`、`hiker_col_type`/`hiker_extra` 透传 | 全通过 |
| `#xxx#` 页面标识 24 项（`#concat#` 保留为分段分隔符） | `HandbookFullChainProbe` | PASS |
| 47 条链接路由与播放防线 | `HikerProtocol.classify/isActionRoute/isSniffRoute` | PASS |
| 86 条 JS API 与变量注入 | `HandbookApiProbe`（149 符号 + 21 行为） | 21/21 PASS |
| 网页桥 `fy_bridge_app/fba` 32+ 项 | `WebBridgeProbe`（本地 HTTP 服务验证请求头回传） | 4/4 PASS |
| 17 类导入协议、小程序包/合集包/订阅 | `HikerImportProtocol` / `IMPORT_PROTOCOLS`、安全 `COPY` | 已落地 |
| `intent#js#`、`danmu#` 特殊子页面 | `SpecialPageProbe` | 2/2 PASS |
| 开放接口：WebDAV / EPUB / Python 拒绝 | `OpenApiProbe`（本地 WebDAV 服务 + 合成 EPUB） | 3/3 PASS |
| 视频地址解析链 | `PlayChainProbe` | 19/19 PASS |

离线单元测试 9 套全通过：`CompatTest(13)`、`CryptoTest`、`HttpTest`、`ModuleTest`、`ParserTest`、`RuntimeTest`、`SecurityTest(7)`、`SelectorTest`、`StoreTest`。`SecurityTest` 确认全局 `java.*` 不可见、`loadJavaClass/findJavaClass` 严格拒绝，D3 沙箱无回退。

#### C. 编译与安全边界

- `tools/jvm-host/build-host.sh` 编译通过；
- `hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon`：`BUILD SUCCESSFUL in 37 s 858 ms`（含 SignHap，签名 HAP）；
- 明确拒绝/降级边界：`initChaquopy`（Python 依赖 Chaquopy APK，禁止进程与动态加载）直接报错；`fy_bridge_app` 的 UI/系统类方法（弹窗、新页面、第三方 App 唤起、导入口令等）在 JVM 规则沙箱内安全降级；投屏 `/playUrl`–`/playMe` 属宿主 HTTP 服务、广告订阅与 `extra.delegateOnlySearch` 属宿主 ArkTS 规则合并层，不在 JVM 规则引擎内；
- 真机回归待设备连接后由用户确认执行，`hdc list targets` 仍为空；此前自动点击回归脚本被安全策略拦截，未做等价重试。

### 8.11 275听书分类根因定位与两行式云口令兼容（本地提交 `966254d`、`2c97144`）

**用户问题**：云口令 `云6oooole/xxxxxx/gqowij9a8csg2ifg` / `小程序：275听书` 解析不出分类，需判断是解析能力问题还是源本身无分类；并要求配置地址兼容这种两行式口令，自动去掉第二行，只保留第一行做解析记录。

#### A. 结论：源本身有分类，属宿主解析能力问题

解码该云口令对应的规则 JSON（`title=275听书`、`author=宇宙`、`class_name=""`、`class_url=""`，小程序式规则），其子页面 `ts275view` / `ts275data` 明确包含：

- 首页 5 个频道入口 `ICONS = ['分类', '热门', '评书', '榜单', '我的']`（`col_type: icon_5`）；
- `FQ.cats()` 返回 15 个真实分类（热门提取、悬疑、盗墓、玄幻、都市、历史、评书、相声、儿童、恐怖、言情、军事、修仙、科幻、官场），`FQ.sources()` 返回 7 个听书源，`FQ.pingshuCats()` 返回评书/相声/戏曲等栏目；
- 频道页 `channel(d, name)` 通过 `scroll_button` 渲染分类按钮，并调用 `FQ.category(cur, page)` 请求上游站点获取书籍列表；首页调用 `FQ.category('recommend', page)`。

#### B. 两处宿主根因与修复（`966254d`）

1. **`MY_PAGE` 注入为字符串**：`HikerRuntime` 原以 `HikerJs.jsVar("MY_PAGE", page)` 生成 `var MY_PAGE = "1";`，而规则以 `MY_PAGE === 1` 严格判断首页/第 1 页，恒为 `false`，导致 `home(d)` 整个第一页（导航+分类入口）被跳过、`FQ.category('recommend', "1")` 返回空。修复为纯数字时注入数字字面量。
2. **导航 `@rule=` 动作未执行**：`HikerRule.navCategoryContent` 原先只处理 `@lazyRule=` 与 `hiker://page/`，而规则 `subRule` 使用 `$('hiker://empty#page=fypage#').rule(fn, arg)` 生成 `@rule=js:(...)` 导航动作，点击分类频道不会执行 `channel` 子页面。修复为执行 `@rule=` JS 并直接以 `setResult` 列表渲染该频道页。
3. 通用无意义导航标题补「我的/个人中心」，避免个人中心冒充 TVBox 分类。

修复后 `Ts275Probe` `pass=11 fail=0`：首页解析出 `分类 / 热门 / 评书 / 榜单` 4 个真实频道分类，4 个频道分类动作均可执行；规则内 15 类 / 7 源与 `MY_PAGE === 1` 均验证通过。离线环境无外网时 `FQ.category()` 书籍列表为空属上游网络依赖，真机联网后应返回真实书籍。

#### C. 两行式口令兼容（`2c97144`）

`ConfigLineStore.normalizeConfigAddress` 剔除 `小程序：xxx` / `名称：xxx` 等说明行；当首行为海阔口令且后续行不像地址时一并丢弃，多行 TVBox/猫源地址不受影响。接入 `SettingsPage`（输入校验、多行拆分、海阔导入、`_loadConfigInner` 并回写输入框）、`HikerRuleStore.importHikerCloudCode` 与 `ApiConfig.loadConfig` 兜底。用户粘贴 `云6oooole/xxxxxx/gqowij9a8csg2ifg\n小程序：275听书` 后，输入框、解析记录与线路历史只保留第一行。`normalizeConfigAddress` 7 组用例 `7/7 PASS`。

#### D. 回归验证

- `tools/jvm-host/build-host.sh` 0 error；10 套离线测试 ALL PASS；8 组定向探针全通过（`HandbookFullChainProbe 26/26`、`HandbookApiProbe 21/21`、`PlayChainProbe 19/19`、`WebBridgeProbe 4/4`、`OpenApiProbe 3/3`、`SpecialPageProbe 2/2`、`HttpEnhanceProbe`、`Ts275Probe 11/11`）；
- `hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon`：`BUILD SUCCESSFUL in 51 s 951 ms`（含 SignHap）；
- 真机回归仍待设备连接后由用户确认执行，不推送、不打 tag、不改版本号。

### 8.12 275听书「有分类、没数据」根因定位与内嵌 JVM TLS 信任库补齐（本地提交 `c84e4b2`）

**用户反馈**：`是有分类，没数据，查原因，看看是不是已按手册完善解析能力`（承接 `966254d` / `2c97144` / `d8728f5` / `9cb6912` 之后）。

#### A. 根因：不是解析语法缺口，而是内嵌 JVM TLS 信任库缺根 CA

真机已确认 275听书 4 个频道分类（推荐 / 分类 / 热门 / 评书 / 榜单）与详情页均正常，但频道页书籍列表为空。逐层定位：

1. 上游接口正常：本机 `curl 'https://www.i275.com/tingyou-app/rank?type=extract&limit=20'` 返回 `HTTP=200 SIZE=7306 application/json`，含 20 条真实书籍；
2. 规则层 `fetch` 与数据层 `d.category('recommend', 1)` 均返回空（`Ts275NetDiag`: `fetchLen=0, catLen=0`），说明不是 `MY_PAGE` 或 `@rule=` 导航问题；
3. `Ts275HttpDiag` 用 `HikerHttp.request(..., {withStatusCode:true})` 拿到真实异常：
   `statusCode=0, error="SSLHandshakeException: PKIX path building failed: ... SunCertPathBuilderException: unable to find valid certification path to requested target"`；
4. 证书链（`openssl s_client -showcerts`）：
   - `CN=i275.com` ← `C=CH, O=TuringSign Global SA, CN=TuringSign RSA Secure CA 2`
   - `TuringSign RSA Secure CA 2` ← `C=CH, O=WISeKey, OU=OISTE Foundation Endorsed, CN=OISTE WISeKey Global Root GB CA`
   - `OISTE WISeKey Global Root GB CA` 自签名根（Verify return code: 19）；
5. 信任库核对：开发机 JDK 17 `cacerts` 89 个 CA、内嵌 JRE `entry/libs/arm64-v8a/jre/lib/security/cacerts` 109 个 CA，均不含 `OISTE` / `WISeKey` / `TuringSign`；Windows 系统根证书包含该根，故 `curl` 可通。`HikerHttp.fetch0` 捕获握手异常后普通 `fetch()` 返回空串，规则层表现为「有分类、没数据」。

这是**全局网络层缺口**：所有使用同类 CA 的海阔规则都会受影响，手册 86 条 JS API 中的 `fetch/request/post` 虽已实现，但缺少对应信任锚导致实际不可用。

#### B. 修复：补齐受信任 CA，不放宽证书校验

- `tools/jvm-host/certs/oiste-wisekey-root.pem`、`tools/jvm-host/certs/turing-sign-ca2.pem`：从真实站点证书链导出的两个 CA 证书，同步到 `entry/src/main/resources/resfile/jvm-host/certs/`；
- `entry/libs/arm64-v8a/jre/lib/security/cacerts`：导入上述两个 CA（109 → 111 个 trustedCertEntry），使内嵌 JVM 所有 TLS 连接默认信任该根；
- `tools/jvm-host/src/hiker/HikerHttp.java`：新增 `trustedSocketFactory()`，以 JVM 默认信任库为基底合并 `certs/*.pem`（支持 `hiker.certs.dir`、class 源目录、classpath `/certs/`），生成标准 `TrustManagerFactory` + `SSLContext`；HTTPS 连接与 `HostOverrideSocketFactory` 均使用该工厂并设置 `HttpsURLConnection` 默认工厂。**不做空 `X509TrustManager`、不信任所有证书、保留主机名与证书链严格校验**；新增 CA 只需把 PEM 放入 `certs/` 目录。

#### C. 验证结果

离线：
- `Ts275HttpDiag`: `statusCode=200`、`error=null`、`HikerHttp.fetch` 返回 5986 字符（20 条书籍）；
- `Ts275NetDiag`: `fetchLen=5986`、`catLen=20`、`catFirst=万古神帝丨玄幻丨热血丨紫襟团队演播丨多人有声剧`；
- `Ts275Probe`: `pass=11 fail=0`，频道列表 `hiker_nav:0/1/2/3` 分别 `list=20/20/30/20`，首页输出由 206B 增至 19917B；
- 10 套离线测试 ALL PASS（`CompatTest 13`、`CryptoTest`、`HttpTest`、`ModuleTest`、`ParserTest`、`RuntimeTest`、`SecurityTest 7`、`SelectorTest`、`StoreTest`、`RealSampleTest 13`）；
- 8 组定向探针全通过（`HandbookApiProbe 21/21`、`PlayChainProbe 19/19`、`HandbookFullChainProbe 26/26`、`WebBridgeProbe 4/4`、`OpenApiProbe 3/3`、`SpecialPageProbe 2/2`、`HttpEnhanceProbe`、`Ts275Probe 11/11`），D3 沙箱无回退。

真机（`4DT0224C18033421`，`entry-default-signed.hap` 354,177,017 bytes）：
- `hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon`：`BUILD SUCCESSFUL`（含 SignHap）；核对 HAP 内 `libs/arm64-v8a/jre/lib/security/cacerts` 为 111 个 CA、与入库文件逐字节一致，`resources/resfile/jvm-host/certs/*.pem` 与 `hiker/HikerHttp.class` 均已打包；
- 首页 275听书线路：轮播与「为你推荐」显示真实书籍（万古神帝、青山、剑来、蛊真人、诡秘之主等）；
- 「分类」页：`分类 20 部`，20 条真实书籍卡片；
- 详情页：万古神帝 `集数：1275`，第 1–12 集分集正常，播放/搜索/下载按钮齐全；
- 点击播放：MPV `tracks refreshed audio=1`、`mpv startup: first frame after open=1492ms`，音频渲染器正常启动，播放链路端到端可用。

### 8.13 配置地址批量导入海阔口令与海阔规则正式支持（本地提交 `b9fd17e`、`82b9b14`）

**用户反馈**：`在配置地址中增加批量导入海阔口令功能，一次全部加入到线路中，并自动识别避免重复`，随后 `去掉设置通用里关于海阔的开关和入口，直接支持就好，不是实验性的了`。

#### A. 批量导入与双重去重（`b9fd17e`）

- `HikerRuleStore.ets`：
  - 新增 `extractHikerCloudCodes(text)`，从任意粘贴文本中按出现顺序提取全部唯一 `云6oooole/xxxxxx/<id>`（兼容云5/云6），自动忽略 `小程序：名称` 等说明行、空行与标点，先按口令 ID 去重；
  - 新增 `KEY_CLOUD_MAP = 'hiker_cloud_code_map_v1'` 持久化「口令 ID → 稳定规则 key」映射（上限 512），已导入口令再次出现时直接跳过，不再请求网络；
  - 抽出 `loadHikerPayload(clean)` 供单条与批量共用；新增 `parseHikerRuleKeys(payload)` 在落盘前计算 `hiker:<16hex>` 内容 key，实现「不同口令指向同一规则」的内容级去重；
  - 新增 `batchImportHikerCloudCodes(rawText, onProgress?)`，单次最多 64 条，返回 `HikerBatchImportResult`（`imported / keys / duplicates / failed / total / error`），逐条进度回调；
  - `HikerCloudCodeEntry / HikerRuleKeyPreview / HikerBatchFailure / HikerBatchImportResult` 均为显式接口，满足 ArkTS 严格对象字面量检查。
- `SettingsPage.ets`：
  - 「配置地址」弹窗新增「批量导入海阔口令（一次全部加入线路，自动去重）」按钮（检测到云口令或选择海阔类型时显示），带进度与结果提示（新增 X 条、跳过重复 Y 条、失败 Z 条）；
  - `configInputPlaceholder()`、`validateConfigInput()`、`_loadConfigInner()` 对多条云口令改为引导批量导入，不再简单拒绝；
  - 批量导入仅追加海阔独立线路并刷新线路列表，**不切换当前播放线路**。

#### B. 正式默认支持、移除实验性开关（`82b9b14`）

- `HikerRuleStore.ets`：`isHikerRulesEnabledSync()` / `isHikerRulesEnabled()` 恒返回 `true`，`setHikerRulesEnabled()` 删除旧 `hiker_rules_enabled` key 以清理历史设置；`loadHikerSourceBeans()` 移除 flag guard；保留接口兼容既有调用方；
- `SettingsPage.ets`：删除设置「通用」中的「海阔规则（实验性）」整组（「启用海阔规则」开关与「导入海阔规则」入口）、对应 `@State`、写 flag 逻辑、`doImportHiker()` 与独立导入 BottomSheet；导入统一收敛到「配置地址」；
- `JvmBoot.ets`：两处 Rhino/jsoup classpath 注释由「仅在 feature flag 打开时」改为正式支持说明。

#### C. 真机验证（`4DT0224C18033421`）

- 编译与安装：两笔提交分别编译通过，中间态 `BUILD SUCCESSFUL in 50 s 672 ms`（含 SignHap）；最终态 `BUILD SUCCESSFUL in 39 s 125 ms`，`install bundle successfully`；
- 设置「通用」页控件树确认 `HAS_HIKER_SWITCH= False`，无「海阔」「启用海阔」「导入海阔规则」文案；
- 「数据 → 配置地址」输入 6 行分享文本（4 条唯一口令：含 1 条重复口令与 `小程序：275听书` 两行式说明），输入框提示 `检测到 4 条海阔云口令，请点「批量导入海阔口令」一次全部加入线路`，批量按钮自动出现；
- 首次点击批量导入：`batchImportHikerCodes total=4 imported=1 dup=3 fail=0`，提示 `批量导入完成：新增 1 条、跳过重复 3 条；已全部加入海阔线路`；
- 再次点击同一批文本验证幂等：`batchImportHikerCodes total=4 imported=0 dup=4 fail=0`，提示 `批量导入完成：跳过重复 4 条；已全部加入海阔线路`；
- 「线路切换」：`共 20 条线路（海阔独立线路 14 条）`（由 19 条增至 20 条），收集全部海阔 `hiker:<16hex>` key 共 18 次出现 / 14 个唯一值，与 UI 计数一致、无重复；当前激活仍为 `● 青花瓷影视 hiker:bc6d5d9137717550`，批量导入未改变播放线路。

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

### 8.14 首页豆瓣推荐点击直接搜索与线路切换 TAB 化（真机验证）

**用户反馈**：`1.修改首页的豆瓣推荐默认点击后进行搜索，目前进入后需再点1次跨源搜索；2.切换线路更改为按类型的TAB选项卡，每个TAB卡内先显示自己类型的线路，并配上搜索按功能便于快速过滤`。

#### A. 豆瓣推荐点击直接进入跨源搜索

- `HomePage.ets`：`goSearchByName()` 跳转 `SearchPage` 时显式带 `{ keyword: name, autoSearch: true }`，关闭滤镜动画并吞掉路由异常；`openItem()` 对 `sourceKey === DOUBAN_SOURCE_KEY` 的条目直接走 `goSearchByName()`；
- `SearchPage.ets`：新增 `autoSearchHandled` 一次性闸门与 `consumeRouteKeyword()`，在 `aboutToAppear()` 与 `onPageShow()` 两处兜底消费路由参数 `keyword`，保证只要路由参数就绪即自动执行一次 `doSearch()`，不因生命周期时序漏掉或重复发起跨源搜索。

#### B. 线路切换按类型 TAB + 搜索过滤

- `SettingsPage.ets`：新增 `LineSwitchTabItem`、`LineSwitchGroup` 接口与 `lineSwitchTab / lineSwitchKeyword / lineSwitchGroups / lineSwitchTabs` 状态；
- `lineKindGroupKey()` 将线路归一到 `tvbox / catvod / hiker` 三类；`refreshLineSwitchList()` 统一维护 `全部 / TVBox / 猫源 / 海阔` 四个 TAB 的数量角标、分组顺序与关键字过滤（匹配名称、`url`、`lineKindLabel`）；
- `LineSwitchTabBar()` 显示 TAB 名称与数量角标、当前选中下划线；`LineSwitchContent()` 内含搜索框与分组列表，无匹配时给出「当前类型下没有匹配的线路」提示；
- `openHistoryDialog()` 默认落在当前激活线路所属类型的 TAB，先显示自己类型线路；「全部」TAB 下当前激活类型排最前；海阔线路仍独立分组，不与 TVBox/猫源混合。

#### C. 真机验证（`4DT0224C18033421`）

- 编译与安装：`BUILD SUCCESSFUL in 41 s 901 ms`（含 SignHap），`install bundle successfully`；
- 线路切换：「设置 → 数据 → 线路切换」显示 `全部 (20) / TVBox (5) / 猫源 (1) / 海阔 (14)`，默认 TVBox TAB 显示 `TVBox 配置线路 · 5 条`；
- 搜索过滤：输入 `Jim` 后仅剩 `TVBox 配置线路 · 1 条` 与 `○ Jim`；输入无效关键字 `Jimzzz` 显示「当前类型下没有匹配的线路」；
- 海阔 TAB：`海阔独立线路（仅显示该规则源，不与其他线路混合） · 14 条`，含 `○ 河豚`、`○ 青花瓷影视`、`○ Y5影院`、`○ 麦田影院`；「全部」TAB 下当前激活类型排最前；
- 豆瓣推荐点击：首页「推荐」页签点击豆瓣卡片「以他人之名」，无需再点「搜索」即直接跳转 `pages/SearchPage` 并自动出现 `搜索结果: 21 条` → `搜索结果: 94 条`、`搜索中...` 及 21+ 条跨源结果，搜索历史同步写入「以他人之名」。

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

### 8.15 D3 受控沙箱边界扩展与规则内下拉筛选通用解析（本地提交 `478a207`、`2fc9b41`）

**用户反馈**：`河豚、麦田等海阔源数据获取不够完整，另外，海阔源是否提供筛选功能，是没有还是没有解析处理，比如电影按类型、时间等等，就是在分类有下拉框可以筛选` → `筛选+上游协议一起查` → `改 D3 沙箱边界，丰富功能`。

#### A. 根因判定（先诊断，后改代码）

| 源 | 现象 | 根因归类 |
| --- | --- | --- |
| 河豚 `y7ml8mb1umo0m92i` | `_filterRows('movie')` 返回 4 组筛选，但 `_catItems('movie',1)` / `_pd().categoryList('movie',1,{},'最新')` 返回 0 | **解析层能力缺口**：`htcore` / `gz46` 依赖 `java.net.URL`、`java.util.zip.GZIPInputStream`、`java.io.ByteArrayInputStream`、`java.lang.Integer/StringBuilder/System.arraycopy`、`java.util.Base64.getEncoder()` 与通用 `javax.crypto.Cipher`，原 D3 受控兼容层未覆盖；且 `HikerRule.categorySchema()` 只识别 `getCategoryZones/CategoryFilter` |
| 麦田影院 `疯狂影视.json` | 分类页 `vodshow/1-----------.html` 返回 HTTP 200 但 0 张卡片；现网 `/vodtype/1.html` 有 158 张 `public-list-box` 卡片 | **规则自身 URL 模板过期**，非解析层过滤误杀；规则内 `scroll_button` 子类型（电影/电视剧/综艺/动漫/短剧）改为状态切换，不提供电影类型/年份下拉筛选 |
| 聚合影视 `rule_juhe.json` | 已有 6 组真实筛选 | 已正常解析，作为回归基线 |

#### B. D3 受控扩展（`478a207`）

发现 `__hikerJC` 已由 `entry/src/main/resources/resfile/jvm-host/hiker/HikerJavaCompat.js` 在 `$.require` 模块作用域注入，因此直接扩展既有兼容层而非另起重复实现：

- `HikerJavaCompat.js`：补齐 `java.lang.Integer / StringBuilder / System.arraycopy / Thread.sleep`、`java.io.ByteArrayInputStream`、`java.util.zip.GZIPInputStream`、`java.util.Base64.getEncoder()/getDecoder()`、`java.nio.ByteBuffer / ByteOrder / StandardCharsets`、`java.net.URL / HttpURLConnection`、`android.util.Base64`，并将 `javax.crypto.Cipher` 改为按算法名统一分发；`BigInteger.toString(10)` 改为精确十进制转换；
- `HikerJavaCompat.java`：新增 `base64Encode / base64Decode / gzip / cipher / httpBytes` 与 `bigint.toDec`，移除不可编译的 `android.util.Base64` Java 源码回退；`httpBytes` 仅允许 `http/https`，复用 `HikerHttp.trustedSocketFactory()` 严格校验证书链与主机名，超时与响应大小受 `HikerHttp.MAX_TIMEOUT_MS / MAX_RESPONSE_BYTES` 约束；
- **安全边界不变**：`HikerSandbox.WhitelistShutter` 仍仅放行 `hiker.*`，不向脚本暴露全局 `java / javax / Packages`、反射、`Runtime / ProcessBuilder / Thread / ClassLoader` 或任意文件访问。

#### C. 规则内下拉筛选通用解析（`2fc9b41`）

- `HikerRule.java` 新增 `probeRowFilterSchema()`：从规则原文扫描 `$.require(...)` 模块名，动态检测 `_filterRows / _catItems / _pd().categories`，通过 `_filterState` 各选项 `href` 与当前状态的差异反推状态键、从 `_filterState` 源码提取状态变量名，再按 `label` 归一为 TVBox `class / area / year / sort / lang` 筛选组，**不做规则名硬编码**；
- 新增 `categoryRowFilterContent()`：把 TVBox `extend` 写回规则自身状态变量（如 `jj_path46`），调用规则 `_catItems(zoneId, page)` 并把卡片映射为 TVBox `list`；
- 保留原 `getCategoryZones/CategoryFilter` 与 `minoRequest("/api/v1/category/videos")` 链路，聚合影视无回归。

#### D. 离线验证结果

- 宿主编译 `build-host.sh`、签名 HAP `hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon`：`BUILD SUCCESSFUL in 39 s 857 ms`（含 SignHap），核对 HAP 内 `HikerJavaCompat.js / HikerJavaCompat.class / HikerRule.class` 与最新编译产物一致；
- 离线测试 10 套全部通过：`SecurityTest (7)`、`CompatTest (13)`、`CryptoTest`、`RuntimeTest`、`ParserTest`、`SelectorTest`、`StoreTest`、`ModuleTest`、`HttpTest`、`RealSampleTest (13)`；`RuleTest` 仍仅在既有过期断言 `js play toast` 处失败，按约束未改断言；
- 河豚 `FilterDiag`：`class=4`（电影/剧集/综艺/动漫）、`list=36`、`filterGroups=4`（类型/地区/年份/排序），4 个分类页各返回 36 条；
- 河豚 `FilterApplyDiag` 筛选实际生效：`{}` → 36 条（首条「一天2011」）、`{"area":"香港"}` → 36 条（首条「风暴2013」）、`{"year":"2024"}` → 3 条（首条「手机见鬼」）、`{"sort":"最热"}` → 3 条（首条「九龙城寨之围城国语」）、组合条件 `{"class":"科幻","area":"美国","year":"2024","sort":"评分"}` → 36 条（首条「致命正义」）；`{"class":"动作"}` 结果与默认相同，系上游 `categoryList` 未消费 `ext.cls` 且返回项 `vod_class` 为空的规则自身限制，非桥接层问题；
- 聚合影视回归：`class=6 list=24 filterGroups=6`（类型/分类/地区/语言/年份/排序），6 个分类页列表数量不变；
- 河豚 `HtPdDiag`：`_pd().categoryList('movie',1,{},'最新')` 由 0 条恢复为 21 条，`_catItems('movie',1)` 由 0 条恢复为 36 条。

当前无真机连接（`hdc list targets` 返回 `[Empty]`），真机验收待设备接入后执行。全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

### 8.16 聚合影视 MINO 播放解析失败排查（诊断字符串 `tok:tk:MFyDIAzYmgkdWSHUK fresh:同/无`）

**用户反馈**：`有些源播放会显示解析播放地址失败：播放解析失败［诊断 MINO tok:tk:MFyDIAzYmgkdWSHUK fresh：同／无］，请换线路重试`。

#### A. 诊断字符串来源与语义校正

- App 与 JVM 宿主源码均无该文案；来自设备端云规则「聚合影视」`rule_juhe.json` 的 `dmhdata` 子页面 `yzPlayResolve()`：

  ```js
  var diag = ' [诊断 ' + String(source || '?') + ' tok:' + String(path || '').slice(0, 20) +
      (freshTok && freshTok !== String(path || '')
        ? ' fresh:' + freshTok.slice(0, 20) : ' fresh:同/无') + ']';
  return 'toast://播放解析失败' + (err1 ? '(' + err1.slice(0, 60) + ')' : '') + diag + '，请换线路重试';
  ```

- `tok:` 是诊断标签，**不是重复 `tk:` 前缀**：`tk:MFyDIAzYmgkdWSHUK` 恰好 20 个字符，与 `slice(0,20)` 完全吻合；上游 MINO `/api/v1/video/detail` 返回的 token 本身即带单个 `tk:` 前缀（`HD$tk:iFQ-...`），剥离 `tk:` 反而导致 `票获取失败`；
- `fresh:同/无` 表示刷新线路得到的 `freshTok` 与原 `path` 相同或未取到（MINO 详情对同一影片会返回稳定 token 字符串，因此「同」属正常现象；未能救回说明上游票根同样失效）。

#### B. 端到端实测与根因

在离线宿主上加载真实 `rule_juhe.json` 与解码后的 `Mino / mino / dmhdata` 模块，对接上游 `http://43.248.128.122:578` 实测：

| 验证项 | 结果 |
| --- | --- |
| ECDH 握手 `/api/v1/security/init` | 成功，`sessionId / signHex / bodyHex` 正常（D3 受控兼容层 EC/ECDH/HKDF/HMAC/AES-GCM 全部可用） |
| 当前有效 token `tk:iFQ-...` 调 `/api/v1/vod/ticket` | 成功，返回 `https://xg.minotv.cn/...m3u8#isVideo=true#` |
| 报错 token `tk:MFyDIAzYmgkdWSHUK`（及去前缀形式）调 `/api/v1/vod/ticket` | **上游返回 `4805:票根已失效,请重新进入详情`** |
| `yzPlayResolve('MINO','tk:MFyDIAzYmgkdWSHUK',1,'山海异兽录','2026','HD')` | 成功返回可播 m3u8（刷新线路救回） |
| `yzPlayResolve('MINO','tk:MFyDIAzYmgkdWSHUK',1,'','','')` | 精确复现 `toast://播放解析失败 [诊断 MINO tok:tk:MFyDIAzYmgkdWSHUK fresh:同/无]，请换线路重试` |

**根因结论**：并非 App/宿主兼容层缺陷，也不是 `tk:` 前缀重复。是**上游 MINO 票根过期（4805）**：详情/备用线路缓存中的旧 token 失效后，规则内 `yzPlayOne()` 通过 `safeGet` 吞掉了 `M.getErr()` 的 `4805` 原因（仅转成 `toast://MINO解析失败(...)` 后因不匹配 `^https?:` 被丢弃），导致 `err1` 为空、诊断信息误导；若此时刷新线路未拿到不同于旧 token 的有效票根（或片名为空导致跳过刷新），最终落到诊断 toast。

#### C. 处理建议

- 用户侧：重新进入详情/切换线路刷新票根即可恢复（实测新 token 可正常解析出 m3u8）；
- 规则侧可选优化（云规则，不在本地代码内）：`yzPlayOne` 透出 `M.getErr()` 到 `err1`，并在 `4805` 时清理 `dx_backup_v4_` 缓存后重拉详情；
- App 侧可选增强：对 `播放解析失败 [诊断` 类错误提供「重新加载详情」一键重试入口。本次仅完成定位，未改动业务代码。

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

### 8.17 App 侧票根失效自动刷新详情重试

针对 §8.16 定位的聚合影视 MINO 票根过期（`4805:票根已失效,请重新进入详情`、规则诊断 toast `播放解析失败 [诊断 ...]`），在 App 侧实现播放解析失败时的免手动重进详情自动救回。

#### A. 改动文件与职责

| 文件 | 改动 |
| --- | --- |
| `entry/src/main/ets/viewmodel/SourceViewModel.ets` | `getDetailContent` 增加 `forceRefresh` 参数；新增 `setTicketRefreshContext / isTicketExpiredError / refreshTicketEpisodeUrl`；`getPlayContent` 抽出 `raceOnce(epId)`，捕获票根过期错误后自动刷新详情并单次重试 |
| `entry/src/main/ets/pages/DetailPage.ets` | `goPlayer()` 起播前登记 `sourceKey / vodId / flag / epIndex / epName` 纯标量上下文 |
| `entry/src/main/ets/pages/PlayerPage.ets` | `loadPlayUrl()` 调 `getPlayContentWithPrefetch` 前登记上下文 |
| `entry/src/main/ets/pages/MpvPlayerPage.ets` | mpv 独立进程 `:mpv` 静态上下文不共享，在解析门内自行登记上下文 |

#### B. 触发条件与策略

- 仅对 Hiker 源生效（`isHikerApi(bean.api)`），且错误消息匹配 `/票根已失效|票根失效|4805[:：]|播放解析失败\s*\[诊断/i`，不影响 TVBox / 猫源原有行为；
- 强制重拉详情：`DataCache.clearPrefix(DataCache.keyPrefix(sourceKey, 'detail'))` 清掉 90s 详情短 TTL 缓存后重新请求，绕过旧 token；
- 新鲜选集定位优先级：原剧名且 URL 与旧 URL 不同 → 原集数下标 → 首条与旧 URL 不同的选集；若原线路在刷新后消失则退回首条线路；
- 安全边界：`sourceKey / vodId / flag` 三者必须与起播上下文一致；按 `sourceKey|flag|staleUrl前80字符` 设 60s 冷却并上限 64 项自动清理；**仅自动重试一次**，失败时保留原错误提示，避免死循环；
- `raceOnce` 每次重试重建 22s 超时定时器，并在 `finally` 中统一清理，避免定时器泄漏；
- 上下文仅保存纯标量，不持有页面实例，避免页面泄漏。

#### C. 编译验证

修复 ArkTS 编译错误（`fetchDetail(spider, timeoutMs)` 改为 `fetchDetailOnce(spider, timeoutMs)`）后，DevEco Studio 内置 `hvigorw.bat assembleHap --no-daemon` 含签名通过：

```text
> hvigor Finished :entry:default@SignHap... after 9 s 20 ms
> hvigor BUILD SUCCESSFUL in 45 s 546 ms
33 tasks in total: 18 executed, 15 up-to-date
```

本轮 diff 为 4 个 ArkTS 文件、129 行新增 / 10 行删除。

#### D. 真机冒烟

真机 `4DT0224C18033421` 接入后，`hdc install -r entry-default-signed.hap` 安装成功并启动 `com.wyf.tvbox`：配置恢复成功，`parseConfig: Hiker-only line key=hiker:068f845e7cc9da45 count=1`，首页加载 `hiker:068f845e7cc9da45`（河豚4K）与 mpv 子进程初始化正常，无崩溃。MINO 票根过期自动重试需用户在具体影片上复现 4805 场景后进一步确认（本次为自动化冒烟，未执行 UI 点播）。


#### E. 真机 MINO 票根场景实测与冷却键修正（`02a088d`）

真机 `4DT0224C18033421` 在聚合影视独立线路 `hiker:41b29b45c6f701c7` 上实际复现用户报错并验证自动重试链路：

```text
23:21:27.600 [Play] playerContent failed source=hiker:41b29b45c6f701c7 flag=默认
              err=播放解析失败 [诊断 MINO tok:tk:MFyDlAzYmgkdWSHUK fresh:同/无]，请换线路重试
23:21:28.070 SourceViewModel: ticket refresh hiker:41b29b45c6f701c7 flag=默认 changed=true
```

- **发现缺陷**：首轮实现冷却键取 `staleUrl.substring(0, 80)`，而海阔 `@lazyRule=.js:` 选集 URL 长 1263 字符、差异全在尾部 token，前 80 字符对所有选集完全相同；因此 23:21:40 / 23:21:52 / 23:22:03 / 23:22:09 / 23:22:21 连续 5 次不同 token 的失败全部被 60s 冷却静默拦截，未触发刷新。
- **修正（`02a088d`）**：冷却键改为 `sourceKey|flag|staleUrl.length|staleUrl尾部120字符`，冷却由 60s 降至 15s；对上下文不匹配、冷却拦截、详情为空、选集为空分别输出 `ticket refresh skip: ...` 诊断日志。
- **修正后真机复验**（新签名 HAP 已安装）：
  ```text
  23:29:24.531 [Play] playerContent failed ... [诊断 MINO tok:tk:jkTbqim4dqdxIDbFX fresh:同/无]
  23:29:24.938 SourceViewModel: ticket refresh hiker:41b29b45c6f701c7 flag=默认 changed=true
  23:29:51.336 SourceViewModel: ticket refresh skip: cooldown hiker:41b29b45c6f701c7
  23:29:51.780 SourceViewModel: ticket refresh hiker:41b29b45c6f701c7 flag=默认 changed=true
  ```
  不同 token 的失败各自触发详情刷新，同一 token 短期内由冷却保护，不再误伤其它选集。
- **残留限制**：自动刷新详情能换取新鲜选集 token 并救回部分票根失效场景，但当 MINO 上游会话缓存 `mino_s` 本身已失效时，规则侧 `/api/v1/vod/ticket` 仍返回 `4805`，App 侧重拉详情无法清除规则私有会话缓存（真机 23:29:37 / 23:29:44 仍可见诊断 toast）。彻底解决需在规则侧或宿主侧提供按规则清理 `mino_s` 并重建 ECDH 握手的受控入口，属于后续可选项；本次保持规则与 D3 沙箱边界不变。

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

#### F. 规则侧 MINO 会话缓存受控清理与重握手条件重建

针对 §8.17-E 残留限制，在 D3 安全边界不变的前提下，为票根/会话失效错误增加当前规则命名空间内的精准缓存重置：

- `HikerStore.clearItemPrefix(String ruleTitle, String prefix)`：仅遍历并删除指定规则 `items` 存储中匹配前缀的键，不打开全局存储、不访问任意文件；
- `HikerRule.resetTicketSessionCaches(String msg)`：仅在 `playJson()` 收到 `toast://` 或 `playerContent()` 捕获异常且消息命中 `票根 / 4805 / 诊断 MINO / 诊断 DSX` 时触发，清理当前规则 `mino_s`（ECDH 会话）、`ay_items_v1`（详情索引）、`dx_backup_v4_*`（备选线路缓存）并使 `CATEGORY_SCHEMAS` 缓存失效；下一次 `handshake(false)` 因 `mino_s` 缺失而重新执行 ECDH 握手，下一次详情请求因 `ay_items_v1` 缺失而重拉新鲜选集 token；
- 约束校验：`getName()` 为空或默认 `HikerRule` 时直接返回，避免误伤其它规则或全局命名空间。

离线探针 `%LOCALAPPDATA%\Temp\hiker-audit\CacheResetProbe.java` 验证结果：

```text
PASS: 票根错误仅清理当前规则 mino_s / ay_items_v1 / dx_backup_v4_*，保留无关键
```

宿主类经 `JH=/d/HarmonyOS/jdk-17.0.2 bash tools/jvm-host/build-host.sh` 重编译，签名 HAP 经 DevEco Studio 内置 `hvigorw.bat assembleHap --no-daemon` 编译成功（`BUILD SUCCESSFUL in 48 s 393 ms`），真机 `4DT0224C18033421` 安装并启动 `com.wyf.tvbox` 正常，配置加载 `hiker:30ef7dea8325e349`（麦田影院）无崩溃。具体 4805 场景下的端到端恢复需在用户点播聚合影视影片时复验。

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

#### F. 规则侧 MINO 会话缓存受控清理与重握手条件重建

针对 §8.17-E 残留限制，在 D3 安全边界不变的前提下，为票根/会话失效错误增加当前规则命名空间内的精准缓存重置：

- `HikerStore.clearItemPrefix(String ruleTitle, String prefix)`：仅遍历并删除指定规则 `items` 存储中匹配前缀的键，不打开全局存储、不访问任意文件；
- `HikerRule.resetTicketSessionCaches(String msg)`：仅在 `playJson()` 收到 `toast://` 或 `playerContent()` 捕获异常且消息命中 `票根 / 4805 / 诊断 MINO / 诊断 DSX` 时触发，清理当前规则 `mino_s`（ECDH 会话）、`ay_items_v1`（详情索引）、`dx_backup_v4_*`（备选线路缓存）并使 `CATEGORY_SCHEMAS` 缓存失效；下一次 `handshake(false)` 因 `mino_s` 缺失而重新执行 ECDH 握手，下一次详情请求因 `ay_items_v1` 缺失而重拉新鲜选集 token；
- 约束校验：`getName()` 为空或默认 `HikerRule` 时直接返回，避免误伤其它规则或全局命名空间。

离线探针 `%LOCALAPPDATA%\Temp\hiker-audit\CacheResetProbe.java` 验证结果：

```text
PASS: 票根错误仅清理当前规则 mino_s / ay_items_v1 / dx_backup_v4_*，保留无关键
```

宿主类经 `JH=/d/HarmonyOS/jdk-17.0.2 bash tools/jvm-host/build-host.sh` 重编译，签名 HAP 经 DevEco Studio 内置 `hvigorw.bat assembleHap --no-daemon` 编译成功（`BUILD SUCCESSFUL in 48 s 393 ms`），真机 `4DT0224C18033421` 安装并启动 `com.wyf.tvbox` 正常，配置加载 `hiker:30ef7dea8325e349`（麦田影院）无崩溃。具体 4805 场景下的端到端恢复需在用户点播聚合影视影片时复验。

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

#### G. 其他海阔源分类筛选缺失排查与通用 UI 筛选桥接

针对「除聚合影视外，其他海阔源的分类筛选都没出现」，用 13 条真实云口令规则（云规则样本见 `%LOCALAPPDATA%\Temp\hiker-audit\cloud_rules\`）全量跑 `HikerRule.homeContent(true)` 审计，确认此前仅聚合影视与河豚输出 `filters`，其余 11 条为空。根因是多数小程序式海阔规则并不使用 `hs.getCategoryZones / _pd().categories` 结构化接口，而是把分类与筛选渲染成 `scroll_button / flex_button / icon_*` 过程式按钮行，宿主 `filterContentItems()` 将这些按钮过滤后只输出空 `filters`，首页分类栏则退化为「首页 / 分类 / 热榜」等导航按钮。

实现（不按规则名硬编码、D3 沙箱边界不变）：

- `HikerRule` 新增 `HikerUiOption / HikerUiGroup` 与 `HikerCategorySchema.uiGroups / uiContextAction`；
- `probeUiFilterSchema()` 从规则渲染出的按钮 `@lazyRule=.js:` 动作中通用解析 `putMyVar(key, value)`（含闭包调用实参），同键多值归为一个筛选组，过滤 `navtitle` 导航切换键与「收藏」等无意义项；
- 主分类组按 key/名称评分自动选出并映射为 `hiker_cate:<value>` 真实 TVBox 分类，其余组映射为下拉 `filters`（分类 / 地区 / 年份 / 排序 / 语言）；
- 存在「分类」导航时额外采集一次该页按钮并合入，记录 `uiContextAction`；探测结束通过 `HikerSession.snapshotProcessVars() / restoreProcessVars()` 恢复进程变量，不污染首页状态；
- `categoryUiFilterContent()` 回放分类与下拉选项对应的状态写入动作后重新执行规则渲染，输出筛选后的视频列表。

13 条真实规则回归审计（宿主 `build-host.sh` 编译 + `RuleFilterAudit`）：

```text
麦田影院     class=5  list=27  filters=（源站分类页当前触发人机验证）
Y5影院       class=6  list=85  filters=hiker_cate:*={排序2}
皮皮驴       class=5  list=80  filters=
275听书      class=4  list=20  filters=
4K影视       class=4  list=37  filters=（复杂模块内状态，未走 putMyVar 按钮）
辉煌影视     class=24 list=12  filters=（navClasses 兜底）
奇优影院     class=5  list=26  filters=
河豚4K       class=2  list=0   filters=（navClasses 兜底）
咸鱼影视     class=2  list=24  filters=（navClasses 兜底）
疯狂影视     class=16 list=125 filters=（navClasses 兜底）
聚合影视     class=6  list=24  filters=hiker_cate:23/24/25/26/9/27={类型5,分类19,地区9,语言7,年份8,排序3}
青花瓷影视   class=6  list=65  filters=hiker_cate:*={排序2}
河豚         class=4  list=36  filters=hiker_cate:movie/series/variety/anime={类型15,地区12,年份11,排序3}
```

功能探针 `UiFilterRunProbe` 验证筛选可执行：Y5影院选「电视剧 + 最热」返回 24 条剧集（`vod_remarks` 含评分），4K影视选「剧集」返回 21 条。麦田影院分类页实测触发源站人机验证提示，属上游反爬，非解析缺陷；河豚4K / 咸鱼 / 疯狂 / 辉煌等规则按钮动作不采用 `putMyVar`，仍保持 `navClasses` 兜底不退化。

离线单测 `SecurityTest / CompatTest / CryptoTest / RuntimeTest / ParserTest / SelectorTest / StoreTest / ModuleTest / HttpTest` 9 套全部通过；DevEco Studio 内置 `hvigorw.bat assembleHap --no-daemon` 签名编译成功（`BUILD SUCCESSFUL in 47 s 167 ms`），真机 `4DT0224C18033421` 安装启动正常，当前海阔线路 `hiker:c567f1e08adc5e50`（疯狂影视）首页 `sortList=16 videoList=125`，无崩溃。

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

### §8.20 播放地址转换链手册全项核对与 JSON 组合形式归一化

按手册 §21 / §43 核对 `x5Play://`、`url;{headers}`、JSON `{urls/headers}` 与 `{url/header}`、`hiker://files/` 真实文件检查、`file://...##标记` 剥离、`#concat#` 分段、`video://` 网页嗅探兜底 7 项能力：7 项主体均已落地，最终统一输出 TVBox `parse=0 / url / header` JSON，由 `JvmSpider.playerContent()` 解析为 `PlayInfo`（url + header + parse）交给 AVPlayer / mpv。

新增组合形式缺口与修复（`HikerRule.playJson()`）：

- 原先 JSON 分支提前 `return`，导致 JSON 内嵌 `hiker://files/...` 未映射为真实 `file://`、`#concat#` 未生成 m3u8 索引、URL 自身 `;{headers}` 与 JSON `header` 未合并；
- 现改为先解出 `s` 与 `jsonHeaders`，再统一走 `webRule/toast` 拦截 → `#concat#` 分段 → `parseUrl` → `x5Play://` 剥离 → `hiker://files/` 存在性检查 → `file://##` 剥离 → `video://` 嗅探 → `isPlayableUrl` 校验 → 输出 `parse=0 / url / header`（`spec.headers` 与 `jsonHeaders` 合并，JSON header 优先）；
- `playConcat()` 增加 `baseHeaders` 合并与分段 `x5Play://` 剥离。

回归结果：

```text
PlayChainProbe    PROBE_SUMMARY pass=19 fail=0
PlayChainGapProbe json+x5Play / json+headers / json+hikerFiles / json+concat / jsonUrlsNoHeader / concatWithHeaders 全部转为可播地址
9 套离线单测      ALL PASS；RhinoProbe 正常
```

残留边界：分段索引 `file://...concat_*.m3u8` 的 header 只能取首段/JSON 显式头，跨鉴权域分段不支持逐段不同 header；`video://` 嗅探依赖页面源码含带扩展名的直链，需 WebView 执行的页面仍明确报错，不把伪地址交给播放器。

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

### §8.21 海阔源运行环境标识与首页标签对齐

海阔源实际运行环境：与 TVBox 共享主进程内嵌 JVM（`libjvm_napi.so`），由 `JvmSpider` 调用 `com.github.catvod.spider.HikerRule`，规则 JS 在 Rhino 1.7.13 + D3 受控沙箱中执行，HTTP 走 JVM 侧 `HikerHttp`；不启动猫源 Node.js，也不使用 CPython / QuickJS。

首页「鸿视」后的运行环境标签原先仅按「py 源 → Python / 配置地址 .js.md5 → Node.js / 其余 → JVM 模式」三分支判断，海阔源落入「其余」分支，显示 `JVM · JIT`，与普通 TVBox Java spider 无法区分。

`HomePage.refreshRuntimeLabel()` 新增海阔分支：`isCurrentSourceHiker()` 以 `getActiveLineKind() === LINE_KIND_HIKER` 或当前 `SourceBean.api === csp_HikerRule` 判定，标签显示 `JVM · 海阔`（解释模式显示 `JVM · 海阔(解释)`），并保留异步 `getRecordedJvmMode()` 的序号防过期覆盖。

签名 HAP `BUILD SUCCESSFUL in 41 s 722 ms`，真机 `4DT0224C18033421` 安装启动后 UI 布局导出确认显示 `鸿视` + `JVM · 海阔`。

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

### §8.22 疯狂影视电视剧选集标题 HTML 富文本泄漏修复

真机截图与 UI 树定位：疯狂影视（`voyrkwgumugikufd`）电视剧详情页实际已解析出 12 集且第 01 集播放链正常（`hiker://empty@lazyRule=.js:$.require("FRH").playOf("239480",1,1)` → `https://v15.zuidazym3u8.com/.../index.m3u8`，mpv 硬解起播成功）；异常是选集标题把规则 `flex_button` 的富文本原样带进 `vod_play_url`：`““””<small><font color=" 555555">第01集</font></small>`，界面看起来像 HTML 而误判为选集解析失败。

修复 `HikerRule`：新增 `stripHtmlTitle()` 统一剥离 `““””` 前缀、HTML 标签（含 `<br>`）与常见实体（`&nbsp;/&amp;/&lt;/&gt;/&quot;/&#39;`），`cleanNavTitle()` 复用；列表 `vod_name`、详情 `vod_name` 与 `vod_play_url` 集数标题均改为纯文本输出。

回归：`FrhEpisodeProbe` 输出 `EPISODES=12 / 第01集…第12集 / EPISODE_HTML=false`；`PlayChainProbe pass=19 fail=0`；9 套离线单测 ALL PASS；签名 HAP `BUILD SUCCESSFUL in 42 s 47 ms`，真机 `4DT0224C18033421` 截图确认选集已显示为 `第01集…第12集`。

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

补充防线：`playJson()` / `playConcat()` 新增 `isHtmlPageUrl()`，对规则播放函数常见的 `.html/.htm/.shtml` 播放页回落显式返回 `播放解析结果是网页而非视频直链`，不再把网页地址交给播放器；`PlayChainGapProbe` 两条 HTML 用例均正确拒绝。


### §8.23 独播库（`psbc8xpsd8hotyck`）`hiker://empty?s=` 详情入口修复

云口令 `psbc8xpsd8hotyck` 解码后规则标题「独播库」，列表项详情入口为 `hiker://empty?s=%2Fvoddetail%2F152693`（参数 `s` 由 `detail_find_rule` 的 JS 通过 `getParam('s')` 读取，`detail_find_rule` 为 `js:function dbkU(s){...}`）。

复现：`DbkProbe` 执行 `homeContent(true)` 返回 `classes=4 / list=48`，但 `detailContent(["hiker://empty?s=%2Fvoddetail%2F152693"])` 返回 `__hiker_error="detail items empty:  / "`，即「获取不到详情」。根因是 `HikerRule.detailContent()` 的兜底分支仅允许 `targetUrl` 协议为 HTTP 或 FILES 才执行 `detail_find_rule`，把 `hiker://empty` 这类带查询参数的 JS 详情入口直接跳过。

修复：`detailContent()` 兜底分支增加 `(HikerProtocol.EMPTY.equals(proto) && jsDetail)` 条件，仅对 `js:` / `.js:` 详情规则放行 `hiker://empty`；`runJsRule()` 中 `fetchPageHtml()` 对非 HTTP 直接返回空串，不产生无效网络请求，且 `MY_URL` 正确设为 `hiker://empty?s=...`，`getParam('s')` 与 `decodeURIComponent()` 可正常取值。同时在 `stripHtmlTitle()` 增加成对引号剥离，兼容上游把片名做成 JSON 字符串字面量的情况。

回归：

```text
DbkProbe          HOME classes=4 list=48；DETAIL err=none；VOD name=像风一样自由 from=默认；EPISODES=1
                  PLAY={"parse":0,"url":"https://vid.dbokutv.com/.../chunklist.m3u8","header":{}}
PlayChainProbe    PROBE_SUMMARY pass=19 fail=0
PlayChainGapProbe JSON 组合 6 项全转为可播地址；HTML 回落 2 项正确拒绝
FrhEpisodeProbe   EPISODES=12 / 第01集…第12集 / EPISODE_HTML=false
9 套离线单测      ALL PASS；RhinoProbe 正常
```

全程不 `git push`、不打 tag、不建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

真机验收：宿主类重编译后，DevEco Studio 内置 `hvigorw.bat assembleHap --no-daemon` 签名编译 `BUILD SUCCESSFUL in 37 s 770 ms`，`hdc install -r entry-default-signed.hap` 安装到 `4DT0224C18033421` 并启动。详情页显示「我们仅有一次的人生 / 来源：独播库 / 播放线路：默认 / 选集：1」；点选第 1 集后 hilog 显示 `sourceKey=hiker:4523dac18087f4a8`、`mpv parse result: urlLen=129 head=https://vid.dbokutv.com/.../chunklist.m3u8`、`mpv decode profile: hwdec=ohcodec format=hls vcodec=H.264`、`first frame after open=6154ms`，播放进度正常推进。

### §8.24 海阔全链路系统性对齐（主页 / 分类 / 筛选 / 详情 / 搜索 / JS 运行时）

按用户要求不再「碰到一个修一个」，对照 `hiker-miniapp-spec` 对 URL 分发、JS 运行时、Java 兼容层与 $ 工具做系统性对齐，小步本地提交 4 组：

1. `ffa1213 refactor(hiker): 统一 URL 分发归一化与冲突字符处理`
   - `HikerUrl`：补齐 `#autoReader#` 白名单、`#threads=\d{1,2}#` 收紧、`decodeConflict()`（中文双写 `？？/＆＆/；；/，，` 还原）、`decodeBase64Once()`、`split()` 先 `@rule=` 后 `@lazyRule=` 顺序、`stripModifiers()`、6 段 `@rule=` 第 6 段 `col_type`；
   - `HikerHttp` / `HikerApi` / `HikerRuleParser.resolveLazyRule()`：统一冲突字符解码；
   - `HikerRule.detailContent()`：兜底分支按规范 §03 §5 统一放行 `js:` / `.js:` 详情规则，不再逐个协议补丁。
2. `396c5fe refactor(hiker): 对齐 JS 运行时前导协议与 Java 兼容层`
   - `HikerRuntime`：`getRule()` 改传 `JSON.stringify(MY_RULE)`、过滤 LitePal 字段、`MY_NAME='海阔视界'`、`MY_PRE_LINE`、`FROM_HISTORY`、`_displayName`、`MY_TICKET`、`MY_PARAMS`；
   - `HikerRule`：`probeRowFilterSchema()` 改用 `JSON.stringify(MY_RULE)`、显式排除 `input` 控件、`stripHtmlTitle()` 增强富文本/成对引号清理并新增 `cleanSingleLineTitle()`；
   - `HikerJavaCompat.js`：补齐 `HttpURLConnection` 方法面（`setUseCaches/setDoInput/connect/getHeaderFields` 等）、`java.util.Arrays.copyOfRange/copyOf/fill`、`java.util.UUID.randomUUID()`，D3 沙箱边界不变。
3. `bc7a37c fix(hiker): 对齐 Hikerurl.js 实例方法与 ES2019 语法兼容`
   - `Hikerurl.js`：按规范 §10 补齐 `.input()` / `.confirm()` / `.select()` / `.x5Lazy()` / `.webLazy()` / `.image()` / `.b64()` 与 `$.type/stringify/log/dateFormat/hiker/importRequire`，`$.toString()` 无参返回 `'$'`；
   - `HikerJsCompat`：`Scanner.readTemplate()` 修复 `${...}` 内含字符串/三目表达式时引号吞并导致的 `missing ) in parenthetical`；`transform()` 支持 `catch {}` 可选 catch 绑定改写为 `catch (e)`；
   - `HikerRuntime.PLUGIN_EXT`：`$.require()` 求值期间设置并恢复 `$.importParam`，对齐 `$.importRequire()` 模块参数注入。
4. `0f9b21e refactor(hiker): 对齐隐藏注入键 ruleTitleKey 为 MY_TICKET`
   - `HikerRuntime`：维护 `MY_TICKET(UUID) ↔ 规则标题` 映射，PRELUDE 11 处隐藏注入键由 `MY_RULE` 改为规范 `MY_TICKET`；`HikerApi.ruleTitle()` 反查票据得到存储命名空间，既有按规则标题隔离的测试断言保持通过。

回归结果（14 份云规则全链探针，覆盖首页 / 分类 / 筛选 / 搜索 / 详情）：

```text
麦田影院 home=27 class=5  cate=0  search=1  detailEps=11 detailName=凡人修仙传
Y5影院   home=85 class=6  cate=24 search=26 detailEps=1  detailName=泥面人
皮皮驴   home=80 class=5  cate=80 search=17 detailEps=1  detailName=时光在意的少年
275听书  home=20 class=4  cate=20 search=13 detailEps=50 detailName=万古神帝…
4K影视   home=37 class=4  cate=21 search=21 detailEps=40 detailName=古乐风华录
辉煌影视 home=12 class=24 cate=12 search=3  detailEps=1  detailName=原始黑暗
奇优影院 home=26 class=5  cate=26 search=54 detailEps=1  detailName=像风一样自由
河豚4K   home=21 class=2  cate=21 search=24 detailEps=1  detailName=蜘蛛侠崭新之日
独播库   home=48 class=4  cate=48 search=3  detailEps=1  detailName=像风一样自由
咸鱼影视 home=24 class=2  cate=63 search=50 detailEps=24 detailName=古宅老友记5
疯狂影视 home=125 class=16 cate=36 search=13 detailEps=2  detailName=白蛇：浮生
聚合影视 home=24 class=6  cate=24 search=21 detailEps=1  detailName=井下之物
青花瓷影视 home=65 class=6 cate=24 search=26 detailEps=1  detailName=泥面人
河豚     home=36 class=4  cate=36 search=22 detailEps=1  detailName=克里夫布斯的惊险再冒险
全部 err=/
```

自行检索公开页面新采集 32 条云口令，成功解码 8 条（24 条服务端 `return_code=4004 / 数据未找到`）：`阅动漫 / 阅漫君 / 模板·Q / α` 等大型聚合/模板管理型小程序。修复前暴露 3 类缺口（`Cannot find function input`、`missing ) in parenthetical`、`missing ( before catch-block condition`），修复后复测：

```text
阅动漫(qbnteczxw4etyebp) find_rule ERROR=null HOME=8  searchFind ERROR=null SEARCH=1
阅漫君(ebfifhk4uqtuyxik) find_rule ERROR=null HOME=8  searchFind ERROR=null SEARCH=1
模板·Q(kfltdhuy3knqhur1) find_rule ERROR=null HOME=7  searchFind ERROR=null
α(nstknbefsevi3uin)      语法已通过；仅缺规则自带本地配置文件 hiker://files/rules/zetalpha/alpha/cfg.json
8 条新增规则 BulkRuleProbe 均 home=6~8 / err=/（此前 home=0）
```

离线单测：`CompatTest ALL PASS (13)`、`CryptoTest / HttpTest / ModuleTest / ParserTest / RuntimeTest / SecurityTest ALL PASS (7) / SelectorTest / StoreTest / RealSampleTest ALL PASS (13)`；`PlayChainProbe pass=19 fail=0`；`DbkProbe` 独播库详情与播放链正常。

全程不 `git push`、不打 tag、不建 Release，不改版本号（`0.10.1 / versionCode=10010000`），不改 FnDepot，不改已有测试断言，D3 沙箱边界与阶段 2 native 源站代理授权状态保持不变。

签名 HAP 与真机验收（`746130f` 之后）：`DEVECO_SDK_HOME=D:/HarmonyOS/DevEcoStudio/sdk hvigorw.bat assembleHap --no-daemon` 输出 `BUILD SUCCESSFUL in 36 s 34 ms`；`hdc install -r entry-default-signed.hap` 安装至 `4DT0224C18033421` 并启动，`uitest dumpLayout` 确认首页显示 `鸿视` + `JVM · 海阔` 且已加载真实推荐列表，`hilog` 无海阔 JS 运行时错误。

### §8.25 海阔代码全面审查与全项修复（B1–B19）

按用户要求对 JVM 宿主层 20 个 Java 文件 + 3 个 JS 资源（约 16,544 行）与 ArkTS 集成层 13 个文件做全面审查，输出分级 bug 清单 B1–B19，并在「不影响功能」前提下全修，分 4 组小步本地提交：

1. `145dd9f fix(hiker): 修复宿主层 URL 判定、模板改写、Cookie 与原子写等问题`
   - `HikerUrl`：`VIDEO_EXTS` 扩展名统一补点并大小写不敏感匹配（不再误判 `xmpegallery`），`mime=video%2f` 小写兼容；
   - `HikerJsCompat`：`rewriteJavaNames()` 跳过模板字符串字面量，插值与代码仍重定向；`readTemplateExpr()` 保留嵌套模板转换结果并跳过正则字面量花括号；`catch {}` 改写为唯一绑定名，不遮蔽外层 `e`；
   - `HikerHttp`：`fetch0()` 虚拟文件成功路径补 `withHeaders` / `withStatusCode` wrapper；
   - `HikerCookieJar`：`Domain` 归属请求 host 校验 + 容量上限，拦截跨站 Cookie 污染；
   - `HikerStore`：原子写临时文件改随机后缀，避免并发同一目标竞态；
   - `HikerRuntime`：`MY_PARAMS` 容错 JSON 解析（非 JSON 查询串不再令整条规则 `SyntaxError`）、`extractJsonString()` 改 Gson 顶层字段读取、注入 `MY_TITLE`；
   - `HikerRule`：`CATEGORY_SCHEMAS` 容量上限、`loadRule()` 兼容非 16 位合法文件名。
   - 注：B13（`parseParams()` 追加 `%xx` 解码）与既有 `RuntimeTest` 规范断言冲突（规范要求 `getParam` 保留百分号编码原值由规则自行解码），按「不改已有测试断言」原则回退。
2. `1a2bd4c fix(hiker): 对齐 $.log/.b64/.select 与 Java URLConnection 契约`
   - `Hikerurl.js`：`$.log` 补 `log()` 日志副作用与格式化参数偏移修正；`.b64(quote)` 真正把 js 段包成 `eval(base64Decode(...))`；`.select()` 支持 `$(options, col, title, selectedIndex)` 构造参数；`.image()` 优先读 `$.hiker.MY_RULE` 并兼容词法 `MY_RULE`；
   - `HikerJavaCompat.js`：`getHeaderFields()` 返回 Java 契约 `Map<String, List<String>>`（含 `null` 状态行键、`get(k).get(i)` 与 `size()`），`getResponseMessage()` 返回标准 HTTP 原因短语，`getHeaderField(null)` 返回状态行。
3. `c2f4acf fix(hiker): 修复 ArkTS 集成层预热竞态与导入去重等问题`
   - `JvmSpider.ets`：导出全局唯一 `isHikerRulePlayId()`；`guardWarmup` 先查并 await `warmTasks` 再置 warmed 标记（消除并发预热竞态）；`jvmCall` 成功清零连续超时计数；`convertWithWatchdog` 超时延迟清理残留 `.tmp`；`writeAllBytes` / `downloadFile` 按 `byteLength` 精确写缓冲区；
   - `SourceViewModel.ets`：复用 `isHikerRulePlayId()`，补齐 `toast://` / `x5Rule://` / `webRule://` 伪播放 ID 拦截；
   - `SettingsPage.ets`：`importHikerInput()` 将全部 `￥xxx￥` 导入协议统一走 `loadHikerPayload`，修复 URL 型口令无法拉取；
   - `HikerRuleStore.ets`：`writeTextAtomic()` 随机临时文件；云口令响应大小上限；批量导入按全部规则 key 去重而非只看 `previews[0]`；
   - `ConfigLineStore.ets`：`detectConfigLineKind()` 识别 `pasteme.tyrantg.com/xxxxxx/<id>` 分享链接；`ApiConfig.ets` 修正 `forcedKind` 注释。

回归结果：

```text
10 套离线单测：CompatTest ALL PASS (13) / CryptoTest / HttpTest / ModuleTest /
  ParserTest / RuntimeTest / SecurityTest ALL PASS (7) / SelectorTest /
  StoreTest / RealSampleTest ALL PASS (13)
FixVerify（25 项修复专项）：FixVerify ALL PASS (25)
BulkRuleProbe 14 份云规则：全部 err=/，home/class/cate/search/detail 均正常
BulkRuleProbe 8 条新增云规则：全部 err=/，home=6~8（α 缺本地 cfg.json 属预期）
PlayChainProbe：PROBE_SUMMARY pass=19 fail=0
DevEco Studio hvigorw.bat assembleHap --no-daemon：BUILD SUCCESSFUL in 42 s 897 ms
真机 4DT0224C18033421：hdc install -r + aa start 成功；uitest dumpLayout 确认
  首页显示「鸿视 / JVM · 海阔 / Y5影院」与真实推荐列表（泥面人、斗破苍穹剧场版等）
  及分类入口；hilog 无海阔 JS 运行时错误
```

D3 沙箱边界（仅放行 `hiker.*`、无全局 `java/javax/Packages`、无反射/进程/任意文件）保持有效；不 `git push`、不打 tag、不建 Release，不改版本号（`0.10.1 / versionCode=10010000`），不改 FnDepot，不改已有测试断言，未推进阶段 2 native 源站代理。

### §8.26 海阔 17 类导入协议真实分派与规则合集解析补齐

用户反馈：`￥home_rule_url￥http://hiker.nokia.press/hikerule/rulelist.json?id=6526` 在配置地址中无法像云口令一样生效，询问 17 类导入协议是否全部实现。

复核结论：此前仅在 `HikerRuleStore` 中列出并识别协议标识，实际只有云口令 / `base64://@` / 单条 `rule.json` / zip 包能落盘；`home_rule_url`、`home_sub` 等 URL 合集虽能拉取 URL，但合集 JSON 只识别 `home_rule_url`/`rules` 键，其余协议一律被当规则 JSON 解析导致必然失败；`ConfigLineStore.detectConfigLineKind` 也只按 `￥home_rule` 前缀识别，配置地址中除云口令外的协议会被误判为 TVBox；批量导入/校验/占位提示均只统计 `云[56]oooole`。

本次修复（不改版本号、不改已有测试断言、不扩大 D3 沙箱边界）：

1. `HikerRuleStore.ets`
   - `IMPORT_PROTOCOLS` 补齐手册 17 类 + 官方源码扩展标识（`home_rule_v2`、`ad_block_url`、`publish`、`page_detail`、`projection_screen`、`xiu_tan`）；
   - 协议识别兼容全角 `￥` / 半角 `$` 分隔符，按出现顺序匹配并优先长标识，URL 型载荷自动截断说明文字；
   - 新增 `HikerImportEntry` 与 `extractHikerImportEntries()`：按出现顺序统一提取云口令、全部 `￥xxx￥` 协议与 `@import=js:`，按口令/载荷去重；
   - 新增 `parseHikerPayloadText()` 合集解析器：支持单规则、规则数组、`{home_rule_url}` / `{rules}` / `{ruleList}` / `{data:{list}}` 等包装、`{title,url}` 索引条目（异步拉取最多 24 个）、`rule` 字段内嵌 JSON / 分享口令文本；`collectRulesFromPayload()` 递归展开索引链接；
   - `home_rule_url` / `home_sub` / `home_rule` / `home_rule_v2` 按规则源导入，合集内全部规则落盘并合并为独立海阔线路；
   - `file_url` 支持 `hiker://files/<路径>@<URL>` 拉取写入公开文件目录（与 `HikerStore.rootDir/files` 对齐）；
   - `@import=js:` 按安全白名单实现手册示例：`fetch(input)` 返回规则则导入；`writeFile('hiker://files/...', fetch(input))` 拉取写入 `filesDir/hiker/files`；其它任意 JS 仍按 D3 边界拒绝；
   - 本应用无对应子系统的协议（`search_engine*`、`js_url`、`ad_url_rule`/`ad_block_url`/`ad_subscribe_url`、`bookmark*`、`fast_play_urls`、`xt_dialog_rules`、`web-proxy`、`publish_account`/`publish`、`require_url` 等）不再静默失败，统一返回明确中文原因；
   - 修正 `.hkshell` COPY 目标目录为 `filesDir/hiker/files`（原 `filesDir/hiker_files` 与运行时目录不一致）；
   - 批量导入改为统一处理云口令 + 协议条目，按规则内容 key 去重，云口令仍复用旧映射跳过网络。
2. `ConfigLineStore.ets`
   - 新增 `isHikerProtocolText()` 覆盖全部导入协议与 `@import=js:`，`detectConfigLineKind()` 统一识别为海阔；
   - `normalizeConfigAddress()` 对 `@import=js:` 保留整段原始换行（input 在标记前一行）。
3. `SettingsPage.ets`
   - 配置地址校验、混合地址提示、批量按钮显隐与提示文案统一改用 `extractHikerImportEntries`；
   - `@import=js:` 整段作为一条处理，不再按换行拆分；
   - 文件写入/剪贴板类口令处理成功但未生成规则线路时给出明确提示，不再误报「未返回有效标识」。

离线回归：新增 `scripts/parse-tests/hiker-import-protocols.test.js`，43/43 通过（17 类协议识别与载荷、`$` 兼容、长标识优先级、`@import=js:` input/script、混合批量提取顺序与去重、合集 8 种包装形态、配置地址类型识别）。既有 `hiker-zip-safety` 10/10 通过；`download-validate.test.js` 存在与本轮无关的既有断言失败（未打包第三方脚本目录存在性检查）。

构建：DevEco `hvigorw.bat assembleHap --no-daemon`：`BUILD SUCCESSFUL in 39 s 412 ms`。真机 `4DT0224C18033421` 已 `hdc install -r` 安装并启动，`uitest dumpLayout` 确认首页正常显示 `鸿视 / JVM · 海阔 / 推荐`，进程存活；未自动操作真机导入流程，避免改动真机现有线路与偏好。

### §8.27 顶栏「分类」伪分类下钻为真实分类（河豚4K / 咸鱼影视等）

**用户问题**：部分海阔源顶部分类有一项显示的就是「分类」，能否继续分解为真实分类（如河豚4K）。

**根因与验证结论**：可以分解。河豚4K 的「分类」按钮是纯页面跳转 `hiker://page/fen?c=&sort=hot&p=1#fypage`（非 `@lazyRule=`/`@rule=`），原 `probeUiFilterSchema` 仅识别 `@lazyRule/@rule` 动作而直接跳过；且 chip 动作为 `putMyVar("key",decodeURIComponent("..."))`，原 `parseUiButtonAction` 不支持该包装值、`uiGroupName` 不识别 `dd_fen_c` 这类 `_c` 键名，子页筛选回放后又固定跑首页 `find_rule` 而非子页规则。

**通用修复（不按规则名硬编码、不放宽 D3 沙箱）**：
- `HikerRule.java` 下钻纯 `hiker://page/` 的「分类/频道」子页：二次渲染补全首次请求缓存的真实分类目录（冷缓存首跑 2 类 → 二跑 8 类），展开「筛选 ▾」面板并逐个切换排序/地区/年份/语言/类型维度子标签采集折叠下拉项；探测与分类回放均用 `snapshotProcessVars/restoreProcessVars` 隔离进程状态。
- `parseUiButtonAction` 支持 `decodeURIComponent('...')` 值并 URL 解码；label 清理选中态圆点前缀（🟢 等）；`uiGroupName`/`uiPrimaryScore` 识别 `_c`/`_cat` 分类键后缀。
- 新增 `schema.uiPageUrl`：分类请求回放各组选中按钮状态后执行对应 `hiker://page` 子页渲染（`runPageRule` 支持传入 `page` 页码），未选中下拉组显式重置为空；`stripRefresh` 额外剔除 `Date.now()` 13 位毫秒时间戳 `putMyVar` 重置戳，避免回放把第 2 页强制重置回第 1 页。
- `categoryUiFilterContent` 的列表渲染脚本预算放宽至 18s（仍在外层 `category` 22s JVM 硬超时内），解决多请求子页渲染 10s 脚本超时导致偶发空列表的问题；其余脚本仍默认 10s。

**离线端到端验证（宿主 JVM 实测）**：
- 河豚4K（真机规则 `068f845e7cc9da45`）：顶栏由「分类/最新」2 个导航项变为 8 个真实分类（电影/剧集/动漫/综艺/短剧/漫剧/直播/纪录片），各分类列表实测非空且互不重复（常规分类 21 条/页，直播 4 个 CCTV/卫视频道入口）；下拉筛选含排序 3（热门/最新/高分）、地区 10、年份 10。动漫+日本 返回《死神》《火影忍者》等日漫，排序 `score`/`time` 列表不同，第 2 页返回第 2 页数据。
- 14 个云口令规则回归：河豚4K `class 2→8, list 0→21`；咸鱼影视 `class 2→8` 且 8 个分类全部返回非空真实影片（修复前测得 2 个超时项，调至 18s 后复测全通过）；疯狂影视由 16 个导航项收敛为 12 个真实电影子分类（每个 36 条真实列表）；其余源分类与筛选结构无退化（Y5影院「体育直播」为规则本身只输出独立直播页入口的设计，非本次回归）。
- 单测：新增离线合成规则 `tools/jvm-host/test/UiSubpageCategoryTest.java` 12 项断言全通过；SecurityTest(7)、CompatTest(13)、CryptoTest、RuntimeTest、ParserTest、SelectorTest、StoreTest、ModuleTest、HttpTest 9 套既有单测全部通过；`hiker-import-protocols.test.js` 43/43、`hiker-zip-safety.test.js` 10/10 通过。

**构建与真机冒烟**：`hvigorw.bat assembleHap --no-daemon` 签名编译成功（`BUILD SUCCESSFUL in 48 s 990 ms`）。真机 `4DT0224C18033421` `hdc install -r` 成功、`aa start` 启动成功（进程存活、界面布局正常渲染；当前停留在线路选择弹窗且列表中可见河豚4K）。未自动替用户切换当前线路。全程未 push、未打 tag、未建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

### §8.28 海阔线路管理三项修复（删除即时刷新 / 仅保留视频音频类 / 首页源菜单切换海阔线路）

**用户问题**：
1. 线路切换里点删除不会自动更新 UI；
2. 海阔线路识别时，只保留视频和音频分类的线路，其他不写入线路，并提示用户非视频类线路不支持；
3. 采用海阔源时，首页的源切换列表用所有海阔线路填充，点击可切换海阔线路。

**修复内容**：
- `SettingsPage.ets` 线路切换列表：外层分组 `ForEach` 键加入列表版本签名（`LineSwitchGroup.sig`，由 `lineSwitchRev` 递增生成）、TAB 键加入数量、行键加入线路名，删除/改名后分组与行立即重建刷新；删除当前激活海阔线路时持久化回退 `setActiveLine('tvbox','')`，避免重启后仍指向已删除规则。
- `HikerRuleStore.ets` 海阔规则类别过滤：新增 `hikerRuleTypeOf / isHikerLineType / isHikerRuleSupported / hikerRuleTypeLabel / unsupportedHikerRuleLabel`，仅保留 `video`/`audio`（`music` 视为音频，缺省 `type` 按 `video` 兼容早期规则），`read/news/cartoon/live/all/other/tool` 等一律不写入线路；索引项记录 `type`；`storeRulesList / storeFreshRules / 合集文件导入` 跳过非视频类规则并在 `HikerImportResult.unsupported`、`HikerBatchImportResult.unsupported` 返回（仅非视频类时直接提示「非视频类线路不支持（仅支持视频/音频类海阔规则）：…」）；新增 `loadSupportedHikerEntries()` / `isHikerRuleKeySupported()`，`loadHikerSourceBeans()` 与 `SettingsPage.mergeHikerLines()` 仅写入启用且受支持的线路；`importHikerInput / activateHikerLine` 拦截非支持规则并提示「非视频类线路不支持，已跳过：…」。
- `HomePage.ets` 海阔源菜单：海阔线路模式下 `refreshSourceMenuList()` 改用 `loadHikerSourceBeans()` 填充全部海阔线路（弹窗标题「切换海阔线路」、副标题显示线路数、搜索框按线路名称过滤，选中态按 `sourceKey` 勾选）；`switchHomeSource()` 增加海阔分支调用 `ApiConfig.loadHikerLine(key)` 激活所选海阔线路并重建首页加载态，抽出 `beginSourceSwitchUi()` 复用于 TVBox/猫源切源重置。

**验证**：
- Node 离线：`node scripts/parse-tests/hiker-import-protocols.test.js` 43/43 通过，`node scripts/parse-tests/hiker-zip-safety.test.js` 10/10 通过；新类别函数实测 `video/audio` 支持、`read/all/tool` 拒绝、缺省按 `video`。
- 构建：`hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon`：`BUILD SUCCESSFUL in 37 s 495 ms`（0 ERROR）。
- 真机：`hdc list targets` 当前为空（设备未连接），本轮未执行真机交互验证；三项交互效果待设备在线后复验。全程未 push、未打 tag、未建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

### §8.29 红果短剧 / 红果剧场云口令规则解析修复（`qh6zdtgo7nrmbvsi` / `p2chepkfkknevvdl`）

**用户问题**：云口令 `云6oooole/xxxxxx/qh6zdtgo7nrmbvsi`（小程序：红果短剧）与 `云6oooole/xxxxxx/p2chepkfkknevvdl`（小程序：红果剧场）的 JSON 均可从 `pasteme.tyrantg.com` 正常拉取导入，但 App 内解析/播放失败。

**根因与修复（均不硬编码规则名、不改既有测试断言、不放开全局 Java 反射/进程/任意文件）**：

1. `HikerSandbox` / `HikerRule` 脚本预算：剧场首页 `homeContent` 为空。实测默认 120M 指令数（约 10s）不够，规则自身主脚本+分类遍历需 ~8 亿指令级；`MAX_INSTRUCTIONS` 提高到 600M（可由 `-Dhiker.maxInstructions` 覆盖），`runJsRule` 未显式指定超时时默认 `DEFAULT_RULE_JS_TIMEOUT_MS=20000`。修复后 `DiagProbe p2chepkfkknevvdl`：`home=7311ms classes=12 list=50`，三分类 `hiker_nav:0/1/2 = 5524/1286/3794ms total=50`。
2. `HikerRule.categoryContent` 误用 `indexOfColumn(classes[1], tid)` 查二维分类表（`classes[i][0]=名称, [i][1]=URL`），导致短剧 3 个分类大部分为空；新增 `findClassIndex(classes, tid)`（依次按 URL、名称、数字下标匹配），改用 `classUrl=classes[idx][1]`、`className=classes[idx][0]`。实测 `drama-real/drama-anime/drama-ai` 均 `total=26`（403/1475/1429ms）。
3. 短剧 `hiker://page/ep` 子页详情取不到：`toVodList` 新增 `encodePageExtraId`，把条目 `extra.url`（及 `pageTitle`/`pic`，`pic` 在首个 `@` 前截断以避开 `@Referer=` 参数）编码进 `vod_id`；`HikerRuleParser.parsePage` 保留原始 `url` 值并在新字段 `decodedUrl` 给出 percent-decode 结果（原有 `ModuleTest` 的 `parsePage url` 断言不变），`HikerRule.detailContent` / `runPageRule` 使用 `decodedUrl` 作为子页 `MY_URL`，多线路重放沿传入 `runUrl`。`FullFlow`：`detail len=128816`、`ep` 105 条。
4. 短剧选集被 `isUiControlItem` 误判为控件：选集 URL 为 `https://api5.../bookmall/tab/v?fq=detail&...@lazyRule=.js:<100KB 播放脚本>`，原 `isControlAction` 将其判为 UI 控件，`vod_play_url` 只剩折叠/弹幕按钮。`isFetchAction` 增加 `play_last/hgPlay/hgStream/resolvePlay/doPlay` 信号，`isControlAction` 对 `action.length() > 500` 的长播放脚本直接返回 false；修复后 `vod_play_url` 正常输出 84 集。
5. `Packages.*` 兼容层：剧场 player 与短剧整解脚本使用 `Packages.java.io.File/FileOutputStream/ByteArrayOutputStream`、`Packages.java.net.URL`、`Packages.java.lang.reflect.Array.newInstance(Byte.TYPE,n)`、`Packages.javax.crypto.Cipher`（AES-CTR 5 参原地 `update/doFinal`）、`Packages.android.*`、`java.nio.file.Files/Paths` 等，Rhino 沙箱全局没有 `Packages`。在受控白名单内扩展 `HikerJavaCompat`（新增 `javacompat` op，无全局暴露）：大字节 `byte[]` 句柄表（`JsBytes`，>2KB 走句柄，`MAX_HANDLES=8192 / MAX_HANDLE_BYTES=192MB / MAX_STREAM_BYTES=160MB`）、有状态 Cipher（CIPHER LRU 32，支持 `AES/CTR/NoPadding`、`AES/GCM/NoPadding`、`AES/CBC/*`、`AES/ECB/*`、RSA 及 5 参原地 `update/doFinal`）、流式 HTTP `streamOpen/streamRead*/streamClose`（仅 http/https，走 `HikerHttp.trustedSocketFactory`，最多 16 路）、受控文件原语（只允许 `HikerStore.getFilesDir()` 与 `rootDir/tmp` 内：`fileCheck/fileTemp/fileStat/fileDelete/fileMkdirs/fileList/fileRename/fileWriteBytes/fileReadBytes/fileCopy`）、BAOS/gzip/base64url；`HikerJsCompat.rewriteJavaNames` 增加 `Packages.java./javax./android.` → `__hikerJC.*` 前缀重写，`HikerRuntime.PLUGIN_EXT` 对 `$.require` 加载代码先走 `compat` 重写，`HikerJavaCompat.js` 补齐 File/FileOutputStream/Files/Paths/Thread/CountDownLatch/ByteBuffer/IntBuffer/Base64/GZIPOutputStream/URL 流连接/Cipher 状态外观。
6. 短剧大文件下载落盘：`hgPlay0` 通过 `downloadFile` 下载 CENC 原片到 `hiker://files/_cache/rg_<vid>_<pref>.mp4`（单集约 6MB+，超出 `HikerHttp.MAX_RESPONSE_BYTES=20MB` / `HikerHandbook.MAX_DOWNLOAD_BYTES=8MB`，且原 `HikerStore.BLOCKED_SUFFIX` 含 `.mp4`），随后 `ccDecryptAll` 经 `java.nio.file.Files` 原地 AES-CTR 解密。新增受控路径 `HikerStore.resolveCacheMedia/commitCacheMedia`：仅允许 `hiker://files/_cache/*.mp4`，`HikerHandbook.downloadFile` 对该路径改用新增 `HikerHttp.fetchToFile` 流式写临时文件后原子提交（上限 200MB），其余路径及公开 `writeFile/saveFile/writeHexFile` 的 `.mp4` 拦截语义保持不变（`StoreTest` 原断言仍通过）。

**宿主 JVM 端到端验证（探针不入库）**：
- 剧场：`detail ms=903..2165` 展开正常；`playerContent` 经兼容层生成临时 MP4（实测 5,569,709 字节，`ftypisom...moov` 合法），探针 Windows 路径 `file://D:/...` 仅不满足规则剧本自身 `^file:///` 校验；真机 POSIX 路径会拼为 `file:///data/...`。修复前报「红果未取得可播放的本地媒体」无法区分下载/解密失败。
- 短剧：`detail ms=2350 len=128816`，`play ms=3761 => {"parse":0,"url":"file://.../files/_cache/rg_7716029213534325784_1080p.mp4","header":{}}`；解密缓存 6,075,733 字节，`encv=0 / tenc=0 / hvc1=1`，首帧样本为合法 HEVC VPS NAL（`0000001d4001...`）。
- 离线单测：新增 `tools/jvm-host/test/PackagesCompatTest.java` 21 项全过（Packages/Base64/Build/byte[] 句柄/System.arraycopy/File+Files+Paths+FileOutputStream/GZIP/AES-CTR 5 参原地 doFinal 与 update+final/parsePage decodedUrl/`_cache/*.mp4` 9MB 流式下载与路径拦截）。既有 `SecurityTest(7) / CompatTest(13) / CryptoTest / RuntimeTest / ParserTest / SelectorTest / StoreTest / ModuleTest / HttpTest / UiSubpageCategoryTest(12) / DynamicEvalBridgeTest(39)` 全部通过；`hiker-import-protocols.test.js 43/43`、`hiker-zip-safety.test.js 10/10` 通过。
- 真机：`hdc list targets` 当前为空（设备未连接），本轮未执行真机安装验证；待设备在线后复验两条规则首页/分类/详情/播放。全程未 push、未打 tag、未建 Release，版本号保持 `0.10.1 / versionCode=10010000`。

### §8.30 红果短剧误判非视频类 / 红果剧场多出「清除缓存」分类修复

**用户问题**：`云6oooole/xxxxxx/qh6zdtgo7nrmbvsi`（红果短剧）被判为非视频类无法写入线路；`云6oooole/xxxxxx/p2chepkfkknevvdl`（红果剧场）首页分类多解析出「清除缓存」。

**根因**：
1. 红果短剧规则 JSON 声明 `type:"other"`，但 `col_type:"movie_3"`、`sdetail_col_type:"movie_1"`、`pages[].col_type:"movie_1"`，实际为影视规则；`HikerRuleStore` 此前对 `other` 一律按非视频拒绝。
2. 红果剧场首页 `find_rule` 的 `icon_small_3` 导航项含 `历史/收藏/清除缓存`；前两者在 `MEANINGLESS_NAV_TITLES` 中被过滤，`清除缓存` 不在标题过滤名单且动作脚本超过 `isControlAction` 的 500 字符阈值，被 `extractNavItems` 当成导航分类合成 `hiker_nav:0`。

**修复**：
- `HikerRuleStore.ets`：`hikerRuleTypeOf` 对 `type=other` 增加影视布局判定（`col_type` / `sdetail_col_type` / `pages[].col_type` 为 `movie_*`、`tv_*`、`video`、`video_*`、`short_*`、`drama_*`、`anime_*` 时按 `video` 处理）；显式 `read/news/cartoon/live/all/tool` 不受影响；`hikerRuleTypeByKey` 改为优先按规则 JSON 重新判定并缓存，修正旧索引中残留的 `other` 类别。
- `HikerRule.java`：`MEANINGLESS_NAV_TITLES`、`isMeaninglessNavTitle`、`isUiControlItem` 增加 `清除缓存/清理缓存/清空缓存/清除数据/清理数据/清空数据/清除记录/清理记录/清空记录/缓存管理` 标题过滤，避免纯功能按钮合成分类或视频卡片。

**验证**：
- Node 离线：`hiker-import-protocols.test.js` 51/51 通过（新增 8 项类别断言：`type=other` + 影视布局支持、纯文本/无布局仍拒绝、显式 `read` 不被改写）；真实规则校验：红果短剧 `other -> video supported=true`，红果剧场 `video supported=true`。
- Java 宿主：`build-host.sh` 重编译 0 error；新增 `NavControlFilterTest` 5 项全过（仅保留真实导航分类「短剧」，清除缓存不出现在分类与列表）；既有 `UiSubpageCategoryTest` 12/12 通过；真实红果剧场规则 `homeContent` 分类由 12 个降为 11 个，`清除缓存` 已消失，列表 50 条正常。
- 构建：`hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon`：`BUILD SUCCESSFUL in 48 s 819 ms`（0 ERROR）。
- 真机（设备 `4DT0224C18033421`，安装最新签名 HAP 复验）：
  - 红果剧场（激活线路 `hiker:acd93ce9b46c6c5e`）：冷启动日志 `sourceKey=hiker:acd93ce9b46c6c5e sourceName=红果剧场`，`loadHomeContent` 返回 `sortList=12`；`uitest dumpLayout` 首页分类栏仅「漫剧 / 短剧 / 榜单 / 画风 / 主题」等真实导航分类，**无「清除缓存」**；「历史」「收藏」只出现在底部导航栏，未被当作分类。
  - 红果短剧（设置 → 数据 → 配置地址输入 `云6oooole/xxxxxx/qh6zdtgo7nrmbvsi` 点「加载」）：日志 `parseConfig: Hiker-only line key=hiker:f907b08675ec4bf8 count=1` → `loadHikerLine` → `activateHikerLine`，**未出现「非视频类线路不支持」拦截**；配置地址自动更新为 `hiker:f907b08675ec4bf8` 并关闭弹窗。
  - 冷启动持久化：`sourceKey=hiker:f907b08675ec4bf8 sourceName=红果短剧`，`loadHomeContent result: sortList=6 videoList=26`；首页顶部显示「鸿视 / JVM · 海阔 / 红果短剧」，分类栏「推荐 / 真人剧 / 漫剧 / AI剧 / 漫画 / 小说 / 听书」，列表正常加载剧目（含集数与简介），「小说」分类 26 部。
  - 备注：测试中误触一次短剧播放，出现 `mpv 播放失败：播放解析结果不是可播放地址：pics://...`（规则自身返回图集地址），与本次类别判定/导航过滤无关。
  - 全程未 push、未打 tag、未改版本号（保持 `0.10.1 / versionCode=10010000`）。

### §8.31 真实公开海阔源 51 条全链路探测与通用解析修复

**目标**：不再只依赖历史样本，自行采集公开云口令、官方/社区规则仓库与历史全链路规则，构建 51 条真实规则语料（`D:/tmp/hiker-probe/corpus`，不入库），用 JVM 宿主按 `home → category → detail → play` 全链路探测，把暴露的通用问题全部修掉。

**探测基线（修复前）**：`SUMMARY home=33 cate=16 detail=11 play=7 total=51`（`play` 仅计 M3U8/MP4/TS；另有 275听书 HTTP 音频、红果短剧 FILE 本地媒体）。

**通用根因与修复**：
1. `HikerRuntime.requireCache(url, hours, version)` 引用未定义 `options`；`deleteCache()` 清 `listMyVarKeys()` 与 `clearItem('__hiker_rc_...')`，而缓存实际写在 `getItem/setItem` 规则存储中。修复：补 `options` 参数；新增 `HikerStore.listItemKeys()` + `HikerApi.listItemKeys` + JS `listItemKeys()`；`requireCache/fetchCache` 写入 `_u` 源地址，`deleteCache(url)` 按源地址精准清理所有版本的 `rc/fc` 键及其 `_t/_u` 辅键。
2. `HikerRule.isUiControlItem` 对 `scroll_button/flex_button` 无条件判为 UI 控件，误杀小程序式规则把选集渲染成 `flex_button` 且动作含 `$.require(...).playOf(...)` 的真实播放项（疯狂影视）。修复：先按动作语义 `isFetchAction` 放行取链动作，纯状态切换/刷新按钮仍判控件。
3. `HikerRule.detailContent` 在 `@lazyRule` 直接解析出 JSON 播放载荷 `{"urls":[...]}` 或音视频直链时（ZRF聚合直播 `#noLoading#@lazyRule=.js:$.require("zrfmelive").play(...)`）无独立详情页，原逻辑落入「detail items empty」。修复：新增 `isPlayableResolvedPayload`，将结果直接映射为单集播放项。
4. `HikerRule.toVodList` / `isMeaninglessNavTitle` / `isStatusLikeTitle` 会把配置页入口（`hiker://page/Config?...`）、搜索输入框、无标题/icon 导航、协议确认 toast 按钮、鸣谢卡片「特别鸣谢，小程序提供者：」当成内容条目或详情标题（轻合集系列）。修复：按控件动作与标题语义过滤配置页/确认按钮/鸣谢声明，且不误杀 400.js 样本的分类切换按钮。
5. `docs/hiker/api-coverage.md` 历史 100 项矩阵与实现严重脱节（24 项标「未实现」但实际已实现或安全降级）。修复：保留 100 编号行与 `check_invariants.py` 不变量，回填 24 项状态与统计（已实现 80 / 已降级 19 / 未实现 0 / 安全禁用 1），同步 §3–§5 备注。

**验证**：
- 宿主编译：`JH=/d/HarmonyOS/jdk-17.0.2 bash tools/jvm-host/build-host.sh` 0 error。
- 离线回归：新增 `tools/jvm-host/test/HikerCacheFixTest.java`（缓存 API、按钮语义、lazyRule 直播载荷、配置页控件过滤），`run_offline_regression.sh`：**18 PASS, 1 KNOWN, 0 FAIL**；`SearchRelevanceTest 16/16 PASS`；`check_invariants.py 9 PASS, 0 FAIL`。
- 真实 51 条复测：`SUMMARY home=28 cate=16 detail=16 play=12 total=51`；`play` 由 7 → 12（新增 北觅影视、ZRF聚合直播×2、电影先生、疯狂影视），另保留 275听书 HTTP 音频、红果短剧 FILE 媒体；`home` 由 33 → 28 是过滤配置页/协议/鸣谢控件后的预期收敛，`detail` 由 11 → 16。
- 仍未解决且属平台/上游边界：`c38_28 听合集` 的 `rule://<base64>` 为嵌套 WebView 规则（含 `x5Rule://` 嗅探），`p2chepkfkknevvdl 红果剧场` 依赖 Windows 探针不满足规则自身 `^file:///` POSIX 路径校验，`tg_*` 部分站点首页/详情依赖 X5/WebView 或上游已失效；不做危险放开或规则名硬编码。
- 全程未 push、未打 tag、未建 Release，版本号保持 `0.13.0`。

### §8.32 嵌套 WebView 嗅探规则的宿主级补齐（静态降级 + `rule://` 内嵌规则）

**范围**：承接 §8.31 残留边界，补齐「嵌套 WebView 嗅探」中可在 JVM 宿主安全落地的部分；需要页面 JS 实际执行的部分单列为平台边界。

**改动**：
1. `HikerRule.detailContent` 新增 `decodeNestedRuleJson` / `nestedRuleContent`：识别 `rule://<base64>` 内嵌规则（标准/URL 安全 base64，上限 1MB/4MB，禁止递归），解码后以该内嵌规则的首页列表作为详情结果返回，解决轻合集/听合集把整条规则塞进条目 URL 后无法展开的问题；非法载荷返回空列表，不抛错。
2. `HikerRule.playJson` 对 `x5Rule://<url>@<js>`、`webRule://<url>@<js>`、`x5WebView://<url>javascript:...` 增加静态嗅探降级：`extractSniffTarget` 剥离 `@js` / `javascript:` 段取目标网页，继承 `spec.headers` + JSON 头后复用 `sniffVideoFromPage`（转义解码 + JSON 字段 + `Hls.loadSource` 等播放调用 + iframe/详情页下钻）；命中直链输出 `parse=0 / url / header`，未命中仍返回明确 `ok:false` 错误，伪地址绝不进入播放器。
3. `extractSniffMedia` 增加 `SNIFF_HLS_CALL`，覆盖 `loadSource/setSrc/playUrl/videoUrl/hlsUrl/streamUrl` 形式的播放地址。
4. 新增 `tools/jvm-host/test/HikerNestedSniffTest.java`，纳入 `run_offline_regression.sh` 与 `check_invariants.py`。

**验证**：
- 宿主编译：`JH=/d/HarmonyOS/jdk-17.0.2 bash tools/jvm-host/build-host.sh` 0 error。
- 离线回归：**19 PASS, 1 KNOWN, 0 FAIL**（含新增 `HikerNestedSniffTest` 8 项断言：三类嗅探路由静态降级、Hls.loadSource、无目标/无直链拒绝、`rule://<base64>` 内嵌规则展开与非法载荷容错）；`SearchRelevanceTest 16/16`；`check_invariants.py 9 PASS, 0 FAIL`。

**仍属平台/上游边界（未放开）**：嗅探脚本依赖真实 WebView DOM、页面 JS 签名/加密、异步 XHR 或播放器事件才能算出直链的规则，宿主静态抓包无法覆盖。完整支持需在 ArkTS 侧接入 `@kit.ArkWeb` 组件（`Web` + `runJavaScript` + Cookie/UA 注入）并新增 JVM→ArkTS 异步回调桥；现有 `jvm_napi.cpp` 仅有 ArkTS→JVM 方向调用，无通用宿主回调通道，属于独立工程，本轮不擅自引入，也不放开危险 Java 互操作。
