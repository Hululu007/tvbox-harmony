/**
 * HarmonyOS 7 沉浸光感（液态玻璃）配置与场景映射。
 *
 * 参考 legado-harmony 的 ImmersiveMaterialConfig：
 * - 每个界面部位一条配置（档位、深色叠色、阴影、交互高光、低算力降级）
 * - materialFor(scene) 内部读用户总开关 / 深色态 / 设备算力
 * - 内容区组件不在系统材质生效范围，使用 blurStyleFor + tintFor 手工玻璃
 *
 * 注意：systemMaterial 只接受 Undefined | Material，null 会编译失败。
 */
import { uiMaterial } from '@kit.ArkUI';
import { MaterialPrefs } from './MaterialPrefs';

const APP_DARK_MODE_KEY: string = 'isDarkMode';

export enum GlassScene {
  APP_TOP_BAR = 0,
  BOTTOM_TAB_BAR = 1,
  FLOATING_PILL = 2,
  PANEL = 3,
  CARD = 4,
  MODAL_SHEET = 5,
  POPUP_MENU = 6
}

export enum MaterialTone {
  ULTRA_THIN = 0,
  THIN = 1,
  REGULAR = 2,
  THICK = 3,
  ULTRA_THICK = 4
}

export class MaterialGlobalConfig {
  enabled: boolean = true;
  intensityShift: number = 0;
  darkGlassEnabled: boolean = true;
  allowOnLowPower: boolean = false;

  constructor(enabled: boolean, intensityShift: number, darkGlassEnabled: boolean, allowOnLowPower: boolean) {
    this.enabled = enabled;
    this.intensityShift = intensityShift;
    this.darkGlassEnabled = darkGlassEnabled;
    this.allowOnLowPower = allowOnLowPower;
  }
}

/** 单个界面部位的材质配置 */
export class MaterialSceneConfig {
  scene: GlassScene = GlassScene.APP_TOP_BAR;
  key: string = '';
  displayName: string = '';
  tone: MaterialTone = MaterialTone.REGULAR;
  lowPowerTone: MaterialTone | null = MaterialTone.THIN;
  /** 系统材质层叠色（0xAARRGGBB，0 表示不叠色） */
  tintColor: number = 0x00000000;
  darkTintColor: number = 0x00000000;
  /** 手工玻璃底色调（内容区 backgroundBlurStyle 用） */
  manualTintColor: number = 0x1AFFFFFF;
  manualDarkTintColor: number = 0x1FFFFFFF;
  colorInvert: boolean = false;
  applyShadow: boolean = false;
  interactive: boolean = false;

  constructor(scene: GlassScene, key: string, displayName: string, tone: MaterialTone,
    tintColor: number, darkTintColor: number, applyShadow: boolean) {
    this.scene = scene;
    this.key = key;
    this.displayName = displayName;
    this.tone = tone;
    this.tintColor = tintColor;
    this.darkTintColor = darkTintColor;
    this.applyShadow = applyShadow;
  }
}

export class ImmersiveMaterialConfig {
  static defaults(): MaterialGlobalConfig {
    return new MaterialGlobalConfig(true, 0, true, false);
  }

  static isSupported(): boolean {
    try {
      return uiMaterial.isImmersiveMaterialSupported();
    } catch (_e) {
      return false;
    }
  }

  static getDeviceLevel(): uiMaterial.MaterialLevel {
    try {
      return uiMaterial.getGlobalMaterialLevel();
    } catch (_e) {
      return uiMaterial.MaterialLevel.SMOOTH;
    }
  }

