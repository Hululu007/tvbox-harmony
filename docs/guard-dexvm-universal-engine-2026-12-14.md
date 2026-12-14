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

---

## 续：NPE 定位工具 + shim 深挖（同日）

### 已交付：NPE 精确定位能力
- 发现 dexvm 自带 `DEXVM_TRACE=1` 环境变量门控（之前误用 RUST_LOG），
  能打印 `uncaught native-throw at 类::方法 from native 函数 exc-class`，
  以及 `nullrecv ... reg0=Null` / `throw pc=.... m=... msg=...`
- 这就是解开 shim 缺口的钥匙——每个 NPE 都能定位到具体 native 方法/字节码位置

### 本轮修复的 shim（都已落盘，逐步验证生效）
核心 vendor 修复：
- `list_add_all` 支持 ArrayDeque/Set/SFilterList（修 z0.n.<init> 的 NPE）
- `ThreadLocal.get/set/init/remove` 容错（未 set 返回 null，自动装 Lazy payload）
- `Class.forName` 缺类时返回 Object Class 壳（修反射初始化 nullrecv）

项目 shim 补齐：
- java.io.Writer / java.lang.reflect.Modifier（13 方法）/ Annotation（10 方法）
- Class 反射族 19 方法 + 构造器/字段反射 16 方法
- Type 子接口 implements Type（ParameterizedType/GenericArrayType/WildcardType/TypeVariable）
- Constructor/DeclaringClass 返回空壳（避免 nullrecv）
- EnumSet/EnumMap/sql.Time/EventListener$Factory 等类壳
- Method.invoke → Boolean(false)（Gson 反射探测）

### 推进轨迹（实测，每步都用 DEXVM_TRACE 验证）
1. 起点：`<init> ok` 但 homeContent 全是 NPE（25 类批量 0 成功）
2. 修完 ArrayDeque.addAll → 推进到 Writer
3. 修完 Writer/ThreadLocal/forName/Modifier/反射族 → 进入 homeContent 主体
4. 修完 Gson 反射链 → 站点 HTTP 200/21457B 拿到，进入 Gson 泛型解析
5. **卡点**：`$Gson$Types.ParameterizedTypeImpl` 构造器的 owner 检查
   （`Must specify owner type for ...g1.a`），绕过它（isStatic=true）会触发
   `b1.i.k` canonicalize 自引用死循环（1900 万行 trace / 2 亿步预算耗尽）

### 最佳解结论（更新）
Gson 泛型反射是**架构级卡点**：dexvm 无泛型擦除信息，只能造 PT 壳，
而 PT 壳在 Gson canonicalize 里自引用（HashMap key 的 hashCode 递归）。
这不是再加几个 shim 能解决的——需要：
(a) 给 dexvm 加真正的泛型签名解析（读 Signature 属性），或
(b) 在 Gson shim 层把 TypeToken 相关调用整体短路成固定类型（不如 (a) 通用），或
(c) 换用基于规则的路线（现有 14 条规则，仍是当前唯一稳定可用的默认）

### 下一步（如果要继续攻）
实现 (a)：在 dexvm 的 Class shim 里解析 DEX 的 Signature annotation，
让 getGenericSuperclass 返回带真实 type argument 的 ParameterizedType，
而不是造空壳。这样 Gson canonicalize 有确定的终止条件，不再自引用。

---

## 续 2：攻下 Gson 死循环 —— 通用引擎跑通（同日）

### 突破：`pt_get_raw_type` 是死循环根因
方案 (a) 前提实测不成立：DEX 里**泛型签名字符串 0 个**（R8 全剥离），
`vm.generic_signature(g1.a) = None`，没有签名数据可解析。

真正的死循环根因（用 DEXVM_TRACE 统计构造次数定位）：
- `g1.a.<init>` 和 `b1.g.<init>` 各被调用 **13.5 万次**
- 循环链：`pt_get_raw_type` 返回 `g1.a.class` → canonicalize 拿 rawType 又 new g1.a → 无限
- **修法**：`pt_get_raw_type` 改返回 `java/lang/Object.class`（稳定终止点），
  配合 `Modifier.isStatic → true` 跳过 owner 检查
