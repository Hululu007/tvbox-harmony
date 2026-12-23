/**
 * GuardAutoRule —— csp_*Guard 源的规则自动生成闭环
 *
 * 站点会换、会改版，预制规则必然过期。这里把整条链路自动化：
 *
 *   jar URL
 *     ↓ httpGetBytes 下载
 *   jar（标准 zip）
 *     ↓ zlib 解压
 *   assets/wexshinidie.guard（加密）
 *     ↓ WexDecrypt（256 字节替换表，已逆出且验证固定）
 *   payload zip
 *     ↓ zlib 解压
 *   classes.dex（1206 个类）
 *     ↓ DexStrings（const-string 抽取）
 *   每个 spider 类的候选选择器 + 站点域名
 *     ↓ RuleProbe（对真实站点跑 querySelectorAll 统计）
 *   字段映射（列表项/标题/封面/备注/id）
 *     ↓
 *   GuardRule[] → 持久化 → GuardRuleSpider 直接可用
 *
 * 全程在 App 进程内完成，不启动任何外部服务。
 */
import fs from '@ohos.file.fs';
import { hilog } from '@kit.PerformanceAnalysisKit';
import zlib from '@ohos.zlib';
import util from '@ohos.util';
import { httpGetBytes, httpGetBytesWithMirrorRace, isPublicHttpUrl } from '../utils/HttpUtil';
import { WexDecrypt } from '../utils/WexDecrypt';
import { DexStrings, DexExtractResult, RuleHints, inferRuleHints } from '../utils/DexStrings';
import { probeRule, ProbeResult } from './RuleProbe';
import { discoverSiteConfig, mergeSiteConfigIntoHints, ConfigChainResult } from './GuardConfigChain';
import { probeJson, JsonProbeResult } from './JsonProbe';
import {
  GuardRule, GuardField, GuardListRule, GuardHomeRule, GuardDetailRule, GuardPlayRule,
  emptyField, makeField
} from './GuardRule';
import { registerRuntimeRules, hasGuardRuleByApi } from './GuardRuleSpider';
import { SourceBean } from '../model/SourceBean';

/** 自动生成结果 */
export interface AutoRuleResult {
  ok: boolean;
  /** 成功生成的规则数 */
  generated: number;
  /** 探测失败的类（保留原因便于人工兜底） */
  failed: string[];
  rules: GuardRule[];
  error: string;
  /** 过程日志 */
  log: string[];
}

const PIC_ATTRS: string = 'data-original|data-src|data-echo|src';

/** 从 zip 解压目录里读文件；不存在返回空 */
function readIfExists(path: string): Uint8Array {
  try {
    const st = fs.statSync(path);
    if (!st || st.size <= 0) return new Uint8Array(0);
    const buf = new ArrayBuffer(st.size);
    const f = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      fs.readSync(f.fd, buf);
    } finally {
      fs.closeSync(f);
    }
    return new Uint8Array(buf);
  } catch (_e) {
    return new Uint8Array(0);
  }
}

function writeFileBytes(path: string, data: Uint8Array): void {
  const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, data.buffer as ArrayBuffer);
  } finally {
    fs.closeSync(f);
  }
}

function ensureDir(dir: string): void {
  try {
    fs.mkdirSync(dir);
  } catch (_e) {
    // 已存在
  }
}

/** 清空目录里的旧解压产物，避免读到上一轮的残留 */
function cleanDir(dir: string): void {
  try {
    const names = fs.listFileSync(dir);
    for (const n of names) {
      try {
        fs.unlinkSync(dir + '/' + n);
      } catch (_e) {
        // 忽略
      }
    }
  } catch (_e) {
    // 目录不存在
  }
}

/**
 * 清理 guard_auto 工作目录里累积的中间产物（切配置/多 jar 会留 src_*.jar、payload 等）。
 * 运行久了这些文件只增不减，占满 filesDir 会让 JVM tmpdir 与规则写入失败。
 * 只删派生产物，不碰 filesDir 根下的规则 JSON。
 */
