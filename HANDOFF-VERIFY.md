# 鸿视（tvbox-harmony）真机验收清单

> **按本文件顺序做。** 背景见 [HANDOFF-STATE.md](HANDOFF-STATE.md)。
> 最新三笔提交 `ab644b1` / `ed769f0` / `ceb8abf` **没有完成真机验收**；
> `52ec51e` 只被用户口头确认过「切换不闪退」。以下操作是唯一能补齐证据的手段。

---

## 0. 前置：连设备 → 确认装包 → 起日志

### 0.1 连设备

```bash
HDC=/vol2/1000/DevEco/toolchains/v26/command-line-tools/sdk/default/openharmony/toolchains/hdc
$HDC list targets
```

为空时：让用户到真机「设置 → 开发者选项 → 无线调试」读**当前 IP:端口**，然后：

```bash
$HDC tconn 192.168.1.62:<当前端口>
$HDC list targets
```

旧端口 `29694` / `41389` / `5555` 都可能已失效。

### 0.2 安装并确认最新包

最新包（2026-12-21 07:58 构建）：

```bash
$HDC install -r /vol2/1000/DevEco/hap/com.wyf.tvbox-0.8.0-20261221-075844-loading-jit.hap
$HDC shell 'aa force-stop com.wyf.tvbox'
$HDC shell "bm dump -n com.wyf.tvbox | grep -E 'versionName|updateTime'"
```

本包 SHA256：`e11fa73fe1ff3b4edc41b657b20be02dbf8b8c547aff3a8e1ba327431e1f347d`。
确认 `versionName=0.8.0` 且 updateTime 是本次安装；不要装旧 `label` / `coexist` 包。

### 0.3 日志

```bash
$HDC shell 'hilog -r'
$HDC shell hilog > /tmp/tvbox-verify-live.log 2>&1 &
```

日志采集用后台跑；`timeout 900` 退出码 124 是正常超时。测试完执行
`$HDC shell 'aa force-stop com.wyf.tvbox'`。

---

## V1. JIT 模式恢复（最高风险，先验）

**为什么最高**：用户明确反馈「nodejs 切回 jvm 总是落到解释模式，无 jit」。
最新包加入了一次性迁移 `jvm_jit_retry_v2`，把曾落盘的 `interp` 重试为 `jit`。
这一步从未在真机确认；如果失败，后续所有性能判断都会失真。

- **操作**：
  1. 保持设备连好，清空日志后冷启动 App（本包首次启动）。
  2. 观察 hilog 中 `JvmBoot` 行；进入首页看「鸿视」后小字。
  3. 若还显示 `JVM · 解释`，停止继续操作，先抓完整日志。
- **预期**：
  - 日志出现 `[JvmBoot] 重试 JIT 模式（一次性迁移）`；
  - 随后 `[JvmBoot] 启动 JIT 模式` / `JIT 启动成功`；
  - 首页小字为 `JVM · JIT`；
  - 切换到 `.js.md5` 猫源后再切回 TVBox，仍显示 `JVM · JIT`（不应再降级）。
- **修复前行为**：录制模式为 `interp` 时永远走 `启动解释模式`，无 JIT 尝试。
- **边界**：
  - 全新安装/无 `jvm_run_mode` 记录时，应先弹模式选择框，不能跳过选择直接迁移；
  - 如果本次 JIT 仍失败，日志应出现失败原因并重新落盘 `interp`；此时 `jvm_jit_retry_v2`
    已置 1，重装同一包不会再自动重试，需要改 `jvm_jit_retry_v3` 或清理偏好后重测；
  - 不要只看首页小字（它按 `jvm_run_mode` 显示），要同时确认日志里真的 `JIT 启动成功`。

---

## V2. 点击加载源的等待遮罩（用户直接抱怨点）

**为什么高**：此前用户点击加载后几秒内无任何反应，误以为没生效；最新版把遮罩从
「仅切换环境时」扩大到**所有加载**，且一直保持到检测源对话框弹出。

- **操作**：
  1. 进入设置/输入源页面，填入一个可用的 TVBox 配置地址或猫源地址
     `https://9280.kstore.space/ceshi/index.js.md5`。
  2. 点击「加载」。
  3. 立刻观察屏幕；等后台下载/检测完成后看遮罩消失时机。
- **预期**：
  - 点击后的下一帧立即出现居中半透明遮罩 + 转圈；
  - 文本为「正在载入配置源，请稍候…」；需要切换运行时显示「正在切换运行环境，请稍候…」；
  - 遮罩期间不能点穿到下面界面；
  - 配置加载成功、检测源对话框弹出的同一时刻遮罩消失；
  - 若选中多仓线路，选线路时遮罩应隐藏并弹出线路列表，不能卡死。
- **修复前行为**：`52ec51e` 只有 `loadHint` 文字提示在页面底部；`ab644b1` 只在
  `isRuntimeSwitchNeeded` 为真时弹遮罩，常驻共存下多数时候不弹；用户体感“没反应”。
- **边界**：
  - 输入为空/非法地址：应恢复原状并报错，遮罩不能残留；
  - 多仓配置（检测到多条线路）：先弹线路选择，选择后再显示加载遮罩；
  - 慢网/下载失败：失败后遮罩必须关闭并给出错误，不能转圈卡死；
  - 连续点击两次加载：不能叠出两个遮罩或残留。