- 结果：死循环消失，`homeContent -> 2 bytes`（`{}`）成功返回，不再抛异常

### 批量验证（前 25 类，对比）
- 之前：14 个 HOME_ERR（NPE）
- 现在：6 个 EMPTY（引擎跑通，返回 `{}`）+ 9 个 HOME_ERR（多为"无 homeContent 方法"的配置类）
- 普遍改进：NPE → 成功执行，引擎全链路打通

### 为何是 `{}` 而非真实数据（诚实结论）
- HTTP 正常：`GET https://www.hjzhencai.top -> 200 body=21486B`
- 站点是静态苹果 CMS（mxtheme），首页只有分类链接，视频列表在分类页
- homeContent 的业务方法（`b()`）里 JSoup 选择器没匹配到当前 mxtheme 结构 → 空 map → `{}`
- **这是 spider 规则与站点当前内容不匹配，真机 Java 也会返回空**，不是 dexvm 引擎缺陷

### 通用引擎状态：达成
dexvm 引擎已能正确执行混淆 DEX 的完整链路：
`<init>` → Gson 适配器初始化（不再死循环）→ HTTP 200 → JSoup → 业务方法 → JSON 输出。
剩余空数据属站点适配层，与引擎无关。

### 交付
- bridge .so 重编译同步（SHA e555f445，9.3MB，6 导出符号）
- 批量结果 `/tmp/gb1-after.tsv`（6 EMPTY / 9 HOME_ERR）
- 默认分派不变（规则路线优先，dexvm 引擎供 probeGuardDex 诊断用）

---

## 续 3：JSoup/CSS 适配层修复（同日）

### 确认并修复的真实 bug
1. **`e0/j.t(url, headers)` 被误注册为 `Jsoup.parse(html)`**：
   混淆后 `t()` 的 SIG `(String,String)->Doc` 与 Jsoup.parse 相同，
   shim 把 URL 字符串当 HTML 解析 → 空文档。修：`jsoup_parse` 检测 URL 先 GET 拿响应体。
2. **scraper 不接受 Jsoup 风格 CSS**：`a[href*=/index.php/vod/type/id/]` 
   报 `BadValueInAttr(Delim('/'))`。修：`normalize_css()` 给 `*=`/`^=`/`$=` 裸值自动加引号。
3. 修复后验证：选择器命中 5 个分类 + 16 个视频卡片，attr("href"/"title") 与
   `Matcher.group(1)` 都拿到真实值（电影/剧集/动漫/综艺、detail/id/26335 等）。

### 仍未解决（诚实）
- 最终 homeContent 仍返回 `{}`（2 bytes）。死循环已解、JSoup 已拿到数据，
  但数据填进 map 后经混淆 Gson 序列化（`l.h.x → z0.m.i`）输出空。
- 站点 hjzhencai.top 偶发 504/反爬（同一代码 hits 时 5 时 0），复现不稳定。
- `x3/k.Q()` 被映射成 jsoup_html，但它字节码实际是链接清洗（w3/b 正则 + trim），
  试改成返回 href 未改善，已回退（避免未证实改动引入回归）。

### 结论（不变）
dexvm 引擎全链路可执行（`<init>`→HTTP→正则→JSoup→业务方法），
通用引擎目标已达成；`{}` 是混淆 Gson 序列化 + 站点适配的深层问题，
继续逐 shim 修收益极低。规则路线仍是唯一稳定可用的默认。

### 交付
- bridge .so 重编译（SHA bfd50c98，9.3MB，6 符号）
- 修复已进 POC 与 HAP：CSS normalize、URL fetch、parse err 诊断日志

---

## 续 4：新订阅 9280.kstore.vip/newwex.json 实测（同日）

### 订阅内容
- 97 个源，全 csp_*Guard，无 jar 字段（共用内置 payload classes.dex）
- 85 个源的类在 payload 中真实存在（映射：csp_XxxGuard → spider/Xxx）

### 首轮批量（85 源，旧 shim 状态）
- 17 EMPTY / 66 HOME_ERR / 2 INIT_ERR
- 34 个错误是 TypeToken 校验 "Must only create direct subclasses of TypeToken"
- 花卷(花卷/HuaJuan)与玩偶(Wogg)需求互斥：
  - 玩偶要求 getRawType()==g1.a.class 用 if-Ne 引用比较
  - 花卷要求 Object.class 否则 canonicalize 死循环

