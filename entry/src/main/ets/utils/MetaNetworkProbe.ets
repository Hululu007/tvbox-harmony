import { http } from '@kit.NetworkKit';
import { PreferencesUtil } from './PreferencesUtil';
import { formatError } from './HttpUtil';

/** 影片信息源网络探测：可用性 + 延迟排序，并把最优域名记入本地配置 */

export interface MetaProbeResult {
  source: string;
  sourceKey: string;
  endpoint: string;
  ms: number;
  ok: boolean;
  message: string;
}

interface ProbeTarget {
  source: string;
  sourceKey: string;
  endpoints: string[];
  path: string;
}

/** 阿里 DoH：绕开本地 DNS 污染，HarmonyOS http 模块原生支持 */
export const META_DOH: string = 'https://dns.alidns.com/dns-query';
export const META_BEST_PREFIX: string = 'meta_best_';

const TARGETS: ProbeTarget[] = [
  { source: '豆瓣信息', sourceKey: 'doubaninfo', endpoints: ['https://doubaninfo.com'], path: '/' },
  { source: 'Bangumi', sourceKey: 'bangumi', endpoints: [
    'https://bgmapi.anibt.net', 'https://api.bgm.lat', 'https://api.bgm.tv'
  ], path: '/v0/subjects/1' },
  { source: 'TMDB', sourceKey: 'tmdb', endpoints: [
    'https://api.tmdb.org', 'https://api.themoviedb.org'
  ], path: '/3/configuration' },
  { source: 'OMDb', sourceKey: 'omdb', endpoints: ['https://www.omdbapi.com'], path: '/?t=test' }
];

async function probeOne(target: ProbeTarget, endpoint: string): Promise<MetaProbeResult> {
  const start: number = Date.now();
  const req: http.HttpRequest = http.createHttp();
  try {
    const resp: http.HttpResponse = await req.request(endpoint + target.path, {
      method: http.RequestMethod.GET,
      header: { 'User-Agent': 'Wyf841015/tvbox-harmony (https://github.com/Wyf841015)', 'Accept': '*/*' },
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 5000,
      readTimeout: 5000,
      usingCache: false,
      dnsOverHttps: META_DOH
    });
    const ms: number = Date.now() - start;
    const code: number = resp.responseCode;
    req.destroy();
    // 只要拿到了 HTTP 响应就算可达；401/403 表示域名通但 Key 无效，与网络无关
    const ok: boolean = code > 0 && code < 600;
    return {
      source: target.source, sourceKey: target.sourceKey, endpoint: endpoint,
      ms: ms, ok: ok, message: 'HTTP ' + String(code)
    };
  } catch (e) {
    const ms: number = Date.now() - start;
    try { req.destroy(); } catch (_e) {}
    return {
      source: target.source, sourceKey: target.sourceKey, endpoint: endpoint,
      ms: ms, ok: false, message: formatError(e)
    };
  }
}

/** 并发探测全部域名，按可用性/延迟排序并保存每个源的最优域名 */
export async function probeMetaNetworks(
  onProgress?: (done: number, total: number, result: MetaProbeResult) => void
): Promise<MetaProbeResult[]> {
  const tasks: Promise<MetaProbeResult>[] = [];
  let total: number = 0;
  for (const target of TARGETS) {
    for (const endpoint of target.endpoints) {
      tasks.push(probeOne(target, endpoint));
      total++;
    }
  }
  let done: number = 0;
  const wrapped: Promise<MetaProbeResult>[] = tasks.map((task: Promise<MetaProbeResult>): Promise<MetaProbeResult> => {
    return task.then((r: MetaProbeResult): MetaProbeResult => {
      done++;
      if (onProgress !== undefined) {
        try { onProgress(done, total, r); } catch (_e) {}
      }
      return r;
    });
  });
  const all: MetaProbeResult[] = await Promise.all(wrapped);
  for (const target of TARGETS) {
    const candidates: MetaProbeResult[] = all.filter((r: MetaProbeResult): boolean =>
      r.sourceKey === target.sourceKey && r.ok).sort((a: MetaProbeResult, b: MetaProbeResult): number => a.ms - b.ms);
    if (candidates.length > 0) {
      await PreferencesUtil.put(META_BEST_PREFIX + target.sourceKey, candidates[0].endpoint);
      await PreferencesUtil.put(META_BEST_PREFIX + target.sourceKey + '_ms', String(candidates[0].ms));
    }
  }
  return all.sort((a: MetaProbeResult, b: MetaProbeResult): number => {
    if (a.ok !== b.ok) return a.ok ? -1 : 1;
    if (a.sourceKey !== b.sourceKey) return a.sourceKey.localeCompare(b.sourceKey);
    return a.ms - b.ms;
  });
}

/** 读取已记录的最优域名，供 RichMediaMeta 重排请求顺序 */
export function bestEndpointSync(sourceKey: string, fallback: string): string {
  const v: string = PreferencesUtil.getSync(META_BEST_PREFIX + sourceKey, '');
  return v.length > 0 ? v : fallback;
}