export function cleanupGuardWorkDir(workDir: string): void {
  if (workDir.length === 0) return;
  try {
    const names: string[] = fs.listFileSync(workDir);
    for (const n of names) {
      const isDerived: boolean = n.startsWith('src_') && n.endsWith('.jar') ||
        n === 'payload.zip' || n === 'payload' || n === 'jar' || n.endsWith('.tmp');
      if (!isDerived) continue;
      try {
        const full: string = workDir + '/' + n;
        const st = fs.statSync(full);
        if (st.isDirectory()) {
          cleanDir(full);
          fs.rmdirSync(full);
        } else {
          fs.unlinkSync(full);
        }
      } catch (_e) {
        // 忽略单个文件清理失败
      }
    }
  } catch (_e) {
    // 目录不存在
  }
}


/** JSON 探测结果 → json 模式规则 */
function buildJsonRule(key: string, api: string, apiUrl: string, p: JsonProbeResult): GuardRule {
  const idF: GuardField = makeField(p.id);
  const nameF: GuardField = makeField(p.name);
  const picF: GuardField = makeField(p.pic);
  const remF: GuardField = makeField(p.remarks);

  const home: GuardHomeRule = {
    url: apiUrl,
    catItem: '',
    catId: emptyField(),
    catName: emptyField(),
    item: p.itemPath,
    id: idF,
    name: nameF,
    pic: picF,
    remarks: remF
  };
  const list: GuardListRule = {
    url: apiUrl,
    item: p.itemPath,
    id: idF,
    name: nameF,
    pic: picF,
    remarks: remF
  };
  const detail: GuardDetailRule = {
    url: apiUrl,
    name: nameF,
    pic: picF,
    desc: emptyField(),
    remarks: remF,
    year: emptyField(),
    area: emptyField(),
    director: emptyField(),
    actor: emptyField()
  };
  const play: GuardPlayRule = {
    fromItem: '',
    fromName: emptyField(),
    urlItem: '',
    urlName: emptyField(),
    urlHref: emptyField()
  };
  return {
    key: key, api: api, site: apiUrl, altDomains: [],
    mode: 'json', ua: '', referer: '',
    home: home, category: list, search: list, detail: detail, play: play
  };
}

/** 探测结果 → 完整 GuardRule */
function buildRule(key: string, api: string, site: string, p: ProbeResult): GuardRule {
  const idF: GuardField = p.idFromSelf ? makeField('', 'href') : makeField(p.id, 'href');
  const nameF: GuardField = makeField(p.name, '');
  const picF: GuardField = makeField(p.pic, PIC_ATTRS);
  const remF: GuardField = makeField(p.remarks, '');

  const home: GuardHomeRule = {
    url: '/',
    catItem: '.navbar-item a[href*=/vod/type/], .nav a[href*=/vod/type/], .nav-menu a[href*=/vod/type/]',
    catId: makeField('', 'href', '/id/(\\d+)', 1),
    catName: makeField('', 'title'),
    item: p.item,
    id: idF,
    name: nameF,
    pic: picF,
    remarks: remF
  };

  const cat: GuardListRule = {
    url: '/index.php/vod/show/id/{id}/page/{pg}.html',
    item: p.item,
    id: idF,
    name: nameF,
    pic: picF,
    remarks: remF
  };

  const search: GuardListRule = {
    url: '/index.php/vod/search.html?wd={wd}&page={pg}',
    item: p.item + '||.module-search-item||.module-card-item',
    id: idF,
    name: nameF,
    pic: picF,
    remarks: remF
  };

  const detail: GuardDetailRule = {
    url: '/index.php/vod/detail/id/{id}.html',
    name: makeField('h1||.module-info-heading h1||.video-info-header h1'),
    pic: makeField('.module-item-pic img||.module-info-poster img||.video-info-aux img', PIC_ATTRS),
    desc: makeField('.module-info-introduction-content||.module-info-introduction||.video-info-content'),
    remarks: makeField('.module-info-item-content||.video-info-aux .module-item-text'),
    year: emptyField(),
    area: emptyField(),
    director: emptyField(),
    actor: emptyField()
  };

  const play: GuardPlayRule = {
    fromItem: '.module-tab-item||.downtab-item||.down-src',
    fromName: emptyField(),
    urlItem: '.module-play-list-link||.module-row-one||.down-card',
    urlName: makeField('.module-row-title h4||.down-card-name'),
    urlHref: makeField('.btn-down||.down-card-url', 'href')
  };

  return {
    key: key,
    api: api,
    site: site,
    altDomains: [],
    mode: 'css',
    ua: '',
    referer: '',
    home: home,
    category: cat,
    search: search,
    detail: detail,
    play: play
  };
}

