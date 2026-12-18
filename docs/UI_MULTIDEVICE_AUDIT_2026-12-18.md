# tvbox-harmony UI 多设备自适应审计报告（2026-12-18）

## 范围与依据

- 项目：`/vol3/1000/hermes/tvbox-harmony`，HEAD `7dc4b3e`
- 范围：`entry/src/main/ets/pages` 17 个页面、`components` 10 个组件、`utils/ScreenAdapter.ets`、`utils/DesignSystem.ets`、`EntryAbility.ets`、`MpvPlayerAbility.ets`、`module.json5`
- 官方依据：
  - 栅格布局 GridRow/GridCol：https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/arkts-layout-development-grid-layout
  - 响应式布局（横向/纵向断点、窗口宽度优先）：https://developer.huawei.com/consumer/cn/doc/doccenter-multi-device/bpta-multi-device-responsive-layout
  - 安全区域 expandSafeArea / avoid_cutout：https://developer.huawei.com/consumer/cn/doc/harmonyos-references/ts-universal-attributes-expand-safe-area
  - 沉浸式效果（setWindowLayoutFullScreen + getWindowAvoidArea）：https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/arkts-develop-apply-immersive-effects
- 机器基线：`python3 scripts/ui-audit.py` → P0 4 / P1 1 / P2 1（硬编码色值、热区、字号、圆角、按压反馈；非本报告重点）
- 说明：本报告只审计手机 / 平板 / 折叠 / 分屏 / 自由窗口下的布局与安全区，不修改业务代码。键盘、挖孔等结论需真机最终确认。

## 已具备的能力

- `ScreenAdapter.ets` 使用 vp 宽度而非物理 px 计算断点，并提供上/下/左/右安全区读取函数。
- 11/17 个页面已接入 `getTopSafeAreaVp/getBottomSafeAreaVp` 与 `avoidAreaChange`：Home、Detail、Search、Favorite、History、Settings、Player、LivePlay、BiliLogin、PanLogin、PanConfig。
- `HomePage` 是唯一注册 `windowSizeChange` 的页面，并按窗口宽计算网格列数；横屏时底部导航改为右侧竖排胶囊。
- `DetailPage` 已按 `isWide(bp)` 做宽屏左右两栏布局。
- `SearchPage/FavoritePage/HistoryPage` 使用 `DS.gridTemplate(bp)` 切换网格列数。
- `SettingsPage` 大多数弹窗使用 `DS.dialogMaxWidth(bp)`。
- `MpvPlayerPage` 由独立 `MpvPlayerAbility` 加载，未开启全屏，由系统自动避让安全区；当前不是缺陷，仅作防回归项。

## P0

### P0-1 全局全屏下仍有 4 个页面完全未做安全区避让

- 文件：
  - `entry/src/main/ets/pages/BackupRestorePage.ets:14-30`
  - `entry/src/main/ets/pages/PanBrowsePage.ets:82-147`
  - `entry/src/main/ets/pages/WebDavBrowsePage.ets:82-147`
  - `entry/src/main/ets/pages/JvmTestPage.ets:164-235`
- 问题：`EntryAbility.ets:139` 全局 `setWindowLayoutFullScreen(true)` 后，ArkUI 不再自动避让状态栏/导航条。上述页面没有 `ScreenAdapter` import、没有 inset、没有 `avoidAreaChange`。顶栏分别只有 52/56vp 高且 padding 只含 left/right；`JvmTestPage` 只有通用 `.padding(16)`。
- 影响：状态栏压住返回箭头和标题；底部输入框/列表项被手势条遮挡；挖孔屏横屏时可能被挖孔覆盖。
- 建议：参照 `DetailPage` 接入 `getTopSafeAreaVp/getBottomSafeAreaVp/getLeftSafeAreaVp/getRightSafeAreaVp` + `avoidAreaChange`；顶栏高度改 `52/56 + topInset`，滚动容器底部加 `bottomInset`，并在 `aboutToDisappear` 解绑监听。

