/**
 * 搜索结果封面补全：复用「联网获取扩展信息」(RichMediaMeta) 按结果关键词补封面。
 *
 * 设计约束：
 * - 严格受设置页 metaFetchEnabled 控制，关闭时不发起任何网络请求；
 * - 完全异步/后补，不阻塞搜索结果与来源栏渲染；
 * - 按 generation 作废，退页或重新搜索后旧回调一律丢弃；
 * - 限流（最多 12 个不同候选、2 并发），命中 RichMediaMeta 7 天落盘缓存与失败冷却。
 */
import { VodItem } from '../model/Movie';
import { fetchRichMediaMeta, KEY_META_FETCH, RichMediaMeta } from './RichMediaMeta';
import { PreferencesUtil } from './PreferencesUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';

const MAX_CANDIDATES: number = 12;
const CONCURRENCY: number = 2;

/** 从结果标题提取查封面的片名关键词；链接/磁力/口令类条目返回空串 */
export function extractCoverQuery(rawName: string): string {
  let s: string = (rawName || '').trim();
  if (s.length === 0) return '';
  if (/^(magnet:|thunder:|ed2k:|http:\/\/|https:\/\/|hiker:\/\/|copy:\/\/)/i.test(s)) return '';
  s = s.replace(/\.(mp4|mkv|avi|mov|rmvb|ts|m2ts|iso|flac|mp3|m4a|rar|zip)$/i, '');
  s = s.replace(/[\[\(【][^\]\)】]{0,24}[\]\)】]/g, ' ');
  s = s.replace(/\s*(1080P|720P|2160P|4K|蓝光|BD|HDR|国语|中字|全集)\s*$/i, '');
  s = s.replace(/\s+/g, ' ').trim();
  if (s.length > 40) s = s.substring(0, 40).trim();
  return s;
}

function posterOf(meta: RichMediaMeta | null): string {
  if (meta === null) return '';
  if (meta.poster.length > 0) return meta.poster;
  return meta.backdrop;
}

/**
 * 异步补全封面；每查到一个有效封面立即回调 onBatch(gen, titleToPoster)。
 * 回调中的 gen 与当前搜索 generation 不一致时必须忽略。
 */
export async function enrichSearchCovers(
  gen: number,
  items: VodItem[],
  keyword: string,
  isCurrent: (gen: number) => boolean,
  onBatch: (gen: number, titleToPoster: Map<string, string>) => void
): Promise<void> {
  if (items.length === 0) return;
  try {
    const enabled: boolean = await PreferencesUtil.getBool(KEY_META_FETCH, false);
    if (!enabled || !isCurrent(gen)) return;
  } catch (_e) {
    return;
  }

  const kw: string = keyword.trim();
  const candidates: string[] = [];
  const titleYear: Map<string, number> = new Map<string, number>();
  const seen: Set<string> = new Set<string>();
  const add = (s: string, year: number): void => {
    if (s.length < 2 || seen.has(s)) return;
    seen.add(s);
    candidates.push(s);
    if (year >= 1900 && year <= 2100) titleYear.set(s, year);
  };
  // 优先取真正带片名的结果；标题与关键词相关的排前面
  const named: string[] = [];
  const others: string[] = [];
  for (const v of items) {
    if (v.pic.length > 0) continue;
    const clean: string = extractCoverQuery(v.name);
    if (clean.length === 0) continue;
    const lower: string = clean.toLowerCase();
    const year: number = v.year;
    if (kw.length > 0 && (lower.indexOf(kw.toLowerCase()) >= 0 || kw.toLowerCase().indexOf(lower) >= 0)) {
      named.push(clean);
    } else {
      others.push(clean);
    }
    if (year >= 1900 && year <= 2100) titleYear.set(clean, year);
  }
  for (const s of named) { add(s, titleYear.get(s) ?? 0); if (candidates.length >= MAX_CANDIDATES) break; }
  for (const s of others) { add(s, titleYear.get(s) ?? 0); if (candidates.length >= MAX_CANDIDATES) break; }
  // 结果标题全是文件名/口令时，直接用搜索关键词兜底一张封面
  if (kw.length > 0) add(kw, 0);
  if (candidates.length === 0) return;
  hilog.info(0x0001, 'SearchCoverEnricher', 'enabled gen=%{public}d candidates=%{public}d',
    gen, candidates.length);

  const found: Map<string, string> = new Map<string, string>();
  let cursor: number = 0;
  const runners: Promise<void>[] = [];
  const count: number = Math.min(CONCURRENCY, candidates.length);
  for (let i: number = 0; i < count; i++) {
    runners.push((async (): Promise<void> => {
      while (true) {
        if (!isCurrent(gen)) return;
        const idx: number = cursor++;
        if (idx >= candidates.length) return;
        const title: string = candidates[idx];
        try {
          const meta: RichMediaMeta | null = await fetchRichMediaMeta(title, titleYear.get(title) ?? 0, '');
          const pic: string = posterOf(meta);
          if (pic.length > 0) {
            hilog.info(0x0001, 'SearchCoverEnricher', 'cover hit title=%{public}s',
              title.substring(0, 40));
            found.set(title, pic);
            onBatch(gen, new Map<string, string>(found));
          }
        } catch (_e) {
          // 单个片名查询失败不影响其余结果封面
        }
      }
    })());
  }
  await Promise.all(runners);
  if (!isCurrent(gen) || found.size === 0) return;
  // 兜底：结果标题各自查不到时，用关键词封面回填无封面条目
  const fallback: string = found.get(kw) ?? '';
  if (fallback.length > 0) {
    onBatch(gen, new Map<string, string>(found));
  }
}
