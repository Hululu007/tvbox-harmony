# meow-sources-hub 多仓源解析与解析能力缺口交接（2026-12-22）

## 0. 结论摘要

已读取 `https://upchr.github.io/meow-sources-hub/vod` 并分析其中 8 个入口：

- `肥猫单仓`、`肥猫多仓` 是**入口/外链地址**，不是可直接导入的 TVBox JSON 配置；其中肥猫多仓当前返回 `401 domain name is invalid`，肥猫单仓返回 HTML 门户页。
- 其余 6 个 pack 共 **428 个站点**：`scripts 136`、`aiwex 97`、`park 85`、`lunatv 69`、`fndepot 39`、`18no 2`。
- 当前 App 的 `ApiConfig.isSupportedSource()` 会**静默丢弃**整类源：
  - `scripts` 的 **110 个 Python 源**：`api` 是 `.py` URL，被 `isSupportedSource` 的 `.py` 正则直接拒绝；
  - `park` 的 **85 个 Park 协议源**：`api: park:<key>` 无解析器；
  - `18no` 的 **1 个 HGX 协议源**：`api: hgx:com.zaka.hsck` 无解析器。
  - 合计 **196 / 428 = 45.8%** 当前在 UI 源列表中不可见。
- `aiwex` 的 **97 个 `csp_*Guard`** 会进入 JVM 路线，但当前 `SpiderRunner.java` 的 `home` 固定调用 `homeContent(false)`，导致 `filters` 全部丢失（包括 `Douban` 的 `ext` 筛选文件）。
- 另有大量 HTTP CMS 源本身不可达或返回无效内容：按 hub `health.json`（2026-12-22T08:00:53Z）`fndepot 33/39`、`lunatv 55/69`、`park 49/85` 可用；`scripts` 的 12 个 CMS 本次实测仅 4 个稳定返回、1 个返回 200 但读超时、7 个不可用；`scripts` 的 110 个 `.py` 和 14 个 `.js` 文件 URL 均为 HTTP 200。

完整逐源清单见同目录：

- `docs/meow-sources-hub-sites-2026-12-22.tsv`（428 行，含 pack/key/name/type/api/probe_status/app_support/gap）

> 注意：本次分析不改 `aiwex.json` / 各 pack 源配置，也不要把不支持的源从源配置里删掉；应在 App 项目 `tvbox-harmony` 中补解析能力或至少显式提示“不支持/已跳过”。

---

## 1. 数据来源与探针口径

- Hub 索引：`https://upchr.github.io/meow-sources-hub/vod`（2026-12-22 读取）
- Pack 配置：
  - `https://upchr.github.io/meow-sources-hub/packs/scripts/config.all.json`
  - `https://upchr.github.io/meow-sources-hub/packs/aiwex/config.all.json`
  - `https://upchr.github.io/meow-sources-hub/packs/park/config.all.json`
  - `https://upchr.github.io/meow-sources-hub/packs/lunatv/config.all.json`
  - `https://upchr.github.io/meow-sources-hub/packs/fndepot/config.all.json`
  - `https://upchr.github.io/meow-sources-hub/packs/18no/config.all.json`
- 可用性数据有两类：
  1. **Hub 自带 health**：`health.json`（`probed_at: 2026-12-22T08:00:53Z`，覆盖 fndepot/lunatv/park，193 个源，137 个 usable）。
  2. **本机实时探针**：2026-12-22 20:00~20:10 CST 对 `/tmp/meow-sources` 中配置的 URL 做 HTTP GET 探测；受本机出网、DNS、TLS、并发影响，结果标注为“本次实测”，不等于永久状态。
- `park` 的 `health.json` 中 `空列表` 表示 URL 可访问但返回无可用片单，不一定是网络不可达；`park` 全量 85 个源当前 App 都因 `park:` 协议缺失而不可用。

### 428 个站点分布

