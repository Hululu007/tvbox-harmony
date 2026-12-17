/**
 * 版本说明与首次启动版权声明。
 * 纯字符串模块，不 import ArkUI，首页与设置页共用。
 */

export const FIRST_LICENSE_NOTICE: string =
  '版权声明\n\n' +
  '鸿视（TvBoxHarmony）是开源的影视聚合播放框架，本项目本身不包含任何影视资源、未存储或分发任何影视内容，也不提供版权内容的下载服务。\n\n' +
  '所有片单、封面与播放地址均来自用户自行配置的第三方订阅源；请遵守当地法律法规及订阅源服务条款，并自行判断内容的合法性与可用性。\n\n' +
  '继续使用该声明表示你已理解上述说明。';

const NOTE_010: string =
  '0.1.0 更新内容：\n' +
  '· 支持 JSON/XML、JS、drpy、csp_* jar / Guard 等多种订阅源；\n' +
  '· 内嵌 JVM + 运行时 dex2jar，补上 TVBox 生态 Java 源解析链路；\n' +
  '· JS 引擎改为 native QuickJS，修复 WebView 白屏与异步脚本失败；\n' +
  '· 新增全源检测、逐源诊断、诊断导出与 JVM Spider 诊断入口；\n' +
  '· 首页/直播/播放/设置界面按 HarmonyOS 7 规范重构，支持横竖屏与折叠屏。';

const NOTE_020: string =
  '0.2.0 更新内容：\n' +
  '· HarmonyOS 7 液态玻璃：接入沉浸材质场景映射、顶部玻璃栏与材质强度设置；栏体随滚动自动隐藏，下滑显示，并修复遮挡横幅正文；\n' +
  '· 播放器：接入 mpv-arkts 可选内核，可在设置中切换 AVPlayer / mpv；控件对齐 AVPlayer，修复 mpv_create 失败、ability 复用参数刷新、详情页直接启动与切集标题更新；\n' +
  '· 历史续播：记录源地址、集数与播放进度，点击历史直接续播；按当前默认播放器启动，跨 AVPlayer / mpv 不再出现黑色桥接页；\n' +
  '· 网盘能力：扩展播放结果契约，支持清晰度 / 线路 / 字幕 / 续播字段；播放失败可自动切换网盘线路；\n' +
  '· 新增 AList v3 与 WebDAV 目录浏览，可直接播放网盘视频；本地代理支持请求头注入与 Range 透传；\n' +
  '· AList / WebDAV 配置并入「Cookie 配置」，与其他网盘凭证样式统一，输入框改为紧凑单行；\n' +
  '· 配置订阅：支持多仓 / 变体源（urls、storeHouse、数组、纯文本列表与图片封装 JSON）；\n' +
  '· 底部导航按 legado-harmony 悬浮胶囊规范重做并水平居中。';

const NOTES: Record<string, string> = {
  '0.2.0': NOTE_020,
  '0.1.0': NOTE_010
};

/** 取对应版本的更新说明；未登记版本给出保守的通用提示，不虚构内容 */
export function releaseNotesFor(version: string): string {
  const note: string | undefined = NOTES[version];
  if (note !== undefined && note.length > 0) return note;
  return '已更新到 ' + version + '。详细变更请查看项目仓库的更新记录。';
}
