/**
 * MemoryGuard - 冷启动系统内存压力检查与提示。
 *
 * 【背景】2026-12-25 真机排查：设备处于高内存压力窗口时，JNI_CreateJavaVM 在
 * HotSpot 初始化阶段 mprotect(PROT_EXEC) 失败并直接 exit(1)，进程被 appspawn
 * 记为 exit with code:1，闪退且无任何提示（不走 vfprintf/exit 钩子、不产生信号，
 * JvmBoot 的 sigsetjmp 守卫与回落逻辑都接不住）。因此在创建 JVM 之前先把
 * “内存过低”告知用户，是当前唯一能在闪退发生前给用户可行动提示的位置。
 * 本模块只做读数 + 判定 + 提示，不解决 JVM 初始化 exit(1) 的根因。
 *
 * 【数据来源（按优先级）】
 * 1. /proc/meminfo：fileIo.readTextSync 读取并解析 MemTotal / MemAvailable /
 *    MemFree / SwapTotal / SwapFree（单位 kB）。
 * 2. native sysinfo(2)：libmem_napi.so 的 getSysMem()（/proc 被沙箱拦截时兜底；
 *    参考 SearchCapacity.ets：HarmonyOS NEXT 把 /proc/cpuinfo、/sys 拦在沙箱外）。
 *    注意 sysinfo.freeram 不含可回收 page cache，与 MemAvailable 口径不同，
 *    阈值按来源分别标定，不可混用。
 * 3. 都读不到 → fail-open：不弹窗，仅打 [MemoryGuard] read failed 日志。
 *
 * 【真机实测结论】2026-12-25 设备 4DT0224C18033421：ArkTS fileIo 读 /proc/meminfo
 * 被沙箱拦截，已追加 native open/read /proc/meminfo 尝试；两者都不可读时退到
 * sysinfo(2)（首启日志 source=sysinfo，正常态 freeram+bufferram≈751MB）。
 * 真机首启看 hilog 的 source=procfs|sysinfo 即可确认实际生效来源。
 *
 * 【并发约束】弹窗与启动门、版权/版本弹窗必须串行（LaunchNotice.ets 已有并发弹窗
 * 闪退教训）：EntryAbility 只做检查并暂缓 JVM 启动，由 HomePage 在启动门之前
 * 展示一次，用户点「知道了」后再继续启动流程。每次进程冷启动只检查、只弹一次。
 */
import { fileIo } from '@kit.CoreFileKit';
import { UIContext, promptAction, ComponentContent } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import mem from 'libmem_napi.so';

/** 主判据：MemAvailable 低于该值（MB）判定压力高。
 * 2026-12-30 按用户要求上调为 2500MB，提前提示内存压力；可按真机表现继续调整。 */
export const MEM_AVAIL_WARN_MB: number = 2500;

/** 主判据：MemAvailable 低于总内存该比例判定压力高。
 * 2026-12-30 按用户要求上调为 0.25；**与绝对阈值取「与」**（等价于 min(2500MB, 25%×总内存)）。
 * 原因：真机 11592MB 总量、正常态可用 2818MB（24.3%）时，比例判据单独成立会每次冷启动都弹窗，
 * 与 sysinfo 口径从 0.20 回落到 0.05 是同一类误报；取「与」后大内存设备按 2500MB 判定，
 * 小内存设备仍按 25% 提前提示。 */
export const MEM_AVAIL_WARN_RATIO: number = 0.25;

/** 辅判据：SwapFree 低于 SwapTotal 该比例（swap 接近耗尽）判定压力高。
 * 2026-12-30 按用户要求上调为 0.25；可按真机表现继续调整。 */
export const SWAP_FREE_WARN_RATIO: number = 0.25;

