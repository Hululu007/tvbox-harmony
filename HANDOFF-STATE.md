# 鸿视（tvbox-harmony）交接状态文档

> **第一件事：读 [HANDOFF-VERIFY.md](HANDOFF-VERIFY.md)，按那里的顺序做真机验收。**
> 本文档只回答「项目到哪一步了」；验收操作、预期、边界都在另一份。

**快照时间：2026-12-21 08:33 CST。** 下面的路径、SHA、设备状态都是此刻本机实测值；
接手后先按 §2 复核环境，不要照搬旧文档。

---

## 1. 速览（诚实口径）

| 项 | 状态 |
|---|---|
| 项目 | 鸿视 `com.wyf.tvbox` v0.8.0（`versionCode=8000000`），ArkTS / HarmonyOS NEXT（API 26） |
| 工程根 | `/vol3/1000/hermes/tvbox-harmony` |
| 当前 HEAD | `3ad5f6b`（已提交 JVM 运行时资产）+ 文档修订；以 `git log -1` 为准 |
| 远端 | `origin/main` 已推送包含 `ceb8abf`、交接文档与 `3ad5f6b` 资产提交（验证见 §10） |
| 最新构建 | 干净克隆 `3ad5f6b` 于 09:09 编译成功（`ohpm install --all` + `hvigorw assembleHap`）；signed HAP 318,498,106 字节，SHA256 `9afd0597...`。设备安装过的 07:58 包为 322,164,060 字节，SHA `e11fa73f...` |
| 设备已装 HAP | `/vol2/1000/DevEco/hap/com.wyf.tvbox-0.8.0-20261221-075844-loading-jit.hap`（SHA `e11fa73f...`） |
| 测试基线 | 8 文件：**48 通过 / 1 失败**；失败为既有 `diagnostic.test.js`（见 §4） |
| 设备证据 | `52ec51e` 常驻共存方案用户已回「正确不闪退了」；**之后 `ab644b1`/`ed769f0`/`ceb8abf` 三笔改动未完成真机确认** |
| 设备状态 | 2026-12-21 08:33 `hdc list targets` = `[Empty]`；设备暂时断开，端口需向用户重新确认 |
| 下一步 | 连设备 → 确认已装最新包 → 按 `HANDOFF-VERIFY.md` 验 JIT、等待遮罩、运行方式标注、切源不闪退 |

**两种证据必须分开**：
- 已有代码/编译/单测证据，只能证明「语法与部分逻辑」。
- 最新三笔提交（首页标注、载入遮罩、JIT 一次性重试）**没有设备验收证据**。
- 用户之前在 `52ec51e` 确认过「正确不闪退了」；`7509cfe`/`d676027` 也确认过 `.js.md5` 猫源能解析、能播放。后续改动沿用这套共存方案，但需复测。

---

## 2. 环境事实（本机实测，命令可照抄）

```bash
cd /vol3/1000/hermes/tvbox-harmony

# 工程身份
grep -n 'bundleName\|versionName\|versionCode' AppScope/app.json5
# bundleName com.wyf.tvbox / versionName 0.8.0 / versionCode 8000000

# HEAD 与远端
git rev-parse HEAD                         # ceb8abf...
git log --oneline -1
git remote -v                              # origin: https://gh-proxy.com/https://github.com/Wyf841015/tvbox-harmony.git
git ls-remote origin refs/heads/main       # 应等于本地 HEAD
```

### 完整编译流程（首次克隆照抄）

```bash
# 1. 克隆源码（或进入已有目录）
git clone https://github.com/Wyf841015/tvbox-harmony.git
cd tvbox-harmony

# 2. 加载本机 HarmonyOS 工具链（JDK21 + ohpm + hvigorw + hdc）
source /vol2/1000/DevEco/scripts/env.sh

# 3. 首次必须安装依赖（oh_modules 不入库；Node 的 libnode.so 126MB 超过 GitHub 单文件限制，
#    ohpm 按 oh-package-lock.json5 从内置镜像重新拉取；postInstall 给 node-runtime 补 phone 声明）
ohpm install --all

# 4. 编译（signingConfig 已配置在 build-profile，直接产出 signed HAP）
PATH=/usr/bin:$PATH timeout 580 hvigorw assembleHap --no-daemon

# 5. 确认产物
ls -lh entry/build/default/outputs/default/entry-default-signed.hap
sha256sum entry/build/default/outputs/default/entry-default-signed.hap
```

