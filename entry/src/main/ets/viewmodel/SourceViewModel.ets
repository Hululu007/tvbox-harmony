/**
 * 源 ViewModel
 * 业务逻辑层: 首页/分类/详情/搜索/播放
 */
import { AbsXml, VodInfo, VodItem, PlayInfo, emptyAbsXml, HomeResult } from '../model/Movie';
import { MovieSort, SortData, applyCategoryOrder } from '../model/MovieSort';
import { getApiConfig } from '../api/ApiConfig';
import { Spider } from '../api/Spider';
import { parseXmlHome, parseXmlCategory, parseXmlDetail, parseXmlSearch } from '../api/XmlParser';
import { parseJsonHome, parseJsonCategory, parseJsonDetail, parseJsonSearch } from '../api/JsonParser';
import { formatError, isHostPendingContent } from '../utils/HttpUtil';
import { PanConfig } from '../utils/PanConfig';
import { detectPanByFlag } from '../util/PanDetector';
import { syncCredentialToBackend, syncUcTvTokensToBackend } from '../util/BackendSync';
import { syncPanCredentialsToJvm } from '../utils/PanCredentialBridge';
import { recordOk, recordFail, getSourceRecords } from '../api/ParseDiagnostic';
import { deviceSearchCapacity, engineWeightForApi, weightedSortKeys, WeightedSlotPool } from '../utils/SearchCapacity';
import { DataCache } from '../utils/DataCache';
import { decodePlaybackToken, isUnsafePlaybackUrl, resolvePlaybackUrl } from '../utils/PlaybackUrlResolver';

const HOST_PENDING_MSG: string = '加固爬虫组件未就绪（hostAdmission pending）';

/** 首页推荐拉取策略：默认 / 检测（已有视频即短路）/ 跳过（推荐区已由豆瓣覆盖） */
export enum HomeRecommendMode {
  DEFAULT = 0,
  DETECT = 1,
  SKIP = 2
}

export class SourceViewModel {

  /** extend Map 转稳定字符串，保证同参数不同插入顺序命中同一缓存 key */
  private static stableExtendKey(extend: Map<string, string>): string {
    if (extend.size === 0) return '';
    const pairs: string[] = [];
    extend.forEach((v: string, k: string): void => { pairs.push(k + '=' + v); });
    pairs.sort();
    return pairs.join('&');
  }