| Pack | 总数 | CMS/HTTP | Python | JS | csp/JVM | park | hgx |
|---|---:|---:|---:|---:|---:|---:|---:|
| scripts | 136 | 12 | 110 | 14 | 0 | 0 | 0 |
| aiwex | 97 | 0 | 0 | 0 | 97 | 0 | 0 |
| park | 85 | 0 | 0 | 0 | 0 | 85 | 0 |
| lunatv | 69 | 69 | 0 | 0 | 0 | 0 | 0 |
| fndepot | 39 | 39 | 0 | 0 | 0 | 0 | 0 |
| 18no | 2 | 0 | 0 | 0 | 1 | 0 | 1 |
| **合计** | **428** | **120** | **110** | **14** | **98** | **85** | **1** |

---

## 2. Hub 8 个入口逐个结果

| 入口 | URL | 本次结果 | 备注 |
|---|---|---|---|
| 肥猫单仓 | `https://xn--z7x900a.net/` | HTTP 200，`text/html`，36,313 B | 门户 HTML 页，不是 TVBox JSON；页面里的 `http://hello.肥猫.net/tv` 实际返回 200 JSON（43 个 sites，见下文） |
| 肥猫多仓 | `https://6296.kstore.vip/%E5%A4%9A%E4%BB%93` | HTTP 401，`domain name is invalid` | 当前不可达/被域名校验拒绝；不能直接当配置导入 |
| 脚本源 | `https://upchr.github.io/meow-sources-hub/packs/scripts/config.all.json` | 200 JSON，136 sites | 110 个 `.py` 当前不支持；14 个 `.js` 需回归验证；12 个 CMS 中 7 个不可用/不稳定 |
| aiwex | `https://upchr.github.io/meow-sources-hub/packs/aiwex/config.all.json` | 200 JSON，97 sites | 全部 `csp_*Guard`；`spider.jar` 200（1,070,203 B），97 条对应 85 个唯一类，payload 类 85/85 存在；失败点主要是 JVM `homeContent(false)` 丢 filters 及 Guard 运行覆盖率 |
| Park源 | `https://upchr.github.io/meow-sources-hub/packs/park/config.all.json` | 200 JSON，85 sites | 85 个 `park:` 协议源；`parkSources` 配置值指向 raw 404，实际 `packs/park/park-sources/index.json` 可达；App 完全无 Park 解析器 |
| LunaTV源 | `https://upchr.github.io/meow-sources-hub/packs/lunatv/config.all.json` | 200 JSON，69 sites | health 55/69 可用，14 个不可用/异常 |
| Fndepot来源 | `https://upchr.github.io/meow-sources-hub/packs/fndepot/config.all.json` | 200 JSON，39 sites | health 33/39 可用，6 个不可用/异常 |
| 18no | `https://upchr.github.io/meow-sources-hub/packs/18no/config.all.json` | 200 JSON，2 sites | `Jable`（csp_Jable，site jar 200）走 JVM；`hsck`（`hgx:com.zaka.hsck`）是 HGX manifest + inline QuickJS，当前无执行器 |

### 2.1 肥猫单仓详情

`https://xn--z7x900a.net/` 页面中的“空壳接口”卡片提取到的地址：

- `http://肥猫.net` / `http://hello.肥猫.net/`：302/200 跳回同一个门户页 `https://xn--z7x900a.net/`
- `http://hello.肥猫.net/tv`：`https://hello.xn--z7x900a.net/tv` 返回 200 JSON，19,041 B，**43 个 sites**，`spider` 是 `https://img2.gelonghui.com/library/39734-...png;md5;...`（伪装图片的 jar），站点以 `csp_*` 为主，另有 1 个 `./api/drpy2.min.js`
- `http://www.饭太硬.net/tv`：返回 JPEG 图片（18,351 B，`100x100`），不是 JSON
- `http://w.junce.dpdns.org/fm.gif`：返回 GIF 图片（`GIF89a`，约 377KB），不是 JSON
- `https://9877.kstore.space/sun.json`：HTTP 403，`access denied by file access rule`
- `http://我不是.摸鱼儿.cc/`：302 到 `http://xn--ihqu10cn4c.xn--v4q818bf34b.cc:5666/`，返回 HTML 门户页（4,775 B），不是 JSON