/** 仅有 sysinfo 时的判据：(freeram + bufferram) 低于总内存该比例判定压力高。
 * sysinfo 不含可回收 page cache，口径远小于 MemAvailable，单独标定。
 * 2026-12-25 真机实测（设备 4DT0224C18033421）：正常态 MemAvailable≈3684MB、
 * MemFree≈692MB，sysinfo freeram+bufferram≈751MB（6.5%）；故障窗口 MemFree≈480MB，
 * sysinfo 口径约 500~540MB（4.3%~4.7%）。
 * 2026-12-30 按用户要求先上调为 0.20，但 sysinfo 正常态仅约 6.5% 会稳定误报，
 * 回落为 0.05（≈580MB）：正常态 751MB(6.5%) 不误报，故障窗口 500~540MB(4.3%~4.7%) 仍可捕获。 */
export const SYSINFO_FREE_WARN_RATIO: number = 0.05;

/** 提示标题与固定正文（R3） */
export const MEMORY_WARN_TITLE: string = '内存不足提醒';
export const MEMORY_WARN_TEXT: string = '应用可用内存过低，可能导致闪退，建议清理内存后再次打开。';
/** 补充说明：闪退后的可行动作（清理后台后再运行） */
export const MEMORY_WARN_EXTRA: string = '若已发生闪退，请清理后台应用后再次运行。';

const LOG_DOMAIN: number = 0x0001;
const LOG_TAG: string = 'MemoryGuard';

/** 内存压力检查结果（纯数据，可安全存入 AppStorage） */
export class MemoryPressureInfo {
  ok: boolean = false;
  /** normal | high */
  level: string = 'normal';
  memTotalMb: number = 0;
  /** procfs 口径为 MemAvailable；sysinfo 口径为 freeram + bufferram */
  memAvailableMb: number = 0;
  swapTotalMb: number = 0;
  swapFreeMb: number = 0;
  /** procfs | sysinfo | none */
  source: string = '';
  raw: string = '';
}

interface ProcMemRaw {
  memTotalKb: number;
  memAvailableKb: number;
  swapTotalKb: number;
  swapFreeKb: number;
}

interface SysMemJson {
  ok: boolean;
  totalram: number;
  freeram: number;
  bufferram: number;
  totalswap: number;
  freeswap: number;
}

/** 取 /proc/meminfo 某一行（如 'MemTotal:'）的 kB 数值，不存在返回 -1 */
function parseMeminfoKb(lines: string[], key: string): number {
  for (const line of lines) {
    if (!line.startsWith(key)) continue;
    const rest: string = line.substring(key.length).trim();
    const sp: number = rest.indexOf(' ');
    const numStr: string = sp >= 0 ? rest.substring(0, sp) : rest;
    const v: number = Number.parseInt(numStr, 10);
    return Number.isNaN(v) ? -1 : v;
  }
  return -1;
}

/** 解析 /proc/meminfo 文本；缺少 MemTotal/MemAvailable 时返回 null（交给 sysinfo 兜底） */
function parseMeminfo(text: string): MemoryPressureInfo | null {
  const lines: string[] = text.split('\n');
  const raw: ProcMemRaw = {
    memTotalKb: parseMeminfoKb(lines, 'MemTotal:'),
    memAvailableKb: parseMeminfoKb(lines, 'MemAvailable:'),
    swapTotalKb: parseMeminfoKb(lines, 'SwapTotal:'),
    swapFreeKb: parseMeminfoKb(lines, 'SwapFree:')
  };
  if (raw.memTotalKb <= 0 || raw.memAvailableKb < 0) {
    return null;
  }
  const info: MemoryPressureInfo = new MemoryPressureInfo();
  info.ok = true;
  info.source = 'procfs';
  info.memTotalMb = Math.round(raw.memTotalKb / 1024);
  info.memAvailableMb = Math.round(raw.memAvailableKb / 1024);
  info.swapTotalMb = raw.swapTotalKb > 0 ? Math.round(raw.swapTotalKb / 1024) : 0;
  info.swapFreeMb = raw.swapFreeKb > 0 ? Math.round(raw.swapFreeKb / 1024) : 0;
  info.raw = text.length > 2048 ? text.substring(0, 2048) : text;
  return info;
}

