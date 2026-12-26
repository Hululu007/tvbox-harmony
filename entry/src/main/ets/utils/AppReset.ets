/**
 * 应用数据重置：按类别清除配置、缓存、历史记录、收藏与本地文件。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PreferencesUtil } from './PreferencesUtil';
import { HistoryRepository, CollectRepository } from '../data/Database';
import { clearPlaybackTokenCache } from './PlaybackUrlResolver';
import { MagnetTaskManager } from '../service/MagnetTaskManager';
import { MagnetTrackerService } from '../service/MagnetTrackerService';

const DOMAIN: number = 0x0007;
const TAG: string = 'AppReset';

/** 可清除的数据类别，由用户在设置页勾选 */
export interface ClearDataOptions {
  subscription: boolean;  // 订阅配置
  jvmMode: boolean;       // 运行模式
  preferences: boolean;   // 其他偏好设置
  history: boolean;
  collect: boolean;
  files: boolean;
  cache: boolean;
  /** 磁力下载：任务列表、元数据、fastresume 与已下载数据（可选，兼容旧调用方） */
  magnet?: boolean;
}

/** 订阅配置类 key：订阅地址/内容/历史、失败地址、CSP 入口 */
const SUBSCRIPTION_KEYS: string[] = [
  'config_json', 'config_url', 'config_history', 'config_history_names',
  'config_lines_v1', 'config_line_scan_records_v1', 'failed_config_urls'
];
const SUBSCRIPTION_PREFIXES: string[] = ['csp_entry_'];

/** 运行模式类 key：JVM/JIT 与 Node.js 运行模式 */
const JVM_KEYS: string[] = [
  'jvm_run_mode', 'jvm_jit_pending', 'jvm_jit_retry_v2',
  'jvm_jit_trial', 'jvm_probe', 'jvm_restart_expected',
  'node_run_mode'
];
const JVM_PREFIXES: string[] = ['jvm_'];

function matchKey(key: string, exact: string[], prefixes: string[]): boolean {
  for (let i: number = 0; i < exact.length; i++) {
    if (key === exact[i]) return true;
  }
  for (let i: number = 0; i < prefixes.length; i++) {
    if (key.startsWith(prefixes[i])) return true;
  }
  return false;
}

function clearDirectory(dirPath: string): boolean {
  if (dirPath.length === 0) return true;
  let ok: boolean = true;
  try {
    if (!fs.accessSync(dirPath)) return true;
  } catch (_eAccess) {
    return true;
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(dirPath);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'listFileSync failed: %{public}s', JSON.stringify(e) ?? '');
    return false;
  }
  for (let i: number = 0; i < names.length; i++) {
    const name: string = names[i];
    const child: string = name.startsWith(dirPath) ? name : dirPath + '/' + name;
    try {
      fs.rmdirSync(child);
    } catch (_eDir) {
      try {
        fs.unlinkSync(child);
      } catch (eFile) {
        ok = false;
        hilog.error(DOMAIN, TAG, 'remove failed: %{public}s %{public}s', child, JSON.stringify(eFile) ?? '');
      }
    }
  }
  return ok;
}

/**
 * 按用户选择清除应用持久化数据。
 * 偏好按 key 精确切分：订阅配置 / 运行模式 / 其他偏好互不影响。
 * 返回空字符串表示所选项目全部成功；否则返回失败项描述。
 */
export async function resetAppDataSelective(ctx: common.UIAbilityContext,
  options: ClearDataOptions): Promise<string> {
  const errors: string[] = [];
  clearPlaybackTokenCache();
  const wantSubscription: boolean = options.subscription;
  const wantJvm: boolean = options.jvmMode;
  const wantOtherPrefs: boolean = options.preferences;

  if (wantSubscription || wantJvm || wantOtherPrefs) {
    try {
      const all: Record<string, Object> = await PreferencesUtil.getAll();
      const subKeys: string[] = [];
      const jvmKeys: string[] = [];
      const otherKeys: string[] = [];
      const keys: string[] = Object.keys(all);
      for (let i: number = 0; i < keys.length; i++) {
        const key: string = keys[i];
        if (matchKey(key, SUBSCRIPTION_KEYS, SUBSCRIPTION_PREFIXES)) {
          if (wantSubscription) subKeys.push(key);
        } else if (matchKey(key, JVM_KEYS, JVM_PREFIXES)) {
          if (wantJvm) jvmKeys.push(key);
        } else if (wantOtherPrefs) {
          otherKeys.push(key);
        }
      }
      if (subKeys.length > 0) {
        if (!await PreferencesUtil.deleteKeys(subKeys)) errors.push('订阅配置');
      }
      if (jvmKeys.length > 0) {
        if (!await PreferencesUtil.deleteKeys(jvmKeys)) errors.push('运行模式');
      }
      if (otherKeys.length > 0) {
        if (!await PreferencesUtil.deleteKeys(otherKeys)) errors.push('偏好设置');
      }
    } catch (_ePref) {
      errors.push('偏好设置');
    }
  }

  if (options.history) {
    try {
      await HistoryRepository.clearAll();
    } catch (_eHistory) {
      errors.push('观看历史');
    }
  }
  if (options.collect) {
    try {
      await CollectRepository.clearAll();
    } catch (_eCollect) {
      errors.push('收藏');
    }
  }
  if (options.magnet === true) {
    try {
      const mgr: MagnetTaskManager = MagnetTaskManager.getInstance();
      let ok: boolean = mgr.clearAll(true, ctx.filesDir + '/torrents');
      // libtorrent remove_torrent 为异步操作，稍后再扫一次目录，清理释放句柄瞬间仍可能残留的文件
      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 250); });
      if (!mgr.clearAll(true, ctx.filesDir + '/torrents')) ok = false;
      if (!ok) errors.push('磁力下载');
    } catch (_eMagnet) {
      errors.push('磁力下载');
    }
    try {
      // 重置 tracker 同步状态与订阅源，避免 24h 内误判已同步而不再拉取
      await MagnetTrackerService.getInstance().resetForClear(true);
      // 清理完成后重新拉取一次活跃 tracker（不阻塞清理流程，失败会在后续进入磁力页时重试）
      if (!options.files) {
        MagnetTrackerService.getInstance().maybeAutoUpdate(ctx).catch((): void => {});
      }
    } catch (_eTrackerPref) {}
  }
  if (options.files) {
    if (!clearDirectory(ctx.filesDir)) errors.push('应用文件');
  }
  if (options.cache) {
    if (!clearDirectory(ctx.cacheDir)) errors.push('缓存');
  }
  return errors.join('、');
}

/** 清除全部数据（保留给可能存在的其他调用方） */
export async function resetAppData(ctx: common.UIAbilityContext): Promise<string> {
  return resetAppDataSelective(ctx, {
    subscription: true, jvmMode: true, preferences: true,
    history: true, collect: true, files: true, cache: true, magnet: true
  });
}