结论：`肥猫单仓` 入口地址本身不能直接被 `ApiConfig` 当配置解析；如果要支持该入口，需要增加“门户/多接口发现”或在文档里让用户填实际接口 `https://hello.xn--z7x900a.net/tv`。不要误把 HTML/JPEG/GIF 当配置 JSON。

### 2.2 18no / HGX / spiderJvm

`config.18no.json`：

```json
{
  "spider": "https://upchr.github.io/meow-sources-hub/packs/18no/spider-ext-dex.jar;md5;...",
  "spiderJvm": "https://upchr.github.io/meow-sources-hub/packs/18no/spider-ext.jar;md5;...",
  "hgxSources": "https://upchr.github.io/meow-sources-hub/packs/18no/hgx-sources/"
}
```

- `Jable`：`type 3, api csp_Jable, jar=https://.../spider-ext-dex.jar;md5;...`；jar 200，3,505 B，内部 `classes.dex` 6,268 B；当前 `JvmSpider` 非 Guard 路径理论上能处理 site jar，但需要在真机验证。
- `hsck`：`type 3, api hgx:com.zaka.hsck`；`hgx-sources/index.json` 为 `["com.zaka.hsck.json"]`；manifest 22,306 B，`manifest.runtime = {"kind":"quickjs","entry":"inline"}`，`code` 是 18,680 字节 inline JS；当前 App 完全不识别 `hgx:`，`isSupportedSource()` 会丢弃该源。
- `spiderJvm` 字段当前 `ApiConfig.parseConfigJson` **没有读取**；是否需要用它取决于 18no 的 JVM 兼容路线，另一个 agent 需要明确。

---

## 3. 网址不可达/不可用清单（重点）

> 以下“不可达”分为网络层失败、HTTP 4xx/5xx、TLS/DNS 失败、以及 HTTP 200 但返回空列表/非 JSON。数据来自 hub health（标注 health）或本机 2026-12-22 实测（标注 live）。

### 3.1 fndepot（health 33/39 可用，6 个不可用）

| key | 失败原因（health） |
|---|---|
| 卧龙资源 | `Expecting value: line 1 column 1 (char 0)`，返回非 JSON |
| 卧龙资源2 | 同上 |
| 旺旺短剧 | 同上 |
| 豆瓣资源 | DNS 解析失败 `Name or service not known` |
| 飘零资源 | HTTP 403 Forbidden |
| 魔爪资源 | SSL 证书校验失败 |

### 3.2 lunatv（health 55/69 可用，14 个不可用）

| key | 失败原因（health） |
|---|---|
| api.wwzy.tv | 返回非 JSON |
| bdzy1.com | HTTP 404 |
| dadizy11.com | 返回非 JSON |
| dbzy.tv | No address associated with hostname |
| ffzyapi.com | Remote end closed connection without response |
| lovedan.net | HTTP 404 |
| p2100.net | HTTP 403 |
| semaozy1.com | 返回空列表 |
| souavzyw.com | Name or service not known |
| wolongzyw.com | 返回非 JSON |
| www.maoyanzy.com | HTTP 500 |
| www.xxibaozyw.com | SSL 证书校验失败 |
| wwzy.tv | 返回非 JSON |
| xiangjiaozyw.com | SSL 证书校验失败 |

### 3.3 scripts 的 12 个 CMS（live 2026-12-22 20:0x CST）

