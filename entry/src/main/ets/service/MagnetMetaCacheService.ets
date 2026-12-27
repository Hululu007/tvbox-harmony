/**
 * MagnetMetaCacheService.ets —— 公共种子元数据缓存站竞速。
 *
 * 背景：国内网络下 DHT 引导域名被 DNS 污染、公共 tracker 多为境外服务器，
 * 冷门磁力常常出现「DHT 路由表正常但一个 peer 都连不上 → 永远拿不到元数据」。
 * 而元数据（info 字典）本身与 peer 无关，可以按 info-hash 直接从公共缓存站取回 .torrent，
 * 再交给 native 的 injectTorrent 注入任务（native 会用 info-hash 校验，天然防投毒/防错配）。
 *
 * 策略：多个缓存站并发请求，谁先返回合法 .torrent 就用谁；全部失败则静默放弃，
 * 继续走原有 DHT / Tracker 路径，不影响既有流程。
 */
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import * as MagnetEngine from '../api/MagnetEngine';

const LOG_TAG: string = 'MagnetMetaCache';
const USER_AGENT: string = 'Mozilla/5.0 (Linux; HarmonyOS) tvbox-harmony/magnet-meta';
/** 单站连接/读取超时：缓存站多数在境外，控制在 8s 内避免拖慢整体解析 */
const CONNECT_TIMEOUT_MS: number = 6000;
const READ_TIMEOUT_MS: number = 8000;
/** 合法 .torrent 最小/最大体积（bencode 头部至少几十字节；上限防止被当成下载器打爆内存） */
const MIN_TORRENT_BYTES: number = 64;
const MAX_TORRENT_BYTES: number = 8 * 1024 * 1024;

/**
 * 公共种子元数据缓存站模板（{HASH} 会被替换为大写 40 位 hex）。
 * - itorrents 系列：社区最常用，命中率高，文件以 gzip 传输（HTTP 客户端自动解压）
 * - btcache / torrage：老牌缓存站，作为互补
 */
const CACHE_TEMPLATES: string[] = [
  'https://itorrents.org/torrent/{HASH}.torrent',
  'http://itorrents.net/torrent/{HASH}.torrent',
  'http://btcache.me/torrent/{HASH}.torrent',
  'https://torrage.info/torrent/{HASH}.torrent'
];

export interface MetaCacheResult {
  ok: boolean;
  source: string;
  /** 命中的缓存站模板，便于日志定位哪条通路有效 */
  via: string;
}

export class MagnetMetaCacheService {
  private static instance: MagnetMetaCacheService | null = null;
  /** 已尝试过的 (taskId) 记录，避免同一任务反复打缓存站 */
  private triedTasks: Set<number> = new Set<number>();

  static getInstance(): MagnetMetaCacheService {
    if (MagnetMetaCacheService.instance === null) {
      MagnetMetaCacheService.instance = new MagnetMetaCacheService();
    }
    return MagnetMetaCacheService.instance;
  }

  /** 任务被移除后清掉去重记录 */
  forgetTask(taskId: number): void {
    this.triedTasks.delete(taskId);
  }

  private async fetchOne(url: string): Promise<Uint8Array | null> {
    const req: http.HttpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await req.request(url, {
        method: http.RequestMethod.GET,
        header: {
          'User-Agent': USER_AGENT,
          'Accept': 'application/x-bittorrent,application/octet-stream,*/*'
        },
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: CONNECT_TIMEOUT_MS,
        readTimeout: READ_TIMEOUT_MS,
        usingCache: false
      });
      if (resp.responseCode !== 200) return null;
      const raw: ArrayBuffer | undefined = resp.result as ArrayBuffer | undefined;
      if (raw === undefined || raw === null) return null;
      const bytes: Uint8Array = new Uint8Array(raw);
      if (bytes.length < MIN_TORRENT_BYTES || bytes.length > MAX_TORRENT_BYTES) return null;
      // bencode 顶层一定是字典：首字节 'd'。缓存站返回 HTML 错误页/验证码页时在这里就被挡掉
      if (bytes[0] !== 0x64) return null;
      return bytes;
    } catch (_e) {
      return null;
    } finally {
      req.destroy();
    }
  }

  /**
   * 并发向所有缓存站请求该 info-hash 的元数据，命中即注入任务。
   * - 同一任务只尝试一次；任务已有元数据时直接返回未命中。
   * - 不抛异常：任何失败都返回 ok=false，由调用方继续走 DHT/Tracker 兜底。
   */
  async tryInject(taskId: number, infoHash: string): Promise<MetaCacheResult> {
    const miss: MetaCacheResult = { ok: false, source: '', via: '' };
    if (taskId <= 0) return miss;
    const hash: string = (infoHash ?? '').trim().toLowerCase();
    if (hash.length !== 40 || !/^[0-9a-f]{40}$/.test(hash)) return miss;
    if (this.triedTasks.has(taskId)) return miss;
    this.triedTasks.add(taskId);
    const upper: string = hash.toUpperCase();
    const startedAt: number = Date.now();
    const jobs: Promise<Uint8Array | null>[] = [];
    const urls: string[] = [];
    for (const tpl of CACHE_TEMPLATES) {
      urls.push(tpl.replace('{HASH}', upper));
    }
    for (const u of urls) {
      jobs.push(this.fetchOne(u));
    }
    try {
      const results: (Uint8Array | null)[] = await Promise.all(jobs);
      for (let i = 0; i < results.length; i++) {
        const data: Uint8Array | null = results[i];
        if (data === null) continue;
        const injected: boolean = MagnetEngine.injectTorrent(taskId, data);
        if (injected) {
          hilog.info(0x0007, LOG_TAG, 'meta cache hit task=%{public}d via=%{public}s costMs=%{public}d',
            taskId, urls[i], Date.now() - startedAt);
          return { ok: true, source: urls[i], via: CACHE_TEMPLATES[i] };
        }
      }
      hilog.info(0x0007, LOG_TAG, 'meta cache miss task=%{public}d costMs=%{public}d',
        taskId, Date.now() - startedAt);
      return miss;
    } catch (_e) {
      return miss;
    }
  }
}

/** 供诊断/日志使用：当前配置的缓存站列表 */
export function metaCacheEndpoints(): string[] {
  return CACHE_TEMPLATES.slice();
}
