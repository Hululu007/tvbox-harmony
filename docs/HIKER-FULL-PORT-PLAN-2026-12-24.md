# 海阔视界（HikerView）全量规则解析接入 tvbox-harmony 工作计划（2026-12-24）

> **给接手 Agent 的第一句话**：先读本文件，再读根目录 `HANDOFF.md` 与 `docs/DEV-EXPERIENCE.md`；本文件只描述 Hiker 全量解析接入，不得用本文件覆盖 `HANDOFF.md` 的发布/环境约定。
>
> 目标：在 `tvbox-harmony`（鸿视）中实现**海阔视界规则全量解析**：云口令导入、单个 `rule.json`、规则合集、`.hkzip` 小程序包、首页/分类/筛选/搜索/详情/子页面/选集/播放解析、`preRule`、`lazyRule`、`@rule`、`hiker://`、存储/加密/网络等。
>
> 硬约束：**不影响原 App 功能**。TVBox CMS、`csp_*` JVM/Guard、`csp_XBPQ`、drpy JS、CatVod Node、Python、T4 等现有路径行为保持不变；新能力用独立模块 + 独立存储 + feature flag 隔离；每次提交只做一件事；不主动 push、不改版本号、不改 FnDepot、不改已有测试断言。

---

## 0. 基线与总体架构

| 项 | 值 |
|---|---|
| 工程 | `/vol3/1000/hermes/tvbox-harmony`（另一台机器可能是 Windows 工作区，以 `HANDOFF.md` 为准） |
| 分支 / HEAD | `main` / `5e4fb98`（接手前以 `git log -1` 复核） |
| 版本号 | 保持 `0.10.0`，本工作不升版本 |
| 现有测试基线 | `node --test scripts/parse-tests/*.test.js` 当前 **26/26 通过** |
| HikerView 参考源码 | `/vol2/1000/hikerView-ref`（浅克隆 `qiusunshine/hikerView`，466 MB；只读参考，不回写） |
| 已解码规则样本 | `/tmp/hiker-juhe.bin`（282,492 B，`聚合影视` rule.json；重启会丢，可用下方云口令 API 重新拉取） |

### 推荐架构（重要，避免走弯路）

1. **Java 侧执行 Hiker 规则，ArkTS 侧只负责模型/导入/路由。**
   - 海阔 `JSEngine.java` 的价值在于 Rhino + Java 互操作 + jsoup 选择器；在 ArkTS/QuickJS 重写 100 个 API 的成本高于 JVM 侧复用。
   - 在 `tools/jvm-host/src` 增加 `com.github.catvod.spider.HikerRule`（实现现有 `com.github.catvod.crawler.Spider` 基类），内部用 Rhino 1.7.13 + 移植后的 Hiker 解析层。
   - ArkTS 继续走现有 `JvmSpider` 路径：新增 `api = "csp_HikerRule"`，**不要改现有 `csp_*` 分发顺序**；`ext` 传规则内容或规则 ID（见 §2.B）。
2. **Rhino 只作为 JS 执行器，不直接开放 Java 类。**
   - 不得原样移植 `javaContext`、`javaLoader`、弱 `RhinoClassShutter`；必须做**严格白名单**，禁止任意反射/类加载/文件系统访问（详见 §2.D 安全）。
3. **新功能默认 feature flag 关闭**（如 `hiker_rules_enabled=false`），完成核心链路并验证后再打开；关闭时源列表、配置解析、备份恢复与 0.10.0 完全一致。
4. **Hiker 规则使用独立存储**（`filesDir/hiker/rules/` + `hiker/index.json`），不写入/不污染现有 `config_json`；只在内存源列表合并展示。
5. **可选低风险前置小项**：`csp_XYQHiker` 是 TVBox 侧从 HikerView 选择器移植的格式；`lmw-classes.jar` 已有 `XYQHiker`/`XYQHikerAL`，但当前 JVM host 缺 `com.tencent.smtt.sdk.QbSdk` / `TbsListener` stub，且内置 `Proxy` 缺 `localProxyUrl()`，会 `init` 抛 `ClassNotFoundException`。这不是全量 Hiker 的前置阻塞项，可作为资源层的顺手小修复单列验证，不能替代本计划。

---

## 1. 四类工作包（按依赖/模型/运行时/宿主四类拆）

### A 类：资源与依赖准备（基础设施，先做，不动 ArkTS 行为）

**目标**：让 JVM host 能编译、运行 Rhino + jsoup + Hiker 解析源码，形成可重复的本地测试入口。