| key | 名称 | URI | 结果 |
|---|---|---|---|
| hhzy | 黄河资源 | `https://hhzyapi.com/api.php/provide/vod` | 200 但 15s 内读取不完整（不稳定） |
| app7555 | 555影视 | `https://app7.555618.xyz/api.php/provide/vod` | 200 可用（不同次可能超时） |
| 360zyzz | 360资源 | `https://360zyzz.com/api.php/provide/vod` | 200 可用 |
| builtin_闪电资源 | 闪电资源 | `https://sdzyapi.com/api.php/provide/vod` | 200 可用 |
| builtin_光速资源 | 光速资源 | `https://api.guangsuapi.com/api.php/provide/vod` | 200 可用（偶发超时） |
| jszy | 极速资源 | `https://jszyapi.com/api.php/provide/vod` | 连接超时 |
| dyttzy | 电影天堂 | `http://caiji.dyttzyapi.com/api.php/provide/vod` | 连接超时 |
| donw | DONW影视 | `https://in.donw.work/api.php/provide/vod` | TLS `tlsv1 unrecognized name` |
| qijicms | 奇迹影视 | `http://v12-1-hulucms.nmgzxrl.com/api.php/provide/vod` | HTTP 404（HTML） |
| builtin_量子资源 | 量子资源 | `https://cj.lziapi.com/api.php/provide/vod` | 连接超时 |
| builtin_多多资源 | 多多资源 | `https://tv.yydsys.top/api.php/provide/vod` | HTTP 520 |
| builtin_至臻影视 | 至臻影视 | `http://www.miqk.cc/api.php/provide/vod` | DNS 解析失败 |

> 说明：`app7555`/`光速`/`hhzy` 在本机多次探测有波动；实际线上以 App 内全源检测为准。`jszy` 等可能只是当前网络出口不可达，不一定是站点永久关闭。

### 3.4 park（health 49/85 usable，36 个空列表）

以下 36 个由 hub health 标记 `空列表`（有 URL/脚本但当前无片单），但不是全部 App 可调用：**85 个全部因 `park:` 协议缺失不可用**：

```text
asmrgay asmrmoon av123 book18 canovel cycg danbooru ehentai fanbox fyptt
galgamex gelbooru hanime1 hentaiasmr hentaihaven itchio iwara ixxx jable jm
literotica literotica_audio missav pica pornpics reddit risu_realm rouvideo
rouvideo-drama rule34video spankbang supjav telegram tikporn tubesafari x
```

其余 49 个 health 可用，但 App 同样无法加载，直到实现 Park 协议。

### 3.5 aiwex / 18no / 文件型资源

- `aiwex`：97 个站点均走 `csp_*Guard` 的 JVM 路线，不按 URL 逐个探测；共享 `spider.jar` 200，97 个来源对应 85 个唯一类，payload `classes.dex` 中 85/85 类存在；`aiwex` 的 8 个 `ext` URL 全部 200（包括豆瓣筛选文件 `https://cdn.waimaimingtang.com/file/images/bwc/20260414181247-ae51abfbfe.txt`）。
- `18no`：`Jable` site jar 200；`com.zaka.hsck.json` 200。
- `scripts`：110 个 `.py` URL 全部 HTTP 200；14 个 `.js` URL 全部 HTTP 200。

---

## 4. 解析能力缺口（按优先级）

### P0-1 `scripts`：110 个 Python 源完全不可见

- `scripts` 136 个源中 110 个是 `type: 3` + `api: https://.../packs/scripts/py/*.py`。
- `ApiConfig.isSupportedSource()`（`entry/src/main/ets/api/ApiConfig.ets:328`）显式拒绝：
  ```ts
  if (/^\.\/py\/|^\.\.\/py\/|\.py(\?|$)/i.test(api)) return false;
  ```
- `README.md` 明确写“Python spider ❌ 不支持：无 Python 执行器”。
- 影响：`scripts` pack 80.9% 的源被静默过滤；用户导入该 pack 后看不到这些源。
- 需要：按之前评估路线嵌入 CPython OHOS（或至少在设置/源诊断里列出“110 个 Python 源不支持，未导入”，避免静默丢失）。

### P0-2 `park`：85 个 Park 协议源完全不可见

- 85 个源均为 `type 3, api: park:<key>`，见 `config.park.json`。
- 对应脚本是 `Park.register({...})` / `Park.createVoiceArchive(...)` 格式（示例 `park-sources/asmrgay.js`），**不是** QuickJS 标准 TVBox Spider，也不是 drpy 规则；需要 Park 运行时 API/桥接层。
- `ApiConfig.isSupportedSource()` 对 `park:` 没有任何分支，返回 false → 全部丢弃。
- `config.park.json` 的 `parkSources` 值指向：
  ```text
  https://raw.githubusercontent.com/upchr/meow-sources-hub/main/docs/packs/park/park-sources
  ```
  该 URL 404；实际可用的 GitHub Pages 索引是：
  ```text
  https://upchr.github.io/meow-sources-hub/packs/park/park-sources/index.json
  ```
  实现时需要优先用 GitHub Pages index，并注意 85 个脚本已按 sha256 校验。