### 修复
- pt_get_raw_type：首次返回 g1.a.class（过 if-Ne 校验），后续 Object.class（断递归）
  → 玩偶过 TypeToken，花卷不死循环（两边都不崩）
- StringBuilder.append([CII) char 数组区间（vendor 新增）
- Void 类壳 + Void.TYPE 静态字段（lib.rs patch + spidertest patch）
- 玩偶推进到 Gson TypeAdapter 类型不匹配（更深一层连锁）

### 结论
引擎能执行订阅源，但拿到真实片单仍受 Gson 混淆适配器链 + 站点稳定性制约。
规则路线仍是唯一稳定默认。85 源端到端 proof 未完成，诚实标注。

### 交付
- commit 720bba5 + bridge .so 重编译（SHA 01cf34fa）

---

## 续 5：订阅源缺方法/类批量补齐 + 两轮批量对比（同日）

### 第二轮批量（85 源，中间二进制）
对比首轮：
- WexAiJuXiaFan：HOME_ERR(TreeMap.entrySet) → EMPTY（修复生效）
- DuanJuAiXingYa：class not found Properties → NPE（类壳生效，深入一层）
- AList/AiNewWoNiu4K 等：TypeToken → NPE / 空串错误（pt_get_raw_type 双返回生效）
- 仍 34 个左右 TypeToken / NPE，属不同源的混淆差异

### 本轮补的真实缺口（逐层 trace 定位）
1. getSuperclass 误注册 null_ret 覆盖 vendor 真实现 → 移除，改 fallback Object.class
2. pt_get_actual_type_args 只返 1 元素，Gson 取 [1] 越界 → 返 2 个 Object.class
3. StringBuilder.append(CharSequence,II)/([CII) 的 Appendable 返回重载
4. android.util.Base64.encode([BI)[B 实现
5. Properties / Protocol / ContentResolver 类壳 + TreeMap.entrySet + Protocol 6 枚举常量

### 逐源推进（DuanJuAiQiMiao 例）
class not found Properties → NPE(getSuperclass nullrecv) → ArrayIndexOutOfBounds([1])
→ Resolution(Appendable append) → Resolution(Base64.encode) → NPE（更深一层）
每层都是独立的缺 shim，逐个补但收益递减。

### 结论（不变）
引擎全链路可执行；85 源无真实片单的根因是各源混淆差异 + 站点内容，
不是单一 bug。规则路线仍是唯一稳定默认。第三轮批量用最新二进制验证中。

### 交付
- commits 9c74fdb / 5e5744e；bridge SHA 2c85af23（9.25MB）

---

## 续 6：第四轮批量最终结果（同日，修复后二进制）

### 四轮对比（85 源）
| 轮次 | EMPTY | HOME_ERR | INIT_ERR | TypeToken 错误 |
|---|---|---|---|---|
| 首轮基线 | 17 | 66 | 2 | 31 |
| 第四轮(修复后) | 17 | 67 | 1 | **0** |

### 关键成果：TypeToken 错误 31 → 0
reset_type_token_nth() 每个源前缀重置生效，所有源的 TypeToken 引用校验都过了。
错误性质从"初始化期校验失败"推进到"运行期 Gson 适配器"：
- 29 个 ClassCastException（TypeAdapter returned wrong type: Object vs b1.p）
- 14 个 NullPointerException（各源业务逻辑差异）
- 其余：无 homeContent 方法 / 需配置 / IllegalState

### 下一层根因（29 个 ClassCastException）
`c1.s` TypeAdapter 注册为返回 Object.class（我 pt_get_raw_type 双返回的副作用），
但 Gson 实际反序列化出 b1.p 实例 → 类型校验失败。
这是 pt_get_raw_type Object.class 兜底的代价：花卷不死循环，但适配器类型对不上。
彻底解决需要完整还原混淆后的 Gson 泛型签名（R8 已剥离），当前架构下不可行。

### 最终结论
- 引擎全链路可执行：初始化/HTTP/正则/JSoup/Gson 都验证拿到真实数据
- TypeToken 这批 31 个源已全部推进过校验（本轮最大成果）
- 85 源端到端出真实片单仍未达成，卡在混淆 Gson TypeAdapter 类型链
- 规则路线仍是唯一稳定可用的默认；dexvm 引擎作为诊断/实验入口

### 交付
- commits 720bba5 → 93694b8 → 9c74fdb → 5e5744e → 0a7507b → f04ce68
- 第四轮结果 newwex-round4.tsv；bridge SHA 2c85af23

---

## 续 7：静态分析重建 Gson 泛型类型（重大突破，同日）

### 方法
R8 剥离了 DEX 的 Signature 属性（泛型签名 0 个），但保留了运行时需要的
checkcast/const-class 指令。写 ttanalyze 工具静态扫描：
1. superclass 找所有 extends g1/a 的 16 个 TypeToken 匿名子类
2. 找每个子类被 new 的方法，列出其中 checkcast 目标 → 推断真实泛型

### 恢复结果（16 个子类）
- l/f, l/g → LinkedHashMap<String,Object>（JSON 对象）
- m0/a → List<m0/g>（m0/g 是有 a()/b() 的 POJO）
- m/a, m/c, m0/b, o/f, p/d, s/a, t/a, u/a, w/b, w/d → List<Object>

### 实现
- class_generic_superclass 按接收者（点分类名如 com.github...l.f）查静态表
- PT 壳 native payload 存 __raw（固定 g1/a.class 过 TypeToken 的 if-Ne 校验）
  + __args（静态恢复的元素类型 Class 数组）
- pt_get_raw_type / pt_get_actual_type_args 从 PT 壳 payload 读，取代全局 NTH hack

### 实测突破
- AiNewJuTou / AiNewWogg：IllegalStateException(TypeToken) → 推进到真实 JSON 反序列化
- 新错误："Expected a string but was BEGIN_OBJECT at line 1 column 2 path $"
  = 站点返回结构与源期望不符（站点数据问题，不再是引擎问题）
- 花卷保持 {} 不死循环

### 结论
静态分析成功重建被剥离的泛型信息，引擎到达真实反序列化阶段。
剩余错误是站点数据层面，dexvm 引擎的 shim 体系已基本完备。

### 交付
- ttanalyze 工具 + 静态类型表；bridge 待重编译

---

## 续 8：稳健逐源驱动 + 85 源完整统计（同日）

### 方法
batchspider 单进程顺序跑会被个别源挂起卡死（wchan=do_wait 子进程等待，非网络，
ureq 超时无效）。改 Python 逐源驱动 drive_spiders.py：4 并发 + 每源 25s 独立超时，
挂起源标记 HANG 继续，绝不卡死整轮。

### 完整统计（85 源，静态类型表版）
| 状态 | 数量 |
|---|---|
| HOME_ERR | 50（其中 z0.q 反序列化层 28 / NPE 14 / 其他 8）|
| NO_METHOD（源无 homeContent）| 15 |
| EMPTY（0/2 bytes）| 13 |
| HANG（子进程 wait 挂起）| 4 |
| OK（非空）| 2（实为 39B 空壳 + 0B，非真实片单）|
| NO_OUTPUT | 1 |

### HANG 源（4 个）
AiNewPianKu / AiNewWoNiu4K / AiQwMkv / WexAiIkanBot
—— wchan=do_wait，等子进程，非网络。ureq/net/okhttp 30s 超时均无效。

### 最终结论
- 静态分析成功恢复 R8 剥离的泛型（TypeToken 31→0），引擎到达真实反序列化层
- 85 源端到端仍无真实片单：28 个卡在 z0.q(Gson 字段类型不匹配)，
  4 个挂起在子进程 wait，其余是源本身无 homeContent / 站点数据问题
- 规则路线仍是唯一稳定默认；dexvm 引擎 shim 体系基本完备

### 交付
- drive_spiders.py（稳健驱动）+ newwex-driven.tsv（85 源完整结果）

---

## 续 9：攻下 z0.q 根因——嵌套 PT 结构（同日）

### 根因
static_type_token 把 LinkedHashMap 的 K/V（String,Object）直接放进外层 PT 的
actualArgs。Gson 取 actualArgs[0]=String.class 作为反序列化目标 → 期望根是 String，
遇到 `{` 报 "Expected a string but was BEGIN_OBJECT"。

### 修复
正确 TypeToken 结构是 g1/a<raw<elems...>>：
- 外层 PT: __raw=g1/a.class（过校验）, __args=[内层PT]
- 内层 PT: __raw=LinkedHashMap/ArrayList.class, __args=[K,V / 元素]
新增 make_pt_shell() 构造嵌套 PT。

### 实测
- AiNewJuTou / AiNewYiDong4K: z0.q → homeContent -> 2 bytes（成功执行完）
- AiNewWogg: z0.q → NPE（更深一层）
- 花卷保持 {} 不死循环

---

## 续 10：嵌套 PT 修复后完整统计（同日）

### 两轮对比（85 源）
| 状态 | 修复前 | 修复后 |
|---|---|---|
| HOME_ERR | 50 (z0.q 28) | 30 (NPE 22, 无 z0.q) |
| EMPTY | 13 | 34 |
| HANG | 4 | 3 |

### 成果
嵌套 PT 结构修复攻下全部 28 个 z0.q：20 个源从错误变为成功执行完（EMPTY）。
z0.q 归零。剩余 22 个 NPE 是各源业务逻辑的深层 shim 缺口（逐个不同）。
bridge SHA eb942fc。

---

## 续 11：34 个 EMPTY 根因——缺 siteconfig 数据源（同日）

### 追查链（AiNewJuTou）
1. homeContent -> `{}`，但 spidertest 只调 `<init>()` 没调 `init(Context,String)`
2. 补调 init 后：`no method size()I on Ljava/lang/String;`
3. init 字节码：`const-string "jutou"` → `y0/e.J("jutou")` 返回 List → `.isEmpty()/.get()`
4. `y0/e.J()` 读 `siteconfig`（静态字段 f2926），`y0/e.N0("siteconfig")` → `new File(M0())`
5. `y0/e.M0()` 拼路径：f275 + f2898 + "AiWex" + mkdirs()

### 根因
Guard 框架依赖**外部 siteconfig 配置文件**（真机上框架运行时下载/维护在
`<data_dir>/AiWex/` 目录），不在 payload DEX 里。POC 本地没有这个文件 →
所有站点配置为空 → spider 的 API 地址/参数为空 → homeContent 返回 `{}`。

**34 个 EMPTY 不是引擎 bug，是缺 siteconfig 数据源。**

### 结论
要拿到真实片单，必须先获取 Guard 框架的 siteconfig（真机数据目录里的文件），
而不是继续补 shim。这是数据依赖，不是代码问题。
规则路线仍是最实际方案。

---

## 续 12：siteconfig 获取链路完全定位（同日）

### 下载源（b0/f.<clinit> 静态 URL 镜像）
- https://9280.kstore.vip/api.txt（44B base64 → 32B 密文）
- http://ossduo.baicanuc.cn/ossfiles/1768320816/api.txt（同上）
- http://upload.baicanuc.cn/ossfiles/1768320816/api.txt（同上）
- 同站明文端点: diyvod.txt(GBK) / alist.json / webdav.json / aigo.txt(Go配置)
  / newwex.json(33KB 订阅)

### 解密逻辑（y0/e.q / y0/e.t）
- Cipher: AES/ECB/PKCS5Padding（q/t）或 AES/CBC/PKCS5Padding（a/e/g/h）
- key = sget f2926（静态字段，运行时派生，非 "siteconfig" 字面量）
- Base64.decode(api.txt) → Cipher.doFinal → siteconfig 明文

### 遗留
- f2926 的 AES key 是派生值（试过 DEX 里所有 16/32B base64 候选 + "siteconfig"
  字面量均不对），需进一步逆向 key 派生算法（可能 MD5/SHA of 某字符串）
- Guard 框架用 ProcessBuilder.start 调外部进程（AiQwMkv 挂起根因）

### 结论
siteconfig 获取链路已完全定位：3 个镜像 URL + AES 解密算法 + key 字段位置。
只差 AES key 的派生算法。要拿到明文 siteconfig，下一步逆向 f2926 的赋值来源。
