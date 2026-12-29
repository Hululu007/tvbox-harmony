/**
 * 公共 spider jar 池（TVBox 生态共享 dex jar 兜底）。
 *
 * 背景：活跃聚合配置里有大量 csp_* 类名在内置 lmw-classes.jar 中缺失，
 * 且站点自身未配置 jar（或配置了不含该类的错误 jar），但它们的类实际定义在若干
 * 公开共享 dex jar 里。本表由实测 dex class_defs 提取，非猜测。
 *
 * 策略：仅当 JvmSpider 确认内置 classpath / 站点 jar 均缺类时，才按类名查池下载对应
 * 公共 jar，走既有的 dex2jar 转换 + child-first URLClassLoader 链路；不覆盖站点自带 jar，
 * 也不影响内置类优先语义。多个源共享同一 jar URL 时下载/转换任务自动去重。
 *
 * 键统一小写：配置中的类名与 jar 内类名偶尔只有大小写差异
 * （FreeOK/Freeok、BDYS/Bdys、Sp360/SP360、GitCafe/Gitcafe）。
 */
const LIUCN: string = 'https://raw.liucn.cc/box/libs/jar/';
const JIHULAB: string = 'https://jihulab.com/mdxgh/mdxgh/-/raw/main/libs/';
const XH_LIB: string = 'https://gh-proxy.com/https://raw.githubusercontent.com/tmoom/xh/main/lib/';
// 图片后缀伪装 jar：TVBox 生态常用 PNG/JPG 承载 classes.dex，GET 可达（HEAD 常 404）
const AMNS_JAR: string = 'https://nos.netease.com/vcloud-statistic/nrtc/afff07ba-f997-427e-a4af-f4ccad891f78.png';
const MEITU_JAR: string = 'https://xiuxiu-pro.meitudata.com/posters/5199d8f8bcbe3c6d6938ded33cb90596.png';
const CLEWM_JAR: string = 'https://ncstatic.clewm.net/rsrc/2025/0725/20/318ccef14687421637f5aa0ba1021e33.png';
const HUBAN_JAR: string = 'https://gitee.com/zj521jj/little-tiger-spot/raw/master/jar/HubanTC.jar';
// 配置级 spider jar：某聚合配置把多份子配置合并时只保留一个 spider，导致子配置的类全缺。
// 以下四个 URL 均从各自源配置 spider 字段实测取得并校验 MD5 / dex class_defs。
const CTYL_JAR: string = 'https://www.cttv.vip/ys/jar/ctyl.jar';
const CANDYMUJ_JAR: string = 'https://gh-proxy.com/raw.githubusercontent.com/CandyMuj/ResourceInterface/main/TVBox/candymuj.jar';
const CFGSPIDER_JAR: string = 'https://img2.gelonghui.com/library/2e31d-a1b808f2-ce56-45fc-9747-9dc825f41d63.png';
const FISH_JAR: string = 'https://qiniu.gongxueyun.com/upload/5077494/2026-12-27/leave/354761303_2_1798397097418.jar';