  static scenes(): MaterialSceneConfig[] {
    const list: MaterialSceneConfig[] = [];

    const top: MaterialSceneConfig = new MaterialSceneConfig(
      GlassScene.APP_TOP_BAR, 'app_top_bar', '应用页顶部栏',
      MaterialTone.ULTRA_THIN, 0x00000000, 0x59121212, false);
    top.manualTintColor = 0x1AFFFFFF;
    top.manualDarkTintColor = 0x1A000000;
    list.push(top);

    const bottom: MaterialSceneConfig = new MaterialSceneConfig(
      GlassScene.BOTTOM_TAB_BAR, 'bottom_tab_bar', '底部导航栏',
      MaterialTone.THIN, 0x52FFFFFF, 0x661A1A1A, true);
    bottom.manualTintColor = 0x1AFFFFFF;
    bottom.manualDarkTintColor = 0x1FFFFFFF;
    bottom.interactive = true;
    list.push(bottom);

    const pill: MaterialSceneConfig = new MaterialSceneConfig(
      GlassScene.FLOATING_PILL, 'floating_pill', '悬浮胶囊',
      MaterialTone.THICK, 0x33FFFFFF, 0x591A1A1A, false);
    pill.manualTintColor = 0x1AFFFFFF;
    pill.manualDarkTintColor = 0x1FFFFFFF;
    pill.interactive = true;
    list.push(pill);

    const panel: MaterialSceneConfig = new MaterialSceneConfig(
      GlassScene.PANEL, 'panel', '面板/侧栏',
      MaterialTone.THICK, 0x00000000, 0x661A1A1A, true);
    panel.manualTintColor = 0xB3FFFFFF;
    panel.manualDarkTintColor = 0xB3000000;
    list.push(panel);

    const card: MaterialSceneConfig = new MaterialSceneConfig(
      GlassScene.CARD, 'card', '卡片',
      MaterialTone.THICK, 0x26FFFFFF, 0x661A1A1A, true);
    card.manualTintColor = 0xB3FFFFFF;
    card.manualDarkTintColor = 0xB3000000;
    list.push(card);

    const modal: MaterialSceneConfig = new MaterialSceneConfig(
      GlassScene.MODAL_SHEET, 'modal_sheet', '弹窗/底部面板',
      MaterialTone.ULTRA_THICK, 0x00000000, 0x8C121212, true);
    modal.manualTintColor = 0xCCFFFFFF;
    modal.manualDarkTintColor = 0xCC000000;
    list.push(modal);

    const menu: MaterialSceneConfig = new MaterialSceneConfig(
      GlassScene.POPUP_MENU, 'popup_menu', '弹出菜单',
      MaterialTone.THICK, 0x00000000, 0x661A1A1A, true);
    menu.manualTintColor = 0xCCFFFFFF;
    menu.manualDarkTintColor = 0xCC000000;
    menu.interactive = true;
    list.push(menu);

    return list;
  }

  static forScene(scene: GlassScene): MaterialSceneConfig {
    const all: MaterialSceneConfig[] = ImmersiveMaterialConfig.scenes();
    for (let i = 0; i < all.length; i++) {
      if (all[i].scene === scene) {
        return all[i];
      }
    }
    return all[0];
  }

  static currentDark(): boolean {
    const v: boolean | undefined = AppStorage.get<boolean>(APP_DARK_MODE_KEY);
    return v === undefined ? false : v;
  }

  static enabled(scene: GlassScene, global?: MaterialGlobalConfig): boolean {
    const cfg: MaterialGlobalConfig = global === undefined ? MaterialPrefs.current() : global;
    if (!cfg.enabled) {
      return false;
    }
    if (!ImmersiveMaterialConfig.isSupported()) {
      return false;
    }
    if (ImmersiveMaterialConfig.getDeviceLevel() === uiMaterial.MaterialLevel.SMOOTH && !cfg.allowOnLowPower) {
      return false;
    }
    return true;
  }

  static styleOf(tone: MaterialTone): uiMaterial.ImmersiveStyle {
    switch (tone) {
      case MaterialTone.ULTRA_THIN:
        return uiMaterial.ImmersiveStyle.ULTRA_THIN;
      case MaterialTone.THIN:
        return uiMaterial.ImmersiveStyle.THIN;
      case MaterialTone.THICK:
        return uiMaterial.ImmersiveStyle.THICK;
      case MaterialTone.ULTRA_THICK:
        return uiMaterial.ImmersiveStyle.ULTRA_THICK;
      default:
        return uiMaterial.ImmersiveStyle.REGULAR;
    }
  }

