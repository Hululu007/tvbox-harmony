/**
 * T2Spider - type 2 (JSON 扩展) 源
 *
 * TVBox 约定：
 *   api = JSON CMS 采集接口 —— 首页 / 分类 / 搜索与 type 1 完全一致，走父类实现。
 *   ext = 详情/播放地址前缀（可选）—— 有值时详情与播放用 ext + id 取真实地址；
 *         支持 {id} 占位符（ext="https://site.com/vod/{id}.html"）。
 *   ext 为空或不是 http(s) URL 时，行为退回 type 1。
 *
 * 这里只补 type 2 的差异部分，不重建 JSON 解析逻辑。
 */
import { SourceBean } from '../model/SourceBean';
import { PlayInfo } from '../model/Movie';
import { Spider } from './Spider';

export class T2Spider extends Spider {
  init(bean: SourceBean): void {
    super.init(bean);
  }

  /** 详情：ext 为 URL 时走 ext + id，否则退回父类 CMS 接口 */
  async detailContent(ids: string[]): Promise<string> {
    const id: string = ids.length > 0 ? ids[0] : '';
    const url: string = this.buildExtUrl(id);
    if (url.length === 0) {
      return await super.detailContent(ids);
    }
    return await this.req(url);
  }

  /** 播放：id 为相对地址且 ext 可用时，先补全为绝对地址再走父类解析链 */
  async playerContent(flag: string, id: string): Promise<PlayInfo | null> {
    const isAbsolute: boolean = id.startsWith('http://') || id.startsWith('https://');
    if (isAbsolute) {
      return await super.playerContent(flag, id);
    }
    const url: string = this.buildExtUrl(id);
    if (url.length === 0) {
      return await super.playerContent(flag, id);
    }
    return await super.playerContent(flag, url);
  }

  /** 用 ext 拼详情地址；不是 http(s) URL 时返回空串表示不走扩展路径 */
  private buildExtUrl(id: string): string {
    const bean: SourceBean | null = this.sourceBean;
    if (bean === null) {
      return '';
    }
    const ext: string = bean.ext.trim();
    if (!ext.startsWith('http://') && !ext.startsWith('https://')) {
      return '';
    }
    const encoded: string = encodeURIComponent(id);
    if (ext.indexOf('{id}') >= 0) {
      return ext.replace('{id}', encoded);
    }
    return ext + encoded;
  }
}
