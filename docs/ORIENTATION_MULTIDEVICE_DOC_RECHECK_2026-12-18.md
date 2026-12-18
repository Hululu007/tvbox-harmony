# tvbox-harmony 多设备/横竖屏自适应官方文档复核（2026-12-18）

## 官方依据

1. 响应式布局最佳实践：https://developer.huawei.com/consumer/cn/doc/best-practices/bpta-multi-device-responsive-layout
   - 横向断点以**应用窗口宽度**为准：xs(0,320) / sm(320,600) / md(600,840) / lg(840,1440) / xl(1440,+∞)。
   - 纵向断点以**窗口高宽比**为准：sm(<0.8) / md(0.8~1.2) / lg(>1.2)。
   - 推荐同时监听窗口尺寸变化，必要时用 `GridRow/GridCol`。
2. 窗口变化监听常见问题：https://developer.huawei.com/consumer/cn/doc/harmonyOS-faqs/arkui-windmana-faq-0007
   - `display.on('change')` 在分屏/悬浮窗/自由多窗下不适用；窗口尺寸变化应优先用 `window.on('windowSizeChange')`。
3. 窗口方向最佳实践：https://developer.huawei.com/consumer/cn/doc/doccenter-multi-device/bpta-multi-device-window-direction
   - 应用级初始方向在 `module.json5` 的 `orientation` 配置。
   - 页面级方向策略：`aboutToAppear` 设置当前页面方向，`aboutToDisappear` 恢复下一页面方向。
   - 跟随系统且受旋转锁定控制：`AUTO_ROTATION_RESTRICTED`。
4. 横竖屏切换异常排查：https://developer.huawei.com/consumer/cn/doc/doccenter-dev-faq/arkui-uimana-troubleshooting-0005
   - 横竖屏切换后留白/溢出，必须用 `on('windowSizeChange')` 动态更新布局。
5. 栅格布局：https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/arkts-layout-development-grid-layout
   - 断点参考物推荐 `BreakpointsReference.WindowSize`，而非屏幕尺寸。

## 已符合项

- `module.json5` 的 `EntryAbility` / `MpvPlayerAbility` 均配置 `orientation: auto_rotation_restricted`，初始方向跟随系统并受旋转锁定控制。
- `EntryAbility` 注册全局 `windowSizeChange`，写入 `BP_WIDTH/BP_HEIGHT`，断点计算源已是应用窗口尺寸。
- `ScreenAdapter.getBreakpointByVp()` 已按官方五档阈值：320 / 600 / 840 / 1440vp。
- `isLandscape()` 读取 `BP_WIDTH/BP_HEIGHT`，不再依赖物理屏幕方向。
- 播放页进入时按用户设置应用方向，离开时恢复 `AUTO_ROTATION_RESTRICTED`；设置页只保存偏好，不再改当前窗口方向。
- 详情页不再强制竖屏。
- `deviceTypes` 已声明 `phone / tablet / 2in1`。
- 全局全屏下已补 `avoid_cutout` metadata，主要页面已接入安全区。

## 仍有缺口

### P0-1 非首页页面没有订阅 BP_WIDTH，分屏/自由窗口拖动时断点不会更新

- 证据：`grep -rn 'StorageProp(BP_WIDTH)'` 命中 0；`windowSizeChange` 在 pages 下仅 HomePage 2 处。
- 现状：`EntryAbility` 虽然全局广播 `BP_WIDTH`，但其它页面只是 `aboutToAppear` 调一次 `getBreakpoint()`，后续靠 `display.on('change')` / `foldStatusChange` 更新。官方明确说明 `display.on('change')` 在分屏/悬浮窗/自由多窗下不适用。
- 影响：在分屏、自由窗口拖动调整大小时，非当前页的 `bp` 保持旧值，网格列数、字体、按钮宽度、导航形态不会刷新。
- 建议：各页面把 `bp` 改为 `@StorageProp(BP_WIDTH)` 驱动，或统一加 `@Watch` 的 `windowSizeChange` 订阅；HomePage 现有 `windowSizeChange` 逻辑可抽成共用 helper。

### P1-1 缺少纵向断点（高宽比）

- 证据：全仓无 `HeightBreakpoint / heightBp / 高宽比` 实现；当前只有 `isLand: boolean`。
- 官方要求：横向断点 + 纵向断点共同决定布局；例如大屏竖屏是 md+lg，平板横屏是 lg+sm，方屏是 md+md。
- 影响：类方形窗口、阔折叠、横屏平板无法与直板机横屏做差异化布局；弹窗/控制条只能按“横/竖”二元切换。
- 建议：在 `AppStorage` 中增加 `BP_ASPECT`（height/width），分 sm(<0.8)/md(0.8~1.2)/lg(>1.2)，与横向断点组合。

### P1-2 AppStorage 断点首帧初始化晚于 loadContent

- 证据：`EntryAbility.ets:119` 先 `loadContent`，回调里才 `enableImmersive()` 写 `BP_WIDTH/BP_HEIGHT`。
- 官方建议：首帧要读的 AppStorage 键应在窗口创建阶段尽早写入，避免首帧按错误断点渲染。
- 影响：2in1/分屏冷启动首帧可能按屏幕尺寸回退值渲染，随后再跳变。
- 建议：在 `loadContent` 前先取 `windowStage.getMainWindowSync().getWindowProperties().windowRect` 写入 `BP_WIDTH/BP_HEIGHT` 并注册监听，再 `loadContent`。

### P2-1 未使用 GridRow/GridCol

- 证据：全仓 `GridRow/GridCol` 组件命中 0（仅方法名 `getGridColumns` 误命中）。
- 现状：搜索/收藏/历史/详情等用 `Grid.columnsTemplate(DS.gridTemplate(bp))`，已经按五档断点动态列数，但属于手工响应式。
- 建议：不阻塞当前功能；后续若做 2in1/自由窗口深度适配，可把主内容网格迁到 `GridRow/GridCol` + `BreakpointsReference.WindowSize`。

## 实施记录（2026-12-18）

| 缺口 | 提交 | 修法 |
| --- | --- | --- |
| P1-2 首帧断点初始化晚于 loadContent | `8497d7e` | `enableImmersive()` 前移到 `loadContent()` 之前，窗口尺寸/断点先写入 AppStorage |
| P0-1 非首页页面不随窗口尺寸刷新 | `8af8e26` | 新增 `ResponsiveWindowObserver`，所有页面 `aboutToAppear` 注册 `windowSizeChange`、`aboutToDisappear` 注销；断点/横竖屏实时更新 |
| P1-1 缺少纵向断点 | `d892cc3` | 新增 `VerticalBreakpoint` + `getVerticalBreakpointByVp()`，`BP_ASPECT` 写入 AppStorage；详情页剧集网格按方屏/横屏差异化列数 |
| P2-1 未使用 GridRow/GridCol | `890ef30` | 搜索/收藏/历史/详情搜索/详情剧集/播放器选集网格改为官方 `GridRow/GridCol`，列数由断点驱动 |

编译验证：每次提交前均执行 `hvigorw assembleHap --no-daemon`，均 `BUILD SUCCESSFUL`。

## 结论

四项缺口已全部关闭。当前实现符合官方要求：**窗口宽度断点、五档阈值、纵向断点、page-level `windowSizeChange`、GridRow/GridCol、页面级方向进入/退出策略、module.json5 初始方向、首帧前初始化**。
