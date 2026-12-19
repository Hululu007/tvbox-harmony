/**
 * 应用数据重置：清除全部配置、缓存、历史记录、收藏与本地文件，恢复安装初始状态。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PreferencesUtil } from './PreferencesUtil';
import { HistoryRepository, CollectRepository } from '../data/Database';

const DOMAIN: number = 0x0007;
const TAG: string = 'AppReset';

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
 * 清除应用所有持久化数据。
 * 返回空字符串表示全部成功；否则返回失败项描述。
 */
export async function resetAppData(ctx: common.UIAbilityContext): Promise<string> {
  const errors: string[] = [];
  let prefOk: boolean = false;
  try {
    prefOk = await PreferencesUtil.clearAll();
  } catch (_ePref) {
    prefOk = false;
  }
  if (!prefOk) errors.push('偏好设置');

  try {
    await HistoryRepository.clearAll();
  } catch (_eHistory) {
    errors.push('观看历史');
  }
  try {
    await CollectRepository.clearAll();
  } catch (_eCollect) {
    errors.push('收藏');
  }
  if (!clearDirectory(ctx.filesDir)) errors.push('应用文件');
  if (!clearDirectory(ctx.cacheDir)) errors.push('缓存');
  return errors.join('、');
}
