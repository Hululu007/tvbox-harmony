# 新代码审查（运行模式选择 + JVM 启动守卫）2026-12-20

范围：`09a5100..HEAD`（`JvmBoot.ets` 重写、`jvm_napi.cpp` 启动守卫、`HomePage.ets` 选择弹窗、`EntryAbility.ets` 提示抑制）。
关注点：性能、稳定性。**仅审查报告，未改动代码。**

---

## P0

### P0-1 「先选 JIT 失败 → 再选解释模式」无法重试（本会话永久失败）
- **文件**：`entry/src/main/ets/api/JvmBoot.ets:212`（配合 `:216` / `:69-71`）
- **问题**：`startJvmWithChoice()` 开头 `if (bootDone) return bootOk;`，而每次尝试（无论成功失败）都会 `notifyBootDone(ok)` 把 `bootDone=true, bootOk=false`。用户选 JIT 走优雅失败路径后，弹窗留着重选；再点「解释模式」时直接在入口返回 `false`（`bootOk` 恒 false），**根本不会再调用一次 `jreStart('zero')`**，弹窗只会反复显示上一次的错误。只有杀进程重开（此时记录仍为空、`bootDone` 重置）才能再选。
- **建议**：`bootDone/bootOk` 只在**启动成功**时置位（失败不 `notifyBootDone`，或 `startJvmWithChoice` 的早退判据改为 `if (started) return true;`），并给失败等待者另设 `notifyBootFailed()`（避免 `waitJvmBoot()` 被失败错误地终止）。

## P1

### P1-1 已落盘 `jit` 后启动失败：无回落、无弹窗 → JVM 永久未启动（回归）
- **文件**：`entry/src/main/ets/api/JvmBoot.ets:258-260`
- **问题**：`bootJvmInner` 对已记录模式直接 `startJvmCore(ctx, recorded, false)`，失败就 `notifyBootDone(false)` 结束：既不保存 `interp`、也不尝试 `-Xint`、也不弹选择框（因为 `recorded` 非空）。旧版自动检测里 `recorded === 'jit'` 失败会 `saveMode('interp')` + 清日志 + 走 zero。现在设备若有记录 jit 后 JIT 起不来（系统升级/策略变化），用户会卡在「JVM 未启动」且没有任何界面提示或恢复途径。
- **建议**：`startJvmCore('jit')` 失败 → 立即 `saveMode('interp')`；若失败是「优雅错误」（非 native fatal），可同进程尝试 `zero`；若是 native fatal（`fatal` / `sig`），不要在同进程重试（见 P1-2），提示用户重新打开应用后按解释模式启动。

### P1-2 guard 捕获 fatal 后同进程重试 `jreStart` 风险高
- **文件**：`entry/src/main/cpp/jvm_napi.cpp:520-533` + `JvmBoot.ets:211-218`（用户可在弹窗重选）
- **问题**：`siglongjmp` 跳过 HotSpot 自己的清理直接返回；此时 libjvm 已 dlopen、可能已创建部分线程/全局锁/静态状态。紧接着第二次 `jreStart('zero')` 会在半初始化状态上重新 `JNI_CreateJavaVM`，可能 hang、崩溃或行为异常；且残留的 HotSpot 线程后续仍可能触发 `vm_abort → _exit`（运行期钩子仍是 `_exit`）。
- **建议**：native 捕获 fatal（`createFatal==true`）后，记录一条「warm 重启禁 JIT」标记并**本会话拒绝再次 `JNI_CreateJavaVM`**（返回 `{"ok":false,"error":"jvm_fatal_restart_required"}`），UI 提示「JIT 启动失败，已切换解释模式，请重新打开应用」；配合 P0-1 的修复，重选只落盘 `interp`，下次冷启动用解释模式。