| 编号 | 任务 | 做法 / 资源 | 验收 |
|---|---|---|---|
| A1 | 引入 Rhino 1.7.13 | 本地 jar：`/vol2/1000/hikerView-ref/app/libs/rhino-1.7.13.jar`（1.3 MB，SHA256 `baa4f9015e3bc95e3c8f77a82598f0cc98415b727221e77e2557572a46fb177f`，class major 52，MPL 2.0）。复制到 `tools/jvm-host/lib/` 和 `entry/src/main/resources/resfile/jvm-host/lib/`。官方：<https://github.com/mozilla/rhino/releases/tag/Rhino1_7_13_Release>，Maven：`org.mozilla:rhino:1.7.13` | 本地 JDK17 `RhinoProbe` 输出 `{"v":[2,4,6],"es6":42}`；JVM host 编译不报错 |
| A2 | 引入 jsoup 1.9.2（建议与 HikerView 同版本） | Maven：<https://repo1.maven.org/maven2/org/jsoup/jsoup/1.9.2/jsoup-1.9.2.jar>；复制到上面两个 `lib/`。不要与 `lmw-classes.jar` 内混淆的 `merge` 包混用 | Hiker `CommonParser` 选择器测试（`&&`、`--`、`||`、`,n`、`Text/Html/Attr`、`.js:`）通过 |
| A3 | 补齐 JVM classpath | 在 `entry/src/main/ets/api/JvmBoot.ets` 两处 classpath（约 179、505 行）和 `pages/JvmTestPage.ets`（约 47 行）追加 `rhino-1.7.13.jar`、`jsoup-1.9.2.jar`；`tools/jvm-host/build-host.sh` 的 `lib/*` 会自动包含 `tools/jvm-host/lib` 的 jar，但要确认 `resfile` 打包后确实带 jar | 真机/本地 JVM 能 `Class.forName("org.mozilla.javascript.Context")`；打包清单可见 jar |
| A4 | 解决外部 Java 库 | 见下表 A.1；原则：能不引入 Android 库就替换，必须保持源码兼容的才加纯 Java jar | `build-host.sh` 编译 0 error；无 Android UI 依赖 |
| A5 | 补 Android stub | `tools/jvm-host/src/android/` 已有 `Activity/Context/SharedPreferences/TextUtils/Base64/Log/PackageManager/Looper/Handler` 等；按编译错误逐个补 `androidx.annotation.*`、缺失方法、`android.webkit` 最小 stub；**不要**把 `tools/jvm-host/src` 现有 stub 改成依赖真实 Android | 相关 Hiker 源文件编译通过 |
| A6 | 编译探针（不接入 App） | 在 `tools/jvm-host/src` 下建 `hiker/` 命名空间，先只编译 `CommonParser.java`，再逐步加入 `HomeParser/SearchParser/PageParser/LazyRuleParser/JSEngine`；每步用 `tools/jvm-host/build-host.sh` | 每阶段均可单独 revert；不改变 `SpiderRunner` 现有 `call/callJar` 行为 |
| A7 | 记录依赖矩阵 | 维护本文件 §A.1 表；每解决一个依赖在提交信息里写明替换/新增 | 后续 Agent 可直接按表继续 |
| A8 | （可选）修复 `csp_XYQHiker` | 增加 `com.tencent.smtt.sdk.QbSdk`/`TbsListener` no-op stub；处理 `XYQHiker` 需要的 `Proxy.localProxyUrl()` 兼容；用 `qist/tvbox` 的 `XYQHiker/电影港.json` 做本地 JVM 冒烟 | `XYQHiker` `home` 返回分类、`category` 返回列表；不影响其他 `csp_*` |

#### A.1 外部依赖解决表

| 依赖 | Hiker 原始使用 | 处理方案 | 地址/备注 |
|---|---|---|---|
| Rhino | JS 引擎 | 直接加 jar | `/vol2/1000/hikerView-ref/app/libs/rhino-1.7.13.jar`；官方 Release 见上 |
| jsoup 1.9.2 | `CommonParser`/`JSEngine` HTML 解析 | 直接加纯 Java jar | Maven 见上；MIT |
| fastjson 1.1.73.android | JSON 解析/序列化 | 优先加纯 Java `com.alibaba:fastjson:1.2.83`（API 兼容普通 `JSON/JSONObject/JSONArray`）；若不想加库，用项目已有 `json.jar`/Gson 写 adapter | <https://repo1.maven.org/maven2/com/alibaba/fastjson/1.2.83/fastjson-1.2.83.jar>；Apache 2.0 |
| okhttp / okio | Hiker `HttpHelper` 网络请求 | 复用 `entry/src/main/resources/resfile/jvm-host/lib/okhttp.jar`、`okio.jar`；建议把 `HttpHelper` 从 OkGo 改写为 okhttp/HttpURLConnection | 项目已有；不要引入 OkGo（Android 依赖） |
| okhttp-brotli | 可选响应解压 | 首版去掉/不启用 `BrotliInterceptor`；需要时再补 brotli 纯 Java 依赖 | Hiker 仅 import，非核心 |
| okgo | `HttpHelper`/`BailanImporter` 等网络 | 替换成 okhttp；`RuleImporterManager` 只保留云口令解析所需 HTTP | 不引入 Android OkGo |
| guava Cache | `ticketCache` | 用 `ConcurrentHashMap + 时间戳` 重写（约 20 行） | 不需要 guava |
| EventBus | UI/刷新事件 | 非 UI 下用空事件/回调；Ui 桥接用简单接口 | 不需要 greenrobot |
| LitePal | 规则/数据库 | 核心解析不需要；相关类 stub/no-op | 不需要 LitePal |
| adblockplus `Utils` | 零散工具方法 | 本地实现等价字符串方法 | 不需要 adblock 库 |
| commons-lang3 `StringUtils` | 字符串工具 | 加 `commons-lang3` jar 或改用项目 `StringUtil` | Maven：<https://repo1.maven.org/maven2/org/apache/commons/commons-lang3/3.12.0/commons-lang3-3.12.0.jar> |
| `org.joor.Reflect` | `loadJavaClass` 动态加载 | 禁用该函数（安全）；无需 jar | 见 D 类安全 |
| timber | 日志 | 改为 `android.util.Log` / `System.out` stub | 不需要 jar |
| androidx.annotation | `@Nullable` 等 | 补最小注解 stub；`androidx.annotation.NonNull/Nullable` | 不引入 androidx |
| X5 / WebView | `fetchCodeByWebView`、`QbSdk` 等 | 核心规则不依赖；先 stub/no-op 并在不支持 API 表中标注；需要时再评估真实 WebView 注入 | 本轮不引入腾讯 X5 jar |
| bcprov-jdk16-139 | HikerView 加密辅助 | 优先使用 JDK `javax.crypto` 实现 AES/RSA/MD5/Base64/RC4；如 Hiker `evalPrivateJS`/加密函数确实依赖 BouncyCastle 再只引入纯 Java `bcprov` | Hiker `app/libs/bcprov-jdk16-139.jar` 可作参考 |

