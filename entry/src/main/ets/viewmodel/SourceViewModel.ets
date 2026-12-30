/**
 * 源 ViewModel
 * 业务逻辑层: 首页/分类/详情/搜索/播放
 */
import { AbsXml, VodInfo, VodItem, VodSeries, VodSeriesFlag, PlayInfo, emptyAbsXml, HomeResult } from '../model/Movie';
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
import { isHikerApi } from '../utils/HikerRuleStore';
import { isHikerRulePlayId } from '../api/JvmSpider';
import { DataCache } from '../utils/DataCache';
import { decodePlaybackToken, isUnsafePlaybackUrl, resolvePlaybackUrl } from '../utils/PlaybackUrlResolver';
import { VideoParseRulerManager, SniffResult } from '../util/VideoParseRuler';
import { hilog } from '@kit.PerformanceAnalysisKit';

const HOST_PENDING_MSG: string = '加固爬虫组件未就绪（hostAdmission pending）';

/** 首页推荐拉取策略：默认 / 检测（已有视频即短路）/ 跳过（推荐区已由豆瓣覆盖） */
export enum HomeRecommendMode {
  DEFAULT = 0,
  DETECT = 1,
  SKIP = 2
}

/** 工具型规则（如磁力搜索）暴露的规则内站点/筛选状态选项 */
export interface RuleSite {
  label: string;
  key: string;
  value: string;
}

/** 规则站点清单/结果短时缓存条目（ArkTS 不允许对象字面量作为类型声明） */
class RuleSiteCacheEntry {
  at: number;
  sites: RuleSite[];
  constructor(at: number, sites: RuleSite[]) { this.at = at; this.sites = sites; }
}