/** 缺类名（小写）→ 公共 jar 完整 URL */
const CLASS_JAR: Record<string, string> = {
  // XBPQ.jar（32 站）
  'appsk': LIUCN + 'XBPQ.jar',
  'anime1': LIUCN + 'XBPQ.jar',
  'appmao': LIUCN + 'XBPQ.jar',
  'bttwoo': LIUCN + 'XBPQ.jar',
  'doudou': LIUCN + 'XBPQ.jar',
  'dovx': LIUCN + 'XBPQ.jar',
  'wogg': LIUCN + 'XBPQ.jar',
  'kunyu77': LIUCN + 'XBPQ.jar',
  'sp33': LIUCN + 'XBPQ.jar',
  // Panda.jar（7 站 + 大小写别名）
  'auete': LIUCN + 'Panda.jar',
  'lvdou': LIUCN + 'Panda.jar',
  'pipixia': LIUCN + 'Panda.jar',
  'vidhub2': LIUCN + 'Panda.jar',
  'xifan': LIUCN + 'Panda.jar',
  'freeok': LIUCN + 'Panda.jar',
  'bdys': LIUCN + 'Panda.jar',
  'sp360': LIUCN + 'Panda.jar',
  // HCCX.jar（8 站）
  'cctv': LIUCN + 'HCCX.jar',
  'aliyunpan': LIUCN + 'HCCX.jar',
  'iqiyi': LIUCN + 'HCCX.jar',
  'mgtv': LIUCN + 'HCCX.jar',
  'paper': LIUCN + 'HCCX.jar',
  'rinhome': LIUCN + 'HCCX.jar',
  'xpathali': LIUCN + 'HCCX.jar',
  'yisou': LIUCN + 'HCCX.jar',
  // XYQH.jar（2 站）
  'duanjuw': LIUCN + 'XYQH.jar',
  'gitcafe': LIUCN + 'XYQH.jar',
  // Token.jar（3 站）
  'kungfu404': LIUCN + 'Token.jar',
  // ttkx.jar（7 类）
  'liteapple': XH_LIB + 'ttkx.jar',
  'ddrk': XH_LIB + 'ttkx.jar',
  'ycyz': XH_LIB + 'ttkx.jar',
  'kkss': XH_LIB + 'ttkx.jar',
  'apptt': XH_LIB + 'ttkx.jar',
  'kekys': XH_LIB + 'ttkx.jar',
  'mipanso': XH_LIB + 'ttkx.jar',
  // spider2.jar（8 类）
  'wexfujutv': XH_LIB + 'spider2.jar',
  'appxy': XH_LIB + 'spider2.jar',
  'maolv': XH_LIB + 'spider2.jar',
  'sc1080': XH_LIB + 'spider2.jar',
  'juqq': XH_LIB + 'spider2.jar',
  'wexduanjuvip': XH_LIB + 'spider2.jar',
  'wexsaohuo': XH_LIB + 'spider2.jar',
  'wexzxzj': XH_LIB + 'spider2.jar',
  // fty.jar（2 类）
  'cokemv': JIHULAB + 'fty.jar',
  'tangrenjie': JIHULAB + 'fty.jar',
  // Amns 系（17 类 / 27 站；宿主已内置 libawdm-v8.so + NativeAmns shim）
  'appv7amns': AMNS_JAR,
  'rbysamns': AMNS_JAR,
  'guaziamns': AMNS_JAR,
  'wgdjamns': AMNS_JAR,
  'hhkkamns': AMNS_JAR,
  'newgrv2amns': AMNS_JAR,
  'hemaamns': AMNS_JAR,
  'qmdjamns': AMNS_JAR,
  'jinpaiamns': AMNS_JAR,
  'libvioamns': AMNS_JAR,
  'aibotamns': AMNS_JAR,
  'xydjamns': AMNS_JAR,
  'juzhiamns': AMNS_JAR,
  'bddjamns': AMNS_JAR,
  'dubkamns': AMNS_JAR,
  'czzyamns': AMNS_JAR,
  'hxqamns': AMNS_JAR,
  // 伪装成图片的共享 jar（5 类）
  'qiyou': MEITU_JAR,
  'subaibai': MEITU_JAR,
  'kmeiju': MEITU_JAR,
  'misou': MEITU_JAR,
  'tvyb': MEITU_JAR,
  'xdai': CLEWM_JAR,
  'nmvod': CLEWM_JAR,
  'huban': HUBAN_JAR,
  'guazity': 'http://154.37.215.249:8889/down/CbFspeifNxbT.jar',
  'appte': 'http://154.37.215.249:8889/down/CbFspeifNxbT.jar',
  // ctyl.jar（初忆子配置 spider，63 类 / 64 站；MD5 f74dee97ad9dc06b150f96081b08654b）
  'about': CTYL_JAR, 'agekkk': CTYL_JAR, 'banyue4k': CTYL_JAR, 'bubu': CTYL_JAR,
  'daishu': CTYL_JAR, 'dbku': CTYL_JAR, 'didahd': CTYL_JAR, 'dmghg': CTYL_JAR,
  'dmxq': CTYL_JAR, 'dongmanbashi': CTYL_JAR, 'dsxapp': CTYL_JAR, 'duoduo': CTYL_JAR,
  'dushe': CTYL_JAR, 'fengqi4k': CTYL_JAR, 'fourkmp': CTYL_JAR, 'girigiri': CTYL_JAR,
  'gz': CTYL_JAR, 'hanjutv': CTYL_JAR, 'hellosht': CTYL_JAR, 'hetun': CTYL_JAR,
  'hongguobak': CTYL_JAR, 'hqdianbo': CTYL_JAR, 'huasu': CTYL_JAR, 'huayi': CTYL_JAR,
  'jbd': CTYL_JAR, 'jiongciyuan': CTYL_JAR, 'jisuzhuiju': CTYL_JAR, 'juzhi': CTYL_JAR,
  'kanjuai': CTYL_JAR, 'kanjume': CTYL_JAR, 'kankanya': CTYL_JAR, 'kishuto': CTYL_JAR,
  'luoxuetv': CTYL_JAR, 'miaokan4k': CTYL_JAR, 'mifun': CTYL_JAR, 'mino': CTYL_JAR,
  'mofang4k': CTYL_JAR, 'moviehunter': CTYL_JAR, 'muou4k': CTYL_JAR, 'ncat': CTYL_JAR,
  'nfgc': CTYL_JAR, 'nongmin': CTYL_JAR, 'piandi': CTYL_JAR, 'qiwei': CTYL_JAR,
  'rejutv': CTYL_JAR, 'sikv4k': CTYL_JAR, 'tegou': CTYL_JAR, 'tiantang': CTYL_JAR,
  'wabibabu': CTYL_JAR, 'wftv': CTYL_JAR, 'wupingtai': CTYL_JAR, 'xiaoji': CTYL_JAR,
  'xin6v': CTYL_JAR, 'xinshixun': CTYL_JAR, 'xpg': CTYL_JAR, 'y5': CTYL_JAR,
  'yingtan': CTYL_JAR, 'yingxiang': CTYL_JAR, 'yunbo': CTYL_JAR, 'yunzhenxiang': CTYL_JAR,
  'yutang': CTYL_JAR, 'zip0': CTYL_JAR, 'zjdr': CTYL_JAR,
  // candymuj.jar（CandyMuj 子配置 spider，15 类 / 16 站；MD5 9f391d889e28d3c40092fabb562f408c）
  'btpiaohua': CANDYMUJ_JAR, 'doubanfortvbox': CANDYMUJ_JAR, 'live2vod': CANDYMUJ_JAR,
  'nongming': CANDYMUJ_JAR,
  'candymuj_cokemv': CANDYMUJ_JAR, 'candymuj_dmxq': CANDYMUJ_JAR,
  'candymuj_freeok': CANDYMUJ_JAR, 'candymuj_haokongbu': CANDYMUJ_JAR,
  'candymuj_hjtv': CANDYMUJ_JAR, 'candymuj_lm5': CANDYMUJ_JAR,
  'candymuj_nkvod': CANDYMUJ_JAR, 'candymuj_qiqiyy': CANDYMUJ_JAR,
  'candymuj_taoju': CANDYMUJ_JAR, 'candymuj_yinfans': CANDYMUJ_JAR,
  'candymuj_yzzy': CANDYMUJ_JAR,
  // cfgspider.png（聚合配置级 spider，3 类 / 8 站；MD5 2e31d0d5a96f6af940d1e9f6d926b169）
  'alllive': CFGSPIDER_JAR, 'appdrama2': CFGSPIDER_JAR, 'panmarket': CFGSPIDER_JAR,
  // fish.jar（摸鱼子配置 spider，39 类 / 49 站；含 26 个 AES 加密 App* 家族）
  'aitingmusic': FISH_JAR, 'app88': FISH_JAR, 'appghg': FISH_JAR, 'appun': FISH_JAR,
  'buguyy': FISH_JAR, 'c919ty': FISH_JAR, 'chuxin': FISH_JAR, 'dadun': FISH_JAR,
  'dengfeng': FISH_JAR, 'dianyingyunji': FISH_JAR, 'djhub': FISH_JAR, 'fanshu': FISH_JAR,
  'fishconfig': FISH_JAR, 'fishdrive': FISH_JAR, 'fishhxq': FISH_JAR, 'fishps': FISH_JAR,
  'huahuo': FISH_JAR, 'hzby': FISH_JAR, 'kaifan': FISH_JAR, 'kan360': FISH_JAR,
  'kzn': FISH_JAR, 'laichuang': FISH_JAR, 'ljzx': FISH_JAR, 'music24bit': FISH_JAR,
  'niulai': FISH_JAR, 'piandan': FISH_JAR, 'qingyou': FISH_JAR, 'qiutongty': FISH_JAR,
  'shangtou': FISH_JAR, 'sir88': FISH_JAR, 'tingyou': FISH_JAR, 'tvdy': FISH_JAR,
  'videox': FISH_JAR, 'xganime': FISH_JAR, 'xiehui': FISH_JAR, 'xinghui': FISH_JAR,
  'xingjing': FISH_JAR, 'xunying': FISH_JAR, 'yunfan': FISH_JAR,
};

/** 按 api（csp_ClassName）返回公共 jar 完整 URL；未知类返回空串 */
export function publicJarForApi(api: string): string {
  const raw: string = api.trim();
  if (!raw.startsWith('csp_')) return '';
  let cls: string = raw.substring(4);
  const semi: number = cls.indexOf(';');
  if (semi > 0) cls = cls.substring(0, semi);
  const file: string | undefined = CLASS_JAR[cls.toLowerCase()];
  return file === undefined ? '' : file;
}

/** 站点自带 jar 优先；为空时回落到公共 jar 池 */
export function resolveEffectiveJar(beanJar: string, api: string): string {
  if (beanJar.trim().length > 0) return beanJar.trim();
  return publicJarForApi(api);
}
