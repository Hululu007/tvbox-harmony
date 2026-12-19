/**
 * GuardRuleStore —— 外部规则文件的管理：解析、校验、落盘、导出、装载
 *
 * 目的：把「每个站点的解析规则」从代码里挪到文件里。
 * 以后站点改版/换域名/新增源，只要更新规则文件，APP 重开即生效，不用重新打包。
 *
 * 规则三层（优先级从低到高，后者可覆盖前者）：
 *   1) GuardRulesData.ets 的 GUARD_RULES_JSON —— 编译期内置
 *   2) filesDir/guard_runtime_rules.json     —— 运行时探测自动生成
 *   3) 本文件管理的外部规则文件             —— 用户导入 / 公共目录
 *
 * ── 规则文件格式 ─────────────────────────────────────────────
 * 推荐用带信封的写法（便于携带版本与说明）：
 *
 *   {
 *     "version": 1,
 *     "name": "我的 Guard 规则",
 *     "updatedAt": "2026-12-08",
 *     "rules": [ { ...GuardRule... }, ... ]
 *   }
 *
 * 也兼容裸数组（和 guard_runtime_rules.json 一样的形态）：
 *
 *   [ { ...GuardRule... }, ... ]
 *
 * 单条规则的最小可用形态（css 模式，站点首页 + 分类列表）：
 *
 *   {
 *     "key": "花卷",
 *     "api": "csp_AiNewHuaJuanGuard",
 *     "site": "https://www.hjzhencai.top",
 *     "altDomains": ["https://备用域名.top"],
 *     "mode": "css",
 *     "home":    { "url": "/", "catItem": ".navbar-item a[href*=/id/]",
 *                  "catId": {"sel":"","attr":"href","pattern":"/id/(\\d+)","group":1},
 *                  "catName": {"sel":"","attr":"title","pattern":"","group":1},
 *                  "item": ".module-poster-item",
 *                  "id":   {"sel":"","attr":"href","pattern":"/id/(\\d+)","group":1},
 *                  "name": {"sel":".module-poster-item-title","attr":"","pattern":"","group":1},
 *                  "pic":  {"sel":"img","attr":"data-original|data-src|src","pattern":"","group":1},
 *                  "remarks": {"sel":".module-item-note","attr":"","pattern":"","group":1} },
 *     "category": { "url": "/index.php/vod/show/id/{id}/page/{pg}.html", ...同上... },
 *     "search":   { "url": "/index.php/vod/search.html?wd={wd}&page={pg}", ... },
 *     "detail":   { "url": "/index.php/vod/detail/id/{id}.html",
 *                   "name": {...}, "pic": {...}, "desc": {...}, "remarks": {...} },
 *     "play":     { "fromItem": ".down-src", "urlItem": ".down-card",
 *                   "urlName": {"sel":".down-card-name",...}, "urlHref": {...} }
 *   }
 *
 * 字段说明见 GuardRule.ets 的 GuardField / GuardListRule 注释。
 * URL 模板占位符：{id} {pg} {wd} {cateId} {catePg}
 * 选择器多候选用 `||` 分隔；属性多候选用 `|` 分隔。
 * ────────────────────────────────────────────────────────────
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import { GuardRule } from './GuardRule';
import { registerUserRules } from './GuardRuleSpider';

/** 规则文件版本号（格式变更时递增，加载时用于兼容判断） */
export const GUARD_RULE_FILE_VERSION: number = 1;

/** 外部规则文件名（落在 filesDir 下） */
const USER_RULE_FILE: string = 'guard_rules.json';
/** 外部规则目录名（落在 filesDir 下，可放多个 *.json，按文件名顺序合并） */
const USER_RULE_DIR: string = 'guard_rules';

const MAX_ERRORS: number = 20;

/** 加载/保存结果 */
export interface GuardRuleStoreResult {
  ok: boolean;
  /** 实际生效的规则条数 */
  count: number;
  /** 生效来源（文件名，空表示没有外部规则） */
  source: string;
  /** 被跳过的无效规则条数 */
  skipped: number;
  /** 错误说明（最多 MAX_ERRORS 条） */
  errors: string[];
}

/** 规则信封（带元信息时可读性更好） */
interface RuleEnvelope {
  version?: number;
  name?: string;
  updatedAt?: string;
  rules?: Object[];
}

/** 解析结果 */
interface ParseOutcome {
  rules: Object[];
  errors: string[];
}

function errText(e: Object): string {
  return e instanceof Error ? (e as Error).message : String(e);
}

