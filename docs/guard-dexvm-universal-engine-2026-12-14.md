# Guard 源 dexvm 通用引擎（2026-12-14）

## 已完成（基础设施，已编译进 HAP）
- bridge 补齐 jsoup_shims（之前缺失，是 HTML 解析 NPE 主因之一）
- bridge 补齐 patch_jdk_statics（Collections.EMPTY_*/TimeUnit 枚举静态字段）
- jdk_shims 新增 Currency/AtomicLong/java.sql.Date/Timestamp/TypeVariable 等 shim
- OHOS .so 交叉编译成功并替换：libdexvm_bridge.so 9,298,000 B / SHA d2116b81...（导出符号齐全）
- 新增 GuardDexEngine.ets：复用 GuardAutoRule 解密产物（payload/classes.dex），
  dexvm 加载 + 四大协议方法封装，VM 按 jar 指纹缓存
- ApiConfig 加 probeGuardDex 诊断入口；引擎与入口均已进 modules.abc（strings 命中 6/3）

## 批量测试结果（诚实）
- payload 解密 dex 2,181,088 B / 约 1206 类，其中 catvod spider 类 971 个
- 前 25 个 spider 批量跑 homeContent：14 个跑完，全部 NPE 或"无 homeContent 方法"；
  成功出真实数据的 **0 个**
- 典型：AiNewHuaJuan 的 `<init>` 成功、HTTP 拿到 200/21457B，解析阶段 NPE
- NPE 根因：dexvm 的 shim 覆盖仍不全（jsoup 已补，但还有别的 null 来源）
- 7 个类本身没有 homeContent 方法（基类/配置类，不是 spider）

## 最佳解结论
规则路线（GuardRuleSpider，14 条）仍是当前唯一稳定可用的路线，保留为默认。
dexvm 真执行路线**基础设施已就位但未达可用**，不作为默认分派——
避免让无规则源从"返回空"变成"报错"。

## 剩余工作（按优先级）
1. 定位 NPE 具体位置：dexvm 的 throwable 无 stack，需在 interpret.rs 的 err_npe 处
   加"当前方法+PC"日志（DEXVM_TRACE 门控），才能高效补 shim
2. 逐个补 NPE 涉及的 shim，直到批量测试出现第一个真实片单 JSON
3. 真机验证（需要鸿蒙真机）
4. 覆盖率达标后再切换默认分派

## 复现
```bash
cd scripts/dexvm-poc
cargo run -q --release --bin defined -- /tmp/dexwork/payload/ex/config/classes.dex 'Lcom/github/catvod/spider/'
DEXVM_DEX=/tmp/dexwork/payload/ex/config/classes.dex \
  cargo run -q --release --bin spidertest -- 'Lcom/github/catvod/spider/AiNewHuaJuan;'
```