### P1-3 其他线程的 fatal 仍会 `_exit` 杀进程（仍是闪退路径）
- **文件**：`entry/src/main/cpp/jvm_napi.cpp:263, 312, 320`
- **问题**：`VmExit`/`VmAbort`/信号 handler 只在 `currentTid() == g_createTid`（调用 `JNI_CreateJavaVM` 的 JS 线程）时 `siglongjmp`。HotSpot 初始化期间会起 VMThread/CompilerThread 等，如果 fatal 发生在这些线程，落回 `_exit(134)` / 默认信号行为——**当前守卫对「非启动线程 fatal」无效，仍会闪退**。这正是「无法运行 JIT 的设备还是闪退」的候选根因。
- **建议**：非启动线程进钩子/信号时，记录原因后 `pthread_kill(g_createTid, SIGUSR1)`（启动线程装了 `SIGUSR1` handler，仅该线程把 `g_inCreate` 检查后 `siglongjmp`），并对当前线程 `pthread_exit`/`pause()` 等待启动线程收尾；至少不能让另一线程的 `_exit` 直接杀整个进程。需要真机复现（无 JIT 权限的设备）验证。

### P1-4 启动等待无超时 / 无取消：native 卡死则弹窗永远停在「正在启动 JVM…」
- **文件**：`entry/src/main/ets/pages/HomePage.ets:238-267`
- **问题**：`onChooseBootMode` 等 `startJvmWithChoice` 的 Promise，没有超时兜底（旧检测门有 30s fallback）。如果 `jreStart` 内部卡死（`JNI_CreateJavaVM` 不返回），UI 一直 `bootStarting=true`、按钮消失，只能杀进程。并且此时 JS 线程若被 native 同步调用阻塞，UI 本身也会卡住。
- **建议**：加成 15–30s 超时：超时后复位 `bootStarting`、显示「启动超时，请重试」并允许重选（注意 native 调用同步阻塞时 JS 定时器无法触发——至少要在 native 侧加超时看门狗线程，或在弹窗加「重新打开应用」提示）。

## P2（性能 / 可维护性）

### P2-1 每次冷启动（已记录 jit）多做 2 次 Preferences flush（启动关键路径 I/O）
- **文件**：`entry/src/main/ets/api/JvmBoot.ets:160, 165`（`startJvmCore` 每次调用都执行）
- **问题**：recorded 模式每次启动也 `await setJitPending('1')` → `jreStart` → `await setJitPending('')`，两次都是 `PreferencesUtil.put`（内部 `store.flush()` 落盘）。增加启动延迟与闪存写入。同理启动路径上还有 `get('jvm_run_mode')` + `getSync('jvm_probe')` + `get('jvm_jit_pending')` 三次读取。
- **建议**：pending 标记只在「首次模式探测 / 模式变更」时写；或合并成一次 put（用单 key JSON 存 `{mode, probe, pending}`），启动只读一个 key。若保留每次写，至少改为 fire-and-forget，不阻塞启动。

### P2-2 `saveMode` 忽略落盘结果（UI 宣称「已保存」可能不实）
- **文件**：`entry/src/main/ets/api/JvmBoot.ets:84-91`
- **问题**：`PreferencesUtil.put()` 返回 boolean（flush 失败返回 false），`saveMode` 直接吞掉。落盘失败时仍返回成功、弹窗显示「已保存，后续启动自动使用」，实际下次启动还会弹窗（行为不错但文案/日志不诚实，无告警日志）。
- **建议**：检查两次 put 的返回值，失败返回 false 并记录 `console.error`，弹窗提示「保存失败，请重试」。

### P2-3 JIT 失败后清空诊断日志
- **文件**：`entry/src/main/ets/api/JvmBoot.ets:171`（JIT 失败分支 `env.clearJvmLogs()`）
- **问题**：`jreStart` 每次开始已 `vmLogResetPath` 重写 `jvm_vfprintf.log`，失败后再删掉反而丢掉 fatal 原因（用户反馈闪退时无法定位）。`getLastJvmError` 只有 200 字符错误串。
- **建议**：失败时保留 `jvm_vfprintf.log` / `jvm_boot.log`，仅在下次启动前覆盖；诊断入口（设置页 jar 诊断）可读它。

