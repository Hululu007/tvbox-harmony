/**
 * EsmModuleBundler — 为 QuickJS 全局脚本环境解析 ES Module 相对依赖。
 * TVBox 新式 JS 源（qist js/*.js）用：
 *   import {dual, getJSON} from "../lib/dual.js";
 *   export default dual(logic);
 * QuickJS 的 global eval 没有模块加载器，这里同步/递归抓取依赖并拼成
 * 命名空间对象，主脚本中的 import 改写成解构赋值。
 */
export class EsmModuleBundler {
  private moduleDefs: string[] = [];
  private moduleVars: Map<string, string> = new Map();
  private nextId: number = 0;
  private fetchText: (url: string) => Promise<string>;

  constructor(fetchText: (url: string) => Promise<string>) {
    this.fetchText = fetchText;
  }

  async bundle(code: string, baseUrl: string): Promise<string> {
    const mainBody: string = await this.rewriteImports(code, baseUrl);
    if (this.moduleDefs.length === 0) return mainBody;
    return this.moduleDefs.join('\n') + '\n' + mainBody;
  }

  private resolveUrl(baseUrl: string, spec: string): string {
    if (spec.startsWith('http://') || spec.startsWith('https://')) return spec;
    if (spec.startsWith('//')) return 'https:' + spec;
    const schemePos: number = baseUrl.indexOf('://');
    if (schemePos < 0) return spec;
    const hostStart: number = schemePos + 3;
    const pathPos: number = baseUrl.indexOf('/', hostStart);
    const origin: string = pathPos >= 0 ? baseUrl.substring(0, pathPos) : baseUrl;
    let basePath: string = pathPos >= 0 ? baseUrl.substring(pathPos) : '/';
    const q: number = basePath.indexOf('?');
    if (q >= 0) basePath = basePath.substring(0, q);
    const h: number = basePath.indexOf('#');
    if (h >= 0) basePath = basePath.substring(0, h);
    if (spec.startsWith('/')) return origin + this.normalizePath(spec);
    const slash: number = basePath.lastIndexOf('/');
    const dir: string = slash >= 0 ? basePath.substring(0, slash + 1) : '/';
    return origin + this.normalizePath(dir + spec);
  }

  private normalizePath(p: string): string {
    const segs: string[] = p.split('/');
    const out: string[] = [];
    for (const seg of segs) {
      if (seg.length === 0 || seg === '.') continue;
      if (seg === '..') {
        if (out.length > 0) out.pop();
      } else {
        out.push(seg);
      }
    }
    return '/' + out.join('/');
  }

  private getCatvodVar(): string {
    const key: string = 'virtual:catvod';
    const existing: string | undefined = this.moduleVars.get(key);
    if (existing !== undefined) return existing;
    const v: string = '__modCatvod';
    this.moduleVars.set(key, v);
    this.moduleDefs.push(
      'var __modCatvod = (function(){var exports={};' +
      'exports.Spider=function Spider(){};' +
      'exports.net={req:function(url,options){return Promise.resolve(req(url,options));}};' +
      'return exports;})();'
    );
    return v;
  }

  private async getModuleVar(spec: string, baseUrl: string): Promise<string> {
    if (spec === 'catvod') return this.getCatvodVar();
    const url: string = this.resolveUrl(baseUrl, spec);
    const existing: string | undefined = this.moduleVars.get(url);
    if (existing !== undefined) return existing;
    const varName: string = '__mod' + (++this.nextId);
    this.moduleVars.set(url, varName);
    let raw: string = this.getBuiltinModule(url);
    if (raw.length === 0) {
      try {
        raw = await this.fetchText(url);
      } catch (_e) {
        raw = '';
      }
    }
    if (raw.length === 0) {
      this.moduleDefs.push('var ' + varName + ' = {};');
      return varName;
    }
    const bodyWithImports: string = await this.rewriteImports(raw, url);
    const body: string = this.transformExports(bodyWithImports);
    const def: string = 'var ' + varName + ' = (function(){\nvar exports = {};\n' +
      body + '\nreturn exports;\n})();';
    this.moduleDefs.push(def);
    return varName;
  }

