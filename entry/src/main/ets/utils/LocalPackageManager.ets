/**
 * 本地包管理：TVBox / 影视仓「本地包」在鸿蒙沙箱内的等价实现。
 *
 * 外部包里的配置、jar、直播 txt 不能按 clan://localhost/... 直接读，
 * 必须先经系统文件选择器导入到应用私有目录，再把配置里的相对路径改写到沙箱路径。
 * 对外地址统一形如：
 *   localpkg://files/<文件名>
 *   localpkg://pkgs/<包ID>/<包内相对路径>
 */
import { common } from '@kit.AbilityKit';
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import zlib from '@ohos.zlib';
import { getInjectedContext } from './PreferencesUtil';

export interface LocalPackageRef {
  address: string;
  name: string;
  kind: string;
}

interface LocalLocation {
  filePath: string;
  baseDir: string;
  packageRoot: string;
  packageId: string;
}

export class LocalPackageManager {
  private static instance: LocalPackageManager | null = null;

  static getInstance(): LocalPackageManager {
    if (LocalPackageManager.instance === null) {
      LocalPackageManager.instance = new LocalPackageManager();
    }
    return LocalPackageManager.instance;
  }

  private context(): common.Context {
    const ctx: common.UIAbilityContext | null = getInjectedContext();
    if (ctx === null) {
      throw new Error('应用上下文未就绪');
    }
    return ctx;
  }

  rootDir(ctx?: common.Context): string {
    const c: common.Context = ctx !== undefined ? ctx : this.context();
    return this.sandboxAbsolute(c.filesDir) + '/localpkg';
  }

  private safeSegment(raw: string): string {
    let s: string = raw.trim();
    const bad: string[] = ['/', '\\', '..', ':', '*', '?', '"', '<', '>', '|'];
    for (let i: number = 0; i < bad.length; i++) {
      s = s.split(bad[i]).join('_');
    }
    s = s.replace(/[^\u4e00-\u9fa5A-Za-z0-9._-]/g, '_');
    while (s.indexOf('__') >= 0) { s = s.split('__').join('_'); }
    return s.length > 0 ? s : 'local';
  }

  private joinPath(...parts: string[]): string {
    let out: string = '';
    let absolute: boolean = false;
    for (let i: number = 0; i < parts.length; i++) {
      const raw: string = parts[i].replace(/\\/g, '/');
      if (out.length === 0 && raw.startsWith('/')) absolute = true;
      const segs: string[] = raw.split('/');
      for (let j: number = 0; j < segs.length; j++) {
        const seg: string = segs[j];
        if (seg.length === 0 || seg === '.') continue;
        if (seg === '..') {
          if (out.length > 0) {
            const cut: number = out.lastIndexOf('/');
            out = cut >= 0 ? out.substring(0, cut) : '';
          }
          continue;
        }
        out = out.length === 0 ? seg : out + '/' + seg;
      }
    }
    return (absolute ? '/' : '') + out;
  }

  private ensureDir(path: string): void {
    try { fs.mkdirSync(path, true); } catch (e) { /* already exists */ }
  }

  private exists(path: string): boolean {
    try {
      fs.statSync(path);
      return true;
    } catch (e) {
      return false;
    }
  }

  private copyUriToSandbox(uri: string, dest: string): void {
    const srcFile: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    const dstFile: fs.File = fs.openSync(dest,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      const stat: fs.Stat = fs.statSync(srcFile.fd);
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      fs.readSync(srcFile.fd, buf);
      fs.writeSync(dstFile.fd, buf);
    } finally {
      fs.closeSync(dstFile);
      fs.closeSync(srcFile);
    }
  }

