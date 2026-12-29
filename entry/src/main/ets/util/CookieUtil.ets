/**
 * CookieUtil - Cookie 规范化与 Set-Cookie 合并（纯函数，无平台依赖）
 *
 * 用于：
 * 1. 手动粘贴 Cookie 清洗（去 Cookie: 前缀、换行、外层引号、多余空白）
 * 2. 响应 Set-Cookie 合并进已存 Cookie（同名覆盖、过期删除、新键追加、保持顺序）
 */
const SET_COOKIE_ATTRS: string[] = [
  'expires', 'max-age', 'path', 'domain', 'secure', 'httponly',
  'samesite', 'priority', 'partitioned', 'sameparty'
];

/** 去掉浏览器复制 Cookie 时的常见噪声；不改动值中合法的 '=' 与引号 */
export function normalizeManualCookie(raw: string): string {
  let s: string = raw.replace(/^\uFEFF/, '').trim();
  if (/^cookie\s*:/i.test(s)) {
    s = s.substring(s.indexOf(':') + 1).trim();
  }
  s = s.replace(/[\r\n]+/g, ' ').replace(/\s+/g, ' ').trim();
  if (s.length >= 2
    && ((s.charAt(0) === '"' && s.charAt(s.length - 1) === '"')
      || (s.charAt(0) === "'" && s.charAt(s.length - 1) === "'"))) {
    s = s.substring(1, s.length - 1).trim();
  }
  return s;
}

/** 拆解可能拼接在一起的多个 Set-Cookie（保留 Expires 中的逗号） */
export function splitSetCookies(list: string[]): string[] {
  const out: string[] = [];
  for (const raw of list) {
    if (raw.length === 0) continue;
    const parts: string[] = raw.split(/,\s*(?=[^=;,\s]+\s*=)/);
    for (const part of parts) {
      const p: string = part.trim();
      if (p.length === 0) continue;
      const eq: number = p.indexOf('=');
      const name: string = (eq > 0 ? p.substring(0, eq) : p).trim().toLowerCase();
      if (SET_COOKIE_ATTRS.indexOf(name) >= 0) {
        // 属于上一条 Set-Cookie 的属性（例如 Expires=Wed, 21 Oct ...）
        if (out.length > 0) out[out.length - 1] = out[out.length - 1] + ', ' + p;
        continue;
      }
      out.push(p);
    }
  }
  return out;
}

function isExpiredAttr(attrs: string[]): boolean {
  for (const a of attrs) {
    const lower: string = a.trim().toLowerCase();
    if (lower.startsWith('max-age=')) {
      const n: number = Number(lower.substring('max-age='.length).trim());
      if (Number.isFinite(n) && n <= 0) return true;
    } else if (lower === 'max-age=0') {
      return true;
    } else if (lower.startsWith('expires=')) {
      const t: number = Date.parse(lower.substring('expires='.length).trim());
      if (Number.isFinite(t) && t <= Date.now()) return true;
    }
  }
  return false;
}

/** 把 Set-Cookie 列表合并进现有 Cookie 头；同名覆盖、空值/过期删除，保持已有键顺序 */
export function mergeCookieHeader(current: string, setCookies: string[]): string {
  const base: string = normalizeManualCookie(current);
  const items: string[] = splitSetCookies(setCookies);
  if (items.length === 0) return current;
  const order: string[] = [];
  const values: Map<string, string> = new Map();
  if (base.length > 0) {
    for (const pair of base.split(';')) {
      const seg: string = pair.trim();
      const eq: number = seg.indexOf('=');
      if (eq <= 0) continue;
      const name: string = seg.substring(0, eq).trim();
      const value: string = seg.substring(eq + 1).trim();
      if (name.length === 0 || values.has(name)) continue;
      order.push(name);
      values.set(name, value);
    }
  }
  for (const item of items) {
    const parts: string[] = item.split(';');
    const nv: string = (parts.length > 0 ? parts[0] : '').trim();
    const eq: number = nv.indexOf('=');
    if (eq <= 0) continue;
    const name: string = nv.substring(0, eq).trim();
    const value: string = nv.substring(eq + 1).trim();
    if (name.length === 0) continue;
    const expired: boolean = value.length === 0 || isExpiredAttr(parts.slice(1));
    if (expired) {
      values.delete(name);
      const idx: number = order.indexOf(name);
      if (idx >= 0) order.splice(idx, 1);
    } else {
      if (!values.has(name)) order.push(name);
      values.set(name, value);
    }
  }
  const out: string[] = [];
  for (const name of order) {
    out.push(name + '=' + (values.get(name) ?? ''));
  }
  return out.join('; ');
}