  static async getHomeContent(
    sourceKey: string,
    timeoutMs?: number,
    retries?: number,
    cacheable: boolean = true,
    recommendMode: HomeRecommendMode = HomeRecommendMode.DEFAULT
  ): Promise<HomeResult> {
    await syncPanCredentialsToJvm();
    const config = getApiConfig();
    // 整个 spider 使用期（含两次 native 调用）在同一把 key 锁内，
    // 杜绝配置切换 destroy 与在途 native 调用交错导致 SIGSEGV。
    return await config.withSpider(sourceKey, async (): Promise<HomeResult> => {
      const spider = config.getSpider(sourceKey);
      const bean = config.getSource(sourceKey);
      if (!bean) throw new Error('源不存在');
      spider.requestTimeoutMs = timeoutMs ?? 0;
      spider.requestRetries = retries ?? 0;

      const t0: number = Date.now();
      let content: string = '';
      const homeKey: string = DataCache.buildKey(sourceKey, 'home', 'filter=1');
      const homeTier: number = DataCache.tierFor('home', 1, false);
      try {
        if (cacheable) {
          content = await DataCache.getOrFetch(homeKey, homeTier, async (): Promise<string> => {
            return await spider.homeContent(true);
          });
        } else {
          content = await spider.homeContent(true);
        }
      } catch (e) {
        recordFail(sourceKey, 'home', formatError(e), t0, 0);
        throw new Error(formatError(e));
      }
      // FishGuard 加固源未获准入时返回占位 JSON（带 1 条 __host_pending__ 视频），
      // 合法但不是可用内容：必须按失败处理，否则会被误判「解析成功」。
      if (isHostPendingContent(content)) {
        recordFail(sourceKey, 'home', HOST_PENDING_MSG, t0, 0);
        throw new Error(HOST_PENDING_MSG);
      }
      // 诊断口径与检测口径统一：必须在解析后按 videoList 判定。
      // 之前按 content 非空记 recordOk，{"class":[],"list":[]} 会记成功，
      // 但检测按 videoList.length>0 判失败，用户看到「诊断成功但检测失败」。
      if (content.trim().length === 0) {
        recordFail(sourceKey, 'home', 'empty', t0, 0);
      }
      let result: HomeResult;

      // JS / Python 脚本源 always return JSON
      const isJsSource: boolean = bean.api.endsWith('.js') || bean.api.includes('.js?')
        || /\.py(\?|#|$)/i.test(bean.api);
      if (bean.type === 0 && !isJsSource) {
        result = parseXmlHome(content);
      } else {
        result = parseJsonHome(content);
      }

      result.list.sourceKey = sourceKey;
      for (const v of result.list.videoList) {
        v.sourceKey = sourceKey;
      }
      // 与检测口径统一：解析出实际视频才算成功，只有分类/空列表记 empty。
      if (result.list.videoList.length > 0) {
        recordOk(sourceKey, 'home', t0);
      } else {
        recordFail(sourceKey, 'home', 'empty', t0, 0);
      }

      // 首页推荐: JS 源需要主动拉一次推荐列表
      // real recommend list from homeVod() (e.g. Douban hot). home() usually only
      // returns categories plus at most a placeholder item, so we must call homeVod
      // whenever home() didn't return a proper recommend list (> 1 items).
      // CMS 采集源(ac=list)只返回分类和无封面的列表，需要用 ac=detail 补全带封面的推荐。
      const homeHasPic: boolean = result.list.videoList.some((v: VodItem): boolean => v.pic.length > 0);
      const needRec: boolean = isJsSource || bean.type === 3 || !homeHasPic;
      // P0：豆瓣推荐缓存已就绪时，HomePage 最终会用豆瓣覆盖源推荐，跳过这次 RTT；
      // 全源检测只要 home 已拿到视频就直接成功，同样不必再串行等一次 homeVideoContent；
      // 检测下 home 为 0 条时仍保留 homeVideoContent 兜底，避免漏判靠 homeVod 出数据的源。
      const skipRecommend: boolean = recommendMode === HomeRecommendMode.SKIP
        || (recommendMode === HomeRecommendMode.DETECT && result.list.videoList.length > 0);
      if (!skipRecommend && needRec && (result.list.videoList.length <= 1 || !homeHasPic)) {
        try {
          const t0: number = Date.now();
          let recContent: string = '';
          const recKey: string = DataCache.buildKey(sourceKey, 'homeVideo', '');
          try {
            if (cacheable) {
              recContent = await DataCache.getOrFetch(recKey, 0, async (): Promise<string> => {
                return await spider.homeVideoContent();
              });
            } else {
              recContent = await spider.homeVideoContent();
            }
          } catch (e) {
            recordFail(sourceKey, 'homeVideo', formatError(e), t0, 0);
            throw new Error(formatError(e));
          }
          if (isHostPendingContent(recContent)) {
            recordFail(sourceKey, 'homeVideo', HOST_PENDING_MSG, t0, 0);
            throw new Error(HOST_PENDING_MSG);
          }
          if (recContent.trim().length === 0) {
            recordFail(sourceKey, 'homeVideo', 'empty', t0, 0);
          } else {
            const isXmlSource: boolean = bean.type === 0 && !isJsSource;
            const recResult = isXmlSource ? parseXmlCategory(recContent) : parseJsonCategory(recContent);
            recResult.sourceKey = sourceKey;
            for (const rv of recResult.videoList) {
              rv.sourceKey = sourceKey;
            }
            // 按解析结果记录：基类默认 homeVideoContent 返回 {"class":[],"list":[]} 不算成功
            if (recResult.videoList.length > 0) {
              recordOk(sourceKey, 'homeVideo', t0);
            } else {
              recordFail(sourceKey, 'homeVideo', 'empty', t0, 0);
            }
            const recHasPic: boolean = recResult.videoList.some((v: VodItem): boolean => v.pic.length > 0);
            // 推荐列表更长，或当前列表无封面而推荐有封面时，用推荐列表替换
            if (recResult.videoList.length > result.list.videoList.length || (recHasPic && !homeHasPic)) {
              result.list = recResult;
            }
          }
        } catch (_e) {
          // 首页推荐失败时保持空列表，不打断其余源加载
        }
      }

      // 对齐 TVBox：filterSelect 默认必须为空，只有用户在筛选面板点选后才 put。
      // 预填 init（通常是"全部"）会让 categoryContent 首屏就带上筛选，分类内容串掉。

      if (bean.categories && bean.categories.length > 0) {
        applyCategoryOrder(result.sort, bean.categories);
      }

      return result;
    });
  }

  static async getCategoryContent(
    sourceKey: string,
    tid: string,
    page: number,
    extend: Map<string, string>,
    timeoutMs?: number,
    retries?: number,
    cacheable: boolean = true
  ): Promise<AbsXml> {
    await syncPanCredentialsToJvm();
    const config = getApiConfig();
    return await config.withSpider(sourceKey, async (): Promise<AbsXml> => {
    const spider = config.getSpider(sourceKey);
    const bean = config.getSource(sourceKey);
    if (!bean) throw new Error('源不存在');
    spider.requestTimeoutMs = timeoutMs ?? 0;
    spider.requestRetries = retries ?? 0;

    const t0: number = Date.now();
    // 对齐 TVBox：categoryContent(tid, pg, true, sortData.filterSelect)，
    // 不注入 cateId、不预填筛选值。
    let content: string = '';
    const catArg: string = tid + '|' + page + '|' + SourceViewModel.stableExtendKey(extend);
    const catKey: string = DataCache.buildKey(sourceKey, 'category', catArg);
    const catTier: number = DataCache.tierFor('category', page, extend.size > 0);
    try {
      if (cacheable) {
        content = await DataCache.getOrFetch(catKey, catTier, async (): Promise<string> => {
          return await spider.categoryContent(tid, page, extend);
        });
      } else {
        content = await spider.categoryContent(tid, page, extend);
      }
    } catch (e) {
      recordFail(sourceKey, 'category', formatError(e), t0, 0);
      throw new Error(formatError(e));
    }
    if (isHostPendingContent(content)) {
      recordFail(sourceKey, 'category', HOST_PENDING_MSG, t0, 0);
      throw new Error(HOST_PENDING_MSG);
    }
    if (content.trim().length === 0) {
      recordFail(sourceKey, 'category', 'empty', t0, 0);
    } else {
      recordOk(sourceKey, 'category', t0);
    }
    let result: AbsXml;

    const isJsSourceCat: boolean = bean.api.endsWith('.js') || bean.api.includes('.js?');
    if (bean.type === 0 && !isJsSourceCat) {
      result = parseXmlCategory(content);
    } else {
      result = parseJsonCategory(content);
    }

    result.sourceKey = sourceKey;
    for (const v of result.videoList) {
      v.sourceKey = sourceKey;
    }
    return result;
    });
  }

  static async getDetailContent(sourceKey: string, ids: string[], timeoutMs: number = 12000): Promise<VodInfo | null> {
    const config = getApiConfig();
    return await config.withSpider(sourceKey, async (): Promise<VodInfo | null> => {
    const spider = config.getSpider(sourceKey);
    const bean = config.getSource(sourceKey);
    if (!bean) throw new Error('源不存在');

    const t0: number = Date.now();
    let content: string = '';
    // P1：详情原始 content 增加 90s 短 TTL 缓存（不缓存播放地址，避免过期签名串味）。
    // 过期命中先渲染旧内容，后台刷新重新经过 withSpider 屏障，防止配置切换与在途 native 调用交错。
    const detailKey: string = DataCache.buildKey(sourceKey, 'detail', ids.join(','));
    const detailTier: number = DataCache.tierFor('detail', 1, false);
    const fetchDetailOnce = async (sp: Spider, timeoutMs: number): Promise<string> => {
      // 详情请求必须有上限：JVM 源的同步 OkHttp 调用在部分失效站点会长时间不返回，
      // 之前没有超时会一直停在详情页白屏 LoadingIndicator。
      sp.requestTimeoutMs = timeoutMs;
      sp.requestRetries = 0;
      let detailTimer: number = -1;
      const timeoutPromise: Promise<string> = new Promise<string>((_resolve, reject): void => {
        detailTimer = setTimeout((): void => { reject(new Error('详情加载超时')); }, timeoutMs);
      });
      try {
        return await Promise.race([sp.detailContent(ids), timeoutPromise]);
      } finally {
        if (detailTimer !== -1) {
          clearTimeout(detailTimer);
          detailTimer = -1;
        }
      }
    };
    const fetchDetail = async (): Promise<string> => await fetchDetailOnce(spider, timeoutMs);
    try {
      content = await DataCache.get(detailKey, detailTier);
      if (content.length === 0) {
        const stale: string = await DataCache.getStale(detailKey);
        if (stale.length > 0) {
          content = stale;
          void (async (): Promise<void> => {
            try {
              const updated: string = await config.withSpider(sourceKey, async (): Promise<string> => {
                const sp = config.getSpider(sourceKey);
                return await fetchDetailOnce(sp, timeoutMs);
              });
              if (updated.trim().length > 0 && !isHostPendingContent(updated)) {
                await DataCache.put(detailKey, updated, detailTier);
              }
            } catch (_e) {}
          })();
        } else {
          content = await DataCache.getOrFetch(detailKey, detailTier, fetchDetail);
        }
      }
    } catch (e) {
      recordFail(sourceKey, 'detail', formatError(e), t0, 0);
      throw new Error(formatError(e));
    }
    if (isHostPendingContent(content)) {
      recordFail(sourceKey, 'detail', HOST_PENDING_MSG, t0, 0);
      throw new Error(HOST_PENDING_MSG);
    }
    if (content.trim().length === 0) {
      recordFail(sourceKey, 'detail', 'empty', t0, 0);
    } else {
      recordOk(sourceKey, 'detail', t0);
    }
    let info: VodInfo | null;

    const isJsSourceDet: boolean = bean.api.endsWith('.js') || bean.api.includes('.js?');
    if (bean.type === 0 && !isJsSourceDet) {
      info = parseXmlDetail(content);
    } else {
      info = parseJsonDetail(content);
    }

    if (info) {
      info.sourceKey = sourceKey;
    }
    return info;
    });
  }

  static async searchContent(
    sourceKey: string,
    keyword: string,
    quick: boolean,
    page?: number,
    timeoutMs?: number,
    retries?: number
  ): Promise<AbsXml> {
    const config = getApiConfig();
    return await config.withSpider(sourceKey, async (): Promise<AbsXml> => {
    const spider = config.getSpider(sourceKey);
    const bean = config.getSource(sourceKey);
    if (!bean) throw new Error('源不存在');
    spider.requestTimeoutMs = timeoutMs ?? 0;
    spider.requestRetries = retries ?? 0;

    const t0: number = Date.now();
    let content: string = '';
    try {
      content = await spider.searchContent(keyword, quick, page);
    } catch (e) {
      recordFail(sourceKey, 'search', formatError(e), t0, 0);
      throw new Error(formatError(e));
    }
    if (isHostPendingContent(content)) {
      recordFail(sourceKey, 'search', HOST_PENDING_MSG, t0, 0);
      throw new Error(HOST_PENDING_MSG);
    }
    if (content.trim().length === 0) {
      recordFail(sourceKey, 'search', 'empty', t0, 0);
    } else {
      recordOk(sourceKey, 'search', t0);
    }
    let result: AbsXml;

    const isJsSourceSch: boolean = bean.api.endsWith('.js') || bean.api.includes('.js?');
    if (bean.type === 0 && !isJsSourceSch) {
      result = parseXmlSearch(content);
    } else {
      result = parseJsonSearch(content);
    }

    result.sourceKey = sourceKey;
    for (const v of result.videoList) {
      v.sourceKey = sourceKey;
    }
    return result;
    });
  }

  static async multiSearch(
    sourceKeys: string[],
    keyword: string,
    timeoutMs: number = 8000
  ): Promise<AbsXml[]> {
    const tasks: Promise<AbsXml>[] = [];
    for (const key of sourceKeys) {
      const task = SourceViewModel.searchWithTimeout(key, keyword, timeoutMs);
      tasks.push(task);
    }
    const results = await Promise.allSettled(tasks);
    const list: AbsXml[] = [];
    for (const r of results) {
      if (r.status === 'fulfilled' && r.value.videoList.length > 0) {
        list.push(r.value);
      }
    }
    return list;
  }

  static multiSearchStream(
    sourceKeys: string[],
    keyword: string,
    timeoutMs: number,
    onEach: (key: string, xml: AbsXml, err: string) => void,
    onDone: () => void,
    shouldCancel?: () => boolean
  ): void {
    const total: number = sourceKeys.length;
    if (total === 0) { onDone(); return; }
    // 按机型性能自动定并发（探测不到退回 6），上限 16；
    // P1：按引擎权重 + 历史耗时排序，快源先出结果；重引擎源占 2 槽位。
    const capacity = deviceSearchCapacity();
    const concurrency: number = capacity.concurrency;
    const config = getApiConfig();
    const weightOf = (key: string): number => {
      try {
        const sb = config.getSource(key);
        return sb !== null ? engineWeightForApi(sb.api) : 1;
      } catch (_e) { return 1; }
    };
    const scoreOf = (key: string): number => {
      const heavyPenalty: number = (weightOf(key) - 1) * 8000;
      try {
        const recs = getSourceRecords(key, 1);
        if (recs.length > 0) {
          const r = recs[0];
          return (r.ok ? r.costMs : 60000 + r.costMs) + heavyPenalty;
        }
      } catch (_e) {}
      return 8000 + heavyPenalty;
    };
    const orderedKeys: string[] = weightedSortKeys(sourceKeys, scoreOf);
    const slots: WeightedSlotPool = new WeightedSlotPool(concurrency);
    let cursor: number = 0;
    let doneCount: number = 0;
    const finishOne = (): void => {
      doneCount++;
      if (doneCount >= total) { try { onDone(); } catch (_e) {} }
    };
    const worker = async (): Promise<void> => {
      // 整体 try/catch：worker 是 async 且 fire-and-forget，任何逃逸异常都会
      // 变成 unhandled rejection 直接杀进程；这里兜住并保证 finishOne 一定执行。
      try {
        while (true) {
          if (shouldCancel !== undefined && shouldCancel()) break; // 退页后不再发起新源请求
          const i: number = cursor++;
          if (i >= orderedKeys.length) break;
          const key: string = orderedKeys[i];
          const weight: number = weightOf(key);
          await slots.acquire(weight);
          try {
            if (shouldCancel !== undefined && shouldCancel()) break;
            const xml: AbsXml = await SourceViewModel.searchWithTimeout(key, keyword, timeoutMs);
            if (shouldCancel !== undefined && shouldCancel()) break;
            try { onEach(key, xml, ''); } catch (_e) {}
          } catch (e) {
            try { onEach(key, emptyAbsXml(), formatError(e as Object)); } catch (_e) {}
          } finally {
            // clearSpider 移进 finally：即使它抛异常也被外层 try 兜住
            try { config.clearSpider(key); } catch (_e) {}
            slots.release(weight);
          }
          finishOne();
        }
      } catch (_e) {
        // 兜底：异常也要推进进度，避免 onDone 永不触发
        finishOne();
      }
    };
    const workers: number = Math.min(concurrency, total);
    for (let i: number = 0; i < workers; i++) {
      void worker().catch((): void => { finishOne(); });
    }
    // 不阻塞调用方（fire-and-forget），结果通过 onEach/onDone 回调流式返回
  }

  private static async searchWithTimeout(
    sourceKey: string,
    keyword: string,
    timeoutMs: number
  ): Promise<AbsXml> {
    return new Promise<AbsXml>((resolve) => {
      const timer = setTimeout(() => {
        resolve(emptyAbsXml());
      }, timeoutMs);

      // 搜索场景：底层请求短超时且不重试，避免超时后仍在后台跑满 20s×3
      SourceViewModel.searchContent(sourceKey, keyword, false, undefined,
        Math.max(3000, timeoutMs - 1000), 0)
        .then((result: AbsXml) => {
          clearTimeout(timer);
          resolve(result);
        })
        .catch(() => {
          clearTimeout(timer);
          resolve(emptyAbsXml());
        });
    });
  }

  /** App 优先时，确保 T4 后端使用 App 侧最新网盘凭证 */
  private static async ensurePanCredential(flag: string): Promise<void> {
    const hit = detectPanByFlag(flag);
    if (!hit) return;
    const source = await PanConfig.getCredentialSource(hit.kind);
    if (source !== 'app') return;
    const cred = await PanConfig.get(hit.kind);
    const value: string = hit.kind === 'ali' ? cred.token : cred.cookie;
    if (value.length > 0) await syncCredentialToBackend(hit.kind, value);
    if (hit.kind === 'uc' && cred.token.length > 0) await syncUcTvTokensToBackend(cred);
  }

  static async getPlayContent(
    sourceKey: string,
    flag: string,
    id: string
  ): Promise<PlayInfo | null> {
    let timer: number = -1;
    const timeoutTask: Promise<PlayInfo | null> = new Promise<PlayInfo | null>((_resolve, reject): void => {
      timer = setTimeout((): void => {
        reject(new Error('解析播放地址超时，请重试或切换线路'));
      }, 22000);
    });
    try {
      return await Promise.race([SourceViewModel.getPlayContentRaw(sourceKey, flag, id), timeoutTask]);
    } finally {
      if (timer !== -1) { clearTimeout(timer); }
    }
  }

  private static async getPlayContentRaw(
    sourceKey: string,
    flag: string,
    id: string
  ): Promise<PlayInfo | null> {
    await SourceViewModel.ensurePanCredential(flag);
    await syncPanCredentialsToJvm();
    const config = getApiConfig();
    return await config.withSpider(sourceKey, async (): Promise<PlayInfo | null> => {
    const spider = config.getSpider(sourceKey);
    const t0: number = Date.now();
    try {
      const info = await spider.playerContent(flag, id);
      // 统一播放地址规范化：部分源（如「快映|4K / 夸克原画」）返回 base64 JSON 网盘令牌而非直链，
      // 必须在离开 spider 层前换成真实 HTTP(S) 直链，否则 mpv 会把它当本地文件名报 Filename too long；
      // 同样拦截超过 MAX_PLAYBACK_URL_LEN 的伪直链，避免 AVPlayer / 本地代理 / 投屏被污染。
      if (info !== null && info.url.length > 0 && isUnsafePlaybackUrl(info.url)) {
        const resolved = await resolvePlaybackUrl(info.url, info.header);
        info.url = resolved.url;
        info.header = resolved.headers;
        info.parse = 0;
        info.jx = 0;
      }
      recordOk(sourceKey, 'play', t0);
      return info;
    } catch (e) {
      console.error('[Play] playerContent failed source=' + sourceKey + ' flag=' + flag + ' err=' + formatError(e));
      recordFail(sourceKey, 'play', formatError(e), t0, 0);
      throw new Error(formatError(e));
    }
    });
  }

  private static pendingPlayPromise: Promise<PlayInfo | null> | null = null;
  private static pendingPlayKey: string = '';

  private static playPrefetchKey(sourceKey: string, flag: string, id: string): string {
    return sourceKey + '\n' + flag + '\n' + id;
  }

  static prefetchPlayContent(sourceKey: string, flag: string, id: string): void {
    // 必须挂 catch：预取的 Promise 若用户没进播放页就没人 await，
    // reject 会变成 unhandled rejection，在 WebView/CEF 里可能直接崩 app。
    // 但这里不能把 catch 后的 Promise 存起来——否则解析失败会被当成成功拿到 null，
    // 调用方就不会再发起正式解析。保留原始 Promise，另挂一个处理器防 unhandled。
    const task: Promise<PlayInfo | null> = SourceViewModel.getPlayContent(sourceKey, flag, id);
    task.catch((e: Error): void => {
      console.error('[Play] prefetch failed source=' + sourceKey + ' flag=' + flag + ' err=' + formatError(e));
    });
    SourceViewModel.pendingPlayKey = SourceViewModel.playPrefetchKey(sourceKey, flag, id);
    SourceViewModel.pendingPlayPromise = task;
  }

  static async getPlayContentWithPrefetch(
    sourceKey: string,
    flag: string,
    id: string
  ): Promise<PlayInfo | null> {
    const wantKey: string = SourceViewModel.playPrefetchKey(sourceKey, flag, id);
    if (SourceViewModel.pendingPlayPromise !== null && SourceViewModel.pendingPlayKey === wantKey) {
      const promise = SourceViewModel.pendingPlayPromise;
      SourceViewModel.pendingPlayPromise = null;
      SourceViewModel.pendingPlayKey = '';
      try {
        return await promise;
      } catch (_e) {
        // 预取失败：落到下面重新发起一次正式解析，而不是把 null 当成功结果。
      }
    }
    return await SourceViewModel.getPlayContent(sourceKey, flag, id);
  }
}
