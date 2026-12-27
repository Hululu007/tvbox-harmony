/**
 * MagnetEngine.ets —— 磁力引擎 NAPI 封装与磁力 URI 解析。
 *
 * 合规约束：仅提供本地 BT 协议解析与播放能力，不内置任何资源索引/搜索/排行榜；
 * 日志中不记录完整磁力 URI（Native 侧只记 info_hash）。
 */
import torrent from 'libtorrent_napi.so';

export interface MagnetTaskState {
  id: number;
  infoHash: string;
  name: string;
  state: number;
  paused: boolean;
  hasMeta: boolean;
  done: number;
  total: number;
  downRate: number;
  peers: number;
  seeds: number;
  trkOk: boolean;
  trkErr: string;
  lastErr: string;
}

export interface MagnetFileItem {
  index: number;
  path: string;
  size: number;
  offset: number;
}

export interface MagnetListFilesResult {
  ok: boolean;
  hasMeta: boolean;
  count: number;
  files: MagnetFileItem[];
}

export interface MagnetOpenStreamResult {
  ok: boolean;
  streamId?: number;
  url?: string;
  length?: number;
  hasMeta?: boolean;
}

export interface MagnetParseResult {
  infoHash: string;
  name: string;
  trackers: string[];
}

export interface MagnetPollResult {
  tasks?: MagnetTaskState[];
}

const B32_ALPHABET: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

/** 识别 magnet:?xt=urn:btih:<40hex|32base32> 或 xt=urn:btmh:1220<64hex> */
export function isMagnetUri(input: string): boolean {
  const s: string = (input ?? '').trim();
  if (!/^magnet:\?/i.test(s)) return false;
  return parseMagnet(s) !== null;
}

/** 解码 URI 组件，非法 % 序列时原样返回而不是抛 URIError */
function safeDecode(s: string): string {
  try {
    return decodeURIComponent(s);
  } catch (_e) {
    return s;
  }
}

/**
 * 解析磁力 URI，返回规范化 40 位小写 hex infoHash、显示名与 tracker 列表。
 * - v1（btih）：40 位 hex 或 32 位 base32；
 * - v2（btmh，含多 xt 的混合链）：支持 urn:btmh:1220<64hex> 及 64 位裸 sha256 hex；
 * - 统一优先使用 btih 作为任务主键；纯 v2 取 sha256 前 20 字节 hex（与 native info_hashes.get(V2) 一致）。
 */
export function parseMagnet(uri: string): MagnetParseResult | null {
  try {
    let s: string = (uri ?? '').trim();
    if (/^copy:\/\//i.test(s)) s = s.substring('copy://'.length);
    if (!/^magnet:\?/i.test(s)) return null;
    const query: string = s.slice(s.indexOf('?') + 1);
    const params: string[] = query.split('&');
    let hashV1: string = '';
    let hashV2: string = '';
    let name: string = '';
    const trackers: string[] = [];
    for (const p of params) {
      const eq: number = p.indexOf('=');
      if (eq < 0) continue;
      const key: string = safeDecode(p.slice(0, eq)).toLowerCase();
      const rawVal: string = p.slice(eq + 1);
      // 磁力 URI 规范允许同类型参数带 .1/.2 编号后缀（如 tr.1、xt.1）
      if (/^tr(\.\d+)?$/i.test(key)) {
        // tracker URL 里的 '+' 是字面字符，不能替换为空格
        const tr: string = safeDecode(rawVal).trim();
        if (tr.length > 0 && trackers.indexOf(tr) < 0) trackers.push(tr);
        continue;
      }
      const val: string = safeDecode(rawVal.replace(/\+/g, ' ')).trim();
      if (/^xt(\.\d+)?$/i.test(key)) {
        const m: RegExpMatchArray | null = val.match(/^urn:btih:([0-9a-zA-Z]{32,40})$/i);
        if (m && hashV1.length === 0) {
          const raw: string = m[1];
          if (raw.length === 40 && /^[0-9a-fA-F]{40}$/.test(raw)) {
            hashV1 = raw.toLowerCase();
          } else if (raw.length === 32 && /^[A-Z2-7]{32}$/i.test(raw)) {
            const h: string = base32ToHex(raw.toUpperCase());
            if (h.length === 40) hashV1 = h;
          }
        } else if (!/^urn:btih:/i.test(val) && hashV2.length === 0) {
          const m2: RegExpMatchArray | null = val.match(/^urn:btmh:(?:1220)?([0-9a-fA-F]{64})$/i);
          if (m2) hashV2 = m2[1].slice(0, 40).toLowerCase();
        }
      } else if (key === 'dn' && name.length === 0) {
        name = val;
      }
    }
    const hash: string = hashV1.length === 40 ? hashV1 : hashV2;
    if (hash.length !== 40) return null;
    return { infoHash: hash, name: name, trackers: trackers };
  } catch (_e) {
    return null;
  }
}

function base32ToHex(b32: string): string {
  let bits: number = 0;
  let value: number = 0;
  let out: string = '';
  for (let i = 0; i < b32.length; i++) {
    const idx: number = B32_ALPHABET.indexOf(b32[i]);
    if (idx < 0) return '';
    value = (value << 5) | idx;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      out += ((value >> bits) & 0xff).toString(16).padStart(2, '0');
    }
  }
  return out;
}