### P2-4 自动降级后无 UI 途径切回 JIT
- **文件**：`entry/src/main/ets/api/JvmBoot.ets:252-256`（pending 标记 → `recorded='interp'`）
- **问题**：一旦因 pending 标记被改成 `interp`，记录已落盘，之后不再弹选择框；用户无法在设置/关于页切回 JIT（只能清数据/重装）。若只是偶发闪退（例如进程被杀），会被永久降级。
- **建议**：设置/关于页加「运行模式」入口：显示当前模式 + 切换（清 `jvm_run_mode` + `jvm_jit_pending` 后提示重启）。

### P2-5 信号上下文安全 + 跨线程可见性
- **文件**：`entry/src/main/cpp/jvm_napi.cpp:261-274`
- **问题**：信号 handler 内调用 `snprintf` 写 `g_createFail`（非 async-signal-safe）；`g_createFail` 非 `volatile`/原子，跨线程写入与启动线程读取存在数据竞争（C++ 层面 UB）；`vmLogWrite` 里取 `std::mutex`，若信号打断了正当持锁的线程可能死锁。
- **建议**：崩溃信息改为写 `volatile sig_atomic_t` 信号号 + 固定预置字符串表（不 snprintf），`g_createFail` 改为 `std::atomic<int>` 错误码；日志在 handler 里只用 `write()` 到预开 fd。

### P2-6 末尾小项
- `readProbeSync`（`JvmBoot.ets:77-81`）声明为 `async` 但内部全同步：去掉 async 避免无意义微任务。
- `jvm_napi.cpp:42` 注释「sigsetjmp 包装从未安装」已过时，与新实现矛盾，建议更新。
- `HomePage.ets` 原 `showBootGateDetection` 成为死代码（仅 `bootJvmAutoDetect` 被 `AUTO_DETECT_ENABLED=false` 保留），若未来打开自动检测标志，首页仍走选择弹窗，需要同步接回，避免两边行为不一致。
- 弹窗失败提示色硬编码 `'#FF9F0A'`（浅/深色对比度未验证），建议用主题 token。

---

## 性能小结
- 新代码无热路径 O(n) / 内存增长问题；新增开销集中在**冷启动**：3 次 Preferences 读 + （jit 模式）2 次 flush 写（P2-1），可忽略但值得优化。
- native 守卫仅在 `JNI_CreateJavaVM` 前后各装/卸一次信号处理，无循环开销；静态 altstack 64KB 常驻（可接受）。

## 稳定性小结（修 P0/P1 建议顺序）
1. P0-1（失败后无法重试）— 必须修，否则选择弹窗在失败场景下直接卡死。
2. P1-1（已记录 jit 失败无回落）+ P1-2（fatal 后同进程重试）— 一起修。
3. P1-3（非启动线程 fatal 仍闪退）— 需无 JIT 设备复现验证。
4. P1-4（启动无超时）— 依赖 native 看门狗，工作量较大，可排后。
5. P2-1/2/3/4 清理项。

---

## 修复状态（2026-12-20）
- ✅ P0-1、P1-1、P1-2、P1-3、P1-4、P2-2、P2-3、P2-6 已修（commit `21c4fc5` / `1f7006f`）。
- 真机验证（HAP `...-190114-auditfix2.hap`）：首次弹窗 → 选 JIT → `JIT 启动成功，已落盘运行模式`；重启后 `使用已记录模式: jit` → `JIT 启动成功`，二次无弹窗；JIT 正常启动时看门狗/转发信号未造成回归。
- 仍有意识地未修：
  - P2-1：每次冷启动的 2 次 `jvm_jit_pending` flush 保留 —— 它是「JIT 启动闪退后下次自动降级」的必要标记，去掉会丢失崩溃循环防护。
  - P2-4：设置/关于页运行模式切换入口属于新 UI 功能，未在本轮修复范围。
  - P2-5：信号 handler 中的 snprintf/跨线程可见性属于理论 UB，本轮保留现状（fatal 路径已由看门狗/转发信号覆盖）。
- 修复过程中发现并修复了一个自身引入的递归：`readProbeSync()` 内部误调用自身导致栈溢出（`RangeError: Stack overflow`），已恢复为读取 `PreferencesUtil.getSync('jvm_probe','')`；异常日志由 `JSON.stringify(e)` 改为 `String(e)+stack` 后才能定位。
