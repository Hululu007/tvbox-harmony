# Guard siteconfig 联网获取（2026-12-14）

## 结论：siteconfig 不用真机也能拿到——纯联网挖出明文 JSON

之前的结论"siteconfig 是真机运行时下载写入的明文文件，DEX/jar 里没有"是对的，
但**下载链可以离线复现**，不需要真机安装 TVBox。

## 完整下载链（按 DEX 字节码还原）

1. `b0/f.p()` → `b0/f.e("api.txt")` → 存入字段704
   - api.txt（44B base64）不是 siteconfig 本身，是**网盘配置根 URL**
2. `b0/f.p()` pc28-36：字段704 + `/wexfnwshinidie` → 字段705（网盘配置根路径）
3. `b0/f.p()` pc41-45：`b0/f.e("item.txt")` → `y0/e.w0()` 解析成 JSON
   - **item.txt 是明文 JSON**，含 `config_site` 字段
4. `config_site` 指向一个 `.jpg`（典型"图片藏配置"），下载后按字节当文本解析
   - **这个 .jpg 就是 siteconfig**（明文 JSON，16 键 38 域名）

## 实测端点（镜像站，主站 9280.kstore.vip 会限流）

- `http://upload.baicanuc.cn/ossfiles/1768320816/item.txt` — 1387B 明文 JSON
- `config_site` → `http://oss4liview.moji.com/thd_file/2026/10/27/08d97aca7cc67966a19d05d5ba3ff725.jpg` — 1231B = siteconfig
- `newgo.txt` — 6365B Go 引擎配置（非 siteconfig）
- `stringurl` → String.txt — 174920B 片名库（非 siteconfig）

## siteconfig 内容（16 键 38 域名）

wogg / huajuan / muou / guanying / duoduo / huban / leijing / 123pan /
shayang / jutou / qiwei / libvio / panku / kuaiying / labi / shandian

## 覆盖率（对订阅 newwex.json 97 源）

- 匹配上 10 个：花卷/玩偶/观影/胡ban/木偶/朵朵/快影/喇叭/剧透/libvio
- 未匹配 87 个：域名不在这份 siteconfig，需别的配置组或 spider DEX 内硬编码

## 落盘

- `scripts/dexvm-poc/siteconfig.json` — 挖到的 siteconfig 明文（1231B）
- `scripts/dexvm-poc/rule_coverage.py` — 覆盖率复现工具
- `scripts/dexvm-poc/dumpstrs.rs` — DEX 字符串导出工具

---

## 续 14：解析能力提升 + 换源通用验证（同日）

### 关键纠错：之前的悲观数据全来自 POC 评估 bug
dumpstrs 用 `\n` 拼字符串，Python 按行读被切断 → 17890 行只读出 712 类。
改用 `\x01` 分隔符后真实数字：
- site spider 类 135，有域名 72，有 CSS 选择器 97，有任意线索 106
- 订阅 97 源中 83 个（85%）的 spider 在 DEX 里有选择器/URL 线索
- 之前"路线2产出≈0 / 34 EMPTY 全是 siteconfig 问题"结论作废——App 的
  DexStrings 直接按 DEX string_ids 归属，从无此 bug，一直能抽到选择器

### 订阅顶层 spider（不是 jar 全空）
newwex.json 顶层 `spider` 非空：
`http://oss4liview.moji.com/thd_file/2026/12/12/1abe7987....jpg;md5;0820e221...`
每个源的 jar 空，但 `resolveJar(s, this.spider)` 让 97 源全部继承这个全局
Guard loader → regenerateAllGuardRules 能收集到 jar → 自动生成链可启动。

### 换源通用全链路实测（决定性）
用订阅里的全局 spider（12-12，MD5 1a40d9dc，与旧 guard 完全不同）：
1. 下载 .jpg → APK，含 assets/wexshinidie.guard (1,006,624B)
2. 用 WexDecrypt 固定 S-box 解密 → PK 魔数正确 → classes.dex (2,195,000B)
3. 新 dex 里发现同样的 item.txt 镜像 URL → 配置链自动发现能命中
4. 新 dex 里 38 个 MacCMS 选择器（.module-item / .module-pic img / .lazy 等）
结论：换任意 Guard 配置源，同一套机制（S-box + 配置链 + 选择器抽取）通用。

### 站点结构验证
wogg.net / tv.yydsys.cc / 103.40.14.172:16968 全是标准 MacCMS
（module-item-pic + detail/ + vod/），一套选择器可通杀。

### 能力矩阵（最终）
| 场景 | 能否解析 |
|---|---|
| 换任意 Guard 配置（有全局 spider） | ✅ S-box 通用 + 配置链自动 + 选择器抽取 |
| DEX 有选择器 + 站点可达 | ✅ RuleProbe 命中（85% 源） |
| siteconfig 覆盖域名 | ✅ 配置链自动发现已接入 |
| 非 Guard 框架源 | ❌ 不适用（本就是 Guard 专用） |
