/**
 * GuardSiteFallback —— 站点驱动的 csp_* 通用兜底规则
 *
 * 背景：聚合订阅里有大量 csp_<类名> 源，内嵌 JVM 的 lmw-classes.jar 没有对应类，
 * 站点 jar 也拿不到（或只有空壳），但它们的 ext 里写了明确的公开站点根地址，
 * 且实际是标准 MacCMS 影视站。逐站补 Java 类成本高、收益低，
 * 这里用一份多候选选择器的 MacCMS 模板接管这类源，不造假域名、不误伤特殊服务。
 *
 * 安全边界（只接管同时满足以下条件的源）：
 *   1) api 以 csp_ 开头，且不是 csp_XBPQ / csp_Hiker 等已有专用执行器
 *   2) ext 第一段是公开 http(s) 站点根（不带查询串、非 API/JSON/图片/CDN/网盘/内网）
 *   3) 规则只做 HTML 抓取与 CSS 字段抽取，站点不可达时按正常失败处理
 */

import util from '@ohos.util';
import { SourceBean } from '../model/SourceBean';
import { GuardRule, GuardField } from './GuardRule';
import { base64Decode } from '../util/AESUtil';

/** 明显不是影视站点的主机/路径特征 */
const NON_SITE_HOST: RegExp = /^(?:(?:gh-proxy|api|img|pic|cdn|static|res|assets|download|dl|dns|open|oauth|auth|account|www\.bilibili|bilibili|api\.bilibili|frodo\.douban|api\.douban|douban|www\.baidu|baidu|www\.qq|qq\.com|weixin|servicewechat|github|raw\.github|jsdelivr|unpkg|aliyuncs|myqcloud|bcebos|cloudfront|hdslb|bilibili|myqcloud|servicewechat|115\.com|pan\.quark\.cn|drive-pc\.quark\.cn|www\.aliyundrive|www\.115|www\.123pan|www\.lanzou|www\.weiyun|www\.mgtv|www\.douyu|www\.huya|www\.kuaishou|www\.iqiyi|www\.youku|www\.tencent|www\.netease|www\.gelonghui|ghproxy)\.)/i;

const NON_SITE_TOKEN: RegExp = /(gh-proxy|aliyuncs|myqcloud|bcebos|qcloud|jsdelivr|unpkg|cloudfront|hdslb|xhscdn|meitudata|gelonghui|netease\.com|bilibili|douban|servicewechat|127\.0\.0\.1|localhost|0\.0\.0\.0|192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.|\/spider\/|\/api\/|\/v1\/|\/v2\/|dns-query|filemanager|getuserbriefinfo)/i;

