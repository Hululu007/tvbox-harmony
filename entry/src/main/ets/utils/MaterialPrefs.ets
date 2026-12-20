/**
 * 沉浸材质用户配置：Preferences 落盘 + AppStorage 同步读。
 * 参考 legado-harmony/theme/MaterialPrefs。
 */
import { common } from '@kit.AbilityKit';
import { PreferencesUtil } from './PreferencesUtil';
import { ImmersiveMaterialConfig, MaterialGlobalConfig } from './MaterialSpec';

export const MATERIAL_CONFIG_KEY: string = 'materialGlobalConfig';
const PREF_ENABLED: string = 'material_enabled';
const PREF_INTENSITY: string = 'material_intensity';
const PREF_DARK_GLASS: string = 'material_dark_glass';
const PREF_LOW_POWER: string = 'material_low_power';

export class MaterialPrefs {
  private static cached: MaterialGlobalConfig | null = null;

  static current(): MaterialGlobalConfig {
    if (MaterialPrefs.cached !== null) {
      return MaterialPrefs.cached;
    }
    const stored: MaterialGlobalConfig | undefined = AppStorage.get<MaterialGlobalConfig>(MATERIAL_CONFIG_KEY);
    if (stored !== undefined) {
      MaterialPrefs.cached = stored;
      return stored;
    }
    const fallback: MaterialGlobalConfig = ImmersiveMaterialConfig.defaults();
    MaterialPrefs.cached = fallback;
    AppStorage.setOrCreate<MaterialGlobalConfig>(MATERIAL_CONFIG_KEY, fallback);
    return fallback;
  }

  static async load(_context: common.UIAbilityContext): Promise<MaterialGlobalConfig> {
    const fallback: MaterialGlobalConfig = ImmersiveMaterialConfig.defaults();
    try {
      const cfg: MaterialGlobalConfig = new MaterialGlobalConfig(
        await PreferencesUtil.getBool(PREF_ENABLED, fallback.enabled),
        await PreferencesUtil.getInt(PREF_INTENSITY, fallback.intensityShift),
        await PreferencesUtil.getBool(PREF_DARK_GLASS, fallback.darkGlassEnabled),
        await PreferencesUtil.getBool(PREF_LOW_POWER, fallback.allowOnLowPower)
      );
      MaterialPrefs.apply(cfg);
      return cfg;
    } catch (_e) {
      MaterialPrefs.apply(fallback);
      return fallback;
    }
  }

  static async save(_context: common.UIAbilityContext, cfg: MaterialGlobalConfig): Promise<void> {
    MaterialPrefs.apply(cfg);
    await PreferencesUtil.putBool(PREF_ENABLED, cfg.enabled);
    await PreferencesUtil.putInt(PREF_INTENSITY, cfg.intensityShift);
    await PreferencesUtil.putBool(PREF_DARK_GLASS, cfg.darkGlassEnabled);
    await PreferencesUtil.putBool(PREF_LOW_POWER, cfg.allowOnLowPower);
  }

  static apply(cfg: MaterialGlobalConfig): void {
    MaterialPrefs.cached = cfg;
    AppStorage.setOrCreate<MaterialGlobalConfig>(MATERIAL_CONFIG_KEY, cfg);
    // 材质配置变更计数：页面/组件用 @StorageProp('materialRevision') 订阅以触发重绘
    const prev: number | undefined = AppStorage.get<number>('materialRevision');
    AppStorage.setOrCreate<number>('materialRevision', (prev === undefined ? 0 : prev) + 1);
  }
}