### B 类：数据模型、规则导入与存储（不依赖 UI）

**目标**：把海阔规则从各种来源变成可持久化、可选择的本地规则对象；与 TVBox 配置互不污染。

| 编号 | 任务 | 做法 / 资源 | 验收 |
|---|---|---|---|
| B1 | 补 Hiker 数据模型类 | `JSEngine.java` 的 61 个 Hiker import 中当前源码缺 30 个。**14 个可从 `qiusunshine/youtoo` 取参考/源码**（见 B.1）；剩余约 16 个小 POJO/事件/stub 手写（`ArticleListRule`、`ArticleList`、`ArticleListPageRule`、`SearchResult`、`BaseExtra`、`SettingConfig`、`HomeActionEnum`、`RhinoClassShutter`、`AuthBridgeEvent`、`AuthStorageItem`、`MyBase64`、`CopyEvent`、`RuleModifiedEvent`、`SetPageLastChapterRuleEvent`、`SetPagePicEvent` 等） | 编译 `JSEngine.java` 所需模型不全报 missing；字段覆盖规则 JSON schema |
| B2 | 设计独立 Hiker 规则存储 | `HikerRuleStore`（ArkTS 或 Java + ArkTS 读索引）：`filesDir/hiker/rules/<key>.json` + `filesDir/hiker/index.json`；不写 `config_json`，不改现有备份格式；`clear` 时只清 Hiker 目录 | 重启后规则仍在；删除/禁用不影响 TVBox 配置；备份恢复不报错 |
| B3 | 云口令解析器 | 支持 `云6oooole/xxxxxx/<id>`：`GET https://pasteme.tyrantg.com/api/getContent/<id>`，带 `Referer: https://pasteme.tyrantg.com/`；响应 `data` 形如 `海阔视界规则分享，当前分享的是：小程序￥home_rule_v2￥base64://@聚合影视@<base64>`；解 `base64://@name@payload` 得 rule.json。示例 id：`vp9sc0mtmc7vdazk` → `聚合影视`。`云5oooole` 未验证，不要猜测映射，留 TODO 查证 | 离线 fixture 测试；示例 ID 解码后 `title=聚合影视`，JSON 合法，大小约 282 KB |
| B4 | 支持其他导入形态 | 单个 rule JSON（对象）；规则合集 JSON 数组/`home_rule_url`；`.hiker` 文件按实际格式解析；`.hkzip`/`.hk小程序.zip`（内含 `rule.json` + 可选 `libs.zip`/`data.zip`/`require.json`）；`home_sub` 合集订阅；`￥home_rule￥`/`￥home_rule_v2￥` 口令 | 每种格式有 fixture + 单测；非法输入不崩溃、返回明确错误 |
| B5 | 规则 → `SourceBean` 映射 | 本地规则生成 `key="hiker:<hash>"`、`name=title`、`type=3`、`api="csp_HikerRule"`、`searchable/quickSearch/filterable` 按规则能力置位、`ext=规则 JSON 或 hiker 规则 ID`；在 `ApiConfig` 源列表合并只在内存，不写回 `config_json` | 源列表能看到；切源/切换配置不丢；既有源 key 不冲突 |
| B6 | 导入入口（可后置） | 设置/规则管理新增「导入海阔规则」：粘贴口令、粘贴 JSON、文件选择（`.json/.hkzip`）；至少先提供 ArkTS 函数 `importHikerRuleText()` 供测试调用，UI 可最后做 | 云口令 `聚合影视` 可导入并保存；重复导入按 hash/version 更新不重复 |
| B7 | `ApiConfig` 兼容点 | 新增 `isHikerApi(api)`（只认 `csp_HikerRule`）；在 `resolveJar()` 中返回空串避免继承全局 spider；`isSupportedSource()` 放行；`getSpider()` 走现有 `csp_*` JVM 分支后进入 `JvmSpider`；不要修改原有 `csp_XBPQ`/`csp_*` 判定顺序 | 新源可 dispatch；原有源（CMS/drpy/XBPQ/Guard/Node/Python）测试全过 |
| B8 | 数据迁移/卸载 | 不影响原 App 数据；只在用户清 Hiker 数据时删 `filesDir/hiker/`；设置页可选开关 | 关闭开关后所有既有功能/源列表恢复原样 |

#### B.1 `youtoo` 可提供的缺失类参考（官方作者另一仓库）