/** 通过 native sysinfo(2) 读取；失败抛错由调用方汇总 */
function readSysinfoMem(): MemoryPressureInfo | null {
  const raw: string = String(mem.getSysMem());
  let j: SysMemJson;
  try {
    j = JSON.parse(raw) as SysMemJson;
  } catch (_e) {
    throw new Error('invalid json: ' + raw.substring(0, 120));
  }
  const totalBytes: number = Number(j.totalram) || 0;
  if (j.ok !== true || totalBytes <= 0) {
    return null;
  }
  const freeBytes: number = (Number(j.freeram) || 0) + (Number(j.bufferram) || 0);
  const swapTotalBytes: number = Number(j.totalswap) || 0;
  const swapFreeBytes: number = Number(j.freeswap) || 0;
  const mb: number = 1024 * 1024;
  const info: MemoryPressureInfo = new MemoryPressureInfo();
  info.ok = true;
  info.source = 'sysinfo';
  info.memTotalMb = Math.round(totalBytes / mb);
  info.memAvailableMb = Math.round(freeBytes / mb);
  info.swapTotalMb = Math.round(swapTotalBytes / mb);
  info.swapFreeMb = Math.round(swapFreeBytes / mb);
  info.raw = raw;
  return info;
}

/** 纯查询：读系统内存并计算是否压力高；永不抛（失败返回 ok=false） */
export async function checkMemoryPressure(): Promise<MemoryPressureInfo> {
  const errors: string[] = [];
  // 1) 首选 /proc/meminfo：ArkTS fileIo 在沙箱内可能被拦（真机实测 source 落到 native）
  try {
    const text: string = fileIo.readTextSync('/proc/meminfo');
    const fromProc: MemoryPressureInfo | null = parseMeminfo(text);
    if (fromProc !== null) {
      fromProc.level = shouldWarnMemory(fromProc) ? 'high' : 'normal';
      return fromProc;
    }
    errors.push('procfs(fileIo): missing MemTotal/MemAvailable');
  } catch (e) {
    errors.push('procfs(fileIo): ' + String(e));
  }
  // 1b) 同口径兜底：native open/read /proc/meminfo（若沙箱放行则仍可拿到 MemAvailable）
  try {
    const nativeText: string = String(mem.readProcMeminfo());
    if (nativeText.length > 0) {
      const fromNative: MemoryPressureInfo | null = parseMeminfo(nativeText);
      if (fromNative !== null) {
        fromNative.level = shouldWarnMemory(fromNative) ? 'high' : 'normal';
        return fromNative;
      }
      errors.push('procfs(native): missing MemTotal/MemAvailable');
    } else {
      errors.push('procfs(native): empty or denied');
    }
  } catch (e) {
    errors.push('procfs(native): ' + String(e));
  }
  // 2) 兜底 native sysinfo(2)
  try {
    const fromSys: MemoryPressureInfo | null = readSysinfoMem();
    if (fromSys !== null) {
      fromSys.level = shouldWarnMemory(fromSys) ? 'high' : 'normal';
      return fromSys;
    }
    errors.push('sysinfo: invalid result');
  } catch (e) {
    errors.push('sysinfo: ' + String(e));
  }
  // 3) fail-open（R6）：拿不到数据不误报
  const failed: MemoryPressureInfo = new MemoryPressureInfo();
  failed.ok = false;
  failed.source = 'none';
  failed.raw = errors.join(' | ');
  return failed;
}