/** 读文本文件全文；不存在或失败返回空串 */
function readText(path: string): string {
  try {
    if (!fs.accessSync(path)) return '';
    const st = fs.statSync(path);
    if (!st || st.size <= 0) return '';
    const buf = new ArrayBuffer(st.size);
    const f = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      fs.readSync(f.fd, buf);
    } finally {
      fs.closeSync(f);
    }
    return new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf));
  } catch (_e) {
    return '';
  }
}

function writeText(path: string, text: string): boolean {
  try {
    // 原子写：先写 .tmp 再 rename，避免进程被杀留下半截 JSON 让用户规则全丢
    const tmp: string = path + '.tmp';
    const f = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
    } finally {
      fs.closeSync(f);
    }
    fs.renameSync(tmp, path);
    return true;
  } catch (_e) {
    return false;
  }
}

function ensureDir(dir: string): void {
  try {
    if (!fs.accessSync(dir)) fs.mkdirSync(dir);
  } catch (_e) {
    // 已存在
  }
}

/** 文件是否可当规则文件（按后缀过滤） */
function isJsonName(name: string): boolean {
  return name.length > 5 && name.substring(name.length - 5).toLowerCase() === '.json';
}

/** 校验单条规则，返回问题列表（空 = 通过） */
export function validateGuardRule(o: Object): string[] {
  const problems: string[] = [];
  const r = o as GuardRule;
  if (!r || typeof r !== 'object') return ['不是对象'];
  const key: string = r.key as string;
  const api: string = r.api as string;
  const site: string = r.site as string;
  if (!key || key.length === 0) problems.push('缺 key');
  if (!api || api.length === 0) problems.push('缺 api');
  if (!site || site.length < 6) problems.push('缺 site');
  const mode: string = r.mode ? (r.mode as string) : 'css';
  if (mode !== 'css' && mode !== 'json') problems.push('mode 只能是 css 或 json');
  const hasHome: boolean = !!r.home;
  const hasCat: boolean = !!r.category;
  const hasSearch: boolean = !!r.search;
  const hasDetail: boolean = !!r.detail;
  if (!hasHome && !hasCat && !hasSearch && !hasDetail) {
    problems.push('home/category/search/detail 至少要有其一');
  }
  if (mode === 'css') {
    // css 模式下 site 必须是 http(s) 绝对地址，否则拼不出请求
    if (site && !(site.startsWith('http://') || site.startsWith('https://'))) {
      problems.push('css 模式 site 必须以 http(s):// 开头');
    }
  }
  if (hasHome) {
    const home = r.home;
    if (!home.item || home.item.length === 0) problems.push('home.item 为空');
  }
  if (hasCat) {
    const cat = r.category;
    if (!cat.url || cat.url.length === 0) problems.push('category.url 为空');
    if (!cat.item || cat.item.length === 0) problems.push('category.item 为空');
  }
  if (hasSearch) {
    const s = r.search;
    if (!s.url || s.url.length === 0) problems.push('search.url 为空');
  }
  if (hasDetail) {
    const d = r.detail;
    if (!d.url || d.url.length === 0) problems.push('detail.url 为空');
  }
  return problems;
}

/** 解析一段规则文本：兼容信封与裸数组，逐条校验后返回可用规则 */
export function parseGuardRuleFile(raw: string): ParseOutcome {
  const out: ParseOutcome = { rules: [], errors: [] };
  const text: string = raw ? raw.trim() : '';
  if (text.length === 0) {
    out.errors.push('内容为空');
    return out;
  }
  let parsed: Object | null = null;
  try {
    parsed = JSON.parse(text) as Object;
  } catch (e) {
    out.errors.push('JSON 解析失败：' + errText(e));
    return out;
  }
  let arr: Object[] = [];
  if (Array.isArray(parsed)) {
    arr = parsed as Object[];
  } else {
    const env = parsed as RuleEnvelope;
    if (env.rules && Array.isArray(env.rules)) {
      arr = env.rules;
    } else {
      out.errors.push('既不是规则数组，也没有 rules 字段');
      return out;
    }
    const v: number = env.version ? env.version : GUARD_RULE_FILE_VERSION;
    if (v > GUARD_RULE_FILE_VERSION) {
      out.errors.push('规则文件版本 ' + v + ' 高于当前支持的 ' + GUARD_RULE_FILE_VERSION + '，可能有字段未识别');
    }
  }
  for (let i = 0; i < arr.length; i++) {
    const one: Object = arr[i];
    const problems: string[] = validateGuardRule(one);
    if (problems.length > 0) {
      if (out.errors.length < MAX_ERRORS) {
        const r = one as GuardRule;
        const k: string = (r && r.key) ? (r.key as string) : ('#' + i);
        out.errors.push(k + '：' + problems.join('、'));
      }
      continue;
    }
    out.rules.push(one);
  }
  if (out.rules.length === 0 && out.errors.length === 0) out.errors.push('没有任何可用规则');
  return out;
}