**干净克隆验证（2026-12-21 09:09 实测）**：`git clone --no-hardlinks` 到临时目录 →
`ohpm install --all`（7.8s）→ `hvigorw assembleHap --no-daemon`（5m15s，BUILD SUCCESSFUL）→
生成 `entry-default-signed.hap` 318,498,106 字节，SHA256
`9afd05979de3faead5091d57a77e15a45330258adaf0deb69f09584378d438c7`。

构建成功标志：输出 `BUILD SUCCESSFUL`。干净克隆（`3ad5f6b`）实测产物：
- `entry/build/default/outputs/default/entry-default-signed.hap`：318,498,106 字节，SHA256 `9afd05979de3faead5091d57a77e15a45330258adaf0deb69f09584378d438c7`
- `entry/build/default/outputs/default/entry-default-unsigned.hap`：313,773,831 字节，SHA256 `7e2ec4d7d97263cc81a028becdd043eb12a8c3b2b19e216582fb32a86eb90bf7`
- 设备上 07:58 安装的旧构建为 322,164,060 字节、SHA256 `e11fa73f...`；源码相同但构建缓存/中间产物不同导致体积差异，以当前干净克隆为准。

JVM 运行时资产已随仓库提交（之前被 .gitignore 排除，会导致干净克隆编译缺 `-ljvm`、
运行缺 `jre`/`jvm-host`）：
- `entry/libs/arm64-v8a/jre/`（107MB，含 `libjvm.so`、`lib/modules` 等）
- `entry/src/main/resources/resfile/jvm-host/`（17MB，含 `SpiderRunner.class` 和 jar）

### 打包依赖清单（每一项都已明确来源/是否需要重建）

| 打包内容 | 仓库位置 / 获取方式 | 是否入库 | 来源与重建方式 |
|---|---|---|---|
| Node.js 运行时（`libnode.so`、`libc++_shared.so`） | ohpm `@fellow99/node-runtime 24.2.0` → `oh_modules` → HAP `libs/` | ❌ 不入库（`libnode.so` 126MB 超 GitHub 单文件限制） | `oh-package-lock.json5` 锁定；`ohpm install --all` 自动拉取；`postInstall` 运行 `scripts/patch-node-device-types.js` 补 phone 声明 |
| mpv 播放器（`libmpv.so`、`libmpv_wrapper.so` 等） | ohpm `@mpv-ohos/mpv-arkts 1.0.0` | ❌ 不入库（随 ohpm 依赖） | `entry/oh-package-lock.json5` 锁定；`ohpm install --all` 拉取 |
| JVM 运行时（OpenJDK17 aarch64/musl，含 `libjvm.so`、`lib/modules`） | `entry/libs/arm64-v8a/jre/`（107MB） | ✅ 已入库 | `tools/jvm-host/README.md`：ohos JDK17 zip 下载地址 + SHA256；解压复制到 `jre/` |
| JVM host（`SpiderRunner.class`、`jvm-host/lib/*.jar`、amns shim） | `entry/src/main/resources/resfile/jvm-host/`（17MB） | ✅ 已入库 | 源码 `tools/jvm-host/src*`；`bash tools/jvm-host/build-host.sh`（默认 JDK17 `/usr/lib/jvm/java-17-openjdk-amd64`，可用 `JH=` 覆盖）；Java dex2jar 2.4 已打补丁，补丁脚本 `tools/jvm-host/dex2jar-patch/apply.sh` |
| Go dex2jar（`libgo_dex2jar.so`，纯 Go `classes.dex → jar`） | `entry/libs/arm64-v8a/libgo_dex2jar.so`（6.7MB） | ✅ 已入库 | 复用桥接壳在 `tools/go-dex2jar/`（`main.go`/`go.mod`/`go.sum`/`build.sh`/`ohos-cc.sh`）；依赖 `javajive` v1.4.1（commit `cda6154…`）+ `ohos_golang_go` go1.26.7；`bash tools/go-dex2jar/build.sh` 已验证可重建；当前二进制由仓库外 `/vol2/1000/DevEco/tools/javajive` 编译 |
| dexvm 原生桥（`libdexvm_bridge.so`） | `entry/src/main/cpp/third_party/dexvm/lib/arm64-v8a/` | ✅ 已入库 | Rust 源码 `scripts/dexvm-poc`；交叉编译命令见 `scripts/dexvm-poc/README.md` |
| QuickJS 引擎 | `entry/src/main/cpp/quickjs/`（源码） | ✅ 已入库 | CMake 直接编译，无额外二进制 |
| mbedTLS 3.6.4 静态库 | `entry/src/main/cpp/third_party/mbedtls/lib/{libmbedtls,libmbedx509,libmbedcrypto}.a` | ✅ 已入库 | 预编译静态库（上游 mbedTLS 3.6.4）；编译 HAP 直接链接，一般无需重建；升级时用 SDK/NDK 重新交叉编译并替换 |
| JDK JNI 头文件 | `entry/src/main/cpp/third_party/ohos-jdk/include/` | ✅ 已入库 | 从 ohos JDK include 复制，编译 `jvm_napi` 需要 |
| AMNS / awdm 二进制（`aowunnn.amns`、`libawdm-v8.so`） | `entry/libs/arm64-v8a/` | ✅ 已入库 | 上游 AMNS 私有 native 资源，当前只随包内置，仓库无源码/重建脚本；不要删除（`jvm_napi.cpp` 加载 `libawdm-v8.so`，`SpiderRunner` 读取 `aowunnn.amns`） |