/** 阈值判定（纯函数）：ok=false 永远不告警（fail-open） */
export function shouldWarnMemory(info: MemoryPressureInfo): boolean {
  if (!info.ok) return false;
  const total: number = info.memTotalMb;
  if (total <= 0) return false;
  if (info.source === 'procfs') {
    // 绝对阈值与比例阈值取「与」（等价于 min）：比例判据只在低于绝对阈值时才会额外收紧，
    // 避免大内存设备正常态（如 11592MB 总量、可用 2818MB=24.3%）每次冷启动都误报弹窗。
    const warnMb: number = Math.min(MEM_AVAIL_WARN_MB, total * MEM_AVAIL_WARN_RATIO);
    if (info.memAvailableMb < warnMb) return true;
    if (info.swapTotalMb > 0 && info.swapFreeMb < info.swapTotalMb * SWAP_FREE_WARN_RATIO) return true;
    return false;
  }
  // sysinfo 口径：freeram + bufferram 不含可回收 page cache，只按比例判据
  if (info.memAvailableMb < total * SYSINFO_FREE_WARN_RATIO) return true;
  if (info.swapTotalMb > 0 && info.swapFreeMb < info.swapTotalMb * SWAP_FREE_WARN_RATIO) return true;
  return false;
}

// ===== 启动内存门（严格串行：检查 + 告警确认完成后才允许加载 JVM/mpv）=====
// 门默认打开（兼容独立进程/未走主启动链路的场景）；EntryAbility 冷启动一开始就 closeMemoryGate()，
// 只有「检查完成且无需告警」或「告警弹窗用户已确认/兜底结束」后才 openMemoryGate()。
// JvmBoot 的所有启动入口（bootJvmAsync / ensureJvmForTvbox / startJvmWithChoice）在
// buildJvmEnv()（内部先创建 mpv 再启动 JVM）之前都 await waitMemoryGate()，从结构上保证
// 内存检查/提示与 JVM、mpv 原生加载不会并发进行。
let memoryGateClosed: boolean = false;
let memoryGateWaiters: Array<() => void> = [];

/** 冷启动开始内存检查时关闭内存门（EntryAbility 调用） */
export function closeMemoryGate(): void {
  memoryGateClosed = true;
}

/** 内存门是否仍关闭（JVM/mpv 尚未放行） */
export function isMemoryGateClosed(): boolean {
  return memoryGateClosed;
}

/** 检查通过（无需告警）或告警弹窗关闭后打开内存门，放行 JVM/mpv 加载 */
export function openMemoryGate(): void {
  if (!memoryGateClosed) return;
  memoryGateClosed = false;
  const waiters: Array<() => void> = memoryGateWaiters;
  memoryGateWaiters = [];
  for (const w of waiters) {
    try { w(); } catch (_e) {}
  }
}

/** 等待内存门打开；门已打开/未关闭时立即返回 */
export function waitMemoryGate(): Promise<void> {
  if (!memoryGateClosed) return Promise.resolve();
  return new Promise<void>((resolve: () => void): void => {
    memoryGateWaiters.push(resolve);
  });
}

// ===== 进程内单次检查（R1：冷启动只查一次，切后台回前台不重复）=====
let checkInFlight: Promise<MemoryPressureInfo> | null = null;
let lastInfo: MemoryPressureInfo | null = null;
let warnClaimed: boolean = false;

/** 启动检查入口（single-flight）：EntryAbility 与 HomePage 共享同一次读数，只打一条诊断日志 */
export function runMemoryGuardCheck(): Promise<MemoryPressureInfo> {
  if (checkInFlight === null) {
    checkInFlight = checkMemoryPressure().then((info: MemoryPressureInfo): MemoryPressureInfo => {
      lastInfo = info;
      if (info.ok) {
        const warn: boolean = info.level === 'high';
        hilog.info(LOG_DOMAIN, LOG_TAG,
          '[MemoryGuard] avail=%{public}dMB total=%{public}dMB swapFree=%{public}dMB level=%{public}s warn=%{public}s source=%{public}s',
          info.memAvailableMb, info.memTotalMb, info.swapFreeMb, info.level, String(warn), info.source);
      } else {
        hilog.warn(LOG_DOMAIN, LOG_TAG, '[MemoryGuard] read failed: %{public}s', info.raw);
      }
      return info;
    });
  }
  return checkInFlight;
}