### P0-2 断点基于屏幕宽度而非应用窗口宽度，且仅首页监听 windowSizeChange

- 文件：`entry/src/main/ets/utils/ScreenAdapter.ets:15-30`、`entry/src/main/ets/pages/HomePage.ets:308`
- 问题：`getBreakpoint()` 使用 `display.getDefaultDisplaySync().width/density` 计算 vp 宽度；官方要求断点以应用窗口宽度为准。全仓 `windowSizeChange` 仅 HomePage 两处（注册/解绑），其余页面只注册 `display.on('change')` 或 `foldStatusChange`。
- 影响：分屏、自由窗口、悬浮窗拖动 divider 时，`display.on('change')` 不触发；页面断点停在进入时的旧值，列数/按钮宽/弹窗宽不随窗口变化。
- 建议：入口页注册一次 `windowSizeChange`，`px2vp` 后写入 `AppStorage(BP_WIDTH)` 单键广播；各页用 `@StorageProp(BP_WIDTH)`，值真变才重绘。

## P1

### P1-1 缺少 `avoid_cutout` metadata，挖孔避让代码空转

- 文件：`entry/src/main/module.json5:7-16`
- 问题：metadata 只有 `network_config` 与 `ohos.arkui.UIMaterial.state`；全仓 `avoid_cutout` 0 命中。官方说明 API12 起须配置该 metadata 才把挖孔视为避让区。
- 影响：`ScreenAdapter.ets` 中 `TYPE_CUTOUT` 读取在真机上可能恒为 0，横屏挖孔遮挡风险无法通过现有代码解决。
- 建议：增加 `{ "name": "avoid_cutout", "value": "true" }`，真机验证横竖屏与左右避让。

### P1-2 断点仅 sm/md/lg 三档，缺 xs 与 xl

- 文件：`entry/src/main/ets/utils/ScreenAdapter.ets:8,20-26`、`entry/src/main/ets/utils/DesignSystem.ets:9-13`
- 问题：`Breakpoint = 'sm'|'md'|'lg'`，阈值仅 600/840vp；官方推荐 xs(0-320)/sm(320-600)/md(600-840)/lg(840-1440)/xl(1440+)。
- 影响：≥1440vp 大屏/2in1 没有专属档位；<320vp 窄分屏并入 sm。
- 建议：扩展为 xs/sm/md/lg/xl，DS 各 token 与 `gridColumns` 同步补档。

### P1-3 大屏导航形态按 `isLand`（物理宽>高）判定，平板竖屏仍用底部导航

- 文件：`entry/src/main/ets/pages/HomePage.ets:1096,1129-1139`
- 问题：`BottomTabBar()` 用 `if (this.isLand)` 决定右侧竖排；`isLand` 由 `widthPx > heightPx` 计算。平板/折叠展开竖屏虽宽≥840vp 但 `isLand=false`，落到底部横排胶囊。
- 建议：改为按窗口宽度断点（md/lg）判定侧边栏，外层 `Stack.alignContent` 与内容区 padding 同步切换。

### P1-4 详情页剧集网格与按钮固定尺寸，窄窗口/大屏都不理想

- 文件：`entry/src/main/ets/pages/DetailPage.ets:513-517,764-765,789-790,981`
- 问题：剧集网格固定 4/5/6 列；LG 时两个按钮 `.layoutWeight(0).width(260)`。分屏窄窗口但仍判为 lg 时，6 列 + 两个 260vp 按钮会挤压剧集名和按钮。
- 建议：改用 `GridRow/GridCol` 的 `span`，按钮改 `layoutWeight(1)` 或按窗口宽计算。

### P1-5 播放器选集网格写死 5 列

- 文件：`entry/src/main/ets/pages/PlayerPage.ets:2994`
- 问题：`.columnsTemplate('1fr 1fr 1fr 1fr 1fr')` 固定 5 列，maxHeight 260 不随断点变化。
- 影响：窄分屏每格约 60vp，剧集序号/标题被截断；大屏不增加列数。
- 建议：按 `BP_WIDTH` 动态算列，或改 `GridRow/GridCol`。

