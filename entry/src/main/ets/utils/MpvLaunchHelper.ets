import { common, Want } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { Router } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { buildMpvWant } from './MpvLaunchPayload';

const DOMAIN: number = 0x0001;
const TAG: string = 'MpvLaunch';
/** singleton Ability 正在启动中 */
const ERR_ABILITY_STARTING: number = 16000082;

/**
 * 手机端三方应用不支持静态多进程，MpvPlayerAbility 与 EntryAbility 同进程，
 * 独立 Ability 只会带来额外任务栈/启动窗口与返回时再拉主 Ability 的一次界面跳转。
 * 手机统一走 EntryAbility 应用内路由直达 MpvPlayerPage，体验与 AVPlayer 一致；
 * 平板/PC(2in1) 继续使用 :mpv 独立进程以隔离 JVM/QuickJS native。
 */
export function useInAppMpvRoute(): boolean {
  return deviceInfo.deviceType === 'phone';
}

interface MpvInAppRouteOptions {
  url: string;
  params: Object;
}

/** 应用内路由直达 mpv 播放页（与 AVPlayer 一样只跳一次界面） */
export function launchMpvInApp(uiRouter: Router, params: Record<string, Object>, replace: boolean = false): Promise<boolean> {
  const opts: MpvInAppRouteOptions = { url: 'pages/MpvPlayerPage', params: params as Object };
  const task: Promise<void> = replace ? uiRouter.replaceUrl(opts) : uiRouter.pushUrl(opts);
  return task.then((): boolean => {
    return true;
  }).catch((e: BusinessError): boolean => {
    hilog.warn(DOMAIN, TAG, 'in-app mpv route failed code=%{public}d msg=%{public}s', e.code ?? 0, e.message ?? '');
    return false;
  });
}

function attempt(ctx: common.UIAbilityContext, want: Want, retry: number): Promise<boolean> {
  return ctx.startAbility(want).then((): boolean => {
    return true;
  }).catch((e: BusinessError): boolean | Promise<boolean> => {
    const code: number = e.code ?? 0;
    hilog.warn(DOMAIN, TAG, 'start mpv failed code=%{public}d msg=%{public}s retry=%{public}d', code, e.message ?? '', retry);
    // 已有实例正在启动时会报 16000082，实际已成功拉起，不弹失败提示
    if (code === ERR_ABILITY_STARTING) { return true; }
    if (retry < 1) {
      return new Promise<boolean>((resolve: (ok: boolean) => void): void => {
        setTimeout((): void => {
          attempt(ctx, want, retry + 1).then((ok: boolean): void => { resolve(ok); });
        }, 350);
      });
    }
    return false;
  });
}

let pendingKey: string = '';
let pendingPromise: Promise<boolean> | null = null;
let lastKey: string = '';
let lastAt: number = 0;

/** 用关键字段做合并键，避免对超大 episodes 反复 JSON.stringify */
function wantSignature(want: Want): string {
  const p: Record<string, Object> = want.parameters as Record<string, Object>;
  if (p === undefined || p === null) return '';
  return [p['url'], p['sourceKey'], p['flag'], p['vodId'], p['epIndex'], p['episodesFile']].join('|');
}

/** 统一 mpv 播放入口：手机页内路由一次跳转，平板/2in1 独立进程 Ability */
export function openMpvPlayer(
  uiRouter: Router,
  ctx: common.UIAbilityContext,
  rawWant: Want,
  replace: boolean = false
): Promise<boolean> {
  if (useInAppMpvRoute()) {
    const src: Record<string, Object> = (rawWant.parameters ?? {}) as Record<string, Object>;
    const params: Record<string, Object> = {};
    for (const k of Object.keys(src)) {
      if (k !== 'returnToApp') { params[k] = src[k]; }
    }
    return launchMpvInApp(uiRouter, params, replace);
  }
  return launchMpvPlayer(ctx, buildMpvWant(ctx, rawWant));
}

/** 启动独立的 mpv 播放 Ability；瞬时启动错误内部重试，合并重复点击请求 */
export function launchMpvPlayer(ctx: common.UIAbilityContext, want: Want): Promise<boolean> {
  let key: string = '';
  try { key = wantSignature(want); } catch (_e) { key = ''; }
  const now: number = Date.now();
  if (pendingPromise !== null && key.length > 0 && key === pendingKey) {
    return pendingPromise;
  }
  if (key.length > 0 && key === lastKey && now - lastAt < 700) {
    return Promise.resolve(true);
  }
  lastKey = key;
  lastAt = now;
  pendingKey = key;
  const p: Promise<boolean> = attempt(ctx, want, 0);
  pendingPromise = p;
  p.then((_ok: boolean): void => {
    if (pendingPromise === p) {
      pendingPromise = null;
      pendingKey = '';
    }
    lastAt = Date.now();
  }).catch((): void => {
    if (pendingPromise === p) {
      pendingPromise = null;
      pendingKey = '';
    }
  });
  return p;
}
