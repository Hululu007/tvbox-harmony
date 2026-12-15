/**
 * SourceStage —— 检测过程中每个源的实时阶段（供检测界面显示）。
 *
 * JvmSpider 等耗时链路在关键节点调用 SourceStage.set(key, '下载jar…')，
 * 检测界面注册 listener 后立刻把该行刷新（不等源检测结束）。
 */
export class SourceStage {
  private static stages: Map<string, string> = new Map<string, string>();
  private static listener: ((key: string, stage: string) => void) | null = null;

  static set(key: string, stage: string): void {
    if (key.length === 0) { return; }
    SourceStage.stages.set(key, stage);
    if (SourceStage.listener !== null) {
      try { SourceStage.listener(key, stage); } catch (_e) {}
    }
  }

  static get(key: string): string {
    return SourceStage.stages.get(key) ?? '';
  }

  static clear(key: string): void {
    SourceStage.stages.delete(key);
  }

  static clearAll(): void {
    SourceStage.stages.clear();
  }

  static setListener(fn: ((key: string, stage: string) => void) | null): void {
    SourceStage.listener = fn;
  }
}