/** 把多条规则序列化成信封文本 */
export function serializeRuleFile(rules: Object[], name: string): string {
  let head: string = '{\n  "version": ' + GUARD_RULE_FILE_VERSION + ',\n';
  head += '  "name": ' + JSON.stringify(name) + ',\n';
  head += '  "updatedAt": ' + JSON.stringify(new Date().toISOString().substring(0, 10)) + ',\n';
  head += '  "rules": ' + JSON.stringify(rules, null, 2) + '\n}\n';
  return head;
}

/**
 * 读取 picker 返回的 uri 内容（用于「导入规则文件」）。
 * 失败返回空串，由调用方给出提示。
 */
export function readRuleTextFromUri(uri: string): string {
  if (!uri || uri.length === 0) return '';
  try {
    const st = fs.statSync(uri);
    if (!st || st.size <= 0) return '';
    const buf = new ArrayBuffer(st.size);
    const f = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try {
      fs.readSync(f.fd, buf);
    } finally {
      fs.closeSync(f);
    }
    return new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf));
  } catch (_e) {
    return '';
  }
}

/** 把规则文本写到 picker 返回的目标 uri（用于「导出规则文件」） */
export function writeRuleTextToUri(uri: string, text: string): boolean {
  if (!uri || uri.length === 0 || !text || text.length === 0) return false;
  try {
    const f = fs.openSync(uri, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
    } finally {
      fs.closeSync(f);
    }
    return true;
  } catch (_e) {
    return false;
  }
}

/** 用户规则文件路径（单文件） */
export function userRulePath(filesDir: string): string {
  return filesDir + '/' + USER_RULE_FILE;
}

/** 用户规则目录路径（多文件批量） */
export function userRuleDir(filesDir: string): string {
  return filesDir + '/' + USER_RULE_DIR;
}

/** 列出用户规则目录下的所有 json 文件名（排序后返回） */
export function listUserRuleFiles(filesDir: string): string[] {
  const dir: string = userRuleDir(filesDir);
  const names: string[] = [];
  try {
    if (!fs.accessSync(dir)) return names;
    const all: string[] = fs.listFileSync(dir);
    for (const n of all) {
      if (isJsonName(n)) names.push(n);
    }
  } catch (_e) {
    return names;
  }
  names.sort();
  return names;
}

/**
 * 读全部外部规则文件 → 合并 → 注册到运行时索引。
 * 生效顺序：先 guard_rules.json，再 guard_rules/*.json（按文件名），后者覆盖前者。
 * 返回实际注册结果；无外部文件时 count=0 且 ok=true（不报错，用内置规则）。
 */
export function loadUserRules(filesDir: string): GuardRuleStoreResult {
  const res: GuardRuleStoreResult = { ok: true, count: 0, source: '', skipped: 0, errors: [] };
  if (!filesDir || filesDir.length === 0) {
    res.ok = false;
    res.errors.push('filesDir 为空');
    return res;
  }
  const merged: Map<string, Object> = new Map();
  const usedFiles: string[] = [];

  const consume = (path: string, label: string): void => {
    const text: string = readText(path);
    if (text.length === 0) return;
    const parsed: ParseOutcome = parseGuardRuleFile(text);
    for (const e of parsed.errors) {
      if (res.errors.length < MAX_ERRORS) res.errors.push(label + ': ' + e);
    }
    res.skipped += (parsed.errors.length > 0 ? 1 : 0);
    if (parsed.rules.length === 0) return;
    usedFiles.push(label);
    for (const r of parsed.rules) {
      const gr = r as GuardRule;
      // 以 api 为主键合并，同一 api 后加载的覆盖先加载的
      const id: string = (gr.api && gr.api.length > 0) ? (gr.api as string) : ('key:' + (gr.key as string));
      merged.set(id, r);
    }
  };

  consume(userRulePath(filesDir), USER_RULE_FILE);
  const dir: string = userRuleDir(filesDir);
  for (const n of listUserRuleFiles(filesDir)) {
    consume(dir + '/' + n, USER_RULE_DIR + '/' + n);
  }

  if (merged.size === 0) {
    registerUserRules('');
    res.source = '';
    return res;
  }
  const arr: Object[] = [];
  merged.forEach((v: Object) => {
    arr.push(v);
  });
  const n: number = registerUserRules(JSON.stringify(arr));
  res.count = n;
  res.source = usedFiles.join(', ');
  return res;
}