/** URL 指纹：取长度 + FNV-1a 哈希，用于给 jar 缓存文件命名（无需 crypto 依赖） */
function urlFingerprint(url: string): string {
  let h: number = 0x811c9dc5;
  for (let i = 0; i < url.length; i++) {
    h = h ^ url.charCodeAt(i);
    // FNV prime 16777619，用移位避免浮点
    h = (h + (h << 1) + (h << 4) + (h << 7) + (h << 8) + (h << 24)) >>> 0;
  }
  const hex: string = h.toString(16);
  return url.length.toString(16) + '_' + hex;
}

/** 从类名里取出简短名字作为规则 key，如 Lcom/.../AiNewHuaJuan; → AiNewHuaJuan */
function shortName(clsDesc: string): string {
  const s = clsDesc.replace('L', '').replace(';', '');
  const parts = s.split('/');
  return parts.length > 0 ? parts[parts.length - 1] : s;
}

/** 该类是否是真正的站点 spider（而不是 merge/工具类） */
function isSiteSpider(clsDesc: string): boolean {
  if (clsDesc.indexOf('/merge/') >= 0) return false;
  if (clsDesc.indexOf('$') >= 0) return false;
  const n = shortName(clsDesc);
  // 排除基类/工具类
  const black: string[] = ['Spider', 'BaseSpider', 'Init', 'DexNative', 'ProxyOrigin', 'SpiderDebug'];
  return black.indexOf(n) < 0;
}


/** 常见反爬拦截页特征 */
function looksBlocked(html: string): boolean {
  if (html.length < 500) return true;
  const marks: string[] = ['Just a moment', 'cf-browser-verification', 'Attention Required',
    'Enable JavaScript and cookies', '访问验证', '人机验证', '安全验证',
    '403 Forbidden', '404 Not Found', 'Access denied'];
  for (const m of marks) {
    if (html.indexOf(m) >= 0) return true;
  }
  return false;
}

/** 探测用的 UA 候选，按"最像普通浏览器"到"最像脚本"排列 */
const PROBE_UAS: string[] = [
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36',
  'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1',
  'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Mobile Safari/537.36'
];

export class GuardAutoRule {
  private workDir: string;

  constructor(workDir: string) {
    this.workDir = workDir;
    ensureDir(workDir);
  }

  /**
   * 抓站点首页，带反爬处理：
   * 依次换 UA、换 Referer（有的站点要求 Referer 是自己），
   * 命中拦截页就换下一个，都失败则返回最后一次的内容（可能是空）。
   */
  private async fetchPage(site: string, clientHints: string[] = []): Promise<string> {
    let last: string = '';
    // 身份线索：payload 里若出现微信小程序 page-frame，说明该接口只认小程序身份，
    // 用普通浏览器 UA 会被 400。豆瓣的 frodo.douban.com 就是这样。
    let wxAppId: string = '';
    for (const h of clientHints) {
      const m = /servicewechat\.com\/(wx[0-9a-z]+)\//.exec(h);
      if (m !== null) { wxAppId = m[1]; break; }
    }
    if (wxAppId.length > 0) {
      const hdr = new Map<string, string>();
      hdr.set('User-Agent', 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 ' +
        '(KHTML, like Gecko) Mobile/15E148 MicroMessenger/8.0.44(0x18002c2c) NetType/WIFI ' +
        'Language/zh_CN miniProgram/' + wxAppId);
      hdr.set('Referer', 'https://servicewechat.com/' + wxAppId + '/84/page-frame.html');
      hdr.set('Accept', 'application/json, text/plain, */*');
      try {
        const bytes = await httpGetBytes(site, hdr, PROBE_TIMEOUT_MS);
        const body = new util.TextDecoder('utf-8').decodeToString(bytes);
        if (body.length > 20) return body;
      } catch (_e) {
        // 落到普通 UA 流程
      }
    }
    // 最多试 2 种 UA：逐个试只是为绕过 UA 黑名单，试太多纯浪费时间
    const uaCount: number = Math.min(2, PROBE_UAS.length);
    for (let ui = 0; ui < uaCount; ui++) {
      const hdr = new Map<string, string>();
      hdr.set('User-Agent', PROBE_UAS[ui]);
      hdr.set('Accept', 'text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8');
      hdr.set('Accept-Language', 'zh-CN,zh;q=0.9,en;q=0.8');
      // 有的站点校验 Referer，用自身域名最稳
      hdr.set('Referer', site + '/');
      try {
        const bytes = await httpGetBytes(site, hdr, PROBE_TIMEOUT_MS);
        const html = new util.TextDecoder('utf-8').decodeToString(bytes);
        if (html.length > 500 && !looksBlocked(html)) return html;
        last = html;
      } catch (_e) {
        // 换下一个 UA 再试
      }
    }
    return last;
  }

