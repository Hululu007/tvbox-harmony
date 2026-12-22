/**
 * 播放器轨道选项：统一系统 AVPlayer 与 mpv 的音轨/字幕展示模型。
 */
export interface PlayerTrackOption {
  /** 轨道唯一标识：AVPlayer 用 track index，mpv 用 aid/sid */
  id: string;
  /** audio / subtitle */
  type: string;
  /** 展示文案 */
  label: string;
  /** 语言标记（可能为空） */
  lang: string;
  /** 是否当前选中 */
  selected: boolean;
  /** 是否外挂轨道（区别于影片内嵌轨道） */
  external: boolean;
}

/**
 * 统一语言代码 -> 中文显示名。两个播放器共用，保证同一片源轨道名称一致。
 * 未收录的代码原样返回（大写化仅用于已知缩写，未知保留原文）。
 */
function langDisplayName(code: string): string {
  const c: string = code.trim().toLowerCase();
  if (c.length === 0) return '';
  switch (c) {
    case 'chi': case 'zho': case 'zh': case 'zh-cn': case 'zh-hans': case 'cmn': return '中文';
    case 'cnt': return '普通话';
    case 'yue': case 'zh-hk': case 'zh-tw': return '粤语';
    case 'eng': case 'en': case 'en-us': case 'en-gb': return '英语';
    case 'jpn': case 'ja': return '日语';
    case 'kor': case 'ko': return '韩语';
    case 'fre': case 'fra': case 'fr': return '法语';
    case 'ger': case 'deu': case 'de': return '德语';
    case 'spa': case 'es': return '西班牙语';
    case 'por': case 'pt': return '葡萄牙语';
    case 'rus': case 'ru': return '俄语';
    case 'ita': case 'it': return '意大利语';
    case 'tha': case 'th': return '泰语';
    case 'vie': case 'vi': return '越南语';
    case 'ind': case 'id': return '印尼语';
    case 'may': case 'ms': return '马来语';
    default: return code.trim();
  }
}

interface LangReplace {
  pattern: RegExp;
  name: string;
}

/** 常见英文语言名称 -> 中文，用于归一系统 AVPlayer 返回的英文 track_name */
const EN_LANG_REPLACES: LangReplace[] = [
  { pattern: /traditional\s+chinese|chinese\s*\(\s*traditional\s*\)|zh[-_]?tw|zh[-_]?hk/gi, name: '繁体中文' },
  { pattern: /simplified\s+chinese|chinese\s*\(\s*simplified\s*\)|zh[-_]?cn|zh[-_]?hans/gi, name: '简体中文' },
  { pattern: /\bcantonese\b|\byue\b/gi, name: '粤语' },
  { pattern: /\bmandarin\b|\bcnt\b/gi, name: '普通话' },
  { pattern: /\bchinese\b|\bchi\b|\bzho\b/gi, name: '中文' },
  { pattern: /\benglish\b|\beng\b/gi, name: '英语' },
  { pattern: /\bjapanese\b|\bjpn\b/gi, name: '日语' },
  { pattern: /\bkorean\b|\bkor\b/gi, name: '韩语' },
  { pattern: /\bfrench\b|\bfre\b|\bfra\b/gi, name: '法语' },
  { pattern: /\bgerman\b|\bger\b|\bdeu\b/gi, name: '德语' },
  { pattern: /\bspanish\b|\bspa\b/gi, name: '西班牙语' },
  { pattern: /\bportuguese\b|\bpor\b/gi, name: '葡萄牙语' },
  { pattern: /\brussian\b|\brus\b/gi, name: '俄语' },
  { pattern: /\bitalian\b|\bita\b/gi, name: '意大利语' },
  { pattern: /\bthai\b|\btha\b/gi, name: '泰语' },
  { pattern: /\bvietnamese\b|\bvie\b/gi, name: '越南语' },
  { pattern: /\bindonesian\b|\bind\b/gi, name: '印尼语' },
  { pattern: /\bmalay\b|\bmay\b/gi, name: '马来语' }
];

function containsChinese(s: string): boolean {
  return /[\u4e00-\u9fff]/.test(s);
}

/** 英文语言词归一化成中文，保留其余描述（如 English (AC3 5.1) -> 英语 (AC3 5.1)） */
function normalizeTrackTitle(title: string): string {
  let out: string = title.trim();
  if (out.length === 0 || containsChinese(out)) return out;
  for (const r of EN_LANG_REPLACES) {
    out = out.replace(r.pattern, r.name);
  }
  return out;
}

/**
 * 统一轨道展示名：中文优先，保证 mpv 与系统 AVPlayer 显示风格一致。
 * 1) 轨道标题中的英文语言名归一化为中文；已是中文标题则保留细节
 * 2) 标题无中文时回退语言代码对应的中文名
 * 3) 再回退编码，最后回退「音轨 N / 字幕 N」
 */
export function buildTrackLabel(title: string, lang: string, codec: string, index: string, isAudio: boolean): string {
  const normalized: string = normalizeTrackTitle(title);
  if (normalized.length > 0 && containsChinese(normalized)) return normalized;
  const langName: string = langDisplayName(lang);
  if (langName.length > 0 && containsChinese(langName)) return langName;
  if (normalized.length > 0) return normalized;
  const c: string = codec.trim();
  if (c.length > 0) return c;
  return (isAudio ? '音轨 ' : '字幕 ') + index;
}