  static shiftTone(tone: MaterialTone, shift: number): MaterialTone {
    let v: number = tone + shift;
    if (v < MaterialTone.ULTRA_THIN) {
      v = MaterialTone.ULTRA_THIN;
    }
    if (v > MaterialTone.ULTRA_THICK) {
      v = MaterialTone.ULTRA_THICK;
    }
    return v as MaterialTone;
  }

  static resolveTone(scene: GlassScene, global?: MaterialGlobalConfig): MaterialTone {
    const cfg: MaterialGlobalConfig = global === undefined ? MaterialPrefs.current() : global;
    const sc: MaterialSceneConfig = ImmersiveMaterialConfig.forScene(scene);
    const level: uiMaterial.MaterialLevel = ImmersiveMaterialConfig.getDeviceLevel();
    let base: MaterialTone = sc.tone;
    if (level === uiMaterial.MaterialLevel.SMOOTH) {
      base = sc.lowPowerTone !== null ? sc.lowPowerTone : ImmersiveMaterialConfig.shiftTone(sc.tone, -1);
    } else if (level === uiMaterial.MaterialLevel.GENTLE && base === MaterialTone.ULTRA_THICK) {
      base = MaterialTone.THICK;
    }
    return ImmersiveMaterialConfig.shiftTone(base, cfg.intensityShift);
  }

  static tintFor(scene: GlassScene, darkTheme?: boolean, global?: MaterialGlobalConfig): number {
    const cfg: MaterialGlobalConfig = global === undefined ? MaterialPrefs.current() : global;
    const sc: MaterialSceneConfig = ImmersiveMaterialConfig.forScene(scene);
    const dark: boolean = darkTheme === undefined ? ImmersiveMaterialConfig.currentDark() : darkTheme;
    if (dark && cfg.darkGlassEnabled) {
      return sc.darkTintColor;
    }
    return sc.tintColor;
  }

  static manualTintFor(scene: GlassScene, darkTheme?: boolean, global?: MaterialGlobalConfig): number {
    const cfg: MaterialGlobalConfig = global === undefined ? MaterialPrefs.current() : global;
    const sc: MaterialSceneConfig = ImmersiveMaterialConfig.forScene(scene);
    const dark: boolean = darkTheme === undefined ? ImmersiveMaterialConfig.currentDark() : darkTheme;
    const base: number = (dark && cfg.darkGlassEnabled) ? sc.manualDarkTintColor : sc.manualTintColor;
    // 材质强度（更薄/标准/更厚）同时作用于手工玻璃透明度：
    // 相对原始档位每差一档调整 30% alpha，让强度选择有可见变化
    const resolved: MaterialTone = ImmersiveMaterialConfig.resolveTone(scene, cfg);
    const diff: number = (resolved as number) - (sc.tone as number);
    if (diff === 0) {
      return base;
    }
    const factor: number = Math.max(0.2, 1 + diff * 0.6);
    const alpha: number = Math.floor(((base >>> 24) & 0xFF) * factor);
    const a: number = Math.max(0, Math.min(255, alpha));
    return ((a << 24) | (base & 0x00FFFFFF)) >>> 0;
  }

  static materialFor(scene: GlassScene): uiMaterial.ImmersiveMaterial | undefined {
    const cfg: MaterialGlobalConfig = MaterialPrefs.current();
    if (!ImmersiveMaterialConfig.enabled(scene, cfg)) {
      return undefined;
    }
    const sc: MaterialSceneConfig = ImmersiveMaterialConfig.forScene(scene);
    const options: uiMaterial.ImmersiveOptions = {
      style: ImmersiveMaterialConfig.styleOf(ImmersiveMaterialConfig.resolveTone(scene, cfg)),
      colorInvert: sc.colorInvert,
      applyShadow: sc.applyShadow,
      interactive: sc.interactive
    };
    const tint: number = ImmersiveMaterialConfig.tintFor(scene, ImmersiveMaterialConfig.currentDark(), cfg);
    if (tint !== 0x00000000) {
      options.materialColor = tint;
    }
    return new uiMaterial.ImmersiveMaterial(options);
  }