  /**
   * 主入口：给一个 jar 地址，产出可直接使用的规则。
   *
   * @param jarUrl 源配置里的 spider 字段（http...jar;md5;...）
   * @param log 过程日志容器
   */
  async generate(jarUrl: string, log: string[]): Promise<AutoRuleResult> {
    const res: AutoRuleResult = { ok: false, generated: 0, failed: [], rules: [], error: '', log: log };

    // ── 1. 下载 jar ──
    const cleanUrl: string = jarUrl.split(';')[0];
    if (!cleanUrl.startsWith('http')) {
      res.error = 'jar 地址非法: ' + jarUrl;
      return res;
    }
    // jar 缓存：payload 极少变，命中就跳过下载（1MB × 每次生成）
    // ⚠ 缓存名必须带 URL 指纹：regenerateAllGuardRules 会对多个 jar 复用同一 workDir，
    //   固定名 'src.jar' 会让第二个及之后的 jar 全部读回前一个 jar 的字节（>100KB 就判命中），
    //   于是除第一个 jar 外的规则全部按错误 payload 生成，日志还显示"复用缓存"看着正常。
    const jarKey: string = urlFingerprint(cleanUrl);
    const jarCachePath = this.workDir + '/src_' + jarKey + '.jar';
    let jarBytes: Uint8Array = readIfExists(jarCachePath);
    if (jarBytes.length > 100000) {
      log.push(`复用缓存 jar[${jarKey}]: ${jarBytes.length} 字节`);
    } else {
      try {
        jarBytes = await httpGetBytesWithMirrorRace(cleanUrl, undefined, 45000);
        log.push(`下载 jar[${jarKey}]: ${jarBytes.length} 字节`);
      } catch (e) {
        res.error = 'jar 下载失败: ' + String(e);
        return res;
      }
    }

    // ── 2. 解 jar，拿 payload ──
    const jarPath = this.workDir + '/src_' + jarKey + '.jar';
    const jarOut = this.workDir + '/jar';
    cleanDir(jarOut);
    ensureDir(jarOut);
    writeFileBytes(jarPath, jarBytes);
    try {
      await zlib.decompressFile(jarPath, jarOut);
    } catch (e) {
      res.error = 'jar 解压失败: ' + String(e);
      return res;
    }
    let guard = readIfExists(jarOut + '/assets/wexshinidie.guard');
    if (guard.length === 0) {
      // 有的 jar 把 payload 放在根目录
      guard = readIfExists(jarOut + '/wexshinidie.guard');
    }
    if (guard.length === 0) {
      res.error = 'jar 内未找到 wexshinidie.guard';
      return res;
    }
    log.push(`payload: ${guard.length} 字节`);

    // ── 3. 解密 payload ──
    const dec = WexDecrypt.decryptAndCheck(guard);
    if (!dec.ok) {
      res.error = dec.error;
      return res;
    }
    log.push('payload 解密成功（ZIP 魔数校验通过）');

    // ── 4. 解出 classes.dex ──
    const payloadPath = this.workDir + '/payload.zip';
    const payloadOut = this.workDir + '/payload';
    cleanDir(payloadOut);
    ensureDir(payloadOut);
    writeFileBytes(payloadPath, dec.data);
    try {
      await zlib.decompressFile(payloadPath, payloadOut);
    } catch (e) {
      res.error = 'payload 解压失败: ' + String(e);
      return res;
    }
    const dex = readIfExists(payloadOut + '/classes.dex');
    if (dex.length === 0) {
      res.error = 'payload 内未找到 classes.dex';
      return res;
    }
    log.push(`classes.dex: ${dex.length} 字节`);
    // DEX 已读入内存：清掉解压中间产物，只保留 src_*.jar 供下次复用
    cleanDir(payloadOut);
    cleanDir(jarOut);
    try { fs.unlinkSync(payloadPath); } catch (_e) {}

    // ── 5. 抽字符串 ──
    const extracted: DexExtractResult = new DexStrings(dex).extract();
    if (!extracted.ok) {
      res.error = 'DEX 解析失败: ' + extracted.error;
      return res;
    }
    log.push(`DEX 解析: ${extracted.classCount} 个类`);

    const hints: RuleHints[] = inferRuleHints(extracted.entries);
    log.push(`有线索的类: ${hints.length}`);

    // ── 5.5 配置链自动发现：从 dex strings 找 item.txt → siteconfig，补域名 ──
    // 换源通用关键：域名大部分在服务端 siteconfig，不在 DEX const-string。
    const chain: ConfigChainResult = await discoverSiteConfig(extracted.entries);
    for (const line of chain.log) log.push('[config-chain] ' + line);
    if (chain.ok) {
      const injected: number = mergeSiteConfigIntoHints(hints, chain.sites);
      log.push(`[config-chain] 注入域名到 ${injected} 个 spider`);
    } else if (chain.error.length > 0) {
      log.push('[config-chain] ' + chain.error);
    }

    // ── 6. 并发探测 ──
    // 串行探测会卡死：单站最坏 2 次 UA × 20s，40 个站点要几十分钟。
    // 现在：单站 5s 超时、最多 2 次 UA、4 路并发、上限 20 站 / 60s。
    const startedAt: number = Date.now();
    const todo: RuleHints[] = [];
    for (const h of hints) {
      if (!isSiteSpider(h.cls)) continue;
      const site0 = h.hosts.find((x: string) => x.startsWith('http') && x.length > 10 && !x.endsWith('//'));
      if (site0 === undefined || !isPublicHttpUrl(site0)) continue;
      todo.push(h);
      if (todo.length >= MAX_PROBE_SITES) break;
    }
    log.push(`待探测站点: ${todo.length}`);

    let cursor: number = 0;
    let doneCount: number = 0;
    // 每个 worker 拿到一个类就完整处理：JSON 路线 → HTML 路线
    const probeOne = async (h: RuleHints): Promise<void> => {
      const site = h.hosts.find((x: string) => x.startsWith('http') && x.length > 10 && !x.endsWith('//'));
      if (site === undefined) return;
      // 这个 host 是从第三方 jar 的 DEX 里抽出来的，不能无条件信任：
      // 挡掉回环 / 私网 / 云元数据，避免恶意 jar 借 App 探测内网
      if (!isPublicHttpUrl(site)) {
        log.push('跳过内网/非法站点: ' + site);
        return;
      }
      const name = shortName(h.cls);
      const cands: string[] = [];
      for (const sel of h.selectors) cands.push(sel);
      for (const sel of h.urlTemplates) cands.push(sel);
      const api = 'csp_' + name + 'Guard';

      // ── 路线 1：JSON API ──
      // DEX 里常带完整接口地址（douban 的 frodo.douban.com/api/v2/...?apikey=、
      // bili 的 api.bilibili.com/x/web-interface/...）。这类源没有 CSS 选择器，
      // 探 HTML 必然失败，必须直接打接口按响应结构推字段路径。
      const apiUrls: string[] = [];
      for (const c of cands) {
        if (!c.startsWith('http')) continue;
        if (c.indexOf('?') > 0 || c.indexOf('/api/') > 0 || c.indexOf('/x/') > 0 ||
          c.indexOf('/emby/') > 0 || c.indexOf('/v2/') > 0) {
          apiUrls.push(c);
        }
      }
      for (const u of apiUrls.slice(0, 3)) {
        const body: string = await this.fetchPage(u, h.clientHints);
        const trimmed = body.trim();
        if (trimmed.length < 20) continue;
        if (!trimmed.startsWith('{') && !trimmed.startsWith('[')) continue;
        const jp: JsonProbeResult = probeJson(trimmed);
        if (!jp.ok) continue;
        res.rules.push(buildJsonRule(name, api, u, jp));
        res.generated++;
        log.push(`✅ ${name} [JSON] — ${jp.note}`);
        return;
      }

      // ── 路线 2：HTML ──
      const html: string = await this.fetchPage(site, h.clientHints);
      if (html.length < 200) {
        res.failed.push(`${name}: 抓取失败或被拦截(${html.length}B)`);
        return;
      }
      const probe: ProbeResult = probeRule(html, cands);
      if (!probe.ok) {
        res.failed.push(`${name}: ${probe.note}`);
        return;
      }
      res.rules.push(buildRule(name, api, site, probe));
      res.generated++;
      log.push(`✅ ${name} ${site} — ${probe.note}`);
    };

    const probeWorker = async (): Promise<void> => {
      while (true) {
        const i: number = cursor++;
        if (i >= todo.length) return;
        if (Date.now() - startedAt > MAX_GENERATE_MS) {
          log.push('已达单次时长上限，停止探测');
          return;
        }
        try {
          await probeOne(todo[i]);
        } catch (e) {
          res.failed.push(`${shortName(todo[i].cls)}: 探测异常 ${String(e)}`);
        }
        doneCount++;
        // 让用户能看到在推进，而不是干等
        AppStorage.setOrCreate('guardRulePrepareMsg',
          `探测 ${doneCount}/${todo.length}，已生成 ${res.generated} 条`);
        log.push(`[${doneCount}/${todo.length}] 完成`);
      }
    };
    const pws: Promise<void>[] = [];
    for (let i = 0; i < PROBE_CONCURRENCY; i++) pws.push(probeWorker());
    await Promise.all(pws);

    res.ok = res.generated > 0;
    if (!res.ok && res.error.length === 0) {
      res.error = '所有站点探测均失败，见 failed';
    }
    return res;
  }