/**
 * 判断是否为 bencode 编码的 .torrent：合法种子顶层是字典（首字节 'd'=0x64），
 * 第二字节可能是 announce / info / created by 等任意键长度，不能固定要求 "d1"。
 */
export function isTorrentFileData(data: Uint8Array): boolean {
  return data !== undefined && data.length > 20 && data[0] === 0x64;
}

export function init(saveDir: string): boolean {
  try {
    return Boolean(torrent.init(saveDir));
  } catch (_e) {
    return false;
  }
}

export function addMagnet(uri: string): number {
  try {
    const s: string = (uri ?? '').trim();
    return Number(torrent.addMagnet(/^copy:\/\//i.test(s) ? s.substring('copy://'.length) : s));
  } catch (_e) {
    return -1;
  }
}

export function addTorrentBuffer(data: Uint8Array): number {
  try {
    return Number(torrent.addTorrentBuffer(data));
  } catch (_e) {
    return -1;
  }
}

/**
 * 运行期追加 DHT 引导节点（"ip:port" 列表，逗号/空白分隔）。
 * 供 DoH 解析出真实 IP 后绕过被污染的 DNS 注入；native 只接受字面量 IP。
 */
export function addDhtNodes(nodes: string): number {
  try {
    return Number(torrent.addDhtNodes(nodes));
  } catch (_e) {
    return 0;
  }
}

/**
 * 把外部（如公共种子缓存站）拿到的 .torrent 内容注入已存在的磁力任务。
 * native 会用 info-hash 校验，不匹配直接丢弃；返回 true 表示元数据注入成功。
 */
export function injectTorrent(taskId: number, data: Uint8Array): boolean {
  try {
    return Number(torrent.injectTorrent(taskId, data)) === 1;
  } catch (_e) {
    return false;
  }
}

export function listFiles(taskId: number): MagnetListFilesResult {
  const empty: MagnetListFilesResult = { ok: false, hasMeta: false, count: 0, files: [] };
  try {
    const raw: string = String(torrent.listFiles(taskId));
    return JSON.parse(raw) as MagnetListFilesResult;
  } catch (_e) {
    return empty;
  }
}

export function setFilePriority(taskId: number, idxs: number[], prio: number): boolean {
  try {
    return Boolean(torrent.setFilePriority(taskId, idxs, prio));
  } catch (_e) {
    return false;
  }
}

export function setSequential(taskId: number, on: boolean): boolean {
  try {
    return Boolean(torrent.setSequential(taskId, on));
  } catch (_e) {
    return false;
  }
}

export function openStream(taskId: number, fileIdx: number): MagnetOpenStreamResult {
  const fail: MagnetOpenStreamResult = { ok: false };
  try {
    const raw: string = String(torrent.openStream(taskId, fileIdx));
    return JSON.parse(raw) as MagnetOpenStreamResult;
  } catch (_e) {
    return fail;
  }
}

export function closeStream(streamId: number): boolean {
  try {
    return Boolean(torrent.closeStream(streamId));
  } catch (_e) {
    return false;
  }
}

export function setSeekWindow(taskId: number, fileIdx: number, byteOffset: number): boolean {
  try {
    return Boolean(torrent.setSeekWindow(taskId, fileIdx, byteOffset));
  } catch (_e) {
    return false;
  }
}

export function pause(taskId: number): boolean {
  try {
    return Boolean(torrent.pause(taskId));
  } catch (_e) {
    return false;
  }
}

export function resume(taskId: number): boolean {
  try {
    return Boolean(torrent.resume(taskId));
  } catch (_e) {
    return false;
  }
}

export function remove(taskId: number, deleteFiles: boolean = false): boolean {
  try {
    return Boolean(torrent.remove(taskId, deleteFiles));
  } catch (_e) {
    return false;
  }
}

export function saveResume(taskId: number): boolean {
  try {
    return Boolean(torrent.saveResume(taskId));
  } catch (_e) {
    return false;
  }
}

export function restoreTasks(): number {
  try {
    return Number(torrent.restoreTasks());
  } catch (_e) {
    return 0;
  }
}

/** 设置动态 tracker 列表（换行/逗号分隔），会同时应用到已有任务并触发重新宣告；返回接受数量 */
export function setTrackers(trackers: string): number {
  try {
    return Number(torrent.setTrackers(trackers));
  } catch (_e) {
    return 0;
  }
}

export function poll(): MagnetTaskState[] {
  try {
    const raw: string = String(torrent.poll());
    const obj: MagnetPollResult = JSON.parse(raw) as MagnetPollResult;
    return obj.tasks ?? [];
  } catch (_e) {
    return [];
  }
}

export function netCheck(): string {
  try {
    return String(torrent.netCheck());
  } catch (_e) {
    return 'error=1';
  }
}

export function exportLog(path: string): string {
  try {
    return String(torrent.exportLog(path));
  } catch (_e) {
    return '';
  }
}

/** 切换前后台时请求所有进行中任务落盘 fastresume（非阻塞，由 native 告警线程写盘） */
export function saveAllResume(): number {
  try {
    return Number(torrent.saveAllResume());
  } catch (_e) {
    return 0;
  }
}