- Hub health 49/85 可用，修复后可覆盖约 49 个；需实现 `Park.*` API shim、脚本加载、分类/播放映射。

### P0-3 `18no`：HGX 协议 + `spiderJvm` 字段不支持

- `hsck` 使用 `api: hgx:com.zaka.hsck`，`hgxSources`：
  ```text
  https://upchr.github.io/meow-sources-hub/packs/18no/hgx-sources/
  ```
  index 返回 `["com.zaka.hsck.json"]`；manifest 22,306 B，`code` 18,680 字节 inline JS，`runtime.kind=quickjs`。
- 当前 `ApiConfig` 不读 `hgxSources`，`isSupportedSource` 不认 `hgx:`，源被静默丢弃。
- `spiderJvm` 字段也未读取（`config.18no.json` 有 `spiderJvm`）；需要确认 Jable/HSK 需要用 `spiderJvm` 还是 site jar。
- 可复用现有 QuickJS，但需要 HGX manifest 解析 + 运行时 API adapter；先只支持 `manifest.runtime.entry == inline` 的 `quickjs` 情况。

### P0-4 JVM `homeContent(false)` 导致 `aiwex` 97 源无筛选

- `SourceViewModel`/`ApiConfig` 调 `spider.homeContent(true)`；
- `entry/src/main/ets/api/JvmSpider.ets:564` 丢弃 `filter`；
- `tools/jvm-host/src/SpiderRunner.java:315` 固定 `m.invoke(spider, false)`；
- `NewDouBan.homeContent(boolean bl)` 只有 `bl=true` 才拉取 `ext` 中的 filters；
- 结果：`Douban` 等源的筛选配置丢失，前端不显示筛选入口。
- 修复：`SpiderRunner.java` 的 `case "home"` 改为 `m.invoke(spider, true)`；`JvmSpider.homeContent(filter)` 透传 `filter`；重新编译 `tools/jvm-host` 宿主类和 HAP。
- 注意：`aiwex` 共 97 条 / 85 个唯一 `csp_*Guard` 类，类都存在，但 README 记录历史 JVM Guard 覆盖约 63/85；需真机/全源检测确认实际可用率。

### P1-1 配置元数据字段缺失

当前 `parseConfigJson()` 只读取 `spider`、`sites`、`lives`、`parses` 等，未处理：

- `spiderJvm`
- `parkSources`
- `hgxSources`
- `hgx:...` / `park:...` 源的 `api` 分发

建议扩展 `SourceBean`/`ApiConfig` 或新增 `SourcePackMeta`，否则 HGX/Park 实现后仍拿不到脚本入口。

### P1-2 不支持源被静默丢弃

`ApiConfig.isSupportedSource()`（`ApiConfig.ets:325-341`）在解析配置时就过滤不支持类型；用户看不到“本配置有 110 个 Python、85 个 Park、1 个 HGX 被跳过”。

建议：
- `getSource()`/配置加载时记录 `unsupported` 统计（key/name/type/api/reason）；
- 设置页/源检测弹窗提示“已跳过 N 个不支持源”，并保留原始配置可导出/诊断；
- 不要把不支持的源继续塞进主页造成空源，但也不要静默消失。

### P1-3 `scripts` 14 个 JS 需要回归验证

- 14 个 JS 均为 `type 3`、`api` 指向 `packs/scripts/js/*.js`，样本 `jumi.js` 使用：
  - `var spider = { __jsEvalReturn: function(){...} }`
  - `req(url, { method, headers })` / `print(...)`