  /**
   * qist 系 JS 源共用的 lib/dual.js、lib/gbk.js、lib/catvod.js 内嵌等价实现，
   * 避免每次检测都去 GitHub raw 拉依赖导致 10s 超时（外网慢时全部 drpy_js 失败）。
   */
  private getBuiltinModule(url: string): string {
    const clean: string = url.split('?')[0];
    if (clean.endsWith('/lib/dual.js')) {
      return `export function isLegacy() { return typeof req === "function"; }
export const DEFAULT_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36";
function mergeHeaders(extra) { return Object.assign({"User-Agent": DEFAULT_UA}, extra || {}); }
export async function http(url, options) {
  var opts = Object.assign({}, options || {});
  opts.headers = mergeHeaders(opts.headers);
  if (opts.ua) { opts.headers["User-Agent"] = opts.ua; delete opts.ua; }
  if (typeof req === "function") {
    var res = req(url, opts);
    return res && res.content != null ? String(res.content) : "";
  }
  var res2 = await globalThis.__netReq(url, opts);
  if (res2 && res2.error) throw new Error(String(res2.error));
  return res2 && res2.content != null ? String(res2.content) : "";
}
export async function getJSON(url, options) { return JSON.parse(await http(url, options)); }
export function dual(logic) {
  var legacy = {
    init: function(ext) { return logic.init ? logic.init(ext) : undefined; },
    home: async function(filter) { return JSON.stringify(await logic.homeContent(filter)); },
    homeVod: async function() { var d = logic.homeVideoContent ? await logic.homeVideoContent() : {list:[]}; return JSON.stringify(d); },
    category: async function(tid, pg, filter, extend) { return JSON.stringify(await logic.categoryContent(tid, pg, filter, extend)); },
    detail: async function(id) { return JSON.stringify(await logic.detailContent([id])); },
    search: async function(wd, quick, pg) { return JSON.stringify(await logic.searchContent(wd, quick, pg || "1")); },
    play: async function(flag, id, flags) { return JSON.stringify(await logic.playerContent(flag, id, flags)); }
  };
  if (typeof req === "function") {
    globalThis["__JS" + "_SPIDER__"] = legacy;
    return legacy;
  }
  class App {
    init(ext) { return logic.init ? logic.init(ext) : undefined; }
    homeContent(filter) { return logic.homeContent(filter); }
    homeVideoContent() { return logic.homeVideoContent ? logic.homeVideoContent() : {list:[]}; }
    categoryContent(tid, pg, filter, extend) { return logic.categoryContent(tid, pg, filter, extend); }
    detailContent(ids) { return logic.detailContent(ids); }
    searchContent(wd, quick, pg) { return logic.searchContent(wd, quick, pg); }
    playerContent(flag, id, vipFlags) { return logic.playerContent(flag, id, vipFlags); }
  }
  return App;
}
`;
    }
    if (clean.endsWith('/lib/gbk.js')) {
      return `export function gbkTool() {
  return {
    encode: function(s) { return String(s == null ? "" : s); },
    decode: function(s) { return String(s == null ? "" : s); },
    decodeBytes: function(bytes) {
      try {
        if (typeof __napiBridge === "function") {
          var b64 = "";
          var chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
          for (var i = 0; i < bytes.length; i += 3) {
            var a = bytes[i], b = i + 1 < bytes.length ? bytes[i + 1] : 0, c = i + 2 < bytes.length ? bytes[i + 2] : 0;
            b64 += chars.charAt(a >> 2) + chars.charAt(((a & 3) << 4) | (b >> 4));
            b64 += i + 1 < bytes.length ? chars.charAt(((b & 15) << 2) | (c >> 6)) : "=";
            b64 += i + 2 < bytes.length ? chars.charAt(c & 63) : "=";
          }
          return __napiBridge("gbkDecode", JSON.stringify([b64]));
        }
      } catch (e) {}
      return String(bytes || "");
    }
  };
}
`;
    }
    if (clean.endsWith('/lib/catvod.js') || clean.endsWith('/catvod.js')) {
      return `export class Spider {}
export const net = { req: function(url, options) { return Promise.resolve(req(url, options)); } };
`;
    }
    return '';
  }

  private namedBindings(inner: string): string[] {
    const out: string[] = [];
    const items: string[] = inner.split(',');
    for (const rawItem of items) {
      const item: string = rawItem.trim();
      if (item.length === 0) continue;
      const m: RegExpExecArray | null =
        /^([A-Za-z_$][\w$]*)(?:\s+as\s+([A-Za-z_$][\w$]*))?$/.exec(item);
      if (m !== null) {
        if (m[2] !== undefined && m[2].length > 0) {
          out.push(m[1] + ': ' + m[2]);
        } else {
          out.push(m[1]);
        }
      }
    }
    return out;
  }