仓库：<https://github.com/qiusunshine/youtoo>（`master`）；raw 根路径：
`https://raw.githubusercontent.com/qiusunshine/youtoo/master/app/src/main/java/com/example/hikerview/`

`JSEngine.java` 缺失 import 中，以下 14 个可在 `youtoo` 找到同名类（仍需按 Hiker 版本核对 API 差异）：

- `ui/browser/model/SearchEngine.java`
- `ui/browser/util/CollectionUtil.java`
- `ui/base/BaseCallback.java`
- `ui/rules/model/AccountPwd.java`
- `ui/rules/model/SubscribeRecord.java`
- `ui/rules/service/HomeRulesSubService.java`
- `ui/rules/service/RuleImporterManager.java`
- `ui/rules/service/require/RequireUtils.java`
- `ui/rules/service/BailanImporter.java`、`CmdImporter.java`、`NetCutImporter.java`、`PastebinImporter.java`、`PastemeImporter.java`、`Pasteme2Importer.java`
- `event/home/LoadingEvent.java`、`event/home/SetPageTitleEvent.java`
- `event/rule/ClsItemsFindEvent.java`、`ConfirmEvent.java`、`ItemFindEvent.java`、`ItemModifyEvent.java`
- `service/http/ContentTypeAfterInterceptor.kt`、`ContentTypePreInterceptor.kt`
- `utils/M3u8Utils.kt`、`utils/ThreadTool.kt`

**注意**：`ArticleListRule`、`ArticleList`、`SearchResult`、`BaseExtra` 等核心模型在 `hikerView` 与 `youtoo` 当前 tree 都未找到，需要按规则 JSON schema + `JSEngine` 实际 getter/setter 用法手写 POJO（建议先 grep `ArticleListRule` 在 `JSEngine`、`HomeParser`、`SearchParser` 的调用点确定字段）。

#### B.2 云口令解析验证脚本（交给 Agent 复现）

```bash
# 1) 拉云口令内容
curl -sL -H 'referer: https://pasteme.tyrantg.com/' \
  'https://pasteme.tyrantg.com/api/getContent/vp9sc0mtmc7vdazk' -o /tmp/juhe-cloud.json

# 2) 解码（Python；查看 rule.json 大小/标题/字段）
python3 - <<'PY'
import json, base64, re
d = json.load(open('/tmp/juhe-cloud.json'))
data = d['data']
payload = data.split('￥home_rule_v2￥', 1)[1].strip()
m = re.search(r'base64://@([^@]+)@(.+)$', payload, re.S)
raw = base64.b64decode(m.group(2).strip())
print('name=', m.group(1), 'bytes=', len(raw))
open('/tmp/juhe-rule.json', 'wb').write(raw)
print(json.loads(raw)['title'])
PY
```

已实测结果：`聚合影视`，rule.json **282,492 B**，`version=2026121412`，`pages` 含 **20 个子页面**，`find_rule` 约 17 KB 混淆 JS，`pages` 约 247 KB；22 段 JS 全部通过 Rhino 1.7.13 语法编译（`languageVersion=200`，`optimizationLevel=-1`）。

### C 类：Rhino + Hiker 运行时与全量解析（核心工作量）

**目标**：实现可执行真实海阔规则的 `HikerRule` / `HikerJSRuntime`。不要先照搬整个 3299 行 `JSEngine.java`，按接口层分步实现，每步有测试。

