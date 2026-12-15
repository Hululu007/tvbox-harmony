# dex2jar 2.4 补丁（R8 new-instance + super <init>）

## 现象

R8 优化后的 dex 会出现 `new-instance X` 紧跟 `invoke-direct {v}, Super.<init>`
（类 X 没有自己的构造器，R8 直接把 super() 内联成对 Super/Object 的调用）。
dex2jar 2.4 的 `NewTransformer` 把这两条指令合并成 `INVOKE_NEW` 时，
用 **invoke 的 owner（Super/Object）** 当 new 的类型，丢掉 `new-instance` 的真实类型 X：

| dex 原指令 | dex2jar 输出 | 后果 |
|---|---|---|
| `new-instance c1.f` + `invoke-direct c1.g.<init>`（c1.g abstract） | `new c1.g` | InstantiationError（27/85 guard 类） |
| `new-instance TypeToken匿名子类` + `invoke-direct TypeToken.<init>` | `new TypeToken` | IllegalStateException "Must only create direct subclasses of TypeToken"（20/85） |
| `new-instance s0.g`（无构造器类）+ `Object.<init>` | `new Object` / 缺 <init> | NoSuchMethodError |

## 改动

1. `dex-ir/.../expr/InvokeExpr.java`：新增 `public String newType;`（clone 里拷贝）
2. `dex-ir/.../ts/NewTransformer.java`：`invokeNew.newType = newExpr.type`，
   `invokeNew.owner` 仍是原构造器 owner
3. `dex-translator/.../converter/IR2JConverter.java`：
   `INVOKE_NEW` 的 `visitTypeInsn(NEW, ...)` 用 `newType != null ? newType : getOwner()`；
   `invokespecial` 仍用 `getOwner()`（JVM 允许 `new 子类` + `invokespecial 超类.<init>`）

源码来自 https://github.com/pxb1988/dex2jar （Apache-2.0），只改了上面 3 处。

## 应用

```bash
bash tools/jvm-host/dex2jar-patch/apply.sh   # 默认作用到 resfile/jvm-host/lib
```

编译完 `jar uf` 回 `dex-ir-v2.4.jar` / `dex-translator-v2.4.jar`。
`resfile/jvm-host` 在 .gitignore，重建运行时资产后必须重新跑这个脚本。

## 验证

```bash
# 转换 payload dex 后，c1.g 的 <clinit> 应显示 new c1.f（不是 c1.g）
$JAVA/bin/javap -p -c -cp payload-classes.jar com.github.catvod.spider.merge.c1.g | head -12
# 85 个 guard 类 homeContent：修前 1 OK，修后 63 OK（74%）
```