/**
 * 保存用户规则（校验通过才落盘，然后立即注册生效）。
 * 用于设置页的「导入规则文件」与「粘贴规则文本」。
 */
export function saveUserRules(filesDir: string, raw: string): GuardRuleStoreResult {
  const res: GuardRuleStoreResult = { ok: false, count: 0, source: '', skipped: 0, errors: [] };
  const parsed: ParseOutcome = parseGuardRuleFile(raw);
  for (const e of parsed.errors) {
    if (res.errors.length < MAX_ERRORS) res.errors.push(e);
  }
  if (parsed.rules.length === 0) {
    res.errors.push('没有可用规则，未保存');
    return res;
  }
  const text: string = serializeRuleFile(parsed.rules, '用户导入规则');
  const ok: boolean = writeText(userRulePath(filesDir), text);
  if (!ok) {
    res.errors.push('写入失败：' + userRulePath(filesDir));
    return res;
  }
  const loaded: GuardRuleStoreResult = loadUserRules(filesDir);
  res.ok = loaded.ok;
  res.count = loaded.count;
  res.source = loaded.source;
  res.skipped = parsed.errors.length;
  for (const e of loaded.errors) {
    if (res.errors.length < MAX_ERRORS) res.errors.push(e);
  }
  return res;
}

/** 删除全部外部规则，回到内置 + 运行时两层 */
export function clearUserRules(filesDir: string): boolean {
  let ok: boolean = true;
  try {
    const p: string = userRulePath(filesDir);
    if (fs.accessSync(p)) fs.unlinkSync(p);
  } catch (_e) {
    ok = false;
  }
  try {
    const dir: string = userRuleDir(filesDir);
    if (fs.accessSync(dir)) {
      for (const n of listUserRuleFiles(filesDir)) {
        try {
          fs.unlinkSync(dir + '/' + n);
        } catch (_e) {
          ok = false;
        }
      }
    }
  } catch (_e) {
    ok = false;
  }
  registerUserRules('');
  return ok;
}

/**
 * 导出当前生效的外部规则（信封格式），便于分享给别人或做备份。
 * 只导出外部文件里的规则；内置与自动生成的不含在内。
 */
export function exportUserRules(filesDir: string): string {
  const merged: Map<string, Object> = new Map();
  const collect = (path: string): void => {
    const text: string = readText(path);
    if (text.length === 0) return;
    const parsed: ParseOutcome = parseGuardRuleFile(text);
    for (const r of parsed.rules) {
      const gr = r as GuardRule;
      const id: string = (gr.api && gr.api.length > 0) ? (gr.api as string) : ('key:' + (gr.key as string));
      merged.set(id, r);
    }
  };
  collect(userRulePath(filesDir));
  const dir: string = userRuleDir(filesDir);
  for (const n of listUserRuleFiles(filesDir)) {
    collect(dir + '/' + n);
  }
  const arr: Object[] = [];
  merged.forEach((v: Object) => {
    arr.push(v);
  });
  return serializeRuleFile(arr, '鸿视 Guard 规则导出');
}

/** 外部规则状态摘要（给设置页显示） */
export interface GuardRuleSummary {
  userCount: number;
  files: string[];
  dir: string;
  singlePath: string;
}

export function getRuleSummary(filesDir: string): GuardRuleSummary {
  const files: string[] = [];
  let count: number = 0;
  const one: string = readText(userRulePath(filesDir));
  if (one.length > 0) {
    files.push(USER_RULE_FILE);
    count += parseGuardRuleFile(one).rules.length;
  }
  const dir: string = userRuleDir(filesDir);
  for (const n of listUserRuleFiles(filesDir)) {
    const t: string = readText(dir + '/' + n);
    if (t.length > 0) {
      files.push(USER_RULE_DIR + '/' + n);
      count += parseGuardRuleFile(t).rules.length;
    }
  }
  return {
    userCount: count,
    files: files,
    dir: dir,
    singlePath: userRulePath(filesDir)
  };
}