### P1-6 PlayerPage / LivePlayPage 缺横屏左右安全区

- 文件：`entry/src/main/ets/pages/PlayerPage.ets:14,414-439`、`entry/src/main/ets/pages/LivePlayPage.ets:16,236-252`
- 问题：顶部/底部 inset 已处理，但未引入 `getLeftSafeAreaVp/getRightSafeAreaVp`；控制条左右 padding 固定 12/16/8vp。LivePlayPage 的 `avoidCb` 还会无条件把 `topSafe` 写成 `getTopSafeAreaSync(win)`，横屏状态栏移到侧边时返回 0，顶部 padding 被清零。
- 建议：补左右 inset 并应用到控制条；`avoidAreaChange` 的 TYPE_SYSTEM/TYPE_CUTOUT 分支读取 `leftRect/rightRect`；横屏时按方向分别取 top/left/right。

### P1-7 多个页面完全无断点适配，固定宽度面板在窄窗口溢出

- 文件：`entry/src/main/ets/pages/LivePlayPage.ets:1949,2012,2069`、`pages/PanBrowsePage.ets:107,134,143`、`pages/WebDavBrowsePage.ets:82-147`、`pages/BackupRestorePage.ets`、`pages/BiliLoginPage.ets`、`pages/PanLoginPage.ets`、`pages/FloatPlayerPage.ets`、`pages/JvmTestPage.ets`
- 问题：这些页面没有 `getBreakpoint`/窗口宽判断；LivePlayPage 弹层写死 280/240/320vp 且用 `margin right:100` 锚定。
- 建议：面板改百分比 + `constraintSize({ maxWidth })`，锚定偏移按窗口宽计算；统一接 `BP_WIDTH`。

### P1-8 收藏/历史/搜索/详情结果网格依赖可能过期的 bp

- 文件：`entry/src/main/ets/pages/FavoritePage.ets:211`、`HistoryPage.ets:278`、`SearchPage.ets:405`、`DetailPage.ets:576`
- 问题：网格列数来自 `DS.gridTemplate(this.bp)`，而 bp 的更新依赖 display 监听；分屏 resize 不触发。LG 时 9 列在 840vp 窗口每格不足 90vp。
- 建议：网格 span 直接绑定 `BP_WIDTH`；为 xl 档增加列数，窄窗口按实际宽度动态算列并设最小卡片宽。

### P1-9 设备类型只声明 phone/tablet

- 文件：`entry/src/main/module.json5:17-20`
- 问题：`deviceTypes` 只有 `phone`、`tablet`，未声明 `2in1`。
- 影响：官方多设备场景中的 PC/2in1 形态不在声明范围内，无法验证 xl(≥1440vp) 与键鼠/自由窗口适配。
- 建议：若产品要求支持 2in1，补 `"2in1"` 并适配 xl 断点；若不要求，在 README 明确支持范围。

### P1-10 全局未配置键盘避让模式

- 文件：`entry/src/main/ets/entryability/EntryAbility.ets:134-147`
- 问题：全仓 `setKeyboardAvoidMode/KeyboardAvoidMode` 0 命中。含 TextInput 的页面包括 PanBrowsePage、WebDavBrowsePage、MpvPlayerPage、PlayerPage 等。
- 建议：显式 `setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE 或 OFFSET)`，真机验证键盘弹出时输入框与按钮不被遮挡。

## P2

