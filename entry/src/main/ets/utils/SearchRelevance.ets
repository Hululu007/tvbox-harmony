/**
 * 搜索结果关联度算法（通用，不依赖具体规则或站点）
 *
 * 目标：把「关键词只被埋在长句/广告里」「全站最新列表里恰好带几个字」的弱相关结果挡掉，
 * 同时保留片名命中、带画质/集数/年份后缀的正常影视与磁力文件名结果。
 *
 * 评分维度：
 * 1) 引流/色情广告特征 → 直接判 0；
 * 2) 关键词在清洗后标题中的连续命中与位置（越靠前越像片名）；
 * 3) 关键词占标题长度比重（密度）与标题总长度（长句埋词降权）；
 * 4) 多词关键词按最长主词 + 其余 token 覆盖率折算；
 * 5) 无连续命中时用字符二元组重合度做兜底，避免误杀别名/轻微错字但挡住无关结果。
 *
 * 阈值 MIN_SCORE=52：实测真机「庆余年」搜索中，
 *   - 保留：庆余年14.mp4 / 庆余年(第2季).Joy.of.Life...2160p / 🔍 庆余年（入口由页面单独放行）
 *   - 滤除：(同城美女真实裸聊 yuu22.com)...看着庆余年花样多样... / 全站最新资源列表顺带提及
 */
export const DEFAULT_MIN_SCORE: number = 52;
const MIN_SCORE: number = DEFAULT_MIN_SCORE;
/** 设置页「搜索过滤」偏好键：关联度过滤开关与阈值 */
export const KEY_RELEVANCE_FILTER: string = 'magnet_relevance_filter_enabled';
export const KEY_RELEVANCE_SCORE: string = 'magnet_relevance_min_score';
/** 设置页可选阈值档位（分数越高过滤越严格） */
export const RELEVANCE_SCORE_PRESETS: number[] = [35, 52, 68, 80];

/** 把阈值收敛到 0~100，非法值回退默认值 */
export function clampMinScore(v: number): number {
  if (isNaN(v)) return DEFAULT_MIN_SCORE;
  return Math.max(0, Math.min(100, Math.round(v)));
}
const AD_PATTERN: RegExp = /(同城|约炮|约跑|裸聊|少妇|人妻|诱惑|做爱|无套|啪啪|色情|福利姬|加\s*[Vv微]|加\s*Q|微信公众号|公众号|扫码|优惠券|刷单|代理|推广|全文阅读|免费看|在线看|加群|联系\s*QQ|手机\s*号|\d{6,})/;
const TECH_PATTERN: RegExp = /(\b(1080P|720P|2160P|4K|WEB[\s.-]?DL|WEBRIP|BLURAY|BD|HDR|H\.?264|H\.?265|X265|HEVC|DD[+]?5\.?1|DDP|AC3|AAC|10BIT|REMUX|DV)\b|国语|中字|双语|全集|全\d+集|已完结|完结|无广告|无水印|高清|超清|蓝光|抢先版|枪版)/gi;

/** 全角 ASCII 转半角 + 统一小写 + 去空白 */
function normalize(s: string): string {
  let out: string = '';
  for (let i: number = 0; i < s.length; i++) {
    const code: number = s.charCodeAt(i);
    const ch: string = code >= 0xFF01 && code <= 0xFF5E
      ? String.fromCharCode(code - 0xFEE0) : s.charAt(i);
    out += ch;
  }
  return out.toLowerCase().replace(/\s+/g, ' ').trim();
}

/** 清洗标题：去协议/链接、扩展名、方括号装饰与画质封装标签，保留片名主体 */
function cleanTitle(raw: string): string {
  let s: string = normalize(raw);
  if (s.length === 0) return '';
  s = s.replace(/^(magnet:|thunder:|ed2k:|copy:|https?:\/\/|hiker:\/\/)/, '');
  s = s.replace(/\.(mp4|mkv|avi|mov|rmvb|ts|m2ts|iso|flac|mp3|m4a|rar|zip)(\?|$)/i, '');
  s = s.replace(/[\[\(【\]\)】]/g, ' ');
  s = s.replace(TECH_PATTERN, ' ');
  s = s.replace(/[^a-z0-9\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]+/g, ' ').replace(/\s+/g, ' ').trim();
  return s;
}

/** 字符二元组集合，用于别名/轻微错字的兜底相似度 */
function bigrams(s: string): Set<string> {
  const out: Set<string> = new Set<string>();
  const compact: string = s.replace(/\s+/g, '');
  for (let i: number = 0; i + 1 < compact.length; i++) {
    out.add(compact.substring(i, i + 2));
  }
  if (compact.length === 1) out.add(compact);
  return out;
}