  private bindImport(clause: string, modVar: string): string {
    let rest: string = clause.trim();
    const parts: string[] = [];
    // 只有 "defaultName, {..}" / "defaultName, * as NS" 才有前置 default 导入；
    // "{a, b}" 里的逗号是命名导入分隔符，不能在这里拆。
    if (!rest.startsWith('{') && !rest.startsWith('*')) {
      const comma: number = rest.indexOf(',');
      if (comma > 0) {
        const defName: string = rest.substring(0, comma).trim();
        if (/^[A-Za-z_$][\w$]*$/.test(defName)) {
          parts.push('var ' + defName + ' = ' + modVar + '.default;');
        }
        rest = rest.substring(comma + 1).trim();
      }
    }
    if (rest.startsWith('*')) {
      const ns: RegExpExecArray | null = /^\*\s+as\s+([A-Za-z_$][\w$]*)$/.exec(rest);
      if (ns !== null) parts.push('var ' + ns[1] + ' = ' + modVar + ';');
    } else if (rest.startsWith('{')) {
      const end: number = rest.lastIndexOf('}');
      if (end > 0) {
        const inner: string = rest.substring(1, end);
        const names: string[] = this.namedBindings(inner);
        if (names.length > 0) {
          parts.push('var { ' + names.join(', ') + ' } = ' + modVar + ';');
        }
      }
    } else if (/^[A-Za-z_$][\w$]*$/.test(rest)) {
      parts.push('var ' + rest + ' = ' + modVar + '.default;');
    }
    return parts.join(' ');
  }

  private async rewriteImportLine(line: string, baseUrl: string): Promise<string | null> {
    let stmt: string = line.trim();
    if (stmt.endsWith(';')) stmt = stmt.substring(0, stmt.length - 1).trim();
    const side: RegExpExecArray | null = /^import\s+['"]([^'"]+)['"]$/.exec(stmt);
    if (side !== null) {
      await this.getModuleVar(side[1], baseUrl);
      return '';
    }
    const m: RegExpExecArray | null =
      /^import\s+(.+?)\s+from\s+['"]([^'"]+)['"]$/.exec(stmt);
    if (m === null) return null;
    const clause: string = m[1].trim();
    const spec: string = m[2].trim();
    const modVar: string = await this.getModuleVar(spec, baseUrl);
    return this.bindImport(clause, modVar);
  }

  private async rewriteImports(code: string, baseUrl: string): Promise<string> {
    const lines: string[] = code.split('\n');
    const out: string[] = [];
    for (const line of lines) {
      const trimmed: string = line.trim();
      if (trimmed.startsWith('import ') || trimmed.startsWith('import\t')) {
        const replacement: string | null = await this.rewriteImportLine(line, baseUrl);
        if (replacement !== null) {
          out.push(replacement);
          continue;
        }
      }
      out.push(line);
    }
    return out.join('\n');
  }

  private transformExports(body: string): string {
    const names: string[] = [];
    const declRe: RegExp = /export\s+(?:async\s+)?(?:function|class|const|let|var)\s+([A-Za-z_$][\w$]*)/g;
    let m: RegExpExecArray | null = declRe.exec(body);
    while (m !== null) {
      names.push(m[1]);
      m = declRe.exec(body);
    }
    let out: string = body.replace(
      /export\s+(async\s+function|function|class|const|let|var)\s+/g, '$1 ');
    out = out.replace(/\bexport\s+default\s+/g, 'exports.default = ');
    const extra: string[] = [];
    const braceRe: RegExp = /^[ \t]*export[ \t]*\{([^}]*)\}[ \t]*;?[ \t]*$/gm;
    let bm: RegExpExecArray | null = braceRe.exec(out);
    while (bm !== null) {
      const items: string[] = bm[1].split(',');
      for (const rawItem of items) {
        const item: string = rawItem.trim();
        if (item.length === 0) continue;
        const nm: RegExpExecArray | null =
          /^([A-Za-z_$][\w$]*)(?:\s+as\s+([A-Za-z_$][\w$]*))?$/.exec(item);
        if (nm !== null) {
          const exported: string = nm[2] !== undefined && nm[2].length > 0 ? nm[2] : nm[1];
          extra.push('exports.' + exported + ' = ' + nm[1] + ';');
        }
      }
      bm = braceRe.exec(out);
    }
    out = out.replace(braceRe, '');
    let tail: string = '';
    for (const n of names) tail += 'exports.' + n + ' = ' + n + ';\n';
    for (const e of extra) tail += e + '\n';
    return out + '\n' + tail;
  }
}