**结论**：克隆后执行 `ohpm install --all` 即可获得全部编译输入；仓库内已包含 `jre`、`jvm-host`、`libgo_dex2jar.so`、dexvm 桥、mbedtls 静态库和全部源码。Go dex2jar 现在也有重建壳和文档；唯一没有源码的是 AMNS/awdm 私有二进制（只能随包使用，不能从本仓库重建）。干净克隆实测可完成 `hvigorw assembleHap --no-daemon`（见上）。

**不要用** `/vol2/1000/DevEco/scripts/build.sh` 编本工程：其内部硬编码
`PROJ=/vol3/1000/hermes/legado-harmony`，会编出 legado 的 HAP。

### 签名材料（在仓库外，仓库内 grep 找不到）

- `build-profile.json5` 的 `signingConfigs.default` 指向
  `/vol2/1000/DevEco/sign/config/default_tvbox-harmony_*.p7b` 与配套 `.p12`。
- 当前构建命令已能自动产出 signed HAP，**不要**把 keystore 密码写入仓库或日志。
- 若换机器出现签名失败：先核对 `build-profile.json5` 中的 profile/keystore 路径是否存在、是否绑定当前设备 UDID。

### 设备连接与安装

```bash
HDC=/vol2/1000/DevEco/toolchains/v26/command-line-tools/sdk/default/openharmony/toolchains/hdc
$HDC list targets
# 为空时让用户到真机「设置 → 开发者选项 → 无线调试」查看当前 IP:端口，然后：
$HDC tconn 192.168.1.62:<当前端口>
$HDC list targets
```

旧端口（`29694`、`41389`、`5555`）均可能失效，**无线调试端口每次重连都会变**。
安装与日志：

```bash
$HDC install -r /vol2/1000/DevEco/hap/com.wyf.tvbox-0.8.0-20261221-075844-loading-jit.hap
$HDC shell 'aa force-stop com.wyf.tvbox'
$HDC shell 'hilog -r'
$HDC shell hilog > /tmp/tvbox-live.log 2>&1
```

---

## 3. 当前运行架构（必须理解，不要随意改回旧方案）

### 3.1 Node.js 猫源（`.js.md5`）

- 入口：`ApiConfig.ets` 识别 `.js.md5` 地址 → `CatVodNodeRuntime.ets`。
- 运行时：`@fellow99/node-runtime 24.2.0`，通过 entry 自编译 NAPI
  `entry/src/main/cpp/catvod_node_napi.c`（产物 `libcatvod_node_napi.so`）**裸名 `dlopen("libnode.so")`**。
- 手机不能申请 `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`，所以走
  `--jitless` + fetch polyfill 路线。