| 编号 | 任务 | 做法 / 注意 | 验收 |
|---|---|---|---|
| C1 | Rhino 执行器壳 `RhinoBridge` | `Context.enter()`；`setOptimizationLevel(-1)`；`setLanguageVersion(200)`；`initStandardObjects`；严格 `ContextFactory` + `ClassShutter`；限制超时/递归；捕获 `RhinoException` 返回结构化错误 | JS 可以 eval 并在入参/返回值中与 Java 桥交互；超时/异常不会杀 JVM |
| C2 | 全局上下文变量 | 注入 `MY_RULE`（rule JSON 对象）、`MY_URL`、`MY_HOME`、`MY_PAGE`、`MY_KEYWORD`、`MY_PARAMS`、`MY_TYPE`、`MY_CLASS_NAME`、`MY_CLASS_URL`、`MOBILE_UA`、`PC_UA`、`MY_NAME`、`MY_TICKET`（如需）；按 `HomeParser/SearchParser` 规则每次请求重置 | 简单 `find_rule` 输出 `MY_URL/MY_RULE.title` 正确 |
| C3 | 核心结果 API | `setResult(d)`、`setPreResult()`、`setHomeResult(res)`、`setSearchResult()`、`setStrResult()`、`setLastChapterResult()`、`setError()`、`getResCode()`；结果字段 `title/url/pic_url/img/desc/col_type/extra` | 简单选择器/JS 规则能输出 TVBox `Video` 列表 |
| C4 | 网络 API | `fetch/request/post/postRequest/fetchCookie/getCookie/batchFetch`；`fetch` options：`headers/method/body/timeout/redirect/withHeaders/withStatusCode/inputStream/toHex`；cookie jar；GBK/GB2312；URL 增强 `;POST;GBK;{headers}`、`？？`、`JsonBody`、`Image @headers=`；响应大小/超时上限 | 用真实站点抓 HTML/JSON；GBK 页面正确解码；cookie 可复用；无网络时明确报错 |
| C5 | HTML/XML 解析 API | 移植 `CommonParser`（`&&`、`--`、`||`、`,n`、`Text`、`Html`、`Attr`、`.js:`、`+`/`＋`、`parseDom*`、`pdfh`、`pdfa`、`pd`、`xpath/xpathArray`）；底层 jsoup 1.9.2；保留 Hiker 语义（不是 TVBox `pdfh` 的简化子集） | 对 Hiker 选择器样例逐项断言；真实站点首页/搜索/选集解析通过 |
| C6 | 规则流程解析 | 移植/适配 `HomeParser`、`SearchParser`、`PageParser`、`LazyRuleParser`；支持 `find_rule/searchFind/detail_find_rule/sdetail_find_rule/last_chapter_rule`、`==>` 索引、`fyIndex`、`*` 继承、`@rule`/`@lazyRule`、页面标签 `#... #` 清理 | 首页/分类/搜索/详情/播放五步全链路样例通过 |
| C7 | 存储与虚拟文件 | `getVar/putVar/clearVar`（会话）、`getMyVar/putMyVar`（规则级）、`getItem/setItem/clearItem`（持久化，按规则隔离）；`hiker://files/` 映射到 `filesDir/hiker/files/`；`fileExist/readFile/writeFile/saveFile/deleteFile`；禁止跳出根目录 | 重启后 `setItem` 保留；临时 `putVar` 清空；路径穿越被拒绝 |
| C8 | 加密/编码/插件 | `base64Encode/Decode`、`md5`、`encodeStr/decodeStr`（UTF-8/GBK）、`aesEncode/Decode`、`rsaEncrypt/Decrypt`、`getCryptoJS`、`evalPrivateJS`、`getPrivateJS`、RC4/MyBase64；依赖 `bcprov` 只有确实需要 AES/RSA 时引入 | 各加密 API 的固定向量测试；`getCryptoJS` 返回脚本能 eval 常用加解密 |
| C9 | 协议/页面/模块 | `hiker://home/search/page/empty/assets/files/images`；`http(s)`/`video://`/`pics://`/`toast://`/`input://`/`select://`/`web://`/`x5://`/`x5Play://` 等规则链接解析；`$()` 对象、`.lazyRule()`、`.rule()`、`.input()`、`.toString()`、`$.exports`、`$.require()`、`pages` JSON 解析、`getParam/MY_PARAMS`、`preRule`、`initConfig/config.*`；子页面路由映射到详情/选集/播放流程 | 能跑 `聚合影视` 的 `pages` 核心页面（至少 `hs/jzdata/erji/DetailHeader/Config/...` 所依赖的路由/数据层）；未支持页面安全降级 |
| C10 | 全量 Hiker API 清单 | 以 `JSEngine.java` 的 **100 个 `@JSAnnotation` 方法** + `app/src/main/assets/help_js.json` 为清单，建 `api-coverage.md` 表：`api | Java 实现 | 测试 | 状态`；核心优先，UI 相关可用返回 `error`/toast 降级但不得静默崩溃 | 100 项都有状态记录；核心视频流程 API 100% 覆盖；未支持项明确可见 |
| C11 | 结果映射到 TVBox | `HikerRule` 实现 `Spider.homeContent/categoryContent/searchContent/detailContent/playerContent`，输出 TVBox 标准 JSON：`class/list`、`vod_id/vod_name/vod_pic/vod_remarks`、`vod_play_from/vod_play_url`；`detailContent` 传集数列表；`playerContent` 执行播放 `lazyRule` 得到最终直链并带 headers；封面/详情字段尽量保留 | `聚合影视` 或简单真实规则能在 TVBox 界面完成 home→category→search→detail→play；遇到 `playerContent` 解析失败给出错误信息 |
| C12 | 真实样本逐级验证 | 样本 1：简单 `home_rule` JSON；样本 2：云口令 `聚合影视`；样本 3：`qiusunshine/hiker-rules` 38 个规则中可联网站点；样本 4：`TyrantG/hikerViewRules/VIDEO/400.js` 等；记录每步成败、API 缺口 | 至少 1 个完整播放链、多个首页/搜索/详情通过；缺口回填到 C10 |

### D 类：宿主接入、安全隔离与回归验收（保证不影响原 App）

