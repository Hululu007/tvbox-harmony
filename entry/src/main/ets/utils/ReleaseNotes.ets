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

const NOTE_060: string =
  '0.6.0 更新内容：\n' +
  '· 本地配置与本地包：支持导入本地配置文件与 ZIP 本地包，兼容多种目录结构、前导空格、listFileSync 绝对路径与绝对沙箱路径；按内容识别 JSON，修复「本地仓.txt」被当纯文本导致 0 个源；支持带 // 注释的配置与直播相对路径改写；切换线路显示名称并支持删除；\n' +
  '· 播放器与 mpv：修复 mpv 点击播放无反应、重复启动、PiP 画面比例/尺寸/无画面、横屏安全区与系统栏、播放错误闪现与瞬时错误误报；点击播放立即拉起 mpv，相同参数合并并防抖；缓存提示移到播放器中央并加加载图标；默认播放速度同步读取并传入系统/mpv 播放器；\n' +
  '· 弹幕：弹幕外推按视频播放倍速计算，修复 2x 下抖动；修复 mpv 首次加载竞态导致弹幕不加载；\n' +
  '· 片头片尾：改为分秒数字调整并自动落盘，稳定跳转与配置加载竞态；暂停后不自动拉起 PiP；横屏弹窗居中并适配主题；\n' +
  '· 下载与聚合：详情页新增下载按钮，优先调用 OneDM，支持批量地址与文件名；下载范围/解析进度改用主题化遮罩并拦截返回；聚合搜索改为左侧来源筛选 + 右侧结果；\n' +
  '· 多设备自适应：按 HarmonyOS 7 官方规范改造首页/搜索/收藏/历史/详情/播放器的 GridRow/GridCol 与纵向断点，监听窗口尺寸与密度变化并避让安全区；2in1 设备形态声明；恢复首页三栏分区与通栏 Banner；\n' +
  '· 网盘能力：新增光鸭云盘、联通云盘 Cookie 配置与直链解析；重写 115 分享链接解析；UC 增加 TV Token 手动配置、扫码自动获取与过期自动刷新；全部网盘凭证同步到 T4 后端与内嵌 JVM 文件凭证，UC TV Token 一并桥接；\n' +
  '· 设置：通用设置新增「清除缓存与数据」，一键清理配置、数据库、文件与缓存并重启恢复初始状态；\n' +
  '· 图标与合规：重新设计应用图标（深海蓝青渐变 + 玻璃光环播放键）；补全版权声明、修改说明、第三方许可正文与自研边界，移除许可不明的 libwexproxy.so；\n' +
  '· 影片信息：移除 apizero / Fanart.tv / TVMaze，新增 Bangumi 资料源；两个播放器加入封面淡入淡出转场。';

const NOTE_050: string =
  '0.5.0 更新内容：\n' +
  '· 播放器：统一系统画中画，退桌面继续播放、回应用恢复；修复 mpv PiP 比例与反复进入失效；新增中央悬浮播控、锁屏、三态横竖屏、默认播放速度、片头片尾跳过（自定义秒数 / mm:ss）；\n' +
  '· 弹幕：支持用户自配 API、本地 XML/JSON、B站 XML 与 dandanplay / danmu_api 兼容接口；播放页弹幕开关；数字字号、透明度、速度、显示区域、随机颜色；60fps 渲染、文本宽度缓存、轨道防重叠与溢出丢弃；\n' +
  '· 字幕：两个播放器支持在线搜索与本地字幕，TheSubtitleDB 免 key、字幕共享计划索引与 gh-proxy 加速；自动匹配已下载字幕并直接加载；\n' +
  '· 设置：播放设置独立分页，新增系统音效开关；备份还原独立分页，支持多版本时间戳备份、WebDAV / 本地导出导入、退出自动备份、恢复后重载配置；设置页左右滑动切换；\n' +
  '· 新增轻启检查更新，商店未上架时回退 GitHub 发布页；\n' +
  '· 收藏与历史封面缺失自动补全，保存时不再覆盖已有封面。';

const NOTES: Record<string, string> = {
  '0.6.0': NOTE_060,
  '0.5.0': NOTE_050,
  '0.2.0': NOTE_020,
  '0.1.0': NOTE_010
};

/** 版本顺序：从新到旧（About 页展示用） */
const VERSION_ORDER: string[] = ['0.6.0', '0.5.0', '0.2.0', '0.1.0'];

/** 取对应版本的更新说明；未登记版本不虚构内容，只提示在关于页查看完整历史 */
export function releaseNotesFor(version: string): string {
  const note: string | undefined = NOTES[version];
  if (note !== undefined && note.length > 0) return note;
  return '已更新到 ' + version + '。本次为维护更新，完整版本历史可在「设置 → 关于 → 查看更新说明」中查看。';
}

/** 全部版本更新内容（打包在 App 内，About 页一次看全） */
export function allReleaseNotes(): string {
  const parts: string[] = [];
  for (const v of VERSION_ORDER) {
    const note: string | undefined = NOTES[v];
    if (note !== undefined && note.length > 0) parts.push(note);
  }
  return parts.join('\n\n');
}
