/**
 * WebDavClient - WebDAV 目录源
 * 支持：
 *   webdav://browse?base=<url>&path=<path>&user=<user>&pass=<pass>
 * 目录浏览用 PROPFIND，播放直链为 base + path + Basic Authorization。
 */
import { util } from '@kit.ArkTS';
import { PanClient, PanPlayItem, PanResolveResult, emptyResolveResult } from './PanTypes';
import { panRequest, PanHttpResponse } from './PanHttp';

export interface WebDavFile {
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

function basicAuth(user: string, pass: string): string {
  if (user.length === 0 && pass.length === 0) return '';
  const bytes: Uint8Array = new util.TextEncoder().encodeInto(user + ':' + pass);
  return 'Basic ' + new util.Base64Helper().encodeToStringSync(bytes);
}

function xmlTag(block: string, tag: string): string {
  const re: RegExp = new RegExp('<(?:[A-Za-z0-9]+:)?' + tag + '[^>]*>([\\s\\S]*?)</(?:[A-Za-z0-9]+:)?' + tag + '>', 'i');
  const m: RegExpMatchArray | null = block.match(re);
  return m !== null && m.length > 1 ? m[1] : '';
}

function decodeXml(s: string): string {
  return s.replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"').replace(/&#39;/g, "'");
}

export class WebDavClient implements PanClient {
  match(rawUrl: string): boolean {
    return rawUrl.toLowerCase().startsWith('webdav://');
  }

  async resolve(rawUrl: string): Promise<PanResolveResult> {
    const q: string = rawUrl.substring(rawUrl.indexOf('?') + 1);
    const base: string = trimSlash(queryValue(q, 'base'));
    const path: string = queryValue(q, 'path');
    const user: string = queryValue(q, 'user');
    const pass: string = queryValue(q, 'pass');
    if (base.length === 0 || path.length === 0) {
      return emptyResolveResult('WebDAV 链接缺少 base / path');
    }
    const headers: Map<string, string> = new Map<string, string>();
    const auth: string = basicAuth(user, pass);
    if (auth.length > 0) headers.set('Authorization', auth);
    const url: string = base + (path.startsWith('/') ? path : '/' + path);
    const item: PanPlayItem = {
      label: 'WebDAV 原画',
      url: url,
      headers: headers,
      quality: '原画',
      sourceName: 'WebDAV',
      format: this.formatOf(path)
    };
    return { items: [item], error: '' };
  }

  static async listFiles(baseRaw: string, path: string, user: string, pass: string): Promise<WebDavFile[]> {
    const base: string = trimSlash(baseRaw);
    const p: string = path.startsWith('/') ? path : '/' + path;
    const headers: Map<string, string> = new Map<string, string>();
    const auth: string = basicAuth(user, pass);
    if (auth.length > 0) headers.set('Authorization', auth);
    headers.set('Depth', '1');
    headers.set('Content-Type', 'application/xml; charset=utf-8');
    const body: string = '<?xml version="1.0" encoding="utf-8"?>'
      + '<d:propfind xmlns:d="DAV:"><d:prop>'
      + '<d:displayname/><d:getcontentlength/><d:resourcetype/>'
      + '</d:prop></d:propfind>';
    const resp: PanHttpResponse = await panRequest(base + p, {
      method: 'PROPFIND',
      body: body,
      headers: headers,
      readTimeout: 15000
    });
    if (resp.status !== 207 && resp.status !== 200) {
      throw new Error('WebDAV HTTP ' + String(resp.status));
    }
    const blocks: RegExpMatchArray | null = resp.body.match(/<(?:[A-Za-z0-9]+:)?response[^>]*>[\s\S]*?<\/(?:[A-Za-z0-9]+:)?response>/gi);
    const out: WebDavFile[] = [];
    if (blocks === null) return out;
    const selfPath: string = p;
    for (const block of blocks) {
      const hrefRaw: string = xmlTag(block, 'href');
      if (hrefRaw.length === 0) continue;
      let href: string = decodeXml(hrefRaw);
      // href 可能是绝对 URL，取 pathname 部分
      const schemeIdx: number = href.indexOf('://');
      if (schemeIdx >= 0) {
        const slash: number = href.indexOf('/', schemeIdx + 3);
        href = slash >= 0 ? href.substring(slash) : '/';
      }
      if (!href.startsWith('/')) href = '/' + href;
      let decodedHref: string = href;
      try { decodedHref = decodeURIComponent(href); } catch (_e) {}
      if (decodedHref === selfPath || decodedHref === selfPath + '/') continue;
      const nameTag: string = decodeXml(xmlTag(block, 'displayname'));
      let name: string = nameTag;
      if (name.length === 0) {
        const trimmed: string = decodedHref.endsWith('/') ? decodedHref.substring(0, decodedHref.length - 1) : decodedHref;
        const slash: number = trimmed.lastIndexOf('/');
        name = slash >= 0 ? trimmed.substring(slash + 1) : trimmed;
      }
      if (name.length === 0) continue;
      const isDir: boolean = /<[^>]*collection\s*\/?>/i.test(block);
      const size: number = Number(xmlTag(block, 'getcontentlength') || '0');
      out.push({
        name: name,
        path: decodedHref.endsWith('/') ? decodedHref : (isDir ? decodedHref + '/' : decodedHref),
        isDir: isDir,
        size: isNaN(size) ? 0 : size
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
