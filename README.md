# 鸿视 (TvBoxHarmony)

面向 HarmonyOS NEXT 的原生视频聚合播放应用，ArkTS / ArkUI 编写，支持手机、平板与 2in1 设备。

> 桌面显示名「鸿视」，包名 `com.wyf.tvbox`，仓库名 `TvBoxHarmony`，指的是同一个项目。

## 这个仓库和上游的关系

基线是 [yuppiesnotzhuhao/TvBoxHarmony](https://github.com/yuppiesnotzhuhao/TvBoxHarmony) 的 `3914aae`。
之后 **70 个提交**全部是 Spider 引擎层的重写，加上按 HarmonyOS 7 规范做的 UI 整改。

一句话概括：**上游只能跑 JSON / XML / JS 三类源；这个版本补上了 TVBox 生态里最难跑的两类 —— Java 字节码源（`jar`）和加密 Guard 源（`csp_*Guard`），并把手写 JS 引擎换成了编译进 HAP 的 native QuickJS。**

改动规模：

| 项 | 上游 | 现在 |
|---|---|---|
| `.ets` 文件数 | 62 | 80 |
| `.ets` 代码行数 | 18,552 | 24,127 |
| 新建 Rust 源码 | — | 191 个 `.rs` 文件 |

---

## 相对上游增加了什么

### 1. Spider 引擎从 3 种扩到 7 种

| 引擎 | 上游 | 现在 | 实现位置 |
|---|---|---|---|
| JSON 源（type 0） | ✅ | ✅ | `T0Spider` / `JsonParser` |
| XML 源（type 1） | ✅ | ✅ | `T1Spider` / `XmlParser` |
| JS 源（type 3） | WebView | ✅ **native QuickJS** | `QuickJsEngine.ets` |
| **type 2 / type 4** | ❌ | ✅ **新增** | `T2Spider.ets` / `T4Spider.ets` |
| **`jar` Java 字节码源** | ❌ | ✅ **新增** | `DexVmEngine.ets` + `CspSpider.ets` |
| **`csp_*XBPQ` 规则源** | ❌ | ✅ **新增** | `XbpqRule.ets` / `XbpqSpider.ets` |
| **`csp_*Guard` 加密源** | ❌ | ✅ **新增** | `GuardRule.ets` / `GuardRuleSpider.ets` |

### 2. 把 JVM 搬进了 HAP —— dexvm

为了让 `jar` 类型的源能跑，fork 了 [dexvm](https://github.com/tachibana-shin/dexvm)（Rust 写的 Dalvik 虚拟机）并做了以下事情：

- **交叉编译到鸿蒙 aarch64**，以 `.so` 形式随 HAP 分发
- **NAPI 接入 ArkTS**，`loadDex` / `call` / `destroy` 全链路打通，ArkTS 侧入口是 `DexVmEngine.ets`
- **补了约 145 个宿主类、414 条 native 方法**，覆盖 JDK 基础类、okhttp、SSL、SQLite、Gson 等
- 实测结果：
  - 真实 CatVodSpider jar **10/15 类可实例化**
  - **TVBox 协议的 4 个方法全部执行通过**
  - `pg.jar` **73 个类全部可跑**

Rust 侧还修了几个 dexvm 内核问题：

| 问题 | 影响 |
|---|---|
| `NewInstance` 用 `JValue::Null` 填所有字段 | 基本类型字段全被读成 Null，jsoup 的 `pos` / `len` / `eof` 全失效 |
| **`InstanceOf` 的 `type_idx` 被 `& 0xff` 截断** | `instance-of` 的操作数是 16 位，只取低 8 位会让所有 `type_idx > 255` 的判定指向错误的类 |
| `IGet` / `IPut` 对 auto_stub 字段直接抛异常 | 卡在业务代码并不依赖的字段上 |

### 3. 用 Rust 重写了 jsoup

payload 里的 jsoup 被混淆后整个内联在 `merge.*` 包里，跑在 VM 里时单次 `homeContent` 里 `CharacterReader` 被调用 **36,152 次**。

静态扫完 86 个 spider 类后确认实际只用到 **12 个 API**（`select` 116 次、`selectFirst` 116 次、`attr` 83 次、`html` 82 次、`text` 26 次等），于是用 `scraper`（html5ever）在宿主侧重写了这一层，源码在 `scripts/dexvm-poc/src/jsoup_shims.rs`。

效果：`QueryParser` / `TokenQueue` / `CharacterReader` 的 VM 调用全部消失。

### 4. 补上 Android 基础能力

`csp_*` 系列源几乎都会调 `InitOrigin.context().getSharedPreferences(...)`。原 dexvm 这条路全返回 null，调用方立刻 NPE。补的东西：

- **`SharedPreferences` 内存实现**（`getString` / `getInt` / `getBoolean` / `getLong` / `edit` / `putXxx` / `apply` / `commit`）
- **`Context` 子对象**：`getContentResolver` / `getApplicationContext` / `getResources` / `getAssets` / `getMainLooper`
- **`Settings$Secure` / `$System` / `$Global`** 的 `getString` / `getInt`
- **绕开 `InitOrigin.init()` 里的 native `.so` 加载器**（`com.wexfnw.libso.LoadNiMa`），改用直接覆盖 `context()` 的方式

### 5. Guard 源：鸿蒙侧自解密 + 规则自生成

`csp_*Guard` 这类源的 jar 是加密的（伪装成 `.jpg` 下载，`wexshinidie.guard` 是单字节 S-box 替换的完整 dex）。这条链全部在 App 内完成，**不需要外部服务，也不需要 ART**：

```
加密 jar (1MB, 伪装 .jpg)
  → WexDecrypt（256 字节 S-Box 单字节还原）
  → 解出 wexshinidie.guard（1MB）→ 2MB dex（035 格式，1206 类）
  → DexStrings 抽字符串（含父类继承）
  → RuleProbe 探测真实站点
  → 生成 GuardRule → 持久化 → 运行时规则表
```

换站能自愈：jar 变了会重新抽字符串、重新探测、重新生成规则，不依赖预制。

相关源码：`WexDecrypt.ets`、`DexStrings.ets`、`RuleProbe.ets`、`GuardAutoRule.ets`、`GuardRule.ets`、`GuardRuleSpider.ets`。

逆向结论和可复现脚本在 `scripts/wexguard_reverse/`。

### 6. 其他引擎

- **native QuickJS 替换 WebView 引擎**：JS 源不再依赖 WebView，启动快、无白屏，`QuickJsEngine.ets`
- **drpy2 引擎**：内置引擎库本地优先、网络兜底，真实豆瓣源端到端跑通 30 条数据
- **C++ HTTP 层补全 HTTPS**：mbedtls 同步 TLS

### 7. UI 按 HarmonyOS 7 规范重做

- 品牌从「微影视」改为「鸿视」，包名 `com.wyf.tvbox`，版本 `0.1.0`
- 底部导航重构（去搜索、加主页），推荐独立成页
- 设置页改 4 个 tab
- 图标重新设计，应用内符号统一走 HarmonyOS Symbol
- 影音娱乐类首页视觉按 HarmonyOS 7 规范重构

### 8. 可诊断性和性能

- **全源解析状态面板**：每个源的结果和错误直接显示，不用猜哪条挂了
- **解析失败可视化**：`ParseDiagnostic.ets`
- 全源检测改 **8 并发**，完成一个立即更新 UI
- 引擎/站点脚本按 URL 内存缓存
- 源检测后释放 JS 上下文
- 异步 HTTP 并发与 TTL 治理
- 构建产物迁到 `/vol2`，项目目录从 1.8G 降到 105M

---

## 当前状态（实测数据，不修饰）

| 源类型 | 状态 |
|---|---|
| JSON / XML / JS / type2 / type4 | ✅ 可用 |
| `jar` 源（CatVodSpider） | ✅ TVBox 协议 4 方法通过，`pg.jar` 73 类可跑 |
| `csp_*XBPQ` 规则源 | ✅ 可用 |
| **`csp_*Guard`（规则驱动）** | ⚠️ **98 个源中约 8–10 个可稳定出数据** |
| **`csp_*Guard`（dexvm 真执行）** | 🔬 **86 个源中 2 个能返回结构，仍未拿到真实片单** |

`csp_*Guard` 那 98 个源共用一个 jar、一个 2MB dex、86 个 spider 类。规则驱动的路径已经能跑通一部分；dexvm 真执行这条路径还在探测中，卡点在于外部依赖面：

- dex 静态引用了 **528 个未定义的类**，其中 `java.util` 87 + `java.lang` 85 ≈ 276 个 JDK 类是大头
- dexvm 是纯 Rust 实现，没有 boot classpath，这 276 个类只能逐个手写 shim。宿主 shim 目前注册了 414 条（JDK 246 / Android 89 / okhttp 61 / jsoup 18），但覆盖的仍是调用最频繁的那部分，不是全量
- 另有 11 个源直接 `new OkHttpClient()`，不走可以替换的内联包装层

这部分结论和详细数据记录在 `docs/newwex-route-analysis-2026-12-06.md`。

---

## 目录结构

```
entry/src/main/ets/
  api/            数据源解析与播放接口
    DexVmEngine.ets      dexvm 的 ArkTS 入口
    QuickJsEngine.ets    native QuickJS 引擎
    DrpyEngine.ets       drpy2 引擎
    CspSpider.ets        jar 源执行
    GuardRule*.ets       Guard 源规则生成与执行
    Xbpq*.ets            XBPQ 规则引擎
    RuleProbe.ets        站点探测
  components/     通用 UI 组件（弹幕、字幕、图片等）
  data/           本地数据库（收藏、历史等）
  model/          数据模型
  pages/          页面（首页、播放、直播、搜索、设置等）
  util/           工具方法
  utils/          设计系统、偏好存储、导航等
  viewmodel/      业务视图模型

scripts/
  dexvm-poc/      Rust dexvm fork + 宿主 shim + 诊断工具
  wexguard_reverse/  wexguard.so 逆向结论与解密脚本
  parse-tests/    解析器回归测试
  guard_tests/    Guard 规则测试
  gen_guard_rules.py
```

## 编译

- DevEco Studio 6.0 以上
- HarmonyOS SDK API 26
- 打开工程根目录，同步依赖后 `Build → Build Hap(s)/APP(s)`

命令行：

```bash
bash /vol2/1000/DevEco/scripts/build.sh
```

产物在 `/vol2/1000/DevEco/hap/`，文件名带包名、版本号和编译时间。

### 签名

仓库里不含个人证书。直接构建会报签名错误，需要先配置：

**方式一：自动签名（测试用）** — `File → Project Structure → Signing Configs` → 勾选 `Automatically generate signature`

**方式二：手动签名（发布用）** — 准备自己的 `.p12` / `.cer` / `.p7b`，填别名和密码

> 签名密码、私钥、证书、Profile 文件不要提交到 Git。

### Rust 部分（可选）

`scripts/dexvm-poc` 是独立的 Rust 工程，只在需要修改 dexvm 或宿主 shim 时才编译：

```bash
cd scripts/dexvm-poc
source ~/.cargo/env
cargo build --release --bin spidertest
```

## 订阅地址

在「设置 → 数据源 → 配置地址」里填订阅 JSON 地址加载源。首页展示第一个可用源的分类和推荐内容，可在设置里切换默认源。

## 说明

- 本应用不内置任何视频源，全部内容来自用户自行填写的第三方订阅地址。
- 请遵守当地法律法规与订阅源的服务条款。
- 播放遇到问题时可在「设置 → 关于」里看版本信息，并按需向源提供方反馈。

## License

本项目采用 [Apache License 2.0](LICENSE)，基于 [yuppiesnotzhuhao/TvBoxHarmony](https://github.com/yuppiesnotzhuhao/TvBoxHarmony)（Apache-2.0，基线 `3914aae`）。

内置 / 随包的第三方组件及其许可：

| 组件 | 许可 | 版权 |
|---|---|---|
| dexvm（tachibana-shin/dexvm，fork 修改） | Apache-2.0 | © tachibana-shin |
| QuickJS（quickjs-ng） | MIT | © Fabrice Bellard 等 |
| mbedTLS 3.6.4 | Apache-2.0 | © Arm Limited |
| OpenJDK JRE | GPL-2.0 + Classpath Exception | © Oracle / OpenJDK 贡献者 |
| dexlib2（dex-translator/reader/ir） | Apache-2.0 | © Google / smali |
| ASM 9.5 | BSD-3-Clause | © OW2 |
| OkHttp / Okio / Gson / Picasso | Apache-2.0 | © Square, Inc. / Google |
| Kotlin stdlib | Apache-2.0 | © JetBrains |
| JSON-java | JSON License | © JSON.org |
| Protobuf / Brotli / SLF4J / PersistentCookieJar | BSD-3-Clause / MIT / MIT / Apache-2.0 | © Google / QOS.ch / Francisco Montiel |
| drpy / drpy2 及随附 JS 库（cheerio、crypto-js 等） | LGPL-3.0 / MIT | © hjdhnx 等 |
| jsoup 接口（Rust 重写） | MIT | © Jonathan Hedley |

完整的第三方许可清单、文件位置与说明见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)，
也可在应用内「设置 → 关于 → 版权与许可」查看。