- 预加载 `catvod_fetch_polyfill.js`（用 `node:http/https` 实现 fetch，拦截 undici，
  吞掉 `WebAssembly is not defined`），Node 内部端口 `127.0.0.1:18988`。
- `/full-config` 的 `video.sites` 在 `CatVodNodeRuntime` 内扁平化到顶层，未改全局配置解析。
- 网盘/B站 Cookie 从设置同步到猫源：`PUT /website/api/credential/...`。

### 3.2 JVM（TVBox 普通源）

- 入口：`JvmBoot.ets` + `entry/src/main/cpp/jvm_napi.cpp`。
- JVM 在 App 启动阶段创建并**常驻**。worker 线程改用
  `AttachCurrentThreadAsDaemon`；主线程 `DestroyJavaVM` 前需 Detach（旧坑，见 §6）。
- 已确认的硬限制：**同一进程里 `DestroyJavaVM` 之后再次 `JNI_CreateJavaVM` 会返回
  `rc=-5 (JNI_EEXIST)`，JVM 不能二次创建。** 因此不要销毁 JVM，不要用 `restartApp` 重启切环境。

### 3.3 自动切环境（当前方案：常驻共存）

- App 启动先起 JVM 并保持驻留；加载 `.js.md5` 时 Node 直接在其后启动（已验证这条路径稳定）。
- Node 活跃时，`JvmSpider` **跳过 `guardWarmup`**，避免 `guard-warmup` 线程 SIGSEGV；
  TVBox 源仍走常驻 JVM。
- 首页「鸿视」后小字**按当前配置地址**判断：
  - `config_url` 以 `.js.md5` 结尾 → `Node.js`
  - 其他 → 按 `jvm_run_mode` 显示 `JVM · JIT` / `JVM · 解释`
- 通过 `AppStorage` 的 `runtime_version` 信号刷新（Node/JVM 状态变化、配置加载成功后写入）。
- 加载源时 `SettingsPage` 显示居中等待遮罩（`showRuntimeDialog` / `waitingText`）：
  点击加载即显示；配置成功且检测源对话框弹出前才关闭（`holdDialog` 控制）。

### 3.4 JIT 模式恢复

- 之前因切换失败把 `jvm_run_mode` 从 `jit` 降级为 `interp` 并落盘，导致后续一直无 JIT。
- `JvmBoot.ets` 新增一次性迁移：`jvm_jit_retry_v2` 未设置且记录为 `interp` 时，
  首次启动强制改为 `jit` 并落盘一次；成功则保持 JIT，失败会再次降级。
- **这是最新包 `...-loading-jit.hap` 的改动，尚未真机确认。**

---

## 4. 测试基线（实测）

```bash
cd /vol3/1000/hermes/tvbox-harmony
node /home/admin/.hermes/skills/project-handoff-documentation/scripts/fail-closed-test-baseline.js \
  --dir=scripts/parse-tests --pattern=.test.js
```

2026-12-21 08:33 输出摘要：

```
文件数: 8  断言: 48 通过 / 1 失败
结论: 1 个文件未通过
  · diagnostic.test.js  EXIT1
```

- 单独跑 `node --test scripts/parse-tests/diagnostic.test.js` 是
  2 通过 / 1 失败；失败断言：`清空只影响指定源，上限 200 条`，期望 200，实际 210。
- 对应实现 `ParseDiagnostic.ets` 常量 `MAX_RECORDS = 2000` / `TRIM_SLACK = 200`；
  这是**既有测试与实现漂移**（测试最初写的是 200 上限），与最近运行时改动无关。
  **不要把断言改松；** 接手后决定是改测试还是改实现。
- `scripts/guard_tests` 依赖 `/tmp/tvsrc` 夹具（当前不存在）和网络，未纳入上面的基线；
  不要因为没跑就当成通过。
- 解析器单测只覆盖 `scripts/` 层，**不覆盖 `entry/src/main/ets` 的 UI/运行时逻辑**。

---

## 5. 本轮完成的工作（17 个 commit）

按时间倒序，远端 `86381d5` 之后：