  /** 把规则持久化，供下次启动直接加载（避免每次探测） */
  saveRules(rules: GuardRule[], path: string): boolean {
    try {
      const json = JSON.stringify(rules);
      const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, json);
      } finally {
        fs.closeSync(f);
      }
      return true;
    } catch (_e) {
      return false;
    }
  }

  /** 读回持久化的规则 JSON 字符串；没有则返回空串 */
  loadRules(path: string): string {
    const b = readIfExists(path);
    if (b.length === 0) return '';
    // 原来用 String.fromCharCode(b[i]) 逐字节转字符：规则 JSON 里含中文键名，
    // UTF-8 多字节字符会被拆成乱码，读回来直接不是合法 JSON。
    try {
      const decoder = util.TextDecoder.create('utf-8');
      return decoder.decodeToString(b);
    } catch (_eDec) {
      return '';
    }
  }
}

/** 批量结果（多 jar） */
export interface AutoBatchResult {
  ok: boolean;
  generated: number;
  failed: string[];
  log: string[];
}

/**
 * 扫描当前配置里所有 csp_*Guard 源，对每个不同的 jar 跑一遍自动生成，
 * 最后把结果注册进 GuardRuleSpider 的运行时规则表。
 *
 * 站点换域名/改版后，用户在设置里点一下"重新生成规则"即可，无需重新打包。
 */