  readTextByPath(path: string): string {
    try {
      const stat: fs.Stat = fs.statSync(path);
      if (stat.size <= 0 || stat.size > 8 * 1024 * 1024) return '';
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        fs.readSync(file.fd, buf);
      } finally {
        fs.closeSync(file);
      }
      return new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf));
    } catch (e) {
      return '';
    }
  }

  /** 选择单个 .json/.txt 配置文件后落盘，返回可直接填进配置框的地址 */
  importConfigFile(uri: string): LocalPackageRef {
    const ctx: common.Context = this.context();
    const root: string = this.rootDir(ctx);
    const filesDir: string = root + '/files';
    this.ensureDir(filesDir);
    const rawName: string = uri.substring(uri.lastIndexOf('/') + 1);
    const ext: string = rawName.toLowerCase().endsWith('.txt') ? '.txt' : '.json';
    let name: string = this.safeSegment(rawName);
    if (!name.toLowerCase().endsWith(ext)) name = name + ext;
    let dest: string = this.joinPath(filesDir, name);
    if (this.exists(dest)) {
      name = this.safeSegment(name.replace(/\.[^.]+$/, '')) + '_' + Date.now() + ext;
      dest = this.joinPath(filesDir, name);
    }
    this.copyUriToSandbox(uri, dest);
    return { address: 'localpkg://files/' + name, name: name, kind: 'config' };
  }

  /**
   * 选择单个本地 .py Python 源脚本，复制到沙箱 localpkg/files 下。
   * 同名文件覆盖，方便用户更新脚本；返回的 localpkg://files/<name>.py
   * 可直接作为「Python 线路」地址，由 ApiConfig 合成单源 TVBox 配置后交 PythonSpider 执行。
   */
  importPythonFile(uri: string): LocalPackageRef {
    const ctx: common.Context = this.context();
    const root: string = this.rootDir(ctx);
    const filesDir: string = root + '/files';
    this.ensureDir(filesDir);
    let rawName: string = uri.substring(uri.lastIndexOf('/') + 1);
    const qIdx: number = rawName.indexOf('?');
    if (qIdx >= 0) rawName = rawName.substring(0, qIdx);
    try { rawName = decodeURIComponent(rawName); } catch (_e) { /* keep raw */ }
    let name: string = this.safeSegment(rawName);
    if (!name.toLowerCase().endsWith('.py')) name = name + '.py';
    const dest: string = this.joinPath(filesDir, name);
    this.copyUriToSandbox(uri, dest);
    return { address: 'localpkg://files/' + name, name: name, kind: 'python' };
  }

  /** 把 localpkg:// 地址解析为沙箱绝对路径；已是绝对路径时原样返回 */
  resolveFilePath(address: string): string {
    const trimmed: string = address.trim();
    if (trimmed.startsWith('localpkg://')) {
      return this.resolveAddress(trimmed).filePath;
    }
    return trimmed;
  }

  /** fs 接受 Context.filesDir 的相对沙箱路径，但 zlib 解压要求 /data/storage 开头的绝对路径 */
  private sandboxAbsolute(path: string): string {
    if (path.startsWith('/')) return path;
    if (path.startsWith('data/storage/')) return '/' + path;
    return path;
  }

  /** 选择本地包 ZIP：解压到沙箱，自动识别包内 config.json / 本地仓.txt 等入口 */
  async importPackageZip(uri: string): Promise<LocalPackageRef> {
    const ctx: common.Context = this.context();
    const root: string = this.rootDir(ctx);
    const pkgRoot: string = root + '/pkgs';
    this.ensureDir(pkgRoot);
    const rawName: string = uri.substring(uri.lastIndexOf('/') + 1);
    const baseName: string = this.safeSegment(rawName.replace(/\.zip$/i, ''));
    const pkgId: string = baseName + '_' + Date.now();
    // 全程使用绝对沙箱路径：相对路径由 fs 创建、绝对路径由 zlib 写入，二者会指向不同位置
    const staging: string = this.sandboxAbsolute(this.joinPath(pkgRoot, pkgId));
    this.ensureDir(staging);
    const tmpZip: string = this.sandboxAbsolute(ctx.cacheDir + '/localpkg_import_' + Date.now() + '.zip');
    try {
      this.copyUriToSandbox(uri, tmpZip);
      // 不指定 keepTopLevelFolder：本地包 ZIP 常有多个顶层文件/目录，
      // 指定 false 时真机会解出 0 个文件；保留顶层结构后递归扫描即可。
      await zlib.decompressFile(this.sandboxAbsolute(tmpZip), this.sandboxAbsolute(staging), {});
      const entry: string = this.findConfigEntry(staging);
      const rel: string = entry.substring(staging.length).replace(/^\/+/, '');
      try { fs.unlinkSync(tmpZip); } catch (_e) { /* ignore */ }
      return {
        address: 'localpkg://pkgs/' + pkgId + '/' + rel,
        name: baseName,
        kind: 'package'
      };
    } catch (e) {
      // 失败时保留 staging 和 ZIP 副本，便于真机上直接排查解压结果
      const msg: string = (e as Error).message;
      throw new Error('本地包导入失败（暂存目录 ' + staging + '，ZIP ' + tmpZip + '）：' + msg);
    }
  }

  private findConfigEntry(dir: string): string {
    const names: string[] = fs.listFileSync(dir, { recursion: true });
    let bestPath: string = '';
    let bestScore: number = -1;
    for (let i: number = 0; i < names.length; i++) {
      // listFileSync(recursion:true) 在不同 API 上可能返回「相对路径」或「绝对路径」，两种都兼容
      let full: string = names[i];
      if (!full.startsWith(dir)) {
        full = dir + (full.startsWith('/') ? full : '/' + full);
      }
      const rel: string = full.substring(dir.length).replace(/^\/+/, '');
      const lower: string = rel.toLowerCase();
      const text: string = this.readTextByPath(full);
      if (text.length < 20) continue;
      let score: number = 0;
      const base: string = rel.substring(rel.lastIndexOf('/') + 1);
      if (lower.endsWith('.txt') || lower.endsWith('.json')) score += 5;
      if (base === '本地仓.txt' || base === '本地仓库.json') score += 100;
      if (base === 'config.json') score += 90;
      if (base === 'api.json') score += 70;
      if (text.includes('"sites"')) score += 50;
      if (text.includes('storeHouse') || text.includes('"urls"') ||
          text.includes('"sources"') || text.includes('"warehouse"')) score += 40;
      if (text.startsWith('{') || text.startsWith('[')) score += 20;
      if (text.includes('http://') || text.includes('https://') || text.includes('./')) score += 10;
      if (score >= 10 && score > bestScore) {
        bestScore = score;
        bestPath = full;
      }
    }
    if (bestPath.length === 0) {
      const sample: string = names.slice(0, 12).join(', ');
      if (names.length === 0) {
        throw new Error('本地包解压后没有文件，请确认 ZIP 格式正确');
      }
      throw new Error('本地包里没有找到配置文件（共 ' + String(names.length) + ' 个文件：' + sample + '）');
    }
    return bestPath;
  }

  private resolveAddress(address: string): LocalLocation {
    const prefix: string = 'localpkg://';
    if (!address.startsWith(prefix)) {
      throw new Error('不是本地包地址: ' + address);
    }
    const rest: string = address.substring(prefix.length);
    const slash: number = rest.indexOf('/');
    const kind: string = slash > 0 ? rest.substring(0, slash) : rest;
    const rel: string = slash > 0 ? rest.substring(slash + 1) : '';
    const root: string = this.rootDir();
    if (kind === 'files') {
      const file: string = this.joinPath(root, 'files', rel);
      return { filePath: file, baseDir: root + '/files', packageRoot: root + '/files', packageId: '' };
    }
    if (kind === 'pkgs') {
      const parts: string[] = rel.split('/');
      const packageId: string = this.safeSegment(parts.length > 0 ? parts[0] : '');
      const inner: string = parts.slice(1).join('/');
      const packageRoot: string = this.joinPath(root, 'pkgs', packageId);
      const file: string = this.joinPath(packageRoot, inner);
      return { filePath: file, baseDir: file.substring(0, file.lastIndexOf('/')), packageRoot: packageRoot, packageId: packageId };
    }
    throw new Error('本地包地址格式错误: ' + address);
  }

  private firstExisting(paths: string[]): string {
    for (let i: number = 0; i < paths.length; i++) {
      if (this.exists(paths[i])) return paths[i];
    }
    return '';
  }

  private resolveRelative(baseDir: string, rel: string): string {
    return this.joinPath(baseDir, rel);
  }

  private resolveLegacy(loc: LocalLocation, raw: string): string {
    let rest: string = '';
    const s: string = raw.replace(/\\/g, '/');
    if (s.startsWith('clan://') || s.startsWith('assets://')) {
      const idx: number = s.indexOf('://');
      const after: string = s.substring(idx + 3);
      const slash: number = after.indexOf('/');
      rest = slash >= 0 ? after.substring(slash + 1) : after;
    } else if (s.startsWith('file://')) {
      rest = s.substring('file://'.length).replace(/^\/+/, '');
    } else {
      return '';
    }
    while (rest.startsWith('./')) rest = rest.substring(2);
    if (rest.startsWith('file/')) rest = rest.substring(5);
    const candidates: string[] = [
      this.joinPath(loc.packageRoot, rest),
      this.joinPath(loc.packageRoot, rest.replace(/^[^/]+\//, '')),
      this.joinPath(loc.baseDir, rest),
      this.joinPath(loc.baseDir, rest.replace(/^[^/]+\//, ''))
    ];
    return this.firstExisting(candidates);
  }

  private localizeJson(text: string, loc: LocalLocation): string {
    const re: RegExp = /"(\s*(?:\.\.?[\\/]|(?:clan|file|assets):\/\/)[^"]*)"/g;
    let out: string = '';
    let last: number = 0;
    let match: RegExpExecArray | null = re.exec(text);
    while (match !== null) {
      const raw: string = match[1].trim().replace(/\\/g, '/');
      out += text.substring(last, match.index);
      let resolved: string = '';
      if (raw.startsWith('./') || raw.startsWith('../')) {
        resolved = this.firstExisting([this.resolveRelative(loc.baseDir, raw)]);
      } else {
        resolved = this.resolveLegacy(loc, raw);
      }
      out += resolved.length > 0 ? JSON.stringify(resolved) : match[0];
      last = re.lastIndex;
      match = re.exec(text);
    }
    out += text.substring(last);
    return out;
  }

  private localizeText(text: string, loc: LocalLocation): string {
    const lines: string[] = text.split(/\r?\n/);
    const out: string[] = [];
    for (let i: number = 0; i < lines.length; i++) {
      const raw: string = lines[i].trim();
      if (raw.length === 0 || raw.startsWith('#') || raw.startsWith('//') ||
          raw.startsWith('http://') || raw.startsWith('https://')) {
        out.push(lines[i]);
        continue;
      }
      let resolved: string = '';
      const norm: string = raw.replace(/\\/g, '/');
      if (norm.startsWith('./') || norm.startsWith('../')) {
        resolved = this.firstExisting([this.resolveRelative(loc.baseDir, norm)]);
      } else {
        resolved = this.resolveLegacy(loc, norm);
      }
      out.push(resolved.length > 0 ? resolved : lines[i]);
    }
    return out.join('\n');
  }

  /** 本地包配置可能以 // 注释或说明文字开头，不能只看首字符判断 JSON */
  private isJsonConfigText(text: string): boolean {
    const t: string = text.trim();
    if (t.startsWith('{') || t.startsWith('[')) return true;
    if (!t.includes('{')) return false;
    return t.includes('"sites"') || t.includes('"lives"') || t.includes('"urls"') ||
      t.includes('"storeHouse"') || t.includes('"sources"') || t.includes('"warehouse"') ||
      t.includes('"parses"');
  }

  /** 从任意包内路径反推包根目录（/localpkg/pkgs/<id>/） */
  private packageRootForPath(path: string): string {
    const marker: string = '/localpkg/pkgs/';
    const idx: number = path.indexOf(marker);
    if (idx >= 0) {
      const rest: string = path.substring(idx + marker.length);
      const slash: number = rest.indexOf('/');
      if (slash > 0) return path.substring(0, idx + marker.length + slash);
    }
    return path.substring(0, path.lastIndexOf('/'));
  }

  /** 读取沙箱绝对路径上的配置（多仓线路里直接写本地文件时使用） */
  readConfigTextByPath(path: string): string {
    const text: string = this.readTextByPath(path);
    if (text.length === 0) {
      throw new Error('本地配置读取失败: ' + path);
    }
    const dir: string = path.substring(0, path.lastIndexOf('/'));
    const loc: LocalLocation = { filePath: path, baseDir: dir, packageRoot: this.packageRootForPath(path), packageId: '' };
    if (this.isJsonConfigText(text)) return this.localizeJson(text, loc);
    return this.localizeText(text, loc);
  }

  /** 读取本地包配置（相对路径已改写到沙箱绝对路径） */
  readConfigText(address: string): string {
    const loc: LocalLocation = this.resolveAddress(address);
    const text: string = this.readTextByPath(loc.filePath);
    if (text.length === 0) {
      throw new Error('本地配置读取失败: ' + loc.filePath);
    }
    if (this.isJsonConfigText(text)) return this.localizeJson(text, loc);
    return this.localizeText(text, loc);
  }
}

export function getLocalPackageManager(): LocalPackageManager {
  return LocalPackageManager.getInstance();
}
