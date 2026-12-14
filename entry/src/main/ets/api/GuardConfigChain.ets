/**
 * GuardConfigChain —— Guard 配置链自动发现（换源通用）
 *
 * 背景：csp_*Guard 源的站点域名大部分不在 DEX const-string 里，
 * 而在服务端下发的 siteconfig（明文 JSON）中。之前靠手工 curl 挖，
 * 换配置就失效。本模块把整条链产品化：
 *
 *   jar → WexDecrypt → dex                    （GuardAutoRule 已有）
 *     ↓ DexStrings 抽字符串
 *   item.txt 镜像 URL                          （本模块：从 dex strings 找）
 *     ↓ httpGet
 *   item.txt（明文 JSON，含 config_site）
 *     ↓ 取 config_site
 *   siteconfig（.jpg 实为明文 JSON，16 键 38 域名）
 *     ↓ 解析
 *   Map<站点短名, 域名[]> → 注入 RuleHints.hosts
 *
 * 关键点：完全绕过 api.txt 解密（那是 so JNI 派生 key），
 * 因为 item.txt 的镜像 URL 同样硬编码在 DEX 里，直接可用。
 */
import { httpGet, isPublicHttpUrl } from '../utils/HttpUtil';
import { RuleHints } from '../utils/DexStrings';

/** 配置链发现结果 */
export interface ConfigChainResult {
  ok: boolean;
  /** siteconfig 域名表：key(小写短名) → 域名数组 */
  sites: Record<string, string[]>;
  /** 过程日志 */
  log: string[];
  error: string;
}

/** 从 DEX 抽取的原始字符串条目（与 DexStringEntry 结构兼容，避免循环依赖） */
export interface DexEntryLike {
  cls: string;
  strings: string[];
}


/**
 * 从 DEX 字符串里找 item.txt 的镜像 URL。
 * 只要字符串以 http 开头且路径含 item.txt 即可，不绑定具体域名。
 */
function findItemUrls(entries: DexEntryLike[]): string[] {
  const found: string[] = [];
  for (const e of entries) {
    for (const s of e.strings) {
      if (s.length < 12 || s.length > 300) continue;
      // 排除正则/转义字符
      if (s.indexOf('\\') >= 0 || s.indexOf('[') >= 0 || s.indexOf('{') >= 0) continue;
      const marker: number = s.indexOf('item.txt');
      if (marker < 0) continue;
      // URL 可能在字符串中部（DEX const-string 常带前缀数字/字符），向前找 http 起点
      const h1: number = s.lastIndexOf('https://', marker);
      const h2: number = s.lastIndexOf('http://', marker);
      const start: number = h1 > h2 ? h1 : h2;
      if (start < 0) continue;
      const url: string = s.substring(start, marker + 8).trim();
      if (url.length < 12 || !isPublicHttpUrl(url)) continue;
      if (found.indexOf(url) < 0) found.push(url);
    }
  }
  return found;
}

/** 从 siteconfig JSON 解析域名。兼容 value 为 string[] 或单个 string。 */
function parseSiteConfig(raw: string): Record<string, string[]> {
  const out: Record<string, string[]> = {};
  const obj = JSON.parse(raw) as Record<string, Object>;
  const keys: string[] = Object.keys(obj);
  for (const k of keys) {
    const v: Object = obj[k];
    const urls: string[] = [];
    if (typeof v === 'string') {
      urls.push(v as string);
    } else if (Array.isArray(v)) {
      const arr: Object[] = v as Object[];
      for (const item of arr) {
        if (typeof item === 'string') urls.push(item as string);
      }
    }
    const clean: string[] = [];
    for (const u of urls) {
      if (u.length > 10 && (u.startsWith('http://') || u.startsWith('https://'))) {
        if (clean.indexOf(u) < 0) clean.push(u);
      }
    }
    if (clean.length > 0) out[k.toLowerCase()] = clean;
  }
  return out;
}