function diceSimilarity(a: Set<string>, b: Set<string>): number {
  if (a.size === 0 || b.size === 0) return 0;
  let hit: number = 0;
  a.forEach((g: string): void => { if (b.has(g)) hit++; });
  return (2.0 * hit) / (a.size + b.size);
}

function longSentencePenalty(rawTitle: string): number {
  const len: number = normalize(rawTitle).length;
  if (len > 80) return 30;
  if (len > 50) return 16;
  if (len > 36) return 6;
  return 0;
}

function densityBonus(density: number): number {
  if (density >= 0.5) return 22;
  if (density >= 0.3) return 14;
  if (density >= 0.18) return 5;
  if (density >= 0.1) return -4;
  return -18;
}

/** 计算标题与关键词的关联度（0~100） */
export function relevanceScore(rawTitle: string, rawKeyword: string): number {
  const kw: string = cleanTitle(rawKeyword);
  const title: string = cleanTitle(rawTitle);
  if (kw.length === 0 || title.length === 0) return 0;

  // 1) 引流/广告类标题直接排除，避免「关键词被塞进长广告句」
  if (AD_PATTERN.test(normalize(rawTitle))) return 0;

  const kwCompact: string = kw.replace(/\s+/g, '');
  const titleCompact: string = title.replace(/\s+/g, '');
  if (titleCompact === kwCompact || titleCompact.startsWith(kwCompact)) {
    // 片名完全命中或带季/集/年份/文件名后缀，最高分
    return 100;
  }

  const kwTokens: string[] = kw.split(' ').filter((t: string): boolean => t.length > 0);
  // 多词关键词：优先按最长主词评分（如「庆余年 4K」命中「庆余年」即视为强相关）
  let mainToken: string = '';
  for (const t of kwTokens) {
    if (t.length > mainToken.length) mainToken = t;
  }
  if (mainToken.length >= 2) {
    const p: number = titleCompact.indexOf(mainToken);
    if (p >= 0) {
      let score: number = 55;
      if (p === 0) score += 25;
      else if (p <= 6) score += 16;
      else if (p <= 12) score += 4;
      else score -= 12;
      score += densityBonus(mainToken.length / Math.max(1, titleCompact.length));
      score -= longSentencePenalty(rawTitle);
      if (kwTokens.length > 1) {
        let extra: number = 0;
        for (const t of kwTokens) {
          if (t !== mainToken && titleCompact.indexOf(t) >= 0) extra++;
        }
        score += extra * 8 - (kwTokens.length - 1 - extra) * 4;
      }
      if (/(www\.|\.com|\.cn|\.top|\.xyz|https?:\/\/)/i.test(normalize(rawTitle))) score -= 16;
      return Math.max(0, Math.min(100, Math.round(score)));
    }
  }

  // 2) 多词关键词按 token 覆盖率折算（不含主词连续命中）
  let hitTokens: number = 0;
  let firstPos: number = -1;
  for (const t of kwTokens) {
    const p: number = title.indexOf(t);
    if (p >= 0) {
      hitTokens++;
      if (firstPos < 0 || p < firstPos) firstPos = p;
    }
  }
  const tokenRatio: number = hitTokens / Math.max(1, kwTokens.length);
  if (tokenRatio >= 0.5) {
    let score: number = 55 * tokenRatio;
    if (firstPos === 0) score += 25;
    else if (firstPos <= 6) score += 16;
    else if (firstPos <= 16) score += 7;
    else score -= 8;
    score += densityBonus(kwCompact.length / Math.max(1, titleCompact.length));
    score -= longSentencePenalty(rawTitle);
    return Math.max(0, Math.min(100, Math.round(score)));
  }

  // 3) 无连续命中：用二元组重合度兜底，阈值较高，避免误放无关条目
  const sim: number = diceSimilarity(bigrams(kwCompact), bigrams(titleCompact));
  return sim >= 0.62 ? Math.round(40 + sim * 30) : 0;
}

/** 是否展示该搜索结果（默认阈值；传入 minScore 时按用户设置阈值） */
export function isRelevantResult(rawTitle: string, rawKeyword: string,
  minScore: number = MIN_SCORE): boolean {
  return relevanceScore(rawTitle, rawKeyword) >= clampMinScore(minScore);
}

/** 按设置页开关与阈值过滤：关闭时全部保留 */
export function isRelevantWithConfig(rawTitle: string, rawKeyword: string,
  enabled: boolean, minScore: number): boolean {
  if (!enabled) return true;
  return isRelevantResult(rawTitle, rawKeyword, minScore);
}