| 编号 | 任务 | 做法 | 验收 |
|---|---|---|---|
| D1 | Java `HikerRule` 接入 | 放在 `tools/jvm-host/src/com/github/catvod/spider/HikerRule.java`；编译进 `resfile/jvm-host`（`build-host.sh`）；`ApiConfig` 只新增 `isHikerApi()` 和 `resolveJar()` 排除；`getSpider()` 复用现有 `csp_*` → `JvmSpider`；**不改 `JvmSpider` 既有行为** | 切到 Hiker 源可调用；原有 `csp_*`/`XBPQ`/drpy/Node/Python 源行为相同 |
| D2 | Feature flag 与隔离 | 设置项 `hiker_rules_enabled` 或内存开关，默认关；关闭时 `sourceKeyList`/`sourceBeanList` 不含 Hiker 源；`HikerRuleStore` 独立；初始化失败只记录日志，不阻塞启动 | 开关关闭时源列表与 0.10.0 一致；开关打开仅多 Hiker 源；关掉后不再调用 Rhino |
| D3 | 安全沙箱（必须） | 1) 严格 `ClassShutter` 白名单；禁止 `java.*` 任意类、反射、`Runtime/ProcessBuilder/System`、`Thread`/`ClassLoader`；2) 不注入 `javaContext/javaLoader`；禁 `loadJavaClass`；3) 只暴露白名单包装对象；4) 执行超时（线程中断 + 每次调用计时）与内存/响应大小上限；5) 规则文件路径限制 `hiker://files` 根；6) 导入 zip 限制大小/条目数/路径 `..`；7) 网络只允许 http/https，保留项目现有公网 URL 校验思路 | 安全单测：规则执行 `java.lang.Runtime`、读 `/etc/passwd`、无限循环、zip 炸弹、超长响应全部被阻断/超时且 App 不崩溃 |
| D4 | 原功能回归 | 修改前记录：`node --test scripts/parse-tests/*.test.js` 26/26；`git status` 干净；修改后每阶段重跑；手工/自动化选源：TVBox HTTP source、`csp_*` JVM/Guard、`csp_XBPQ`、drpy JS、CatVod Node、Python、T4；现有设置/备份/清理逻辑不变 | 全部旧测试通过；旧源首页/分类/播放冒烟通过；无新增崩溃/内存异常 |
| D5 | 新功能测试 | `scripts/parse-tests/` 新增 hiker 测试（如果可以引入 Java 测试独立脚本也可放 `tools/jvm-host/test`）；覆盖云口令、base64、模型、选择器、`fetch`、storage、`lazyRule`、`pages`；测试不依赖外网（fixture mock） | 单元测试 100% 通过；外网冒烟单独标记 |
| D6 | 构建与真机验收 | Windows 按 `HANDOFF.md` 后台 `hvigorw assembleHap --no-daemon`；Linux 按当前环境构建；真机验证清单见下方 §4；失败必须能回退 flag/回滚提交 | HAP 编译 BUILD SUCCESSFUL；真机验收记录通过/已知限制 |
| D7 | 性能与稳定性 | Rhino 每个规则执行用完 `Context.exit`；避免每次请求重复解析大规则（规则编译/缓存 scope 可复用但状态隔离）；限制并发；内存占用记录；`聚合影视` 大规则加载时间记录 | 切换源/重复搜索不泄漏；内存无明显增长；无 JVM 崩溃 |
| D8 | 文档与收尾 | 更新 `HANDOFF.md` 适当链接；在 `docs/` 记录 API 覆盖、未支持项、验证记录；**不升版本、不修改 FnDepot、不主动 push**（用户另行要求再发布） | 接手人可按文档复现；工作区无未跟踪垃圾 |

---

## 2. 关键代码入口与文件清单

| 位置 | 用途 | 改动原则 |
|---|---|---|
| `entry/src/main/ets/api/ApiConfig.ets` | 配置解析、`isSupportedSource()`（约 338 行）、`getSpider()`（约 1822 行）、`resolveJar()`（约 174 行） | 只加 Hiker 白名单/路由；不要重排既有 `csp_*` 分支 |
| `entry/src/main/ets/api/JvmBoot.ets` | classpath 构建（约 179、505 行） | 追加 jar 路径，不改已有顺序/参数 |
| `entry/src/main/ets/api/JvmSpider.ets` | `csp_*` Java spider 调用、`call/callJar` | 尽量不改；若需要 Hiker 专用方法，加独立分支 |
| `entry/src/main/ets/pages/JvmTestPage.ets` | JVM 诊断页 classpath（约 47 行） | 同步追加 jar |
| `tools/jvm-host/src/SpiderRunner.java` | Java 宿主入口 `call/callJar` | 保持现有 catvod spider 逻辑；Hiker 走实现 `Spider` 的类 |
| `tools/jvm-host/src/com/github/catvod/spider/` | 新 `HikerRule.java`、`HikerJSEngine.java` 等 | 新增文件为主 |
| `tools/jvm-host/build-host.sh` | 编译 Java 宿主到 `resfile/jvm-host` | 确认 `lib/*` 包含新 jar；别漏 resfile 拷贝 |
| `entry/src/main/resources/resfile/jvm-host/lib/` | 运行时 jar/依赖 | 新增 `rhino-1.7.13.jar`、`jsoup-1.9.2.jar` 等；注意仓库已跟踪该目录（`.gitignore` 未忽略），避免无意义二进制变更 |
| `entry/src/main/ets/model/SourceBean.ets` | 源模型 | Hiker 源映射复用 `SourceBean`，仅必要时增加字段（尽量不改） |
| `HANDOFF.md` / `docs/DEV-EXPERIENCE.md` | 项目约定/坑 | 先读；只在收尾时补专题链接；不要覆盖规范 |

### HikerView 参考源码关键路径

- 规则解析：`app/src/main/java/com/example/hikerview/service/parser/CommonParser.java`（Hiker 选择器核心，约 511 行）
- 首页/搜索/页面/懒解析：`HomeParser.java`、`SearchParser.java`、`PageParser.java`、`LazyRuleParser.java`
- JS 引擎：`JSEngine.java`（3299 行，100 个 `@JSAnnotation`；含 `initRhino`、`runScript`、`parseHome` 等）
- 网络：`HttpHelper.java`（621 行）、`service/http/CodeUtil.java`
- 规则分享/云口令：`utils/AutoImportHelper.java`、`utils/rule/ShareRuleUtil.java`（以及 `youtoo` 的 `ui/rules/service/RuleImporterManager.java`、`BailanImporter.java` 等）
- 说明文档：`app/src/main/assets/help_js.json`、`help_rules.json`、`help_auto_import.json`、`help_col_type.json`、`help_link.json`
- Rhino jar：`/vol2/1000/hikerView-ref/app/libs/rhino-1.7.13.jar`