- P2-1 全仓未真正使用 `GridRow/GridCol`：grep 命中 2 处均为 `getGridColumns` 方法名，组件使用 0 处。官方建议用栅格统一管理断点。
- P2-2 无纵向断点（高宽比 sm/md/lg），横竖屏仅二元 `isLandscape()`（`utils/ScreenAdapter.ets:56-63`），方屏/近 1:1 小窗无法表达。
- P2-3 大屏内容限宽只覆盖设置页（`SettingsPage.ets:3243`），Home/Detail/Favorite/History/Search 主内容在 ≥1440vp 全宽铺开。
- P2-4 播放器次要控件显隐仍取物理方向 `isLand`（`PlayerPage.ets:2742`、`MpvPlayerPage.ets:1121`），分屏/自由窗口下可能错态。
- P2-5 部分弹窗/面板宽度硬编码：`MpvPlayerPage.ets:1316,1411` 的 `maxWidth: 520`、`SettingsPage.ets:2531,2611,2944` 等；应统一走 `DS.dialogMaxWidth(bp)` 或百分比。
- P2-6 10/11 个已处理页面 `topInset` 初值为 0，首帧可能压标题；仅 `DetailPage.ets:66` 有 38vp 兜底。建议由 EntryAbility 预置安全区到 AppStorage。
- P2-7 BiliLogin/PanConfig/PanLogin 的左右安全区只在初始化时算一次，转屏/折叠后不重算。
- P2-8 FloatPlayerPage/MpvPlayerPage 当前运行于非全屏窗口，系统自动避让；若未来改从主 Ability 路由进入，需补 inset（防回归）。

## 核实为非缺陷 / 需真机确认

- `EntryAbility` 全局 `setWindowLayoutFullScreen(true)` 后，各页通过 `getWindowAvoidArea` 自避让，是官方允许方案之一，不单独判缺陷。
- 全仓 `expandSafeArea` 0 命中，因此不存在滚动容器内 `expandSafeArea` 扩展失效问题；沉浸靠 padding 实现。
- `MpvPlayerPage` 由 `MpvPlayerAbility` 加载且未开启全屏，当前不需要补主窗口 inset。
- `avoid_cutout` 与键盘避让结论需真机最终确认；静态审计只确认代码未配置。

## 建议修复顺序

1. P0-1：4 个无安全区页面（状态栏/导航条遮挡是用户直接可见问题）。
2. P0-2：全局 `BP_WIDTH` 广播（一次性解决分屏/自由窗口断点过期）。
3. P1-1 / P1-10：metadata 与键盘避让（配置量小、风险低）。
4. P1-3 / P1-4 / P1-5 / P1-6：平板导航、详情页与播放器控制区。
5. P2：栅格化、纵向断点、限宽居中、弹窗宽度统一。

## 修复实施记录（2026-12-18）

已提交并逐阶段构建、安装到真机：

- `f08307a` P0：全局窗口尺寸广播 + 五档断点 + 4 个无安全区页面接入安全区 + `avoid_cutout` metadata。
- `9774b21` P1：HomePage 侧栏按窗口断点判定；DetailPage 剧集网格 2/3/4/5/6 列且按钮改为弹性宽度；PlayerPage 选集网格按断点 2/3/4/5/6 列；两个播放器的次要控件按窗口宽度显示；PlayerPage/LivePlayPage 补横屏左右安全区。
- `84de8ee` P1：主窗口与 mpv 独立窗口均启用 `KeyboardAvoidMode.RESIZE`。
- `83d3fcb` P1：`deviceTypes` 增加 `2in1`。

最终 HAP：`/vol2/1000/DevEco/hap/com.wyf.tvbox-0.5.0-20261218-201140.hap`  
SHA256：`d97063029dce4850d2f9c2c4f9c4e191c3c379f397ca1dfbf2c0bd72619ec9b4`  
4 次构建均 `BUILD SUCCESSFUL`，4 次安装均 `install bundle successfully`，每次安装后已 `aa force-stop com.wyf.tvbox`。

尚未实施（本次不改，避免大范围重写引入回归）：

- P2-1：全量迁到 `GridRow/GridCol`（当前仍用自定义 `columnsTemplate`，但已按五档断点动态算列）。
- P2-3：大屏内容限宽居中（仅设置页已有）。
- P2-5：个别弹窗硬编码宽度统一走 `DS.dialogMaxWidth`。
- P2-6/P2-7：首帧安全区初值与 Login/网盘配置页左右安全区转屏重算。
