/**
 * MagnetDhtBootstrapService.ets —— 用国内可达 DoH 解析 DHT 引导节点，绕过 DNS 污染。
 *
 * 背景（qBittorrent #23928 / 国内社区实测）：dht.libtorrent.org 与 router.bittorrent.com
 * 的明文 DNS 已被污染，解析结果被劫持到 facebook/twitter/ntt 等无关 IP；
 * router.bittorrent.com:6881 本身也已下线。libtorrent 的 dht_bootstrap_nodes 走系统 DNS，
 * 因此这些域名在国内等于「引导不到任何节点」，冷启动只能靠残留路由表硬撑。
 *
 * 做法：用国内可直连的 DoH（阿里 / 腾讯）以 HTTPS 查询 A 记录拿到真实 IP，
 * 再通过 native addDhtNodes 按字面量 IP 注入（add_dht_node 不做域名解析，污染无效）。
 * 全程失败静默：DoH 不可用时不影响既有裸 IP 引导与路由表持久化恢复。
 */
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import * as MagnetEngine from '../api/MagnetEngine';

const LOG_TAG: string = 'MagnetDhtBoot';
const USER_AGENT: string = 'Mozilla/5.0 (Linux; HarmonyOS) tvbox-harmony/magnet-dht';
const CONNECT_TIMEOUT_MS: number = 5000;
const READ_TIMEOUT_MS: number = 6000;

/** 国内可直连的 DoH JSON 接口（{NAME} 替换为待解析域名） */
const DOH_ENDPOINTS: string[] = [
  'https://dns.alidns.com/resolve?name={NAME}&type=A',
  'https://doh.pub/dns-query?name={NAME}&type=A'
];

/**
 * 需要 DoH 解析的引导域名。
 * 只放「域名本身仍存活、但明文 DNS 可能被污染」的节点；
 * 已下线的 router.bittorrent.com 不再列入（解析出来也没有服务）。
 */
const BOOTSTRAP_DOMAINS: string[] = [
  'dht.libtorrent.org',
  'router.utorrent.com',
  'dht.transmissionbt.com',
  'dht.aelitis.com',
  'dht.btseeders.com',
  'router.bt.ouinet.work'
];

/** 各引导节点端口（与 libtorrent 默认引导端口一致；libtorrent 自家节点为 25401） */
const DOMAIN_PORTS: Map<string, number> = new Map<string, number>();
DOMAIN_PORTS.set('dht.libtorrent.org', 25401);
DOMAIN_PORTS.set('router.utorrent.com', 6881);
DOMAIN_PORTS.set('dht.transmissionbt.com', 6881);
DOMAIN_PORTS.set('dht.aelitis.com', 6881);
DOMAIN_PORTS.set('dht.btseeders.com', 6881);
DOMAIN_PORTS.set('router.bt.ouinet.work', 6881);

interface DohAnswer {
  type?: number;
  data?: string;
}

interface DohResponse {
  Status?: number;
  Answer?: DohAnswer[];
}

export class MagnetDhtBootstrapService {
  private static instance: MagnetDhtBootstrapService | null = null;
  private running: boolean = false;
  private done: boolean = false;

  static getInstance(): MagnetDhtBootstrapService {
    if (MagnetDhtBootstrapService.instance === null) {
      MagnetDhtBootstrapService.instance = new MagnetDhtBootstrapService();
    }
    return MagnetDhtBootstrapService.instance;
  }

  /** 清除数据后允许重新引导 */
  reset(): void {
    this.done = false;
  }

  private async resolveVia(endpointTpl: string, domain: string): Promise<string[]> {
    const req: http.HttpRequest = http.createHttp();
    try {
      const resp: http.HttpResponse = await req.request(endpointTpl.replace('{NAME}', domain), {
        method: http.RequestMethod.GET,
        header: { 'User-Agent': USER_AGENT, 'Accept': 'application/dns-json' },
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: CONNECT_TIMEOUT_MS,
        readTimeout: READ_TIMEOUT_MS,
        usingCache: false
      });
      if (resp.responseCode !== 200 || typeof resp.result !== 'string') return [];
      const parsed: DohResponse = JSON.parse(resp.result as string) as DohResponse;
      if (parsed.Status !== undefined && parsed.Status !== 0) return [];
      const answers: DohAnswer[] = parsed.Answer ?? [];
      const ips: string[] = [];
      for (const a of answers) {
        // type 1 = A 记录；只取 IPv4 字面量
        if (a.type !== 1 || a.data === undefined) continue;
        const ip: string = a.data.trim();
        if (/^\d{1,3}(\.\d{1,3}){3}$/.test(ip)) ips.push(ip);
      }
      return ips;
    } catch (_e) {
      return [];
    } finally {
      req.destroy();
    }
  }

  /** 单个域名：并发问两个 DoH，取先返回的有效结果 */
  private async resolveDomain(domain: string): Promise<string[]> {
    const jobs: Promise<string[]>[] = [];
    for (const tpl of DOH_ENDPOINTS) {
      jobs.push(this.resolveVia(tpl, domain));
    }
    try {
      const results: string[][] = await Promise.all(jobs);
      for (const r of results) {
        if (r.length > 0) return r;
      }
    } catch (_e) {}
    return [];
  }

  /**
   * 解析全部引导域名并注入 native。每个域名最多取 2 个 IP，避免一次注入过多端点。
   * 全程不抛异常；返回实际注入的节点数。
   */
  async bootstrap(): Promise<number> {
    if (this.running || this.done) return 0;
    this.running = true;
    const startedAt: number = Date.now();
    let injected: number = 0;
    try {
      const jobs: Promise<string[]>[] = [];
      for (const d of BOOTSTRAP_DOMAINS) {
        jobs.push(this.resolveDomain(d));
      }
      const results: string[][] = await Promise.all(jobs);
      const nodes: string[] = [];
      for (let i = 0; i < BOOTSTRAP_DOMAINS.length; i++) {
        const domain: string = BOOTSTRAP_DOMAINS[i];
        const port: number = DOMAIN_PORTS.get(domain) ?? 6881;
        const ips: string[] = results[i];
        for (let k = 0; k < ips.length && k < 2; k++) {
          nodes.push(ips[k] + ':' + String(port));
        }
      }
      if (nodes.length > 0) {
        injected = MagnetEngine.addDhtNodes(nodes.join(','));
      }
      hilog.info(0x0007, LOG_TAG, 'doh bootstrap resolved=%{public}d injected=%{public}d costMs=%{public}d',
        nodes.length, injected, Date.now() - startedAt);
      // 只要成功注入过就不再重复；全部失败则允许下次再试（路由表可能仍为空）
      if (injected > 0) this.done = true;
      return injected;
    } catch (_e) {
      return 0;
    } finally {
      this.running = false;
    }
  }
}