---

## 3. 所需资源地址汇总

### 3.1 源码与参考

| 资源 | 地址 / 本地路径 |
|---|---|
| HikerView 源码仓库 | <https://github.com/qiusunshine/hikerView>（本地 `/vol2/1000/hikerView-ref`） |
| HikerView JSEngine | <https://github.com/qiusunshine/hikerView/blob/master/app/src/main/java/com/example/hikerview/service/parser/JSEngine.java> |
| HikerView CommonParser | <https://github.com/qiusunshine/hikerView/blob/master/app/src/main/java/com/example/hikerview/service/parser/CommonParser.java> |
| HikerView HomeParser | <https://github.com/qiusunshine/hikerView/blob/master/app/src/main/java/com/example/hikerview/service/parser/HomeParser.java> |
| HikerView SearchParser | <https://github.com/qiusunshine/hikerView/blob/master/app/src/main/java/com/example/hikerview/service/parser/SearchParser.java> |
| HikerView LazyRuleParser | <https://github.com/qiusunshine/hikerView/blob/master/app/src/main/java/com/example/hikerview/service/parser/LazyRuleParser.java> |
| HikerView HttpHelper | <https://github.com/qiusunshine/hikerView/blob/master/app/src/main/java/com/example/hikerview/service/parser/HttpHelper.java> |
| HikerView help_js | <https://github.com/qiusunshine/hikerView/blob/master/app/src/main/assets/help_js.json> |
| HikerView help_rules | <https://github.com/qiusunshine/hikerView/blob/master/app/src/main/assets/help_rules.json> |
| HikerView help_auto_import | <https://github.com/qiusunshine/hikerView/blob/master/app/src/main/assets/help_auto_import.json> |
| youtoo（作者另一仓库，缺类参考） | <https://github.com/qiusunshine/youtoo> |
| youtoo SearchEngine 示例 | <https://raw.githubusercontent.com/qiusunshine/youtoo/master/app/src/main/java/com/example/hikerview/ui/browser/model/SearchEngine.java> |
| youtoo RuleImporterManager | <https://raw.githubusercontent.com/qiusunshine/youtoo/master/app/src/main/java/com/example/hikerview/ui/rules/service/RuleImporterManager.java> |
| youtoo RequireUtils | <https://raw.githubusercontent.com/qiusunshine/youtoo/master/app/src/main/java/com/example/hikerview/ui/rules/service/require/RequireUtils.java> |
| HikerView 参考文档（DeepWiki） | <https://deepwiki.com/qiusunshine/hikerView/2.2-javascript-engine>；<https://deepwiki.com/qiusunshine/hikerView/2.1-rule-based-content-processing>；<https://deepwiki.com/qiusunshine/hikerView/2.3-protocol-system> |
| 规则写法手册 | <https://docs.189.tyrantg.com/docs/hikerview/help_rules.html>；<https://docs.189.tyrantg.com/docs/hikerview/help_js.html>；<https://docs.189.tyrantg.com/docs/hikerview/help_auto_import.html> |
| 规则样例仓库 1 | <https://github.com/TyrantG/hikerViewRules> |
| 规则样例仓库 2 | <https://github.com/qiusunshine/hiker-rules>（`rules/12月小程序合集.hk合集.zip` 含 38 个小程序 + 297 测试源） |
| 规则样例仓库 3 | <https://github.com/RebornQ/HikerDepotRules> |
| 规则样例仓库 4 | <https://github.com/xyq254245/HikerRule> |
| Hikerskill 说明 | <https://github.com/wsh-feiyu/hikerskill>（含 `SKILL.md` 规则写法/API 速查，可作 API 清单交叉检查） |

### 3.2 依赖/二进制

| 资源 | 地址 / 本地路径 |
|---|---|
| Rhino 1.7.13 本地 jar | `/vol2/1000/hikerView-ref/app/libs/rhino-1.7.13.jar` |
| Rhino 官方 Release | <https://github.com/mozilla/rhino/releases/tag/Rhino1_7_13_Release> |
| Rhino Maven | `org.mozilla:rhino:1.7.13`（<https://repo1.maven.org/maven2/org/mozilla/rhino/1.7.13/rhino-1.7.13.jar>） |
| jsoup 1.9.2 | <https://repo1.maven.org/maven2/org/jsoup/jsoup/1.9.2/jsoup-1.9.2.jar> |
| fastjson 1.2.83（可选） | <https://repo1.maven.org/maven2/com/alibaba/fastjson/1.2.83/fastjson-1.2.83.jar> |
| commons-lang3（可选） | <https://repo1.maven.org/maven2/org/apache/commons/commons-lang3/3.12.0/commons-lang3-3.12.0.jar> |
| Android Rhino 兼容 fork（参考） | <https://github.com/fatlsj/Rhino-For-AutoJs6> |
| Rhino Android 示例（参考） | <https://github.com/gedoor/rhino-android> |
| 现有 tvbox 宿主 jar | `entry/src/main/resources/resfile/jvm-host/lib/`（`lmw-classes.jar`、`okhttp.jar`、`okio.jar`、`json.jar`、`gson.jar` 等） |
| Hiker 云口令示例 API | `https://pasteme.tyrantg.com/api/getContent/vp9sc0mtmc7vdazk`（需 `Referer: https://pasteme.tyrantg.com/`） |

