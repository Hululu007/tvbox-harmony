# csp_*Guard 源走内嵌 JVM（2026-12-15）

## 背景：切 TVBox 原生模式后「所有源检测失败」

3a09d3b 把 `csp_` 源改成 JVM 优先（`getSpider` 里 JvmSpider 在 GuardRuleSpider 之前）。
newwex.json 的 97 个源**全是 `csp_*Guard`**：

- jar（`spider` 字段，伪装 .jpg）里 `classes.dex` 只有 148 个薄壳 `*Guard` 类
  （依赖 `assets/wexguard_v7/v8.so` native 解密 payload）
- 真正的 spider 在 `assets/wexshinidie.guard`（加密 payload，解密后 2.2MB dex / 1209 类，
  类名**不带 Guard 后缀**，如 `com.github.catvod.spider.AiNewHuaJuan`）

JvmSpider 直接 `jvm.call("...AiNewHuaJuanGuard")` → ClassNotFound → ensureJar 把外层 jar
dex2jar 后 callJar(薄壳类) → 壳类跑不起来 → **97 个源全部失败**（此前走 GuardRuleSpider 规则路线）。

## 解法：guard 链路接进 JVM 管道

`JvmSpider`（`guardMode`）：
1. `api = csp_XxxGuard` → 记 `guardClass = com.github.catvod.spider.Xxx`（去掉 Guard）
2. `ensureGuardJar()`：下载 bean.jar → 解压 → 读 `assets/wexshinidie.guard`
   → `WexDecrypt.decryptAndCheck()`（256 字节 S-box，已逆出）→ payload zip → `classes.dex`
   → `jvm.convert(dex, tmp)` → rename → 缓存 `filesDir/jvmguard_<hash>.jar`（jarTasks 去重）
3. `jvm.callJar(jarPath, guardClass, method, ext, arg1, arg2)`（child-first URLClassLoader）

`SpiderRunner.injectInitContext` 扩展：同时处理 `com.github.catvod.spider.Init`
和 newwex 的 `com.github.catvod.spider.InitOrigin`（get() 单例 + Application 字段）。

## dex2jar 两个 bug（已打补丁）

payload dex 是 R8 优化产物，出现 `new-instance X` + `invoke-direct {v}, Super.<init>`
（R8 把无自建构造器的类的 super() 调用直接内联）。dex2jar 2.4 的 `NewTransformer`
直接用 **invoke 的 owner**（超类/Object/抽象类）当 new 的类型：

- `new-instance c1.f` → 被写成 `new c1.g`（c1.g 是 abstract）→ InstantiationError（27/85 类）
- `new-instance g1.a$匿名子类` → 写成 `new g1.a`（TypeToken 直接构造）→
  IllegalStateException "Must only create direct subclasses of TypeToken"（20/85）

**补丁**（dex-ir + dex-translator）：
- `InvokeExpr` 新增 `public String newType`
- `NewTransformer.replace0/replaceAST`：`invokeNew.newType = newExpr.type`（owner 保持原构造器 owner）
- `IR2JConverter`：INVOKE_NEW 的 `visitTypeInsn(NEW, ...)` 用 `newType != null ? newType : getOwner()`；
  invokespecial 仍用 `getOwner()`（JVM 允许 new 子类 + invokespecial 超类 <init>）
- 编译：javac 单文件 → `jar uf dex-ir-v2.4.jar` / `jar uf dex-translator-v2.4.jar`
  → 已替换到 `resfile/jvm-host/lib/`

## 本地批量结果（85 个 guard 类，payload-classes.jar，-Xmx384m）

| 版本 | OK |
|---|---|
| 原 dex2jar + 只注 Init | 1 / 85 |
| + InitOrigin 注入 + dex2jar 补丁 | **63 / 85（74%）出真实片单** |

（第一批里还有 8 个 `InitOrigin.context() is null`；InitOrigin 注入后这一类归零）

剩余未出数据：远程配置未初始化（7）、EMPTY（6）、NPE（3）、Emby 未配置（2）、
DiyVod（1）、AppV7 config not found（1）、RSA BadPadding（1）——多为需要「配置中心」数据/账号的源。
