/**
 * 搜索并发能力探测（多线程搜索的「按机器自动定线程数」）。
 *
 * ## 为什么不是直接读 CPU 核数
 *
 * HarmonyOS NEXT 把 `/proc/cpuinfo`、`/sys/devices/system/cpu` 全部拦在沙箱外
 * （真机实测：连 hdc shell 都是 Permission denied），App 侧拿不到核数；
 * SDK 也没有 `getCpuCount()` 这类接口。系统真正给应用开放的能力信号是
 * `deviceInfo.performanceClass`（API 19+，HIGH / MEDIUM / LOW）与设备类型，
 * 这两个就是「这台机器大概能扛多少并发」的官方口径。
 *
 * ## 策略
 *
 *   性能等级 HIGH   → 12 并发
 *   性能等级 MEDIUM → 8 并发
 *   性能等级 LOW    → 4 并发
 *   探测不到        → 6 并发（沿用历史默认值）
 *
 * 再按设备类型修正：2in1/PC +4，平板 +2，车机/电视封顶 6，手表封顶 3，
 * 最后夹到 [3, 16]（上限从 24 下调，全扫几千源时要给详情页留内存余量）。
 *
 * 为什么上限不是更高：并发瓶颈在源站点的响应，不在本机；开太大只会让
 * 上千个慢源把内存和 socket 占满（全扫几千源时闪退的教训），尤其点进
 * 详情页会和详情页的详情/目录/封面请求叠加。
 */

import { deviceInfo } from '@kit.BasicServicesKit';

/** 搜索并发下限：再低就退化成串行，多源搜索没有意义 */
export const SEARCH_CONCURRENCY_MIN: number = 3;

/** 搜索并发上限：与 ViewModel 的 SEARCH_MAX_CONCURRENCY 保持一致 */
export const SEARCH_CONCURRENCY_MAX: number = 16;

/** 探测不到性能等级时的并发（历史默认值） */
export const SEARCH_CONCURRENCY_FALLBACK: number = 6;

/** 一台设备的搜索并发决策 */
export class DeviceSearchCapacity {
  /** 最终并发数（已按设备类型修正并夹取） */
  concurrency: number = SEARCH_CONCURRENCY_FALLBACK;
  /** high / medium / low / unknown */
  tier: string = 'unknown';
  /** phone / tablet / 2in1 / tv / wearable / car / unknown */
  deviceClass: string = 'unknown';
  /** 人类可读的决策说明（打日志 / 设置页展示） */
  reason: string = '';
}

/** performanceClass 数值 → 等级名（0/1/2 对应 HIGH/MEDIUM/LOW） */
function tierOf(value: number): string {
  if (value === 0) {
    return 'high';
  }
  if (value === 1) {
    return 'medium';
  }
  if (value === 2) {
    return 'low';
  }
  return 'unknown';
}

/** 等级 + 设备类型 → 并发数（纯函数，单测直接喂参数） */
export function concurrencyForTier(tier: string, deviceClass: string): number {
  let base: number = SEARCH_CONCURRENCY_FALLBACK;
  if (tier === 'high') {
    base = 12;
  } else if (tier === 'medium') {
    base = 8;
  } else if (tier === 'low') {
    base = 4;
  }
  // 设备类型修正：大屏/桌面通常散热更好，小型穿戴设备必须克制
  if (deviceClass === '2in1' || deviceClass === 'pc') {
    base += 4;
  } else if (deviceClass === 'tablet') {
    base += 2;
  } else if (deviceClass === 'wearable') {
    base = base < 3 ? base : 3;
  } else if (deviceClass === 'tv' || deviceClass === 'car') {
    base = base < 6 ? base : 6;
  }
  if (base < SEARCH_CONCURRENCY_MIN) {
    base = SEARCH_CONCURRENCY_MIN;
  }
  if (base > SEARCH_CONCURRENCY_MAX) {
    base = SEARCH_CONCURRENCY_MAX;
  }
  return base;
}

/**
 * 读 performanceClass 的数值档位：0 = HIGH / 1 = MEDIUM / 2 = LOW，-1 = 读不到。
 *
 * 注意不能把 `deviceInfo` 命名空间整体转成 ESObject（ArkTS 规则
 * arkts-no-ns-as-obj），只能逐字段访问并各自 try/catch。
 */
