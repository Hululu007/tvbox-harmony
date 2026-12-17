/**
 * HarmonyOS 7 沉浸光感（液态玻璃）场景映射。
 *
 * 用法：
 * - 在系统生效范围（Navigation 标题栏 / bindSheet / bindMenu / TabBar）用 materialFor(scene)；
 * - 在内容区只能用 backgroundBlurStyle(blurStyleFor(scene), blurOptions(isDark)) + 半透明 tintFor(scene)。
 *
 * 注意：systemMaterial 只接受 Undefined | Material，null 会编译失败。
 */
import { uiMaterial } from '@kit.ArkUI';

export enum GlassScene {
  APP_TOP_BAR,
  BOTTOM_TAB_BAR,
  FLOATING_PILL,
  PANEL,
  CARD,
  MODAL_SHEET
}

/** 手工玻璃（backgroundBlurStyle）档位：禁止写死 BlurStyle.Regular */
export function blurStyleFor(scene: GlassScene): BlurStyle {
  switch (scene) {
    case GlassScene.APP_TOP_BAR:
      return BlurStyle.COMPONENT_ULTRA_THIN;
    case GlassScene.BOTTOM_TAB_BAR:
    case GlassScene.FLOATING_PILL:
      return BlurStyle.COMPONENT_ULTRA_THICK;
    case GlassScene.PANEL:
    case GlassScene.CARD:
      return BlurStyle.COMPONENT_THICK;
    case GlassScene.MODAL_SHEET:
      return BlurStyle.COMPONENT_ULTRA_THICK;
    default:
      return BlurStyle.COMPONENT_THICK;
  }
}

/** 手工玻璃的 colorMode 必须跟随应用主题，不能跟随系统浅色 */
export function blurOptions(isDark: boolean): BackgroundBlurStyleOptions {
  return {
    colorMode: isDark ? ThemeColorMode.DARK : ThemeColorMode.LIGHT,
    adaptiveColor: AdaptiveColor.DEFAULT,
    scale: 1.0
  };
}

/** 按面积分档的半透明底色：悬浮控件极淡，面板/卡片偏厚 */
export function tintFor(scene: GlassScene): ResourceColor {
  switch (scene) {
    case GlassScene.APP_TOP_BAR:
    case GlassScene.BOTTOM_TAB_BAR:
    case GlassScene.FLOATING_PILL:
      return $r('app.color.glass_floating');
    case GlassScene.MODAL_SHEET:
      return $r('app.color.glass_panel');
    case GlassScene.PANEL:
    case GlassScene.CARD:
    default:
      return $r('app.color.glass_card');
  }
}

/** 系统材质档位，按组件在屏幕上的位置选，不按页面重要度选 */
export function materialFor(scene: GlassScene): uiMaterial.ImmersiveMaterial {
  let style: uiMaterial.ImmersiveStyle = uiMaterial.ImmersiveStyle.REGULAR;
  switch (scene) {
    case GlassScene.APP_TOP_BAR:
      style = uiMaterial.ImmersiveStyle.ULTRA_THIN;
      break;
    case GlassScene.BOTTOM_TAB_BAR:
      style = uiMaterial.ImmersiveStyle.THIN;
      break;
    case GlassScene.FLOATING_PILL:
      style = uiMaterial.ImmersiveStyle.ULTRA_THIN;
      break;
    case GlassScene.PANEL:
    case GlassScene.CARD:
      style = uiMaterial.ImmersiveStyle.THICK;
      break;
    case GlassScene.MODAL_SHEET:
      style = uiMaterial.ImmersiveStyle.ULTRA_THICK;
      break;
    default:
      break;
  }
  return new uiMaterial.ImmersiveMaterial({
    style: style,
    materialColor: tintFor(scene),
    applyShadow: false,
    interactive: false
  });
}

/** null → undefined 包装，供 .systemMaterial(...) 直接调用 */
export function materialOrUndefined(scene: GlassScene, enabled: boolean = true): uiMaterial.ImmersiveMaterial | undefined {
  if (!enabled || !uiMaterial.isImmersiveMaterialSupported()) {
    return undefined;
  }
  return materialFor(scene);
}
