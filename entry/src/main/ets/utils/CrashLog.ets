import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { getInjectedContext } from './PreferencesUtil';

const LOG_NAME: string = 'last-error.log';

/** 脱敏：凭据/查询参数不落盘 */
export function sanitizeLog(text: string): string {
  return text
    .replace(/(token|secret|password|cookie|authorization|apikey|api_key)\s*[=:]\s*[^&\s"']+/gi, '$1=[REDACTED]')
    .replace(/([?&][^=&]+=)[^&\s]+/g, '$1[REDACTED]')
    .slice(0, 4000);
}

function logPath(): string {
  const ctx = getInjectedContext();
  return ctx === null ? '' : ctx.filesDir + '/' + LOG_NAME;
}

/** 异常/致命播放错误落盘，覆盖式只保留最后一次 */
export function appendCrashLog(tag: string, message: string): void {
  const p: string = logPath();
  if (p.length === 0) return;
  try {
    const line: string = new Date().toISOString() + ' [' + tag + '] ' + sanitizeLog(message) + '\n';
    const f = fileIo.openSync(p, fileIo.OpenMode.CREATE | fileIo.OpenMode.APPEND | fileIo.OpenMode.WRITE_ONLY);
    try {
      fileIo.writeSync(f.fd, line);
    } finally {
      fileIo.closeSync(f);
    }
  } catch (_e) {}
}

export function readCrashLog(): string {
  const p: string = logPath();
  if (p.length === 0) return '';
  try {
    if (!fileIo.accessSync(p)) return '';
    const st = fileIo.statSync(p);
    const buf = new ArrayBuffer(Math.min(st.size, 8000));
    const f = fileIo.openSync(p, fileIo.OpenMode.READ_ONLY);
    try { fileIo.readSync(f.fd, buf); } finally { fileIo.closeSync(f); }
    return new util.TextDecoder().decodeToString(new Uint8Array(buf));
  } catch (_e) {
    return '';
  }
}

export function clearCrashLog(): void {
  const p: string = logPath();
  if (p.length === 0) return;
  try {
    if (fileIo.accessSync(p)) fileIo.unlinkSync(p);
  } catch (_e) {}
}