/** 最近一次检查结果（未检查时为 null） */
export function getLastMemoryPressureInfo(): MemoryPressureInfo | null {
  return lastInfo;
}

/** 领取一次告警展示权：同一进程只弹一次；压力不高或已被领取返回 false */
export function claimMemoryWarn(info: MemoryPressureInfo): boolean {
  if (warnClaimed || !shouldWarnMemory(info)) return false;
  warnClaimed = true;
  return true;
}

// ===== 提示弹窗（轻量：纯文本 + 单按钮，不加载图片、不发请求）=====
class MemoryWarnDialogParams {
  title: string = MEMORY_WARN_TITLE;
  body: string = MEMORY_WARN_TEXT + '\n' + MEMORY_WARN_EXTRA;
  detail: string = '';
  controller: promptAction.DialogController;
  onDone: () => void;

  constructor(controller: promptAction.DialogController, onDone: () => void, detail: string) {
    this.controller = controller;
    this.onDone = onDone;
    this.detail = detail;
  }
}

@Builder
function MemoryWarnDialogContent(params: MemoryWarnDialogParams): void {
  Column({ space: 12 }) {
    Text(params.title)
      .fontSize(20)
      .fontWeight(FontWeight.Bold)
      .fontColor($r('app.color.font_primary'))
      .textAlign(TextAlign.Start)
      .width('100%')

    Text(params.body)
      .fontSize(15)
      .fontColor($r('app.color.font_primary'))
      .textAlign(TextAlign.Start)
      .lineHeight(24)
      .width('100%')
    if (params.detail.length > 0) {
      Text(params.detail)
        .fontSize(12)
        .fontColor($r('app.color.font_secondary'))
        .textAlign(TextAlign.Start)
        .width('100%')
    }

    Row() {
      Blank()
      Text('知道了')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.font_on_brand'))
        .backgroundColor($r('app.color.brand_fill'))
        .borderRadius(16)
        .padding({ left: 20, right: 20, top: 10, bottom: 10 })
        .height(44)
        .onClick(() => {
          // 先关闭弹窗再回调，避免回调里立即启动的后续流程与当前弹窗叠窗
          params.controller.close();
          params.onDone();
        })
    }
    .width('100%')
  }
  .width('100%')
  .padding(20)
  .backgroundColor($r('app.color.comp_background_card'))
  .borderRadius(20)
  .alignItems(HorizontalAlign.Start)
}

/**
 * 展示内存不足提示（R3/R4）：autoCancel=false，只有「知道了」一个确认动作；
 * 关闭后通过 onDone 通知调用方继续启动。打开失败也会回调 onDone，不阻断启动。
 */
export function showMemoryPressureDialog(uiContext: UIContext, info: MemoryPressureInfo, onDone?: () => void): void {
  let finished: boolean = false;
  const finish = (): void => {
    if (finished) return;
    finished = true;
    if (onDone) onDone();
  };
  try {
    const controller: promptAction.DialogController = new promptAction.DialogController();
    const detail: string = info.ok
      ? ('当前可用 ' + info.memAvailableMb + ' MB / 总计 ' + info.memTotalMb + ' MB')
      : '';
    const params: MemoryWarnDialogParams = new MemoryWarnDialogParams(controller, finish, detail);
    const content: ComponentContent<MemoryWarnDialogParams> =
      new ComponentContent<MemoryWarnDialogParams>(uiContext, wrapBuilder(MemoryWarnDialogContent), params);
    const options: promptAction.BaseDialogOptions = { autoCancel: false };
    uiContext.getPromptAction().openCustomDialogWithController(content, controller, options)
      .catch((_e: Error): void => { finish(); });
  } catch (_e) {
    finish();
  }
}
