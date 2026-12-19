import { SubtitleService, SubtitleCandidate } from './SubtitleService';
import { common } from '@kit.AbilityKit';

/** 字幕会话：封装标题/集名/filesDir，统一双播放器的本地查找、在线搜索、选择与下载记忆流程。 */
export class SubtitleSession {
  private service: SubtitleService;
  private filesDir: string;
  private title: string;
  private epName: string;

  constructor(service: SubtitleService, filesDir: string, title: string, epName: string) {
    this.service = service;
    this.filesDir = filesDir;
    this.title = title;
    this.epName = epName;
  }

  findLocal(): string {
    return this.service.findLocal(this.filesDir, this.title, this.epName);
  }

  searchOnline(): Promise<SubtitleCandidate[]> {
    return this.service.searchOnline(this.title, this.epName);
  }

  async pickLocal(ctx: common.UIAbilityContext): Promise<string> {
    const path: string = await this.service.pickLocal(ctx, this.filesDir);
    if (path.length > 0) {
      this.service.remember(this.filesDir, this.title, this.epName, path);
    }
    return path;
  }

  async downloadAndRemember(item: SubtitleCandidate): Promise<string> {
    const path: string = await this.service.download(item, this.filesDir, this.epName);
    this.service.remember(this.filesDir, this.title, this.epName, path);
    return path;
  }
}
