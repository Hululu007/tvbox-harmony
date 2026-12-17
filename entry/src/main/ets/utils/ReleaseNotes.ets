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

const NOTES: Record<string, string> = {
  '0.1.0': NOTE_010
};

/** 取对应版本的更新说明；未登记版本给出保守的通用提示，不虚构内容 */
export function releaseNotesFor(version: string): string {
  const note: string | undefined = NOTES[version];
  if (note !== undefined && note.length > 0) return note;
  return '已更新到 ' + version + '。详细变更请查看项目仓库的更新记录。';
}