class RuleSiteItemsCacheEntry {
  at: number;
  items: VodItem[];
  constructor(at: number, items: VodItem[]) { this.at = at; this.items = items; }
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
      const filterCategories: boolean = getApiConfig().isFilterNonVideoCategories();
      const sourceTitle: string = bean.name || '';
      if (bean.type === 0 && !isJsSource) {
        result = parseXmlHome(content, filterCategories, sourceTitle);
      } else {
        result = parseJsonHome(content, filterCategories, sourceTitle);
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

  static async getDetailContent(sourceKey: string, ids: string[], timeoutMs: number = 0,
    forceRefresh: boolean = false): Promise<VodInfo | null> {
    const config = getApiConfig();
    return await config.withSpider(sourceKey, async (): Promise<VodInfo | null> => {
    const spider = config.getSpider(sourceKey);
    const bean = config.getSource(sourceKey);
    if (!bean) throw new Error('源不存在');
    // 海阔规则详情可能要现场握手/boot（如咕噜咕噜单次 8~15s），默认 12s 会稳定判超时；
    // 其它源保持 12s 上限，避免死站长时间白屏。
    const detailTimeoutMs: number = timeoutMs > 0 ? timeoutMs : (sourceKey.startsWith('hiker:') ? 20000 : 12000);
    timeoutMs = detailTimeoutMs;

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
      if (forceRefresh) {
        // 票根失效时跳过 90s 详情缓存，强制重拉以换取新鲜选集 token
        await DataCache.clearPrefix(DataCache.keyPrefix(sourceKey, 'detail'));
        content = await fetchDetailOnce(spider, timeoutMs);
      } else {
        content = await DataCache.get(detailKey, detailTier);
      }
      if (!forceRefresh && content.length === 0) {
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
      hilog.warn(0x0001, 'SourceViewModel', 'detail empty source=%{public}s id=%{public}s ms=%{public}d',
        sourceKey, ids.join(',').substring(0, 120), Date.now() - t0);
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
    if (info === null) {
      hilog.warn(0x0001, 'SourceViewModel', 'detail parse null source=%{public}s id=%{public}s ms=%{public}d len=%{public}d head=%{public}s',
        sourceKey, ids.join(',').substring(0, 120), Date.now() - t0, content.length,
        content.substring(0, Math.min(320, content.length)).replace('\n', ' '));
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
    // 搜索原始 content 90s 短 TTL 缓存（单飞去重）：重复搜索/回退重搜秒开，
    // 空结果与 hostAdmission 占位不落盘，避免源恢复后被旧空结果挡住。
    const searchKey: string = DataCache.buildKey(sourceKey, 'search',
      keyword + '|' + (quick ? '1' : '0') + '|' + String(page ?? 1));
    const searchTier: number = DataCache.tierFor('search', 1, false);
    const fetchSearch = async (): Promise<string> => {
      const c: string = await spider.searchContent(keyword, quick, page);
      const trimmed: string = c.trim();
      if (trimmed.length === 0 || isHostPendingContent(c)
        || /"list"\s*:\s*\[\s*\]/.test(trimmed) || /<list>\s*<\/list>/.test(trimmed)) {
        throw new Error('__empty_search__');
      }
      return c;
    };
    try {
      content = await DataCache.getOrFetch(searchKey, searchTier, fetchSearch);
    } catch (e) {
      if (String(e).indexOf('__empty_search__') >= 0) {
        content = '';
      } else {
        recordFail(sourceKey, 'search', formatError(e), t0, 0);
        throw new Error(formatError(e));
      }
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
      let finished: boolean = false;
      const finishOnce = (): void => {
        if (finished) return;
        finished = true;
        finishOne();
      };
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
          let started: boolean = false;
          try {
            if (shouldCancel !== undefined && shouldCancel()) break;
            started = true;
            const xml: AbsXml = await SourceViewModel.searchWithTimeout(key, keyword, timeoutMs);
            if (shouldCancel !== undefined && shouldCancel()) break;
            try { onEach(key, xml, ''); } catch (_e) {}
          } catch (e) {
            try { onEach(key, emptyAbsXml(), formatError(e as Object)); } catch (_e) {}
          } finally {
            // clearSpider 必须在同一把 keyed 锁内执行：搜索与规则站点分站加载共用同一个 spider，
            // 锁外 destroy 会打断在途调用，造成「同样关键词有时有结果、有时全空」。
            void config.clearSpiderSafely(key);
            slots.release(weight);
          }
          if (started) finishOnce();
        }
      } catch (e) {
        hilog.warn(0x0001, 'SourceViewModel', 'multiSearchStream worker error %{public}s',
          formatError(e as Object).substring(0, 160));
      } finally {
        finishOnce();
      }
    };
    const workers: number = Math.min(concurrency, total);
    for (let i: number = 0; i < workers; i++) {
      void worker().catch((e: Object): void => {
        hilog.warn(0x0001, 'SourceViewModel', 'multiSearchStream worker escaped %{public}s',
          formatError(e).substring(0, 160));
      });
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
        hilog.warn(0x0001, 'SourceViewModel', 'searchWithTimeout key=%{public}s kw=%{public}s timeout=%{public}dms',
          sourceKey, keyword.substring(0, 40), timeoutMs);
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

  /** 票根失效自动刷新上下文：起播时由详情页登记纯标量，避免持有页面实例 */
  private static ticketRefreshSourceKey: string = '';
  private static ticketRefreshVodId: string = '';
  private static ticketRefreshFlag: string = '';
  private static ticketRefreshEpIndex: number = -1;
  private static ticketRefreshEpName: string = '';
  private static ticketRefreshCooldown: Map<string, number> = new Map<string, number>();
  private static readonly TICKET_REFRESH_COOLDOWN_MS: number = 15000;

  static setTicketRefreshContext(
    sourceKey: string, vodId: string, flag: string, epIndex: number, epName: string
  ): void {
    SourceViewModel.ticketRefreshSourceKey = sourceKey;
    SourceViewModel.ticketRefreshVodId = vodId;
    SourceViewModel.ticketRefreshFlag = flag;
    SourceViewModel.ticketRefreshEpIndex = epIndex;
    SourceViewModel.ticketRefreshEpName = epName;
  }

  /** MINO 等源票根过期或海阔规则播放诊断 toast，均可通过重拉详情换取新 token 救回 */
  private static isTicketExpiredError(msg: string): boolean {
    return /票根已失效|票根失效|4805[:：]|播放解析失败\s*\[诊断/i.test(msg);
  }

  /** 强制重拉详情并按原线路/集数定位新鲜选集 URL；失败或 token 未变化时返回空串 */
  private static async refreshTicketEpisodeUrl(
    sourceKey: string, flag: string, staleUrl: string
  ): Promise<string> {
    if (SourceViewModel.ticketRefreshSourceKey !== sourceKey ||
        SourceViewModel.ticketRefreshVodId.length === 0 ||
        SourceViewModel.ticketRefreshFlag !== flag) {
      hilog.info(0x0001, 'SourceViewModel', 'ticket refresh skip: context mismatch %{public}s', sourceKey);
      return '';
    }
    const now: number = Date.now();
    // 海阔 @lazyRule 选集 URL 差异在尾部 token，不能用前缀做冷却键（会导致所有选集共享冷却）
    const tail: string = staleUrl.substring(Math.max(0, staleUrl.length - 120));
    const cooldownKey: string = sourceKey + '|' + flag + '|' + staleUrl.length + '|' + tail;
    const last: number | undefined = SourceViewModel.ticketRefreshCooldown.get(cooldownKey);
    if (last !== undefined && now - last < SourceViewModel.TICKET_REFRESH_COOLDOWN_MS) {
      hilog.info(0x0001, 'SourceViewModel', 'ticket refresh skip: cooldown %{public}s', sourceKey);
      return '';
    }
    SourceViewModel.ticketRefreshCooldown.set(cooldownKey, now);
    if (SourceViewModel.ticketRefreshCooldown.size > 64) {
      SourceViewModel.ticketRefreshCooldown.forEach((_v: number, k: string): void => {
        if (now - _v > SourceViewModel.TICKET_REFRESH_COOLDOWN_MS) {
          SourceViewModel.ticketRefreshCooldown.delete(k);
        }
      });
    }
    try {
      const info: VodInfo | null = await SourceViewModel.getDetailContent(
        sourceKey, [SourceViewModel.ticketRefreshVodId], 12000, true);
      if (info === null) {
        hilog.info(0x0001, 'SourceViewModel', 'ticket refresh skip: detail null %{public}s', sourceKey);
        return '';
      }
      const flags: VodSeriesFlag[] = info.seriesFlags;
      let flagName: string = flag;
      if (flags.length > 0 && !flags.some((f: VodSeriesFlag): boolean => f.name === flagName)) {
        flagName = flags[0].name;
      }
      const series: VodSeries[] | undefined = info.seriesMap.get(flagName);
      if (!series || series.length === 0) {
        hilog.info(0x0001, 'SourceViewModel', 'ticket refresh skip: series empty %{public}s', sourceKey);
        return '';
      }
      // 优先按剧名匹配，其次按原集数下标，最后退回首条与旧 token 不同的选集
      let picked: VodSeries | undefined = undefined;
      if (SourceViewModel.ticketRefreshEpName.length > 0) {
        picked = series.find((s: VodSeries): boolean =>
          s.name === SourceViewModel.ticketRefreshEpName && s.url.length > 0 && s.url !== staleUrl);
      }
      if (!picked && SourceViewModel.ticketRefreshEpIndex >= 0 &&
          SourceViewModel.ticketRefreshEpIndex < series.length) {
        const at: VodSeries = series[SourceViewModel.ticketRefreshEpIndex];
        if (at.url.length > 0 && at.url !== staleUrl) picked = at;
      }
      if (!picked) {
        picked = series.find((s: VodSeries): boolean => s.url.length > 0 && s.url !== staleUrl);
      }
      const freshUrl: string = picked ? picked.url : '';
      hilog.info(0x0001, 'SourceViewModel', 'ticket refresh %{public}s flag=%{public}s changed=%{public}s',
        sourceKey, flagName, String(freshUrl.length > 0));
      return freshUrl;
    } catch (e) {
      hilog.warn(0x0001, 'SourceViewModel', 'ticket refresh failed %{public}s err=%{public}s',
        sourceKey, formatError(e).substring(0, 120));
      return '';
    }
  }

  static async getPlayContent(
    sourceKey: string,
    flag: string,
    id: string
  ): Promise<PlayInfo | null> {
    let timer: number = -1;
    const raceOnce = (epId: string): Promise<PlayInfo | null> => {
      if (timer !== -1) { clearTimeout(timer); timer = -1; }
      const timeoutTask: Promise<PlayInfo | null> = new Promise<PlayInfo | null>((_resolve, reject): void => {
        timer = setTimeout((): void => {
          reject(new Error('解析播放地址超时，请重试或切换线路'));
        }, 22000);
      });
      return Promise.race([SourceViewModel.getPlayContentRaw(sourceKey, flag, epId), timeoutTask]);
    };
    try {
      try {
        return await raceOnce(id);
      } catch (e) {
        const msg: string = formatError(e);
        const bean = getApiConfig().getSource(sourceKey);
        if (!bean || !isHikerApi(bean.api) || !SourceViewModel.isTicketExpiredError(msg)) {
          throw new Error(msg);
        }
        // 海阔票根过期：清详情缓存重拉，用新鲜选集 URL 自动重试一次
        const freshId: string = await SourceViewModel.refreshTicketEpisodeUrl(sourceKey, flag, id);
        if (freshId.length === 0) throw new Error(msg);
        return await raceOnce(freshId);
      }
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
      // 兜底防线：任何 spider 都不允许把未解析的海阔伪规则 ID 当成播放地址交给 mpv/AVPlayer，
      // 否则播放器会报 Cannot open file '@lazyRule=...'，用户只看到「无法播放」而看不到真实原因。
      if (info !== null && info.url.length > 0 && isHikerRulePlayId(info.url)) {
        throw new Error('播放规则未解析出直链（' + sourceKey + '），请重试或切换线路');
      }
      // 统一解析兜底：源明确标记 parse=1 / jx=1 时必须走解析接口。
      // JsSpider / PythonSpider / T4Spider 自己会解析，但猫源（CatVodNodeSpider）、JVM/jar 源、
      // CSP / T2 / XBPQ / Guard 都只把 parse/jx 透传上来，播放页又只用 url+header，
      // 结果就是把 VIP 落地页直接喂给播放器。这里按 TVBox 原版口径统一补齐解析。
      if (info !== null && !info.copy && info.url.length > 0 && (info.parse === 1 || info.jx === 1)) {
        const resolved: SniffResult | null = await SourceViewModel.resolveByParseApi(info.url, info.header);
        if (resolved !== null) {
          info.url = resolved.url;
          info.header = resolved.headers;
          info.parse = 0;
          info.jx = 0;
        }
      }
      // 统一播放地址规范化：部分源（如「快映|4K / 夸克原画」）返回 base64 JSON 网盘令牌而非直链，
      // 必须在离开 spider 层前换成真实 HTTP(S) 直链，否则 mpv 会把它当本地文件名报 Filename too long；
      // 同样拦截超过 MAX_PLAYBACK_URL_LEN 的伪直链，避免 AVPlayer / 本地代理 / 投屏被污染。
      if (info !== null && info.url.length > 0 && !info.copy && isUnsafePlaybackUrl(info.url)) {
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

  /**
   * 源标记 parse=1 / jx=1 时统一走解析接口（默认解析或自动解析）。
   * 未解析出直链返回 null，调用方保留原地址交给播放器再试一次。
   */
  private static async resolveByParseApi(url: string, headers: Map<string, string>): Promise<SniffResult | null> {
    if (decodePlaybackToken(url) !== null) { return null; }
    const config = getApiConfig();
    const defaultParse = config.getDefaultParse();
    const isAuto: boolean = !!defaultParse && defaultParse.type === -1;
    const parseUrl: string = defaultParse ? defaultParse.url : '';
    const autoUrls: string[] = [];
    if (isAuto) {
      for (const pb of config.getParseBeanList()) {
        if (pb.type !== -1 && pb.url.length > 0) { autoUrls.push(pb.url); }
      }
    }
    if (parseUrl.length === 0 && !isAuto) { return null; }
    // 外层 getPlayContent 有 22s 竞速上限，spider.playerContent 已经吃掉一部分时间；
    // 解析阶段给 8s 硬预算，超时直接放弃并保留原地址，避免把「解析不出」变成「整体超时」。
    const BUDGET_MS: number = 8000;
    let timer: number = -1;
    const budget: Promise<SniffResult | null> = new Promise<SniffResult | null>((resolve: (v: SniffResult | null) => void): void => {
      timer = setTimeout((): void => { resolve(null); }, BUDGET_MS);
    });
    try {
      const task: Promise<SniffResult> = isAuto
        ? VideoParseRulerManager.resolveVideoUrlAuto(url, autoUrls, headers)
        : VideoParseRulerManager.resolveVideoUrl(url, parseUrl, headers);
      // 预算内没跑完时 task 仍在后台：挂一个处理器，避免 unhandled rejection。
      task.catch((_e: Error): void => {});
      const out: SniffResult | null = await Promise.race([task, budget]);
      if (out !== null && out.url.length > 0 && out.isVideo && out.url !== url) {
        hilog.info(0x0001, 'SourceViewModel', 'parse api resolved len=%{public}d auto=%{public}s',
          out.url.length, String(isAuto));
        return out;
      }
    } catch (e) {
      hilog.warn(0x0001, 'SourceViewModel', 'parse api failed: %{public}s', formatError(e));
    } finally {
      if (timer !== -1) { clearTimeout(timer); }
    }
    return null;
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

  /** 规则站点清单与分站结果短时缓存：避免同关键词重复搜索反复压 JVM */
  private static ruleSitesCache: Map<string, RuleSiteCacheEntry> = new Map();
  private static ruleSiteItemsCache: Map<string, RuleSiteItemsCacheEntry> = new Map();
  private static readonly RULE_SITE_CACHE_TTL_MS: number = 3 * 60 * 1000;

  /** 构造预设规则状态的详情入口 ID：#__state=<key>=<value>（位于 @rule= 之前，避免污染脚本体） */
  private static buildRuleStateEntryId(entryId: string, key: string, value: string): string {
    const pair: string = '#__state=' + key + '=' + encodeURIComponent(value);
    const ri: number = entryId.indexOf('@rule=');
    if (ri > 0) {
      return entryId.substring(0, ri) + pair + '#' + entryId.substring(ri);
    }
    return entryId + pair;
  }

  /** 通用：读取工具型规则的站点/状态清单（宿主 detailContent 输出 __sites） */
  static async getRuleSites(sourceKey: string, entryId: string, keyword: string = ''): Promise<RuleSite[]> {
    const cacheKey: string = sourceKey + '|' + keyword.trim() + '|' + entryId;
    const hit = SourceViewModel.ruleSitesCache.get(cacheKey);
    if (hit !== undefined && Date.now() - hit.at < SourceViewModel.RULE_SITE_CACHE_TTL_MS) {
      return hit.sites;
    }
    const sites: RuleSite[] = await getApiConfig().withSpider(sourceKey, async (): Promise<RuleSite[]> => {
      const spider = getApiConfig().getSpider(sourceKey);
      spider.requestTimeoutMs = 6000;
      spider.requestRetries = 0;
      // 宿主快通道：只抽取 __sites 按钮组，跳过状态按钮探测与多线路展开
      const raw: string = await spider.detailContent([entryId + '#__sitesonly=1']);
      const obj: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const sitesRaw: Object | undefined = obj['__sites'];
      if (!Array.isArray(sitesRaw)) return [];
      const out: RuleSite[] = [];
      for (const s of sitesRaw as Object[]) {
        const o: Record<string, Object> = s as Record<string, Object>;
        const label: string = String(o['label'] ?? '');
        const key: string = String(o['key'] ?? '');
        const value: string = String(o['value'] ?? '');
        if (label.length > 0 && key.length > 0 && value.length > 0) {
          out.push({ label: label, key: key, value: value });
        }
      }
      return out;
    });
    if (sites.length > 0) {
      if (SourceViewModel.ruleSitesCache.size > 16) SourceViewModel.ruleSitesCache.clear();
      SourceViewModel.ruleSitesCache.set(cacheKey, new RuleSiteCacheEntry(Date.now(), sites));
    }
    return sites;
  }

  /** 通用：按指定站点/状态渲染工具型规则内容，返回可直接展示的结果条目 */
  static async getRuleSiteItems(
    sourceKey: string, entryId: string, site: RuleSite, virtualKey: string, keyword: string = ''
  ): Promise<VodItem[]> {
    const stateId: string = SourceViewModel.buildRuleStateEntryId(entryId, site.key, site.value);
    // 必须带关键词：同一 #__state + @rule 入口在不同搜索词下产出不同内容，
    // 否则换词后会命中上一轮的缓存，造成「搜什么结果都一样」。
    const cacheKey: string = sourceKey + '|' + keyword.trim() + '|' + stateId;
    const hit = SourceViewModel.ruleSiteItemsCache.get(cacheKey);
    if (hit !== undefined && Date.now() - hit.at < SourceViewModel.RULE_SITE_CACHE_TTL_MS) {
      return hit.items.map((v: VodItem): VodItem => {
        v.sourceKey = virtualKey;
        return v;
      });
    }
    const items: VodItem[] = await getApiConfig().withSpider(sourceKey, async (): Promise<VodItem[]> => {
      const spider = getApiConfig().getSpider(sourceKey);
      // 单站短超时：同一规则源一次只允许一个 native JVM 调用在途，避免并发触发 JVM SIGSEGV
      spider.requestTimeoutMs = 5000;
      spider.requestRetries = 0;
      const raw: string = await spider.detailContent([stateId]);
      const obj: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const detailErr: Object | undefined = obj['__hiker_error'];
      if (detailErr !== undefined) {
        hilog.warn(0x0001, 'SourceViewModel', 'getRuleSiteItems detail error %{public}s', String(detailErr).substring(0, 200));
      }
      const listRaw: Object | undefined = obj['list'];
      if (!Array.isArray(listRaw) || listRaw.length === 0) return [];
      const vod: Record<string, Object> = listRaw[0] as Record<string, Object>;
      const playUrl: string = String(vod['vod_play_url'] ?? '');
      const out: VodItem[] = [];
      for (const seg of playUrl.split('#')) {
        const sep: number = seg.indexOf('$');
        if (sep <= 0) continue;
        const title: string = seg.substring(0, sep).trim();
        const url: string = seg.substring(sep + 1).trim();
        const ruleBacked: boolean = url.includes('@rule=') || url.includes('@lazyRule=')
          || /^(hiker:\/\/|\.js:|js:|magnet:|thunder:|ed2k:)/i.test(url);
        if (!ruleBacked || title.length === 0) continue;
        out.push({
          id: url, tid: 0, name: title, type: '', pic: '', lang: '', area: '', year: 0,
          state: '', note: '', actor: '', director: '', des: '', sourceKey: virtualKey,
          tag: '', action: '', last: ''
        });
      }
      if (out.length === 0 && playUrl.length > 0) {
        hilog.warn(0x0001, 'SourceViewModel', 'getRuleSiteItems no rule-backed items head=%{public}s',
          playUrl.substring(0, 120).replace('\n', ' '));
      }
      return out;
    });
    if (SourceViewModel.ruleSiteItemsCache.size > 96) SourceViewModel.ruleSiteItemsCache.clear();
    SourceViewModel.ruleSiteItemsCache.set(cacheKey, new RuleSiteItemsCacheEntry(Date.now(), items));
    return items;
  }
}
