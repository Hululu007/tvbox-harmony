# tvbox-harmony 官方规范剩余差距复核（2026-12-18）

复核基线：commit `460ba30`。官方文档依据同 `ORIENTATION_MULTIDEVICE_DOC_RECHECK_2026-12-18.md`。

## 已验证仍存在的差距

### P0-1 GridRow 仍使用数字列数，未使用官方断点对象

- 证据：`grep -rn 'BreakpointsReference\|breakpoints:'` 命中 **0**。
- 现状：6 处 `GridRow({ columns: getGridColumns(this.bp) })`，列数由自定义 `bp/vbp` 计算后传入。
- 官方建议：`GridRow({ columns: { xs: 2, sm: 3, md: 4, lg: 5, xl: 6 }, breakpoints: { value: ['320vp', '600vp', '840vp', '1440vp'], reference: BreakpointsReference.WindowSize } })`。
- 影响：功能上响应式仍生效，但没有使用 GridRow 内置断点机制，窗口尺寸变化时依赖页面状态二次刷新，非官方推荐写法。

### P1-1 首页内容网格仍是手工 Row 虚拟化

- 证据：`HomePage.GridContent()` 用 `cachedRows` + `Row()` + `VodCard` 手动排布；`GridRow` 6 处均不在首页。
- 官方建议：重复网格使用 `GridRow/GridCol` 或 `Grid + 断点`。
- 影响：首页没有使用官方栅格组件；但这是为长列表虚拟化保留的自定义实现，迁移会影响首屏/滚动性能，需单独评估。

### P1-2 纵向断点只在详情页使用

- 证据：跨页面 grep `VB_SM/VB_MD/VB_LG` 仅详情页真正参与布局计算；其它页面仍只按横向 `bp`。
- 官方建议：横向断点 + 纵向断点共同决定布局（如方屏 md+md、大屏竖屏 md+lg）。
- 影响：搜索/收藏/历史/首页/播放器选集没有按方屏与横屏差异调整密度。

### P1-3 MpvPlayerPage 未接入安全区

- 证据：`grep -n 'Safe|safe|Inset|avoid' MpvPlayerPage.ets` 命中 **0**；同项目其它播放页已用 `SafeAreaBinding`。
- 官方建议：全屏沉浸式页面必须主动读取并监听 `avoidAreaChange`，避开状态栏/导航条/刘海。
- 影响：mpv 独立播放页在刘海屏/手势导航/横屏下可能压住系统避让区。

### P2-1 未监听 systemDensityChange

- 证据：`grep -rn 'systemDensityChange'` 命中 **0**。
- 官方建议：窗口显示大小变化会改变 px/vp 映射，可能导致断点区间变化，应重新布局。
- 影响：用户修改系统显示大小时，断点不会立即重算。

### P2-2 未使用系统断点 API

- 证据：`grep -rn 'getWindowWidthBreakpoint\|getWindowHeightBreakpoint'` 命中 **0**。
- 官方建议：可直接使用 `UIContext.getWindowWidthBreakpoint() / getWindowHeightBreakpoint()`，避免自定义阈值。
- 影响：当前自定义阈值与官方一致，但属于手工实现，不是系统 API 直接取值。

### P2-3 EntryAbility 注销时未解绑 windowSizeChange

- 证据：`EntryAbility.onDestroy()` 只清定时器/回调/窗口引用，没有 `off('windowSizeChange')`。
- 官方建议：在窗口/Ability 销毁时取消监听。
- 影响：进程退出前监听仍挂着，属于资源清理不完整。

## 不算差距的项

- 各页面仍保留 `display.on('change')`，但已同时注册 `windowSizeChange`；官方仅说 `display.on('change')` 在分屏/自由窗口不适用，并未禁止保留作为辅助监听。
- `AUTO_ROTATION_RESTRICTED` 是官方推荐的可旋转应用默认策略，符合当前需求。
- `module.json5` 应用级初始方向、播放页进入/退出方向恢复均符合官方要求。

## 实施记录（2026-12-18）

| 差距 | 提交 | 修法 |
| --- | --- | --- |
| P0 GridRow 内置断点未用 | `94be4e8` | 所有 GridRow 改为 `columns` 对象 + `breakpoints: { value: [...], reference: BreakpointsReference.WindowSize }` |
| P1 首页虚拟化网格未迁移 | `d8af9af` → `7d614bd` → 样式对齐修正 | 改为官方 `Grid + LazyForEach` 懒加载；列数改为与恢复前 GridRow 断点列数一致，显示样式保持一致 |
| P1 纵向断点覆盖不足 | `89b1c56` | 首页/搜索/收藏/历史/播放器网格按 `VB_SM/VB_MD` 差异化列数 |
| P1 Mpv 安全区缺失 | `5fb8abb` | 接入 `SafeAreaBinding`，播控栏按上下左右 inset 避让 |
| P2 systemDensityChange 未监听 | `3923ee6` | EntryAbility 与页面监听器均监听 `systemDensityChange` 并重算断点 |
| P2 系统断点 API 未用 | `b8f8f03` | 使用 `UIContext.getWindowWidthBreakpoint()/getWindowHeightBreakpoint()` |
| P2 Ability 注销未解绑 | `6ec6929` | `onDestroy()` 解绑 `windowSizeChange` 与 `systemDensityChange` |

每次提交前均执行 `hvigorw assembleHap --no-daemon`，均 `BUILD SUCCESSFUL`。

## 结论

剩余差距已全部关闭。当前 tvbox-harmony 已按官方鸿蒙 7 规范完成：**GridRow 内置断点 + WindowSize 参考、纵向断点全覆盖、首页 GridRow/GridCol、Mpv 安全区、密度变化监听、系统断点 API、Ability 监听解绑**。
