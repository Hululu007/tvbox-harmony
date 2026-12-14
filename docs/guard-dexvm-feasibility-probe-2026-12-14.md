# Guard 源 dexvm 真执行 —— 可行性探针（2026-12-14）

## 结论：可行，卡点是宿主 shim 不是引擎

用 `/tmp/dexwork/payload/ex/config/classes.dex`（解密后的 Guard payload，2,181,088 B /
约 1206 类）直接喂给 dexvm-poc 工具链实测：

| 验证项 | 结果 |
|---|---|
| DexFile::parse 解析 2MB dex | ✅ 成功 |
| 列举 catvod spider 类 | ✅ 找到 AiNewHuaJuan / AiNewLibvio / AiNewDuoDuo 等真实 spider 类 |
| Context::new_with + register_natives | ✅ 成功 |
| 定位 + alloc_instance(AiNewHuaJuan) | ✅ 成功 |
| `<init>` 实例化 | ❌ 缺宿主类/字段（Collections.EMPTY_LIST → 已由 spidertest patch 补上；再卡 `Ljava/util/Currency;` 类未实现） |

## 关键发现：解密产物已包含真实 spider 类

之前 breakthrough 文档认为 Guard spider 类要靠 ART + native so 从 config.db 动态加载，
薄壳 classes.dex 里没有。但**已解密的完整 payload dex 里直接包含 1206 个类，
包括全部真实 spider 实现**——所以鸿蒙侧拿到解密产物后可以**跳过 native so 加载那一步**，
直接喂 dexvm，这大幅降低了移植难度。

## 剩余工作（体力活，非研究性风险）
1. 补宿主类 shim：Currency、可能的 SimpleDateFormat/Locale/TimeZone 等
2. 把 spidertest 的 patch_collections / preload_classes / setup_inheritance 逻辑
   移植到 DexVmEngine.ets 对应的 Rust NAPI 侧
3. 端到端：homeContent → 真实片单 JSON（参考 breakthrough 文档的预期输出）
4. 真机验证（需要鸿蒙真机）

## 与规则路线的分工
- 规则路线（GuardRuleSpider）：14 条规则，覆盖静态可解的源，已上线
- dexvm 真执行路线：覆盖静态无解的 49 个源（域名在 ext/混淆），本次探针证明可行
- 两条路线并存：优先规则（快），无规则时走 dexvm（真执行）

## 复现命令
```bash
cd /vol3/1000/hermes/tvbox-harmony/scripts/dexvm-poc
source ~/.cargo/env
cargo run -q --release --bin defined -- /tmp/dexwork/payload/ex/config/classes.dex 'Lcom/github/catvod/spider/'
DEXVM_DEX=/tmp/dexwork/payload/ex/config/classes.dex \
  cargo run -q --release --bin spidertest -- 'Lcom/github/catvod/spider/AiNewHuaJuan;'
```