function readPerfClass(): number {
  try {
    const level: deviceInfo.PerformanceClassLevel = deviceInfo.performanceClass;
    if (level === deviceInfo.PerformanceClassLevel.CLASS_LEVEL_HIGH) {
      return 0;
    }
    if (level === deviceInfo.PerformanceClassLevel.CLASS_LEVEL_MEDIUM) {
      return 1;
    }
    if (level === deviceInfo.PerformanceClassLevel.CLASS_LEVEL_LOW) {
      return 2;
    }
    return -1;
  } catch (e) {
    return -1;
  }
}

/** 安全读 deviceType（低版本 / 测试环境里可能不存在或抛） */
function readDeviceType(): string {
  try {
    const v: string = deviceInfo.deviceType;
    return typeof v === 'string' ? v : '';
  } catch (e) {
    return '';
  }
}

/** 安全读 hardwareProfile */
function readHardwareProfile(): string {
  try {
    const v: string = deviceInfo.hardwareProfile;
    return typeof v === 'string' ? v : '';
  } catch (e) {
    return '';
  }
}

/**
 * 探测本机搜索并发。永不抛：任何一步失败都退回 6 并发。
 */
export function deviceSearchCapacity(): DeviceSearchCapacity {
  const out: DeviceSearchCapacity = new DeviceSearchCapacity();
  const tierValue: number = readPerfClass();
  const deviceType: string = readDeviceType();
  const hardwareProfile: string = readHardwareProfile();
  const tier: string = tierOf(tierValue);
  let deviceClass: string = deviceType.length > 0 ? deviceType : hardwareProfile;
  if (deviceClass.length === 0) {
    deviceClass = 'unknown';
  }
  out.tier = tier;
  out.deviceClass = deviceClass;
  out.concurrency = concurrencyForTier(tier, deviceClass);
  const tierText: string = tier === 'unknown' ? '未知（按默认）' : tier;
  out.reason = `性能等级 ${tierText} / 设备 ${deviceClass} → ${out.concurrency} 并发`;
  return out;
}

/** 源引擎权重：JVM / CPython / QuickJS 重引擎占 2 个槽位，CMS/T4/规则源占 1 个 */
export function engineWeightForApi(api: string): number {
  const lower: string = api.toLowerCase().trim();
  if (lower.startsWith('csp_') || lower.startsWith('guard_') ||
      /\.jar(\?|#|$)/.test(lower) || /\.py(\?|#|$)/.test(lower) ||
      /\.js(\?|#|$)/.test(lower) || lower.indexOf('drpy') >= 0 ||
      lower.indexOf('catvod') >= 0) {
    return 2;
  }
  return 1;
}

interface ScoredKey {
  key: string;
  score: number;
}

/** 按代价升序排序：轻引擎/历史快源优先，慢源与历史失败源后置 */
export function weightedSortKeys(keys: string[], scoreOf: (key: string) => number): string[] {
  const scored: ScoredKey[] = keys.map((k: string): ScoredKey => {
    return { key: k, score: scoreOf(k) };
  });
  scored.sort((a: ScoredKey, b: ScoredKey): number => a.score - b.score);
  return scored.map((x: ScoredKey): string => x.key);
}

/** 加权槽位池：重引擎源占 2 槽，避免多个 JVM/CPython/QuickJS 同时抢占内存 */
export class WeightedSlotPool {
  private total: number;
  private free: number;
  private waiters: Array<() => void> = [];

  constructor(total: number) {
    this.total = total > 0 ? total : 1;
    this.free = this.total;
  }

  async acquire(weight: number): Promise<void> {
    const w: number = weight > 1 ? 2 : 1;
    while (this.free < w) {
      await new Promise<void>((resolve: () => void): void => { this.waiters.push(resolve); });
    }
    this.free -= w;
  }

  release(weight: number): void {
    const w: number = weight > 1 ? 2 : 1;
    this.free = Math.min(this.total, this.free + w);
    const pending: Array<() => void> = this.waiters;
    this.waiters = [];
    for (const r of pending) { r(); }
  }
}
