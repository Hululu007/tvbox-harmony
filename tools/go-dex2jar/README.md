# Go dex2jar 原生转换库（libgo_dex2jar.so）

运行时把站点 `classes.dex` 转成 class jar，供内嵌 JVM 的 child-first 类加载使用；
转换失败时回退到 Java dex2jar。`entry/libs/arm64-v8a/libgo_dex2jar.so` 已随仓库提交，
普通编译 HAP 不需要重新生成它。

## 来源

- `javajive` v1.4.1（MIT，© 2026 VillanCh）：<https://github.com/yaklang/javajive>，
  固定提交 `cda6154d054420db71af10cc0e86e9b020f8baad`（本机位于 `/vol2/1000/DevEco/tools/javajive`）
- OpenHarmony Go 工具链 `ohos_golang_go` `release-branch.go1.26`（go1.26.7，支持 `GOOS=openharmony`）
- 本目录 `main.go` 是 c-shared 导出壳：`ConvertDexToJar(src,dst)` / `FreeString(p)`，
  内部调用 `dex2jar.DexFileToJarWithOptions(..., Policy: FailureRecover)`。

## 重新编译

前置：HarmonyOS SDK NDK（默认 `/vol2/1000/DevEco/toolchains/v26/.../native`）、
Go 1.26.7 ohos 工具链（默认 `/vol2/1000/DevEco/tools/ohos-go-official/bin/go`）、
`javajive` 源码（默认 `/vol2/1000/DevEco/tools/javajive`，可用 `JAVAJIVE_DIR` 覆盖）。

```bash
cd /vol3/1000/hermes/tvbox-harmony
bash tools/go-dex2jar/build.sh
# 或指定输出/来源：
# JAVAJIVE_DIR=/path/to/javajive GO=/path/to/go bash tools/go-dex2jar/build.sh /tmp/libgo_dex2jar.so
```

脚本会用 `ohos-cc.sh`（可设 `OHOS_SDK_NATIVE`）作为 CGO 交叉编译器，产出：
`entry/libs/arm64-v8a/libgo_dex2jar.so`。

## 校验

```bash
/vol2/1000/DevEco/tools/ohos-go-official/bin/go version -m entry/libs/arm64-v8a/libgo_dex2jar.so
# 期望包含：go1.26.7 / github.com/yaklang/javajive v1.4.1 /
# build -buildmode=c-shared / CGO_ENABLED=1 / GOARCH=arm64 / GOOS=openharmony
```

当前仓库二进制约 6.7MB；重新编译后大小可能略有差异，以符号可被 `jvm_napi` 链接
（`CMakeLists.txt` 的 `-l:libgo_dex2jar.so`）和 `go version -m` 元数据为准。
