# TVBox csp_*Guard 源地址分析路径研究报告（2026-12-14）

## 1. 问题背景

订阅里的 `csp_XxxGuard` 类源（如 `csp_AiNewHuaJuanGuard`）不是 HTTP CMS 地址，
api 字段只是**类名**。TVBox 原版靠 JAR + JVM(ART) 加载 classes.dex 执行 spider 拿数据。
鸿蒙 NEXT 无 JVM，dexvm 自研引擎走了一遍完整 shim 路线后确认：可跑通引擎，但
Guard 框架的数据源在外部文件（siteconfig），缺数据源则 homeContent 返回 `{}`。
于是主路线改为「规则路线」——不执行字节码，静态/动态分析 jar 生成数据规则。

## 2. 分发入口（ApiConfig.getSpider，ApiConfig.ets:1033）

按 api 形态依次判定：

| 判定 | 分支 | Spider |
|---|---|---|
| type=4 且 http(s) | T4 后端 | T4Spider |
| `isXbpqApi`（csp_XBPQ，ext 明文中文规则 JSON）| 无 jar | XbpqSpider |
| `csp_` 且 `hasGuardRule` | **规则路线（主）** | GuardRuleSpider |
| `csp_` 且 jar.length>0 | jar 即 zip 容器，解 JS | CspSpider |
| `.js` / `.js?` | JS 脚本 | JsSpider |
| type=2 | JSON 扩展 CMS | T2Spider |
| 其余（无 jar csp_ / 非 js spider）| CMS 兼容 | Spider（空壳）|

关键点：`csp_*Guard` 必须排在 CspSpider 之前——Guard 的 jar 是**加密 payload**，
不是普通 JS 容器，执行不了也不必执行。

## 3. 规则自动生成闭环（GuardAutoRule.ets:1-23）

```
jar URL
  ↓ httpGetBytes 下载
jar（标准 zip）
  ↓ zlib 解压
assets/wexshinidie.guard（加密）
  ↓ WexDecrypt（256 字节 S-box 单字节替换，已逆出并两次真机 dump 验证固定）
payload zip（config.db，等长）
  ↓ zlib 解压
classes.dex（约 2.18MB / 1206 类，含全部 spider 实现）
  ↓ DexStrings（const-string 抽取 + 按类归属）
每个 spider 类的候选 CSS 选择器 + 站点域名
  ↓ RuleProbe（对真实站点 HTML 跑 querySelectorAll 统计命中）
字段映射（列表项/标题/封面/备注/id）
  ↓
GuardRule[] → 运行时注册 → GuardRuleSpider 直接可用
全程 App 进程内完成，不启动外部服务。
```

## 4. 三层核心技术

### 4.1 WexDecrypt（utils/WexDecrypt.ets）
- 密文 = 明文经 **256 字节双射置换 S-box**（非流密码/AES），等长。
- S-box 是位重排（如 0xaf↔0x2f 翻转 bit7），so 内/运行内存都不存在，
  运行时生成即弃；两次独立 dump 明文 sha256 一致 ⇒ 固定，已硬编码。
- 解法：`plain = SBOX[cipher]` 逐字节替换，得到 ZIP 魔数 `PK\x03\x04` 校验。
- 明文 ZIP 内容：classes.dex + libwex_v7.so / v8.so + META-INF/MANIFEST.MF。

### 4.2 DexStrings（utils/DexStrings.ets）
纯 ArkTS 解析 DEX，不执行字节码。按 header 偏移读：
- 0x38/0x3C string_ids_size/off
- 0x40/0x44 type_ids_size/off
- 0x58/0x5C method_ids_size/off
- 0x60/0x64 class_defs_size/off
把每个 spider 类（Lcom/github/catvod/spider/Xxx;）引用的字符串捞出来，
推断站点域名、URL 模板、CSS 选择器候选。站点换域名/改版时重新下载 jar→解密→抽取即可。

### 4.3 RuleProbe（api/RuleProbe.ets）
对每个候选选择器跑 `querySelectorAll`，统计 count / 含 <a> / 含 img / 取到真封面 / 文本，
据此定字段映射。四个实测坑：
1. 条目自身可能就是 `<a href>`（MacCMS 常见）→ 不能只找后代 `<a>`
2. 导航栏也有链接文本会盖过列表 → 必须要求「有图」
3. 列表前常放隐藏/模板节点 → 均匀采样而非只取前 N
4. 备注比标题长，"取最长文本"选错 → 关键词区分

## 5. 与 dexvm 路线的对比

| 维度 | dexvm 通用引擎 | 规则路线（当前主）|
|---|---|---|
| 原理 | 自研 JVM 执行 classes.dex | 不执行字节码，抽字符串+探站点 |
| 成果 | 引擎全链路通（TypeToken/Gson/JSoup 全 shim），85 源 z0.q 28→0 | 自动生成 GuardRule，站点换域名自动更新 |
| 卡点 | siteconfig 外部文件缺失（AES key 派生疑依赖真机）；4 源子进程 wait 挂起 | 选择器需对真实站点验证；改版需重跑 |
| 定位 | 诊断/实验入口 | 唯一稳定默认 |

## 6. 结论

TVBox 拿这类源的分析路径核心是：**不跟 JAR/JVM 死磕，而是把 Guard 的抓取逻辑
"逆向成数据规则"**——jar 解出的 classes.dex 里 const-string 就是规则金矿
（域名/URL/选择器），配合 S-box 解密 + 站点实测验证，就能在不执行字节码的
鸿蒙侧复现 spider 能力。dexvm 的价值在于验证"数据确实在 dex 里"并辅助定位
加密/结构化细节，但落地靠规则路线。