export async function regenerateAllGuardRules(sources: SourceBean[], workDir: string,
  filesDir: string = ''): Promise<AutoBatchResult> {
  const out: AutoBatchResult = { ok: false, generated: 0, failed: [], log: [] };
  const jars: string[] = [];
  for (const b of sources) {
    if (!b.api.startsWith('csp_')) continue;
    // csp_XBPQ 是明文规则源，不参与 Guard jar 收集（上游已过滤，这里再挡一次）
    if (b.api.trim().toUpperCase().startsWith('CSP_XBPQ')) continue;
    const j = b.jar.split(';')[0];
    if (j.length === 0 || !j.startsWith('http')) continue;
    if (jars.indexOf(j) < 0) jars.push(j);
  }
  out.log.push(`发现 ${jars.length} 个 Guard jar`);
  if (jars.length === 0) {
    out.failed.push('当前配置里没有 csp_*Guard 源（或 jar 为空）');
    return out;
  }

  const engine = new GuardAutoRule(workDir);
  const allRules: GuardRule[] = [];
  for (const jar of jars) {
    try {
      const r = await engine.generate(jar, out.log);
      for (const rule of r.rules) allRules.push(rule);
      out.generated += r.generated;
      for (const f of r.failed) out.failed.push(f);
      if (!r.ok && r.error.length > 0) out.failed.push(r.error);
    } catch (e) {
      out.failed.push('jar 处理异常: ' + String(e));
    }
  }

  if (allRules.length > 0) {
    const json = JSON.stringify(allRules);
    const n = registerRuntimeRules(json);
    out.log.push(`已注册运行时规则 ${n} 条（内置规则优先，同名不覆盖）`);
    // 落盘：下次冷启动直接读回，不必重新下载 jar + 解 DEX
    if (filesDir.length > 0 && persistRules(filesDir, json)) {
      out.log.push('规则已持久化');
    }
    out.ok = true;
  }
  return out;
}