  static diagnose(scene: GlassScene): string {
    const cfg: MaterialGlobalConfig = MaterialPrefs.current();
    const sc: MaterialSceneConfig = ImmersiveMaterialConfig.forScene(scene);
    if (!cfg.enabled) {
      return '材质总开关已关闭';
    }
    if (!ImmersiveMaterialConfig.isSupported()) {
      return '当前设备不支持沉浸光感，走手工玻璃兜底';
    }
    if (ImmersiveMaterialConfig.getDeviceLevel() === uiMaterial.MaterialLevel.SMOOTH && !cfg.allowOnLowPower) {
      return '低算力设备且未允许低算力材质，走手工玻璃兜底';
    }
    return `材质生效：${sc.displayName}`;
  }

  /** 设置页诊断文案：顶部栏和底部导航栏都要体现 */
  static diagnoseSummary(): string {
    const base: string = ImmersiveMaterialConfig.diagnose(GlassScene.APP_TOP_BAR);
    if (!base.startsWith('材质生效：')) { return base; }
    const top: string = ImmersiveMaterialConfig.forScene(GlassScene.APP_TOP_BAR).displayName;
    const bottom: string = ImmersiveMaterialConfig.forScene(GlassScene.BOTTOM_TAB_BAR).displayName;
    return `材质生效：${top}、${bottom}等`;
  }
}

/** 手工玻璃（backgroundBlurStyle）档位；液态玻璃总开关关闭时返回 NONE（纯平底） */
export function blurStyleFor(scene: GlassScene, _revision?: number): BlurStyle {
  if (!MaterialPrefs.current().enabled) {
    return BlurStyle.NONE;
  }
  const tone: MaterialTone = ImmersiveMaterialConfig.resolveTone(scene);
  switch (tone) {
    case MaterialTone.ULTRA_THIN:
      return BlurStyle.COMPONENT_ULTRA_THIN;
    case MaterialTone.THIN:
      return BlurStyle.COMPONENT_THIN;
    case MaterialTone.REGULAR:
      return BlurStyle.COMPONENT_REGULAR;
    case MaterialTone.THICK:
      return BlurStyle.COMPONENT_THICK;
    case MaterialTone.ULTRA_THICK:
      return BlurStyle.COMPONENT_ULTRA_THICK;
    default:
      return BlurStyle.COMPONENT_THICK;
  }
}

export function blurOptions(isDark: boolean): BackgroundBlurStyleOptions {
  return {
    colorMode: isDark ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
    adaptiveColor: AdaptiveColor.DEFAULT,
    scale: 1.0
  };
}

export function tintFor(scene: GlassScene, _revision?: number): ResourceColor {
  if (!MaterialPrefs.current().enabled) {
    // 关闭液态玻璃：退回实色卡片底，去掉半透明与模糊
    return ImmersiveMaterialConfig.currentDark() ? 0xFF1C1C1E : 0xFFFFFFFF;
  }
  return ImmersiveMaterialConfig.manualTintFor(scene);
}

/** 当前档位相对该部位基础档位的偏移（-1 更薄 / 0 标准 / +1 更厚，含低算力降档） */
export function toneShiftFor(scene: GlassScene, _revision?: number): number {
  const cfg: MaterialGlobalConfig = MaterialPrefs.current();
  const sc: MaterialSceneConfig = ImmersiveMaterialConfig.forScene(scene);
  const resolved: MaterialTone = ImmersiveMaterialConfig.resolveTone(scene, cfg);
  return (resolved as number) - (sc.tone as number);
}

/** 沉浸辉光强度系数：随材质强度档位变化（0.4 ~ 1.6） */
export function glowOpacityFor(scene: GlassScene, _revision?: number): number {
  if (!MaterialPrefs.current().enabled) {
    return 0;
  }
  const shift: number = toneShiftFor(scene);
  return Math.max(0.4, Math.min(1.6, 1 + shift * 0.35));
}

export function materialFor(scene: GlassScene, _revision?: number): uiMaterial.ImmersiveMaterial | undefined {
  return ImmersiveMaterialConfig.materialFor(scene);
}

export function materialOrUndefined(scene: GlassScene, enabled: boolean = true): uiMaterial.ImmersiveMaterial | undefined {
  if (!enabled) {
    return undefined;
  }
  return ImmersiveMaterialConfig.materialFor(scene);
}
