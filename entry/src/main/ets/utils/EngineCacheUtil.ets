/**
 * EngineCacheUtil — 引擎缓存自愈与诊断（P1/P2 共用）
 *
 * 背景：JVM 的 java.io.tmpdir/user.home 都指向 filesDir，JVM 日志、guard 规则、
 * guard_auto 中间产物都落在这里。运行久了这些文件写坏/堆积会让「重启 app 也恢复不了、
 * 必须清数据」。本工具提供精准清缓存（保留 Preferences 配置和 Database 历史收藏）
 * 与诊断导出，替代粗暴的「清除 app 数据」。
 */
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { getInjectedContext } from './PreferencesUtil';

/** 需要清理的引擎派生产物（filesDir 根下，精确名单，不碰用户配置/数据库） */
const ROOT_CACHE_FILES: string[] = [
  'jvm_vfprintf.log',
  'jvm_boot.log',
  'guard_runtime_rules.json',
  'guard_runtime_rules.json.tmp',
  'hs_err_pid.log'
];

/** guard_auto 工作目录名 */
const GUARD_AUTO_DIR: string = 'guard_auto';

function filesDir(): string {
  const ctx = getInjectedContext();
  return ctx === null ? '' : ctx.filesDir;
}

function safeUnlink(path: string): boolean {
  try {
    if (fileIo.accessSync(path)) {
      fileIo.unlinkSync(path);
      return true;
    }
  } catch (_e) {}
  return false;
}

/** 递归删目录内容（只用于 guard_auto 这类纯派生产物目录） */
function purgeDir(dir: string): number {
  let n: number = 0;
  try {
    if (!fileIo.accessSync(dir)) return 0;
    const names: string[] = fileIo.listFileSync(dir);
    for (const name of names) {
      const full: string = dir + '/' + name;
      try {
        const st = fileIo.statSync(full);
        if (st.isDirectory()) {
          n += purgeDir(full);
          fileIo.rmdirSync(full);
        } else {
          if (safeUnlink(full)) n++;
        }
      } catch (_e) {}
    }
  } catch (_e) {}
  return n;
}

export interface EngineCacheClearResult {
  removed: number;
  ok: boolean;
}

/**
 * 精准清除引擎缓存：只删派生产物，保留 Preferences 配置与 Database 历史/收藏。
 * 清完需要重启应用（JVM 是 native 全局单例，无法在 ArkTS 层原地重启）。
 */
export function clearEngineCaches(): EngineCacheClearResult {
  const dir: string = filesDir();
  if (dir.length === 0) return { removed: 0, ok: false };
  let removed: number = 0;
  for (const name of ROOT_CACHE_FILES) {
    if (safeUnlink(dir + '/' + name)) removed++;
  }
  // hs_err_pid_*.log 是 JVM 崩溃时按 pid 生成的，逐个匹配删除
  try {
    const names: string[] = fileIo.listFileSync(dir);
    for (const name of names) {
      if (name.startsWith('hs_err_pid') && name.endsWith('.log')) {
        if (safeUnlink(dir + '/' + name)) removed++;
      }
    }
  } catch (_e) {}
  removed += purgeDir(dir + '/' + GUARD_AUTO_DIR);
  return { removed: removed, ok: true };
}

function tailOf(path: string, maxBytes: number): string {
  try {
    if (!fileIo.accessSync(path)) return '';
    const st = fileIo.statSync(path);
    const size: number = Math.min(st.size, maxBytes);
    if (size <= 0) return '';
    const buf = new ArrayBuffer(size);
    const f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    try {
      fileIo.readSync(f.fd, buf);
    } finally {
      fileIo.closeSync(f);
    }
    return new util.TextDecoder().decodeToString(new Uint8Array(buf));
  } catch (_e) {
    return '';
  }
}

/**
 * 诊断文本：filesDir 下关键派生产物的大小 + JVM 日志尾部。
 * 复现「解析全失败」时把这段导出来，就能判断是 JVM 崩了还是规则坏了。
 * 不含任何凭据（规则/日志只取大小与尾部，凭据不落这些文件）。
 */
export function collectEngineDiagnostics(): string {
  const dir: string = filesDir();
  if (dir.length === 0) return '无法获取 filesDir（context 未注入）';
  const lines: string[] = [];
  const watch: string[] = ROOT_CACHE_FILES.concat([GUARD_AUTO_DIR]);
  for (const name of watch) {
    const p: string = dir + '/' + name;
    try {
      if (!fileIo.accessSync(p)) { lines.push(name + ': 不存在'); continue; }
      const st = fileIo.statSync(p);
      lines.push(name + ': ' + st.size + ' 字节' + (st.isDirectory() ? ' (目录)' : ''));
    } catch (_e) {
      lines.push(name + ': 读取失败');
    }
  }
  const jvmLog: string = tailOf(dir + '/jvm_vfprintf.log', 3000);
  if (jvmLog.length > 0) {
    lines.push('--- jvm_vfprintf.log 尾部 ---');
    lines.push(jvmLog);
  }
  const lastErr: string = tailOf(dir + '/last-error.log', 2000);
  if (lastErr.length > 0) {
    lines.push('--- last-error.log 尾部 ---');
    lines.push(lastErr);
  }
  return lines.join('\n');
}