| commit | 内容 |
|---|---|
| `ceb8abf` | 载入源全程显示等待遮罩；一次性重试 JIT（`jvm_jit_retry_v2`） |
| `ed769f0` | 首页运行方式按当前 `config_url` 判断，切换源后正确显示 Node.js/JVM |
| `ab644b1` | `runtime_version` 通知首页刷新；设置页切换/加载等待遮罩 |
| `52ec51e` | JVM 常驻共存；Node 活跃时跳过 `guardWarmup`（用户确认切换不闪退） |
| `b486e53` | `AttachCurrentThreadAsDaemon` 修复 `DestroyJavaVM` 永挂；Node `uv_async` 停止尝试 |
| `acf63a5` | 回退到猫源稳定版 `d676027`，只保留首页运行方式标注 |
| `6896246` | `restartApp` 切环境方案（后续已否决并回退） |
| `bb47157` | JVM 关停改异步（后确认无法二次创建，已不采用） |
| `f0d44c3` | 输入猫源时停 JVM 切 Node（已回退） |
| `c69b2ed` | 去掉跨线程 `uv_stop`，拒绝 Node/JVM 同驻（旧方案） |
| `1335738` | 互斥切换首版（已回退） |
| `d676027` | 猫源性能与 Cookie：关 pino、缓存 full-config、凭证同步 |
| `7509cfe` | phone 原生跑通 Node 猫源：自编译 NAPI + fetch 垫片 + 配置扁平化 |
| `72e1886`～`7b92d6a` | 内嵌 Node runtime、补 phone 声明、诊断日志 |

更早的稳定功能（0.8.0）：播放器 mpv 手势/投屏、底部 Tab 常驻、图标/闪屏、版权与许可等。

---

## 6. 关键决策与「刻意不做」

| 决策 | 理由 |
|---|---|
| **不销毁 JVM**，Node/JVM 常驻共存 | 实测 `JNI_CreateJavaVM rc=-5`，销毁后不能同进程重建；`restartApp` 方案被用户否决 |
| Node 活跃时跳过 `guardWarmup` | 曾出现 `guard-warmup` 线程 `signo(11)` 闪退；跳过是避免冲突的折中，需真机确认 Guard 源体验 |
| 不把 `stopNode` / `jreStopAsync` 放进正常切换路径 | `stopNode` 实测返回 false、线程未退出；`jreStopAsync` 可销毁但后续不能重建 JVM |
| 运行方式标注按 `config_url` 判断，而不是 `isNodeStarted()` | 常驻共存时 `isNodeStarted()` 永远为 true，会把 TVBox 也标成 Node.js |
| 保留 `stopNode`/`jreStopAsync` 原生接口但不调用 | 后续若要彻底进程隔离/销毁重构可能用得上；先不要删除 |
| `.js.md5` 的 `/full-config` 只在运行适配层扁平化 | 避免改全局 `ApiConfig.parseConfigJson` 影响普通 TVBox 源 |
| 手机不能用 `ALLOW_WRITABLE_CODE_MEMORY` | 仅平板/PC 可申请，继续走 `--jitless` + polyfill |
| 不使用 `restartApp` 自动重启切环境 | 用户判定「逻辑乱了」：输入 md5 源会重启、线路不检测 |
| 飞书安装/升级统计推送按设计保留 | 属于既有功能；审计/报障时不要顺手改掉 |

---

## 7. 已知坑（接手先看）