/** 下载并尝试解析 siteconfig。返回 null 表示这份 item URL 不可用。 */
async function tryOneItemUrl(itemUrl: string, log: string[]): Promise<Record<string, string[]> | null> {
  if (!isPublicHttpUrl(itemUrl)) return null;
  let itemRaw: string = '';
  try {
    itemRaw = await httpGet(itemUrl);
  } catch (e) {
    log.push(`item.txt 下载失败: ${itemUrl}`);
    return null;
  }
  if (itemRaw.length < 20) return null;
  const trimmed: string = itemRaw.trim();
  if (trimmed.indexOf('{') < 0) return null;

  // item.txt 里 config_site 指向 siteconfig（.jpg 藏明文 JSON）
  let configSite: string = '';
  try {
    const item = JSON.parse(trimmed) as Record<string, Object>;
    const cs: Object | undefined = item['config_site'];
    if (typeof cs === 'string') configSite = cs as string;
  } catch (e) {
    log.push('item.txt JSON 解析失败');
    return null;
  }
  if (configSite.length < 12) return null;
  if (!isPublicHttpUrl(configSite)) {
    log.push('config_site 非公网 URL，跳过');
    return null;
  }

  let siteRaw: string = '';
  try {
    siteRaw = await httpGet(configSite);
  } catch (e) {
    log.push(`config_site 下载失败: ${configSite}`);
    return null;
  }
  if (siteRaw.length < 20 || siteRaw.trim().indexOf('{') < 0) return null;
  try {
    const sites: Record<string, string[]> = parseSiteConfig(siteRaw);
    const keyCount: number = Object.keys(sites).length;
    if (keyCount === 0) return null;
    log.push(`siteconfig 解析成功: ${keyCount} 站点键`);
    return sites;
  } catch (e) {
    log.push('siteconfig JSON 解析失败');
    return null;
  }
}

/**
 * 主入口：从 DEX 字符串发现配置链并拿 siteconfig。
 * entries 来自 DexStrings.extract().entries。
 */
export async function discoverSiteConfig(entries: DexEntryLike[]): Promise<ConfigChainResult> {
  const res: ConfigChainResult = { ok: false, sites: {}, log: [], error: '' };
  const itemUrls: string[] = findItemUrls(entries);
  res.log.push(`DEX 中发现 item.txt 镜像: ${itemUrls.length} 个`);
  if (itemUrls.length === 0) {
    res.error = 'DEX 中未发现 item.txt URL';
    return res;
  }
  // 依次试镜像，拿到第一份有效 siteconfig 就返回
  for (const u of itemUrls) {
    const sites: Record<string, string[]> | null = await tryOneItemUrl(u, res.log);
    if (sites !== null) {
      res.sites = sites;
      res.ok = true;
      return res;
    }
  }
  res.error = '所有 item.txt 镜像均未拿到有效 siteconfig';
  return res;
}

/**
 * 把 siteconfig 域名补进 RuleHints。
 * 匹配规则：spider 短名(去 csp_/Guard 前缀后小写)与 siteconfig key 互相包含。
 * 例如 AiNewHuaJuan ↔ huajuan, AiNewWogg ↔ wogg。
 */
export function mergeSiteConfigIntoHints(
  hints: RuleHints[],
  sites: Record<string, string[]>
): number {
  let merged: number = 0;
  const siteKeys: string[] = Object.keys(sites);
  for (const h of hints) {
    const parts: string[] = h.cls.split('/');
    const short: string = parts.length > 0 ? parts[parts.length - 1].replace(';', '') : h.cls;
    const low: string = short.toLowerCase();
    if (low.length < 4) continue;  // 过滤单字母/短名内部类
    for (const k of siteKeys) {
      if (k.length < 3) continue;
      // 双向包含：k 在类名里，或类名(去前缀)在 k 里
      if (low.indexOf(k) >= 0 || k.indexOf(low) >= 0) {
        for (const u of sites[k]) {
          if (isPublicHttpUrl(u) && h.hosts.indexOf(u) < 0) {
            h.hosts.push(u);
            merged++;
          }
        }
      }
    }
  }
  return merged;
}
