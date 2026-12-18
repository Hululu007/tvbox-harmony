import { common, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'MpvLaunch';
/** singleton Ability 正在启动中 */
const ERR_ABILITY_STARTING: number = 16000082;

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

/** 启动独立的 mpv 播放 Ability；瞬时启动错误内部重试，避免误弹“启动 mpv 失败” */
export function launchMpvPlayer(ctx: common.UIAbilityContext, want: Want): Promise<boolean> {
  return attempt(ctx, want, 0);
}
