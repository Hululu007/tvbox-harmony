/**
 * 详情页豆瓣评分：先按片名（+年份）精确搜索豆瓣 subject id，再从豆瓣移动端数据接口取评分。
 * 任一步失败或片名不精确匹配都不显示，避免误报别的影片评分。
 */
import { httpGet } from './HttpUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'DoubanRating';

interface SuggestItem {
  title: string;
  year: string;
  id: string;
  type: string;
}

interface RatingValue {
  value: number;
}

interface MovieDetail {
  title: string;
  year: string;
  rating: RatingValue;
}

function headers(): Map<string, string> {
  const h: Map<string, string> = new Map();
  h.set('User-Agent', 'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36');
  h.set('Referer', 'https://m.douban.com/');
  return h;
}

function normalize(text: string): string {
  return text.trim().replace(/\s+/g, ' ').toLowerCase();
}

export class DoubanRating {
  private static cache: Map<string, string> = new Map<string, string>();
  private static inflight: Map<string, Promise<string>> = new Map<string, Promise<string>>();

  static async getRating(title: string, year: number): Promise<string> {
    const cleanTitle: string = normalize(title);
    if (cleanTitle.length === 0) { return ''; }
    const yearText: string = year > 0 ? String(year) : '';
    const key: string = cleanTitle + '|' + yearText;
    const cached: string | undefined = DoubanRating.cache.get(key);
    if (cached !== undefined) { return cached; }
    const running: Promise<string> | undefined = DoubanRating.inflight.get(key);
    if (running !== undefined) { return await running; }

    const task: Promise<string> = DoubanRating.fetchRating(cleanTitle, yearText, key);
    DoubanRating.inflight.set(key, task);
    try {
      const rate: string = await task;
      // 容量上限：超过 200 部影片就淘汰最早的，避免浏览越多占用越大
    const MAX: number = 200;
    if (DoubanRating.cache.size >= MAX) {
      const first: string | undefined = DoubanRating.cache.keys().next().value;
      if (first !== undefined) DoubanRating.cache.delete(first);
    }
    DoubanRating.cache.set(key, rate);
      return rate;
    } finally {
      DoubanRating.inflight.delete(key);
    }
  }

  private static async fetchRating(title: string, yearText: string, key: string): Promise<string> {
    try {
      const suggestUrl: string = 'https://movie.douban.com/j/subject_suggest?q=' + encodeURIComponent(title);
      const suggestBody: string = await httpGet(suggestUrl, headers(), 8000, 1);
      const list: Object = JSON.parse(suggestBody) as Object;
      if (!Array.isArray(list)) { return ''; }
      let subjectId: string = '';
      for (const raw of list as Object[]) {
        const item: SuggestItem = raw as SuggestItem;
        const itemTitle: string = normalize(item.title ?? '');
        if (itemTitle !== title) { continue; }
        if (yearText.length > 0 && (item.year ?? '') !== yearText) { continue; }
        subjectId = item.id ?? '';
        break;
      }
      if (subjectId.length === 0) {
        hilog.info(DOMAIN, TAG, 'no exact subject for %{public}s', key);
        return '';
      }
      const detailUrl: string = 'https://m.douban.com/rexxar/api/v2/movie/' + subjectId;
      const detailBody: string = await httpGet(detailUrl, headers(), 8000, 1);
      const detail: MovieDetail = JSON.parse(detailBody) as MovieDetail;
      const value: number = detail && detail.rating ? detail.rating.value : 0;
      if (value <= 0) { return ''; }
      const rate: string = value.toFixed(1);
      hilog.info(DOMAIN, TAG, 'rating %{public}s = %{public}s', key, rate);
      return rate;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'fetch failed %{public}s: %{public}s', key, JSON.stringify(e) ?? '');
      return '';
    }
  }
}
