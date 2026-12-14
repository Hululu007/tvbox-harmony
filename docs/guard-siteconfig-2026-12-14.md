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
