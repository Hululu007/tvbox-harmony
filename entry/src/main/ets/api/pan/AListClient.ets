/**
 * AListClient - AList v3 目录源
 * 支持：
 *   alist://browse?base=<url>&path=<path>&pwd=<password>
 * 解析时用 NetDriveConfig 中的 token 调 /api/fs/get 取 short-lived raw_url。
 */
import { PanClient, PanPlayItem, PanResolveResult, emptyResolveResult, singleResolveResult } from './PanTypes';
import { panPostJson, PanHttpResponse } from './PanHttp';
import { NetDriveConfig } from '../../utils/NetDriveConfig';

export interface AListFile {
  name: string;
  path: string;
  isDir: boolean;
  size: number;
}

function trimSlash(s: string): string {
  let out: string = s.trim();
  while (out.length > 1 && out.endsWith('/')) out = out.substring(0, out.length - 1);
  return out;
}

function queryValue(raw: string, key: string): string {
  const parts: string[] = raw.split('&');
  for (let i: number = 0; i < parts.length; i++) {
    const p: string = parts[i];
    const idx: number = p.indexOf('=');
    if (idx < 0) continue;
    if (decodeURIComponent(p.substring(0, idx)) === key) {
      return decodeURIComponent(p.substring(idx + 1));
    }
  }
  return '';
}

export class AListClient implements PanClient {
  match(rawUrl: string): boolean {
    return rawUrl.toLowerCase().startsWith('alist://');
  }

  async resolve(rawUrl: string): Promise<PanResolveResult> {
    const q: string = rawUrl.substring(rawUrl.indexOf('?') + 1);
    const base: string = queryValue(q, 'base');
    const path: string = queryValue(q, 'path');
    const pwd: string = queryValue(q, 'pwd');
    if (base.length === 0 || path.length === 0) {
      return emptyResolveResult('AList 链接缺少 base / path');
    }
    const cfg = await NetDriveConfig.get();
    const token: string = cfg.alistToken;
    const headers: Map<string, string> = new Map<string, string>();
    if (token.length > 0) headers.set('Authorization', token);
    try {
      const body: Record<string, Object> = {
        'path': path,
        'password': pwd,
        'refresh': false
      };
      const resp: PanHttpResponse = await panPostJson(trimSlash(base) + '/api/fs/get', body, headers);
      if (resp.status !== 200) {
        return emptyResolveResult('AList HTTP ' + String(resp.status));
      }
      const root: Record<string, Object> = JSON.parse(resp.body) as Record<string, Object>;
      if (Number(root['code'] ?? -1) !== 200) {
        return emptyResolveResult('AList: ' + String(root['message'] ?? '获取直链失败'));
      }
      const data: Record<string, Object> = root['data'] as Record<string, Object>;
      const rawUrlValue: string = String(data['raw_url'] ?? '');
      if (rawUrlValue.length === 0) {
        return emptyResolveResult('AList 未返回直链');
      }
      const item: PanPlayItem = {
        label: String(data['file_name'] ?? 'AList 原画'),
        url: rawUrlValue,
        headers: headers,
        quality: '原画',
        sourceName: 'AList',
        format: this.formatOf(String(data['file_name'] ?? ''))
      };
      if (data['header'] !== undefined && data['header'] instanceof Object) {
        const h: Record<string, Object> = data['header'] as Record<string, Object>;
        for (const k of Object.keys(h)) item.headers.set(k, String(h[k]));
      }
      return { items: [item], error: '' };
    } catch (e) {
      return emptyResolveResult('AList 解析失败：' + (e as Error).message);
    }
  }

  static async listFiles(baseRaw: string, path: string, password: string): Promise<AListFile[]> {
    const base: string = trimSlash(baseRaw);
    const cfg = await NetDriveConfig.get();
    const headers: Map<string, string> = new Map<string, string>();
    if (cfg.alistToken.length > 0) headers.set('Authorization', cfg.alistToken);
    const body: Record<string, Object> = {
      'path': path,
      'password': password,
      'page': 1,
      'per_page': 0,
      'refresh': false
    };
    const resp: PanHttpResponse = await panPostJson(base + '/api/fs/list', body, headers);
    if (resp.status !== 200) throw new Error('AList HTTP ' + String(resp.status));
    const root: Record<string, Object> = JSON.parse(resp.body) as Record<string, Object>;
    if (Number(root['code'] ?? -1) !== 200) {
      throw new Error(String(root['message'] ?? 'AList 列表失败'));
    }
    const data: Record<string, Object> = root['data'] as Record<string, Object>;
    const content: Object[] = (data['content'] as Object[]) ?? [];
    const out: AListFile[] = [];
    for (const raw of content) {
      const f: Record<string, Object> = raw as Record<string, Object>;
      const name: string = String(f['name'] ?? '');
      if (name.length === 0) continue;
      out.push({
        name: name,
        path: String(f['path'] ?? path + '/' + name),
        isDir: Boolean(f['is_dir']),
        size: Number(f['size'] ?? 0)
      });
    }
    return out;
  }

  private formatOf(name: string): string {
    const lower: string = name.toLowerCase();
    if (lower.endsWith('.m3u8')) return 'm3u8';
    if (lower.endsWith('.mpd')) return 'mpd';
    if (lower.endsWith('.mp4')) return 'mp4';
    if (lower.endsWith('.mkv')) return 'mkv';
    return '';
  }
}
