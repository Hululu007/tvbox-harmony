# JVM Spider 宿主（内嵌 JVM 跑 TVBox catvod spider）

## 结论：本机验证可行

在纯 JVM（无 Android 运行时）里加载 TVBox 的 catvod spider 并调用 `homeContent` 成功：
- `com.github.catvod.spider.HJZhenCai`（花卷）→ 返回 10391 字符真实数据（6分类+筛选）
- `com.github.catvod.spider.Bili` → 成功
- 宿主 shim 来自 emby-tvbox 项目的 spider-host（25 个 android stub + catvod Spider 基类）

## 目录结构

```
tools/jvm-host/
├── src/          Java 宿主源码（SpiderRunner + 25 个 android stub + catvod 基类）
├── lib/          spider jar + json/gson/okhttp/okio/kotlin-stdlib
└── README.md     本文件
```

## 运行时资产

> 当前仓库已提交 `entry/libs/arm64-v8a/jre/` 和 `entry/src/main/resources/resfile/jvm-host/`，
> 克隆后无需再手工拉取即可编译/运行。以下命令保留为将来调整体积策略时的重建参考。

### 1. ohos JDK17（aarch64/musl，API26 验证版）

```bash
cd /tmp
curl -L 'https://gh-proxy.com/https://github.com/LZZLHY/mc-ohos-resources/releases/download/ohos-runtimes/jdk17-ohos-20261027-code1.zip' -o jdk17-ohos.zip
# SHA256 期望: 6f8503d4d85c0bc8228b979a6a5827ad8a3960ad0a231384e76531ca0576f6cf
unzip -q jdk17-ohos.zip -d jdk17-full
# 拷到项目（libs/arm64-v8a/jre/ + cpp/third_party/ohos-jdk/include/）
```

### 2. 编译 Java 宿主（生成 SpiderRunner.class + stubs）

```bash
JH=/usr/lib/jvm/java-17-openjdk-amd64    # 必须用 JDK17（运行时是 AMCL JDK17，class major 必须=61，JDK21编译会major=65导致版本错配）
CP="lib/lmw-classes.jar:lib/*"
$JH/bin/javac -encoding UTF-8 -cp "$CP" -d <resfile>/jvm-host $(find src -name '*.java')
cp lib/*.jar <resfile>/jvm-host/lib/
```

## 签名要求（关键）

内嵌 JVM 的 JIT 需要 `ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY`（受限 ACL 权限）。
当前版本**未声明**该权限——真机 `jreStart` 可能失败（jadx 实测无权限起不来）。
若失败：在 module.json5 声明该权限，并且**先声明权限再生成签名**（顺序反了 profile 里 allowed-acls 为空，安装报 9568289）。

## 真机验证

1. 侧载 `com.wyf.tvbox-*jvmtest.hap`
2. 打开 App → 设置 → 关于 → 🧪 JVM Spider 诊断
3. 点「启动 JVM + 跑花卷 home」
4. 期望：显示 `jreStart: {"ok":true,...}` + 花卷 JSON（含"花卷电影"等分类）

## 已知边界

- HAP 体积 179MB（完整 JRE）；可用 jlink 裁剪到 ~50MB，但需在 arm64 机器上跑 jlink
- 花卷 category/detail 需要正确的网盘 ext 配置（继承 Pan 类），home 已验证
- 53% 的 spider 能在纯 JVM 跑（emby-tvbox 实测），其余依赖 Android UI 类


## dex2jar 补丁（必须）

运行时 jar 转换走内置 dex2jar 2.4，但 R8 产物里 `new-instance X` + `invoke-direct Super.<init>`
会让 dex2jar 把 new 的类型换成超类（abstract 类 → InstantiationError；TypeToken 匿名子类 →
IllegalStateException）。补丁源码与脚本在 `dex2jar-patch/`（改 InvokeExpr/NewTransformer/IR2JConverter
3 处），打包运行时资产后必须执行：

```bash
bash tools/jvm-host/dex2jar-patch/apply.sh   # 给 resfile/jvm-host/lib 的 dex-ir/dex-translator jar 打补丁
```

补丁后 85 个 guard 类 homeContent 从 1 OK → 63 OK。