const FILE_EXT: RegExp = /\.(json|txt|js|css|xml|jpg|jpeg|png|gif|webp|svg|ico|mp4|m3u8|zip|jar|apk|exe|html?)(?:[?#/]|$)/i;

/** 尝试把 base64 文本解码成 UTF-8；失败返回空串 */
function decodeBase64Text(seg: string): string {
  const s: string = seg.trim();
  if (s.length < 16 || s.length > 1024) return '';
  if (!/^[A-Za-z0-9+/=_-]+$/.test(s)) return '';
  try {
    const std: string = s.replace(/-/g, '+').replace(/_/g, '/');
    const padded: string = std + '='.repeat((4 - std.length % 4) % 4);
    const bytes: Uint8Array = base64Decode(padded);
    if (bytes.length < 8 || bytes.length > 4096) return '';
    return new util.TextDecoder('utf-8').decodeToString(bytes);
  } catch (_e) {
    return '';
  }
}

/** 从 ext 的编码形态里补充候选站点根（gh-proxy 解包 / base64 site 字段 / 裸 base64 前缀串） */
function encodedCandidates(text: string): string[] {
  const out: string[] = [];
  // 1) gh-proxy.com/https://<真实站点> 包装
  const proxyRe: RegExp = /gh-proxy(?:\.com)?\/(https?:\/\/[^\s'"<>,\]|]+)/gi;
  let pm: RegExpExecArray | null = proxyRe.exec(text);
  while (pm !== null) {
    out.push(pm[1].split('$$$')[0]);
    pm = proxyRe.exec(text);
  }
  // 2) dict 里的 site / siteUrl / site_urls 字段是 base64 文本（如 {'site': 'aHR0cDovL...'}）
  const fieldRe: RegExp = /['"](?:site_urls|siteUrl|site)['"]\s*:\s*['"]([A-Za-z0-9+/=_-]{16,})['"]/g;
  let fm: RegExpExecArray | null = fieldRe.exec(text);
  while (fm !== null) {
    const dec: string = decodeBase64Text(fm[1]);
    if (dec.length > 0) {
      const m: RegExpMatchArray | null = dec.match(/https?:\/\/[^\s'"<>,\]|]+/gi);
      if (m !== null) {
        for (const u of m) out.push(u);
      }
    }
    fm = fieldRe.exec(text);
  }
  // 3) 裸 ext：部分老 spider 用「1~2 个标记字符 + base64(URL)」编码
  const trimmed: string = text.trim();
  if (trimmed.length >= 20 && trimmed.length <= 600 && /^[A-Za-z0-9+/=_-]+$/.test(trimmed)) {
    for (let skip: number = 0; skip <= 2; skip++) {
      const dec: string = decodeBase64Text(trimmed.substring(skip));
      if (dec.length === 0) continue;
      const m: RegExpMatchArray | null = dec.match(/https?:\/\/[^\s'"<>,\]|]+/gi);
      if (m !== null) {
        for (const u of m) out.push(u);
        break;
      }
    }
  }
  return out;
}

/** 从一段字符串里按优先级提取站点根 URL（支持纯 URL、逗号列表、dict 字面量、base64 编码） */
function firstCleanUrl(text: string): string {
  const candidates: string[] = [];
  // 优先取显式 site / siteUrl / site_urls 字段（Python dict 字面量形态）
  const fieldRe: RegExp = /['"](?:site_urls|siteUrl|site)['"]\s*:\s*(\[[^\]]*\]|['"][^'"]+['"])/g;
  let fm: RegExpExecArray | null = fieldRe.exec(text);
  while (fm !== null) {
    const found: RegExpMatchArray | null = fm[1].match(/https?:\/\/[^\s'"<>,\]|]+/gi);
    if (found !== null) {
      for (const u of found) candidates.push(u);
    }
    fm = fieldRe.exec(text);
  }
  // 其次取所有裸 URL（逗号分隔列表 / 纯 URL）
  const all: RegExpMatchArray | null = text.match(/https?:\/\/[^\s'"<>,\]|]+/gi);
  if (all !== null) {
    for (const u of all) candidates.push(u);
  }
  // 最后尝试解包代理前缀与 base64 编码的站点根
  for (const u of encodedCandidates(text)) candidates.push(u);
  for (const u of candidates) {
    const clean: string = normalizeSiteRoot(u);
    if (clean.length > 0) return clean;
  }
  return '';
}

/** 校验并归一化单个站点根 URL，不合格返回空串 */
function normalizeSiteRoot(rawInput: string): string {
  if (rawInput.indexOf('?') >= 0 || rawInput.indexOf('#') >= 0) return '';
  let raw: string = rawInput.replace(/[\\,}\]]+$/, '');
  raw = raw.replace(/\/+$/, '');
  if (raw.length < 12 || raw.length > 140) return '';
  if (NON_SITE_TOKEN.test(raw)) return '';
  if (FILE_EXT.test(raw)) return '';
  const after: string = raw.substring(raw.indexOf('://') + 3);
  const hostPart: string = after.split('/')[0];
  if (hostPart.length < 4) return '';
  const host: string = hostPart.split(':')[0].toLowerCase();
  if (NON_SITE_HOST.test(host)) return '';
  const isIp: boolean = /^\d{1,3}(?:\.\d{1,3}){3}$/.test(host);
  // 裸 IP（无端口）多为内网/代理/搜索服务，不是影视站点；IP:端口 的 MacCMS 站保留
  if (isIp && hostPart.indexOf(':') < 0) return '';
  if (!isIp && (host.indexOf('.') < 0 || host.split('.').length < 2)) return '';
  const path: string = after.substring(hostPart.length);
  // 只允许站点根或单层目录；多层路径基本是 API/资源
  if (path.length > 0 && path.split('/').filter((p: string) => p.length > 0).length > 1) return '';
  return raw;
}

/** 从 ext 里提取干净的可作为站点根的 http(s) URL */
export function extractCleanSiteRoot(ext: string): string {
  if (!ext || ext.length === 0) return '';
  // 参数分隔符 $$$ 之后是 token/开关，与站点无关
  return firstCleanUrl(ext.split('$$$')[0]);
}

function f(sel: string = '', attr: string = '', pattern: string = '', group: number = 1): GuardField {
  return { sel: sel, attr: attr, pattern: pattern, group: group, replace: '', prefix: '' };
}

const PIC_ATTRS: string = 'data-original|data-src|data-echo|src';
// 覆盖 MacCMS 常见三套主题：module-*（默认）、stui-vodlist__box（stui）、video-card（极简主题）
const ITEM_SEL: string = '.module-poster-item||.module-item||.module-card-item||.module-search-item||.module-poster-itembox||.stui-vodlist__box||.stui-vodlist__item||.video-card';
const NAME_SEL: string = '.module-item-title||.module-poster-item-title||.module-card-item-title||h3 a||h2 a||.stui-vodlist__detail h4 a||.stui-vodlist__title||.video-title';
const PIC_SEL: string = 'img||.stui-vodlist__thumb';
const REM_SEL: string = '.module-item-note||.module-item-text||.module-poster-item-note||.module-card-item-note||.pic-text||.video-episode';
const CAT_ITEM: string = '.navbar-item a[href*=/id/]||.module-class-item a||.module-tab-item||.nav-menu a[href*=/type/]||a[href*=/vodtype/]||a[href*=/vodshow/]||a[href*=/type/]';
const FROM_ITEM: string = '.down-src||.downtab-item||.module-tab-item';
const URL_ITEM: string = '.down-card||.module-row-one';
// MacCMS 分类/搜索 URL 多模板候选：用 || 分隔，GuardRuleSpider 依次尝试直到取出数据
const CAT_URLS: string = '/index.php/vod/show/id/{id}/page/{pg}.html||/vodtype/{id}.html||/type/{id}.html||/vod/show/id/{id}/page/{pg}.html';
const SEARCH_URLS: string = '/index.php/vod/search.html?wd={wd}&page={pg}||/vodsearch/{wd}-------------.html||/search/{wd}.html';

/**
 * 为站点根明确的 csp_* 源构造通用 MacCMS 规则。
 * 不适合时返回 null（交给原有链路，不强行接管）。
 */
export function buildSiteFallbackRule(bean: SourceBean | null): GuardRule | null {
  if (bean === null) return null;
  const api: string = bean.api.trim();
  if (!api.startsWith('csp_')) return null;
  if (api.startsWith('csp_XBPQ') || api.startsWith('csp_Hiker')) return null;
  const site: string = extractCleanSiteRoot(bean.ext);
  if (site.length === 0) return null;

  const idF: GuardField = f('', 'href', '', 1);
  const nameF: GuardField = f(NAME_SEL);
  const picF: GuardField = f(PIC_SEL, PIC_ATTRS);
  const remF: GuardField = f(REM_SEL);
  const catIdF: GuardField = f('', 'href', '/(?:vodtype|vodshow|vod\\/type|type|id)\\/(\\d+)', 1);
  const catNameF: GuardField = f('', '');

  return {
    key: bean.key,
    api: api,
    site: site,
    altDomains: [],
    mode: 'css',
    ua: '',
    referer: '',
    home: {
      url: '/',
      catItem: CAT_ITEM,
      catId: catIdF,
      catName: catNameF,
      item: ITEM_SEL,
      id: idF,
      name: nameF,
      pic: picF,
      remarks: remF
    },
    category: {
      url: CAT_URLS,
      item: ITEM_SEL,
      id: idF,
      name: nameF,
      pic: picF,
      remarks: remF
    },
    search: {
      url: SEARCH_URLS,
      item: ITEM_SEL + '||.module-search-item',
      id: idF,
      name: nameF,
      pic: picF,
      remarks: remF
    },
    detail: {
      url: '/index.php/vod/detail/id/{id}.html',
      name: f('h1||.video-info-header h1'),
      pic: f('.module-item-pic img||.module-info-poster img||.video-info-aux img', PIC_ATTRS),
      desc: f('.module-info-introduction-content||.module-info-introduction||.video-info-content'),
      remarks: remF,
      year: f(),
      area: f(),
      director: f(),
      actor: f()
    },
    play: {
      fromItem: FROM_ITEM,
      fromName: f('', 'data-dropdown-value'),
      urlItem: URL_ITEM,
      urlName: f('.down-card-name||.module-row-title h4'),
      urlHref: f('.down-card-url||.btn-down', 'href')
    }
  };
}