/** 运行时规则的持久化文件名（放在 App filesDir 下） */
const RUNTIME_RULES_FILE: string = 'guard_runtime_rules.json';

/** 单站探测超时：探测只要判断"像不像列表页"，5 秒足够，不必等 20 秒 */
const PROBE_TIMEOUT_MS: number = 5000;
/** 探测并发数 */
const PROBE_CONCURRENCY: number = 4;
/** 单次生成最多探测多少个站点（125 个全探要几分钟，用户等不了） */
const MAX_PROBE_SITES: number = 20;
/** 单次生成总时长上限（毫秒），超时就带着已生成的结果返回 */
const MAX_GENERATE_MS: number = 60000;

/**
 * 启动时把上次生成的规则读回来并注册。
 * 避免每次冷启动都要重新下载 jar + 解 DEX。
 */
export function loadPersistedRules(filesDir: string): number {
  try {
    const path = filesDir + '/' + RUNTIME_RULES_FILE;
    if (!fs.accessSync(path)) return 0;
    const st = fs.statSync(path);
    if (!st || st.size <= 0) return 0;
    const buf = new ArrayBuffer(st.size);
    const f = fs.openSync(path, fs.OpenMode.READ_ONLY);
    let json = '';
    try {
      fs.readSync(f.fd, buf);
    } finally {
      fs.closeSync(f);
    }
    json = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf));
    if (json.length === 0) return 0;
    // 半截 JSON（上次写入被中断）会污染规则表并让所有 Guard 源解析失败。
    // 先校验再注册，坏文件直接删掉，下次冷启动会重新生成。
    try {
      const parsed: Object = JSON.parse(json) as Object;
      if (!Array.isArray(parsed) && (parsed === null || typeof parsed !== 'object')) {
        throw new Error('bad rule json shape');
      }
    } catch (_e) {
      hilog.warn(0x0001, 'YSC', 'loadPersistedRules: 规则文件损坏，删除重建');
      try { fs.unlinkSync(path); } catch (_e2) {}
      return 0;
    }
    return registerRuntimeRules(json);
  } catch (_e) {
    return 0;
  }
}

/** 把运行时规则落盘 */
export function persistRules(filesDir: string, json: string): boolean {
  if (!json || json.length === 0) return false;
  try {
    const path = filesDir + '/' + RUNTIME_RULES_FILE;
    const tmp = path + '.tmp';
    // 原子写：先写 .tmp 再 rename，避免写入过程被杀留下半截 JSON
    const f = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, json);
    } finally {
      fs.closeSync(f);
    }
    fs.renameSync(tmp, path);
    return true;
  } catch (_e) {
    return false;
  }
}

/** 已生成规则是否覆盖了某个源（用于判断"还需不需要生成"） */
export function hasRuntimeRuleFor(api: string): boolean {
  try {
    return hasGuardRuleByApi(api);
  } catch (_e) {
    return false;
  }
}
