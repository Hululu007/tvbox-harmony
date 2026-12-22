/**
 * GitHub 加速节点自动测速
 *
 * 复刻 fast.lopinnn.de5.net「加速节点」页的测速方式：
 * 以 prefix + https://github.com/favicon.ico?_ghfast=<随机串> 发起 GET，
 * 记录响应耗时，按延迟升序返回最快的 N 个节点。
 *
 * 注意：这里直接使用 @ohos.net.http 裸请求，不走 HttpUtil，
 * 否则测速请求会被已配置的镜像前缀重复包裹。
 */
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'GhProxySpeedTest';

/** 网站内置加速节点（前缀模式） */
export const BUILTIN_GH_PROXY_NODES: string[] = [
  'https://ghproxy.net/',
  'https://gh.dpik.top/',
  'https://github.tbap.top/',
  'https://cdn.gh-proxy.com/',
  'https://ghfile.geekertao.top/',
  'https://cdn.akaere.online/',
  'https://gh.acmsz.top/',
  'https://gh-proxy.com/',
  'https://git.yylx.win/',
  'https://ghm.078465.xyz/',
  'https://ghf.xn--eqrr82bzpe.top/',
  'https://tvv.tw/',
  'https://down.mxw.xx.kg/',
  'https://gh.jjj.gv.uy/',
  'https://github.chenc.dev/',
  'https://gh.sixyin.com/',
  'https://git.669966.xyz/',
  'https://ghfast.top/',
  'https://github.ednovas.xyz/',
  'https://github.xxlab.tech/',
  'https://ghp.keleyaa.com/',
  'https://ghproxy.monkeyray.net/',
  'https://gh.noki.icu/',
  'https://g.blfrp.cn/',
  'https://gg.z321.cc.cd/',
  'https://g.z321.cc.cd/',
  'https://gh.my-website.ccwu.cc/',
  'https://gh.07150721.xyz/',
  'https://xsadwsd.kdns.fr/',
  'https://ghproxy.felicity.land/',
  'https://gh.qfmc0721.cc.cd/'
];

const PROBE_TARGET: string = 'https://github.com/favicon.ico';
const PROBE_TIMEOUT_MS: number = 4500;
const PROBE_CONCURRENCY: number = 6;

export interface GhProxyResult {
  prefix: string;
  /** 延迟毫秒；-1 表示不可用或超时 */
  latencyMs: number;
}

/** 排除反爬/停放页/错误页等伪成功响应 */
function isErrorBody(body: string): boolean {
  return /just a moment|attention required|checking your browser|403 forbidden|access denied|cfworker error|domain (is )?for sale|parked domain|abovedomains|^404: Not Found|error 10\d\d/i
    .test(body.substring(0, 4000));
}

/** 单节点探测：返回实际耗时，失败标记 -1 */
function probeNode(prefix: string): Promise<GhProxyResult> {
  return new Promise<GhProxyResult>((resolve: (r: GhProxyResult) => void): void => {
    const nonce: string = Date.now().toString(36) + Math.random().toString(36).slice(2, 8);
    const target: string = prefix + PROBE_TARGET + '?_ghfast=' + nonce;
    const req: http.HttpRequest = http.createHttp();
    let settled: boolean = false;
    let timer: number = 0;
    const start: number = Date.now();

    const finish = (ok: boolean, cost: number): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { req.destroy(); } catch (_e) {}
      resolve({ prefix: prefix, latencyMs: ok ? cost : -1 });
    };

    timer = setTimeout((): void => { finish(false, PROBE_TIMEOUT_MS); }, PROBE_TIMEOUT_MS);

    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.GET,
      header: { 'User-Agent': 'okhttp/3.15', 'Accept': '*/*' },
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: PROBE_TIMEOUT_MS,
      readTimeout: PROBE_TIMEOUT_MS,
      usingCache: false,
      priority: 0
    };

    try {
      req.request(target, options).then((resp: http.HttpResponse): void => {
        const code: number = resp.responseCode;
        const cost: number = Date.now() - start;
        const body: string = typeof resp.result === 'string' ? (resp.result as string) : '';
        const ok: boolean = code > 0 && code < 500 && !isErrorBody(body);
        finish(ok, cost);
      }).catch((_err: Object): void => {
        finish(false, Date.now() - start);
      });
    } catch (_e) {
      finish(false, Date.now() - start);
    }
  });
}

/**
 * 并发测速所有内置节点，返回延迟最短的 limit 个可用节点。
 * onProgress 回调参数为 (已完成数, 总数, 可用数)，用于设置页显示进度。
 */
export async function findFastestGhProxies(
  limit: number = 5,
  onProgress: ((done: number, total: number, ok: number) => void) | null = null
): Promise<GhProxyResult[]> {
  const nodes: string[] = BUILTIN_GH_PROXY_NODES;
  const results: GhProxyResult[] = [];
  let cursor: number = 0;
  let done: number = 0;
  let okCount: number = 0;
  const workerCount: number = Math.min(PROBE_CONCURRENCY, nodes.length);
  const workers: Promise<void>[] = [];

  for (let w = 0; w < workerCount; w++) {
    workers.push((async (): Promise<void> => {
      while (true) {
        const idx: number = cursor++;
        if (idx >= nodes.length) break;
        const r: GhProxyResult = await probeNode(nodes[idx]);
        results.push(r);
        done++;
        if (r.latencyMs >= 0) okCount++;
        if (r.latencyMs >= 0) {
          hilog.info(DOMAIN, TAG, 'probe OK %{public}s %{public}dms', r.prefix, r.latencyMs);
        } else {
          hilog.info(DOMAIN, TAG, 'probe FAIL %{public}s', r.prefix);
        }
        if (onProgress !== null) onProgress(done, nodes.length, okCount);
      }
    })());
  }

  await Promise.all(workers);
  const usable: GhProxyResult[] = results.filter((r: GhProxyResult): boolean => r.latencyMs >= 0);
  usable.sort((a: GhProxyResult, b: GhProxyResult): number => a.latencyMs - b.latencyMs);
  const fastest: GhProxyResult[] = usable.slice(0, limit);
  hilog.info(DOMAIN, TAG, 'speed test done: total=%{public}d usable=%{public}d fastest=%{public}d',
    nodes.length, usable.length, fastest.length);
  return fastest;
}
