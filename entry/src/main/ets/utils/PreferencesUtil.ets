/**
 * 偏好存储工具 - 基于 @ohos.data.preferences
 * 用于存储配置 URL、当前源、历史记录等
 */
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';

const PREF_NAME = 'weiyingshi_prefs';
let prefStore: preferences.Preferences | null = null;
let injectedContext: common.UIAbilityContext | null = null;

async function getStore(): Promise<preferences.Preferences> {
  if (prefStore) return prefStore;
  // 优先使用 EntryAbility 注入的 context；否则回退 getContext()（在早期生命周期可能为 undefined）
  // getContext() 在早期生命周期可能返回 undefined，不能只靠 as 断言掩盖
  let context: common.UIAbilityContext | null = injectedContext;
  if (context === null) {
    try {
      context = getContext() as common.UIAbilityContext;
    } catch (_eCtx) {
      context = null;
    }
  }
  if (context === null) {
    throw new Error('preferences context not ready');
  }
  prefStore = await preferences.getPreferences(context, PREF_NAME);
  return prefStore;
}

async function getStoreFresh(): Promise<preferences.Preferences> {
  let context: common.UIAbilityContext | null = injectedContext;
  if (context === null) {
    try {
      context = getContext() as common.UIAbilityContext;
    } catch (_eCtx) {
      context = null;
    }
  }
  if (context === null) {
    throw new Error('preferences context not ready');
  }
  await preferences.removePreferencesFromCache(context, PREF_NAME);
  prefStore = await preferences.getPreferences(context, PREF_NAME);
  return prefStore;
}

export function setPreferencesContext(ctx: common.UIAbilityContext): void {
  injectedContext = ctx;
}

/** 供非 UI 模块（如 ApiConfig）拿 filesDir 用 */
export function getInjectedContext(): common.UIAbilityContext | null {
  return injectedContext;
}

/**
 * 偏好存储工具。
 *
 * 原来整个类没有任何 try-catch：context 未就绪时 getStore() 会 throw，
 * put/flush 失败也 throw。ThemeManager.applyMode 等调用方直接 await 不捕获，
 * 于是"设置看着改成功、重启又回退"还会抛未处理拒绝。
 * 现在每个方法吞掉底层异常：写失败返回 false、读失败返回默认值。
 */
export class PreferencesUtil {
  static async put(key: string, value: string): Promise<boolean> {
    try {
      const store = await getStore();
      await store.put(key, value);
      await store.flush();
      return true;
    } catch (_e) {
      return false;
    }
  }

  static async get(key: string, defaultValue: string): Promise<string> {
    try {
      const store = await getStore();
      return await store.get(key, defaultValue) as string;
    } catch (_e) {
      return defaultValue;
    }
  }

  /** 跨进程场景先清缓存再读，避免另一进程写入后本进程仍读到旧值 */
  static async getFresh(key: string, defaultValue: string): Promise<string> {
    try {
      const store = await getStoreFresh();
      return await store.get(key, defaultValue) as string;
    } catch (_e) {
      return defaultValue;
    }
  }

  /** 跨进程场景先清缓存再写，保证另一个进程下次读到最新值 */
  static async putFresh(key: string, value: string): Promise<boolean> {
    try {
      const store = await getStoreFresh();
      await store.put(key, value);
      await store.flush();
      return true;
    } catch (_e) {
      return false;
    }
  }

  /** 取全部偏好项（备份服务用）；失败返回空对象 */
  static async getAll(): Promise<Record<string, Object>> {
    try {
      const store = await getStore();
      return await store.getAll() as Record<string, Object>;
    } catch (_e) {
      return {};
    }
  }

  static getSync(key: string, defaultValue: string): string {
    try {
      if (prefStore) {
        return prefStore.getSync(key, defaultValue) as string;
      }
    } catch (_e) {}
    return defaultValue;
  }

  static async putInt(key: string, value: number): Promise<boolean> {
    try {
      const store = await getStore();
      await store.put(key, value);
      await store.flush();
      return true;
    } catch (_e) {
      return false;
    }
  }

  static async getInt(key: string, defaultValue: number): Promise<number> {
    try {
      const store = await getStore();
      return await store.get(key, defaultValue) as number;
    } catch (_e) {
      return defaultValue;
    }
  }

  static getIntSync(key: string, defaultValue: number): number {
    try {
      if (prefStore) {
        return prefStore.getSync(key, defaultValue) as number;
      }
    } catch (_e) {}
    return defaultValue;
  }

  static async putBool(key: string, value: boolean): Promise<boolean> {
    try {
      const store = await getStore();
      await store.put(key, value);
      await store.flush();
      return true;
    } catch (_e) {
      return false;
    }
  }

  static async getBool(key: string, defaultValue: boolean): Promise<boolean> {
    try {
      const store = await getStore();
      return await store.get(key, defaultValue) as boolean;
    } catch (_e) {
      return defaultValue;
    }
  }

  static getBoolSync(key: string, defaultValue: boolean): boolean {
    try {
      if (prefStore) {
        return prefStore.getSync(key, defaultValue) as boolean;
      }
    } catch (_e) {}
    return defaultValue;
  }

  static async delete(key: string): Promise<boolean> {
    try {
      const store = await getStore();
      await store.delete(key);
      await store.flush();
      return true;
    } catch (_e) {
      return false;
    }
  }

  static async has(key: string): Promise<boolean> {
    try {
      const store = await getStore();
      return await store.has(key);
    } catch (_e) {
      return false;
    }
  }

  /** 按 key 集合批量删除（一次 flush），用于按类别精确清除偏好 */
  static async deleteKeys(keys: string[]): Promise<boolean> {
    try {
      if (keys.length === 0) return true;
      const store = await getStore();
      for (let i: number = 0; i < keys.length; i++) {
        await store.delete(keys[i]);
      }
      await store.flush();
      prefStore = null;
      return true;
    } catch (_e) {
      return false;
    }
  }

  /** 清空全部偏好设置（恢复初始状态用） */
  static async clearAll(): Promise<boolean> {
    try {
      const store = await getStore();
      await store.clear();
      await store.flush();
      prefStore = null;
      return true;
    } catch (_e) {
      return false;
    }
  }
}