> 许可提示：Rhino 为 MPL 2.0；jsoup 为 MIT；fastjson/commons-lang3 为 Apache 2.0；HikerView/`youtoo` 仓库源码没有明确 LICENSE 文件，作为**行为参考/内部验证**使用前确认可接受的上游条款；不要直接把大段上游源码作为自有发行物无声明发布。

---

## 4. 推荐执行顺序与验收清单

### 4.1 分阶段顺序

1. **Phase 0（接手检查）**
   - 读 `HANDOFF.md`、`docs/DEV-EXPERIENCE.md`、本文件；
   - `git status`、`git log -1`、跑 `node --test scripts/parse-tests/*.test.js` 记录基线；
   - 不修改工作区已有改动。
2. **Phase A（资源/编译）**：A1→A2→A3→A4→A5→A6；每步 commit；用本地 JDK17 先跑通 Rhino + jsoup probe。
3. **Phase B（模型/导入/存储）**：B1→B2→B3→B4→B5→B7；先 CLI/fixture 测试，不碰 UI。
4. **Phase C（运行时）**：C1→C2→C3→C4→C5→C6→C7→C8→C9→C11→C12；每完成一组 API 就加 fixture 测试。
5. **Phase D（宿主接入/安全/回归）**：D1→D2→D3→D4→D5→D6→D7→D8；保持原有功能回归通过后再开启 flag。
6. 全程小步提交，提交信息写清更新内容（按 `HANDOFF.md` §5 规范）；不 push、不改版本号/README 发布段，除非用户另行要求。

### 4.2 必须保留的回归检查

- `node --test scripts/parse-tests/*.test.js`：改造前基线 26/26，改造后必须全过。
- 旧源抽查：TVBox HTTP CMS、`csp_*` JVM/Guard、`csp_XBPQ`、drpy JS、CatVod Node、Python、T4，各至少 home + category + play 一次。
- 配置相关：导入/切换配置、备份/恢复、清数据、源选择、重启 App。
- 编译：`hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon` 0 ERROR，确认 signed/unsigned 产物生成（按 `HANDOFF.md` 环境）。
- 真机 Hiker 验收：
  1. 云口令 `云6oooole/xxxxxx/vp9sc0mtmc7vdazk` 导入 → 列表出现「聚合影视」；
  2. 首页加载、分类切换、筛选、搜索、详情、选集；
  3. 播放解析（含 `lazyRule`/直链 header）；
  4. 子页面 `pages` 主要页面不崩溃（不支持的 UI 有提示）；
  5. 重启后规则与 `getItem` 数据保留；
  6. 关闭 `hiker_rules_enabled` 后原 App 列表/行为不变；
  7. 恶意规则安全用例（见 D3）全部拦截。

### 4.3 第一版交付物

- [ ] `tools/jvm-host` 内可编译的 `HikerRule` + `HikerJSRuntime`（Java）
- [ ] Rhino/jsoup jar 与 classpath 接入（`JvmBoot`/`JvmTestPage`/宿主构建）
- [ ] `HikerRuleStore` + 云口令解析 + rule JSON/合集/hkzip 导入
- [ ] `ApiConfig` 独立 Hiker 路由（`csp_HikerRule`，feature flag）
- [ ] Hiker API 覆盖矩阵（至少核心视频流程全覆盖，UI-only API 标明降级）
- [ ] `scripts/parse-tests/` 新增 Hiker 测试（fixture 离线可跑）
- [ ] 原有 26/26 测试与真机回归记录
- [ ] 本文件更新（实际落地差异、遗留缺口、下一阶段建议）

---

## 5. 已知风险与决策记录

1. **`JSEngine.java` 不是可独立编译的完整文件**：依赖 30 个缺失 Hiker 类，其中 14 个可从 `youtoo` 参考，其余手写；不要期待“复制 JSEngine.java + rhino jar”直接工作。
2. **`聚合影视` 是重规则**：282 KB，20 个 pages，17 KB 混淆 JS；适合作为最终验收，不适合作为第一步 smoke test。先用简单规则验证骨架，再上它。
3. **rhino 1.7.13 缺 `Promise`/async**：Hiker 规则主体是同步风格；如遇到 Promise/async 规则，记录为已知限制或后续升级 Rhino（升级需回归 1.7.13 API 兼容）。
4. **安全风险高于功能风险**：绝不可把 HikerView 的 `javaContext`/`javaLoader` 暴露给规则；所有 `eval`/`require`/`fetch` 都经受控 shim。
5. **`csp_XYQHiker` 与本计划不是同一件事**：`csp_XYQHiker` 是 TVBox 侧的选择器规则格式，可在 A8 顺手验证；原版海阔 `rule.json`（`find_rule/searchFind/pages/lazyRule`）必须走 C 类 Rhino 运行时。
6. **不要改配置/备份主流程**：Hiker 规则放独立文件目录，只在内存源列表合并；避免破坏已有 TVBox 订阅、备份恢复和源选择体验。

---

*文档创建：2026-12-24；基线分支 `main`，HEAD `5e4fb98`；本文件不是发布说明，不改变 App 版本/默认行为。*