1. **首次编译前先 `ohpm install --all`**：`oh_modules` 不入库（`libnode.so` 126MB 超 GitHub 单文件限制）；不跑会缺依赖。PostInstall 会自动补 phone 设备声明。
2. **设备当前未连接**：`hdc list targets` 为 `[Empty]`；无线调试端口每次重连都变，需向用户确认。
3. **设备上装的是最新包，但未验收**：`...-loading-jit.hap` 已安装，随后 hdc 断开；不要假设已通过真机。
4. **JIT 一次性迁移旗标**：`jvm_jit_retry_v2 = 1` 一旦写入，同版本不会再重试 JIT。若用户仍报 `JVM · 解释`，先看 hilog 中 `[JvmBoot] 重试 JIT` 和 `JIT 启动成功/失败`，不要反复装同一包指望变化。
5. **闪退分类**：先看 hilog 的 `signo`/`THREAD_BLOCK_6S`。`THREAD_BLOCK_6S` 是主线程同步 `DestroyJavaVM` 阻塞 6 秒被系统杀，不是 native 崩。
6. **`guard-warmup` SIGSEGV**：`DFX_SignalHandler :: signo(11)` + `threadName(guard-warmup)` 曾出现；当前折中是 Node 活跃时跳过 `guardWarmup`。
7. **Node 停止不可靠**：`stopNode()` 可能返回 false；不要在主线程同步等 `uv_stop`/`DestroyJavaVM`。
8. **日志采集别用前台 long sleep**：`hdc shell hilog > file` 用 background，超时退出码 124 属正常；旧 `/tmp/catvod-*live.log` 可能已过期。
9. **旧 HAP 文件名容易混淆**：`/vol2/1000/DevEco/hap/com.wyf.tvbox-0.8.0-20261221-000739-label.hap` 等旧包不含 JIT 重试与全程遮罩；以 `...-loading-jit.hap` 为准。
10. **测试基线有 1 个既有失败**：`diagnostic.test.js`，见 §4；不要把它当成自己改动引入，也不要改松断言。
11. **`jvm-options.txt` 当前是 `-Xmx384m`，无 `-Xmx1k` 故障注入**。
12. **测试后收尾**：`$HDC shell 'aa force-stop com.wyf.tvbox'`，不要让 App 挂后台。
13. **用户协作节奏**：用户常用单字「继续/已操作」推进，不要反复停下确认；同一 bug 类连续 3 次修补无效就换方案。改动后立即 commit、编译、复制 HAP 到 `/vol2/1000/DevEco/hap/`（命名 `包名-版本-时间.hap`，chmod 644）并安装，操作完让用户回「已操作」。

---

## 8. 剩余工作（接手建议顺序）

1. **连设备 + 装包确认**：确认安装的是 `e11fa73f...`（`...-loading-jit.hap`），不是旧 `label` 包。
2. **验收 JIT 恢复**：见 `HANDOFF-VERIFY.md` V1。
3. **验收等待遮罩**：见 V2（重点：点击加载到检测源对话框之间的每一秒都有反馈）。
4. **验收运行方式标注**：见 V3。
5. **验收切源稳定**：见 V4（猫源→TVBox→猫源，不闪退、能播放）。
6. **回归 Guard 源**：Node 活跃时 `guardWarmup` 被跳过；若 Guard 源不可用，评估是否只在特定源/时机 warmup，或改为进程隔离方案（需先验证手机能力）。
7. **清理与测试债**：决定 `stopNode`/`jreStopAsync` 是否保留为未调用 API；修正 `diagnostic.test.js` 与 `MAX_RECORDS` 的漂移（先问用户倾向改测试还是改实现）。
8. **远端维护**：推送任何新提交后，仍用 `git ls-remote origin refs/heads/main` 校验远端 SHA。

---

## 9. 文档地图

| 文档 | 状态 |
|---|---|
| `HANDOFF-STATE.md`（本文） | ✅ 权威状态快照，2026-12-21 08:33 |
| `HANDOFF-VERIFY.md` | ✅ 权威验收清单，**先读这份** |
| `README.md` | 产品说明（定位/功能/编译/限制），不是交接清单 |
| `docs/CHANGELOG.md` | 详细版本记录 |
| `docs/FULL-AUDIT-2026-12-19.md`、`docs/PLAYER-*` 等 | 历史审查报告，按日期属于存档；与当前交接状态冲突时以本文为准 |
| 其他 `HANDOFF-*.md` | 当前只有上述两份；若发现旧副本，按历史存档处理，不要照它执行 |

---

## 10. 远端交付状态

```
origin/main：已包含 ceb8abf、交接文档提交与 3ad5f6b JVM 资产提交（以 git ls-remote 实时结果为准）
```

- 远端地址：`https://gh-proxy.com/https://github.com/Wyf841015/tvbox-harmony.git`
- 推送校验命令：`git ls-remote origin refs/heads/main` 与 `git rev-parse HEAD` 比对 SHA。
- 本次已验证 `86381d5..be3c68c main -> main` 推送成功（`GIT_HTTP_VERSION=HTTP/1.1` 走 gh-proxy）。
- 交接核心是信息可达：若推送失败，把本文件和 `HANDOFF-VERIFY.md` 的绝对路径交给接手方，不要只留“已提交”。