- **备注**：当前是 ArkUI `Stack` 自定义遮罩（视觉模态），不是系统 `promptAction` 原生
  dialog。用户若坚持原生对话框样式，再单独改。

---

## V3. 首页运行方式小字随切换更新

**为什么高**：`52ec51e` 后常驻共存使 `isNodeStarted()` 一直为 true，旧逻辑会把 TVBox
也标成 `Node.js`；已改为按 `config_url` 判断，但未真机确认。

- **操作**：
  1. 加载 `.js.md5` 猫源，返回首页，看「鸿视」后小字。
  2. 回设置加载普通 TVBox 配置，返回首页，再看小字。
  3. 再切回猫源看一次。
- **预期**：
  - 猫源：`Node.js`
  - TVBox：`JVM · JIT`（若 JIT 失败为 `JVM · 解释`）
  - 不需要杀进程重启 App；返回首页即更新。
- **修复前行为**：一直显示 `Node.js`；或仅在 `aboutToAppear` 调用一次、切源后不变。
- **边界**：
  - 首页已显示时在设置页切源再返回；
  - 退出 App 重开，按已保存 `config_url` 显示；
  - TVBox 配置地址里带 `.js.md5` 以外的 query 参数不应误判为 Node（只按 `.js.md5` 后缀/查询判断）。

---

## V4. 猫源 ↔ TVBox 源自动切换稳定（不闪退、能播）

**为什么高**：用户此前多次报「nodejs 转 tvbox 闪退」「切 tvbox 不闪退但 jvm 拉不起来」；
当前方案是 JVM 常驻 + Node 后启 + Node 活跃时跳过 `guardWarmup`。逻辑已改多轮，
必须在真机把双向路径各走一遍。

- **操作**：
  1. 冷启动 App（先确保 JVM 已按 V1 启动）。
  2. 加载 `.js.md5` 猫源，等待检测源对话框出现，解析一部片子并开始播放/看首页列表。
  3. 返回，切到 TVBox 配置并加载，进源列表/详情/播放（至少一个普通源、一个 Guard 源）。
  4. 再切回猫源，重复解析与播放。
  5. 整个过程保持 `hilog` 采集。
- **预期**：
  - 每次切换不闪退、不自动重启 App；
  - 猫源解析正确、可播放（此前 `7509cfe`/`d676027` 已确认过）；
  - TVBox 源列表能出内容；Guard 源若失败，记录是哪些源；
  - hilog 中不应出现 `DFX_SignalHandler :: signo(11)` + `threadName(guard-warmup)`、
    `THREAD_BLOCK_6S`、`JNI_CreateJavaVM ... rc=-5`。
- **修复前行为**：
  - 早期互斥方案：切 TVBox 时 `guard-warmup` SIGSEGV 闪退；
  - 同步 `DestroyJavaVM`：主线程阻塞 6 秒，`THREAD_BLOCK_6S` 被杀；
  - 销毁 JVM 后再切回：`JNI_CreateJavaVM rc=-5`，JVM 拉不起来。
- **边界**：
  - 启动时默认配置就是猫源 vs 就是 TVBox 源，两种首启路径；
  - 从播放页直接返回首页再切源；
  - 连续切换 3 次以上；
  - 切后台再回前台后解析/播放；
  - Guard 源（使用 `guardWarmup` 的源）在 Node 活跃期间的表现要单独记一条；
    若明显退化，这是当前折中方案的已知风险，不要直接当作新 bug 修，先回报。

---

## V5. 本地基线复核（非真机项，但接手必须知道）

```bash
cd /vol3/1000/hermes/tvbox-harmony
node /home/admin/.hermes/skills/project-handoff-documentation/scripts/fail-closed-test-baseline.js \
  --dir=scripts/parse-tests --pattern=.test.js
```

预期仍是 8 文件、48 通过 / 1 失败，唯一失败 `diagnostic.test.js`（期望 200，实际 210；
实现 `MAX_RECORDS=2000`，属既有测试漂移）。如果失败集合变化，先判断是否本轮引入；
**不要改松断言来换全绿**。`scripts/guard_tests` 需要 `/tmp/tvsrc` 夹具，当前不存在，未计入基线。

---

## 回报模板（按此结构回传）

```
设备：<型号 / IP:端口>  复核时间：<...>
装包确认：bm dump versionName=... updateTime=...；HAP SHA256 e11fa73f...
【V1 JIT】结果：通过/失败；日志关键行：...；首页小字：...
【V2 遮罩】结果：通过/失败；点击到出现延迟：...；消失时机：...
【V3 标注】结果：通过/失败；猫源显示：...；TVBox 显示：...
【V4 切换】结果：通过/失败；猫源播放：...；TVBox 源：...；Guard 源：...；有无闪退/关键日志：...
【V5 基线】脚本输出摘要：...
失败项定位：hilog 行 / 复现步骤 / 是否稳定复现
```

**判定纪律**：没在真机上看到的项写「未验」，不要用编译通过或单测通过代替。
同一 bug 类连续 3 次修补无效就换方案，不要在旧方案上继续叠补丁。
测试完执行 `$HDC shell 'aa force-stop com.wyf.tvbox'`。
