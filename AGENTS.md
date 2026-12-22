# AGENTS.md — 接手入口（tvbox-harmony）

本文件供后续接手的开发者 / AI Agent 快速定位权威信息。

## 必读顺序
1. **`HANDOFF.md`** — 权威交接手册：环境路径、编译/安装命令、架构、提交规范、发布流程。
2. **`docs/DEV-EXPERIENCE.md`** — 开发经验与踩坑记录：ArkUI 手势/ForEach、缓存与切源、CPython/JVM/Node 运行时、代理、真机调试方法。
3. `README.md` — 产品说明与版本历史。

## 硬性纪律（务必遵守）
- 编译**后台执行 + `--no-daemon`**，`DEVECO_SDK_HOME` 指向 DevEco Studio 的 sdk。
- 用户**未明确要求推送前不 `git push`**。
- 提交信息必须按 `HANDOFF.md` §5 格式：`类型: 概述` + `【更新内容】/【影响范围】/【验证】`。
- 改动闭环：改代码 → commit → 编译 → 安装真机 → 验证；不要只改不验证。
- 主题异常先清缓存全量重编（`rm -rf entry/build .hvigor/cache entry/.cxx`）。
- 真机验证用 `uitest dumpLayout` 定位 + `uitest uiInput` 操作，不凭猜测点坐标。
- 测试基线：`diagnostic.test.js` 有 1 个既有失败，不要改松断言。

## 快速命令
```bash
cd /d/HarmonyOS/Workspace/tvbox-harmony
export PATH="/d/HarmonyOS/DevEcoStudio/tools/hvigor/bin:$PATH"
export DEVECO_SDK_HOME="/d/HarmonyOS/DevEcoStudio/sdk"
hvigorw assembleHap --mode module -p product=default -p module=entry@default --no-daemon
hdc app install entry/build/default/outputs/default/entry-default-signed.hap
```