- `QuickJsEngine.ets:180` 已有 `__jsEvalReturn` 分支，`JsSpider` 也有普通 JS 路径；理论支持，但当前没有针对这 14 个源的回归测试。需要验证 `req` 返回值/状态码、`playerContent` 参数顺序、ESM import 等。

### P1-4 `aiwex` Guard 运行覆盖与 `ext` 配置

- `aiwex` 97 个 `csp_*Guard` 都依赖全局 `spider.jar`；已确认 85/85 个 payload 类存在，且 8 个 `ext` URL 200。
- 但 `README.md` 记录 Guard JVM 路线历史约 63/85 类能出真实片单；需要：
  - 逐个检测 97 个站点（或唯一类 85 个）`homeContent` 是否成功；
  - 记录 `guardWarmup` 成功/失败、`JvmSpider` 是否回退、以及 `NewDouBan` filter 修复后的结果；
  - 把“类存在”与“实际可运行”分开报告。

### P1-5 源可用性/健康检查缺口

- Hub 的 `health.json` 只覆盖 `fndepot/lunatv/park`，未覆盖 `scripts/aiwex/18no`。
- 当前 App 没有内置统一的“导入前 URL/DNS/TLS/JSON 扫描”报告；全源检测只会在点击后逐个报错。
- 建议做预检并分类：
  - `DNS_FAIL` / `TLS_FAIL` / `TIMEOUT` / `HTTP_4XX_5XX`
  - `INVALID_JSON` / `EMPTY_LIST`
  - `PROTOCOL_UNSUPPORTED`（py/park/hgx）
  - `OK`
- 对 `scripts` CMS 这类本机探测不稳定的源，不要一次超时就永久标记死亡，使用 Hub health/多次重试或可配置超时。

### P2-1 肥猫入口兼容

- `肥猫单仓` hub 入口是门户 HTML；需要检测 `text/html` 而不是 JSON，提示用户使用具体接口（例如 `https://hello.xn--z7x900a.net/tv`），或解析页面卡片提取接口地址（不建议默认自动抓取）。
- `肥猫多仓` 当前 401 `domain name is invalid`，先记录为不可达，不要当有效配置导入。
- `http://www.饭太硬.net/tv` 返回 JPEG、`fm.gif` 返回 GIF、`sun.json` 403，均不是可直接解析的配置，遇到二进制/图片响应应明确报错。

---

## 5. 给下一个 Agent 的任务清单（建议按顺序）

1. **T1（小，先做）JVM filter 修复**
   - 修改 `tools/jvm-host/src/SpiderRunner.java` `case "home"`：`m.invoke(spider, true)`；
   - 修改 `entry/src/main/ets/api/JvmSpider.ets` `homeContent(filter)` 透传 `filter`（至少不要在桥接层丢弃）；
   - 用 JDK17 重编译宿主类（参考 `tools/jvm-host/build-host.sh`），确认 `entry/src/main/resources/resfile/jvm-host/SpiderRunner.class` 更新；
   - 验证：导入 `https://upchr.github.io/meow-sources-hub/packs/aiwex/config.all.json` 后，`Douban` 源 `homeContent` 返回包含 `hot_gaia`/`tv_hot` 的 `filters`，UI 出现筛选箭头/面板；回归 `jin`/其他 JVM 源不因 `filter=true` 变慢或报错。

2. **T2（小）不支持源显式统计 + 配置字段兼容**
   - `ApiConfig.parseConfigJson()` 保存 `spiderJvm`、`parkSources`、`hgxSources`；
   - 新增 `unsupportedSources` 统计/诊断（至少 py/park/hgx）；
   - 不改源配置；确保 UI 能看到“已跳过 N 个不支持的源”，而不是静默消失。

3. **T3（中）18no / HGX 支持**
   - 解析 `hgxSources` index -> manifest JSON -> `manifest`、`code`、`runtime.kind=quickjs`；
   - 在 QuickJS 中注入 HGX 运行时 API（按 manifest `capabilities/catalog/network` 约定）；
   - 验证 `com.zaka.hsck` 能 home/search/detail/play；验证 `Jable` `csp_Jable` 的 site jar 转换与 JVM 调用。
   - 先读取 `https://upchr.github.io/meow-sources-hub/packs/18no/hgx-sources/com.zaka.hsck.json` 作为夹具。

4. **T4（大）Park 协议支持**
   - 从 `https://upchr.github.io/meow-sources-hub/packs/park/park-sources/index.json` 读取 85 个脚本；
   - 实现 `park:` 源分发 + `Park.register` / `Park.createVoiceArchive` 等 API shim；
   - 注意 `config.park.json` 的 `parkSources` 字段当前指向 raw 404，不要照抄，使用 GitHub Pages 路径；
   - 用 health 的 49 个可用 key 做首批验收，36 个空列表源可作失败回退测试。

5. **T5（大，可独立立项）Python 源支持**
   - `scripts` 110 个 `.py` 源；当前 `ApiConfig.isSupportedSource` 直接拒绝；
   - 参考此前评估：CPython OHOS 嵌入 + `base.spider` 兼容 + requests/urllib/Crypto/bs4/pyquery 依赖；
   - 先做 PoC 用 `javdb.py`/`missav.py` 两个源；在支持前至少让 T2 显示 unsupported 数量。

6. **T6（中）健康检查与文档/夹具**
   - 在测试资源中固定本次 6 个 `config.all.json` 快照或 fetch mock（避免依赖 GitHub Pages 变化）；
   - 增加 `scripts` 14 个 JS 的 `__jsEvalReturn`/`req` 回归；
   - 生成源状态报告，区分 `URL_FAIL`、`INVALID_JSON`、`EMPTY_LIST`、`PROTOCOL_UNSUPPORTED`。

---

## 6. 验收检查建议

- 导入 `aiwex`：`Douban` 源有 filters；`home` 不报 `homeContent` 错误；97 个 csp 源可检测到（失败原因能显示）。
- 导入 `18no`：Jable 能调用；hsck 能显示 home/category/detail/play，或明确显示 `HGX_UNSUPPORTED` 而不是静默消失。
- 导入 `park`：至少 1 个 health 可用源（如 `asmrhoney`）完成 home/category/detail/play。
- 导入 `scripts`：14 个 JS 全部分发；110 个 Python 在未实现前显示“已跳过 110 个 Python 源”；12 个 CMS 中不可达源能显示具体原因。
- 导入 `fndepot`/`lunatv`：正常 HTTP CMS 可请求；health 标 bad 的源不应导致整个配置加载失败。
- 导入 `肥猫单仓`：HTML 入口给出明确提示，不尝试当 JSON；`肥猫多仓` 401 给出网络/配置错误而非崩溃。
- 任意配置解析后，源总数 = 支持源 + unsupported 统计，且不静默丢源。

---

## 7. 附：本次分析产物

- 逐源 TSV：`docs/meow-sources-hub-sites-2026-12-22.tsv`
  - 列：`pack / key / name / type / api / probe_status / probe_detail / app_support / gap`
  - 共 428 行（不含肥猫门户页/多仓入口，因为无 sites 数组）
- 原始快照（本次临时目录，供复现阶段参考）：
  - `/tmp/meow-sources/config.{scripts,aiwex,park,lunatv,fndepot,18no}.json`
  - `/tmp/meow-sources/vod.json`
  - `/tmp/meow-sources/health.json`
  - `/tmp/meow-sources/scripts-cms-probe.json`
  - `/tmp/aiwex-spider/payload/classes.dex`（aiwex `spider.jar` 解密后的 payload）
- 相关代码位置：
  - `entry/src/main/ets/api/ApiConfig.ets:298` `isUsableSource`
  - `entry/src/main/ets/api/ApiConfig.ets:325` `isSupportedSource`
  - `entry/src/main/ets/api/JvmSpider.ets:564` `homeContent`
  - `tools/jvm-host/src/SpiderRunner.java:311-316` `home` 分支
  - `entry/src/main/ets/api/JsSpider.ets:119` drpy 判定 / `ensureLoaded`
  - `entry/src/main/ets/api/QuickJsEngine.ets:180` `__jsEvalReturn`
