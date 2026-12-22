/**
 * NetworkImage - 带自定义请求头(Referer/UA/Cookie)的网络图片组件
 * 优化：
 * - 无 header 走原生 Image(url) 系统 CDN 缓存
 * - 有 header 时走 http.request，并发限流 6
 * - 按实例指定解码上限降采样：列表默认最长边 720px 控内存，详情大图可传 1280x1920 等更高值
 * - 缓存 key 带解码上限，避免同一 URL 的低清版本污染高清大图
 * - LRU 缓存 + 显示中引用计数：被页面上组件持有的 PixelMap 不释放，等释放引用后再 release
 * - Grid 复用响应式（@Prop + @Watch）
 * - 组件卸载时释放引用；每次 mount 立即重试（不会永远等 semaphore）
 */
import { http } from '@kit.NetworkKit';
import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import fs from '@ohos.file.fs';
import { DS } from '../utils/DesignSystem';

const DOMAIN_IMG: number = 0x00A2;
const TAG_IMG: string = 'NetImg';

const MAX_CACHE: number = 300;
const MAX_CONCURRENCY: number = 6;
const pixelCache: Map<string, image.PixelMap> = new Map();
// 正在被 NetworkImage 组件引用的 PixelMap，数量 >0 时不得 release
const activeRefs: Map<image.PixelMap, number> = new Map();
// 已被淘汰但仍有组件引用，等引用归零后再 release
const pendingRelease: Set<image.PixelMap> = new Set();
const inflight: Map<string, Promise<image.PixelMap | null>> = new Map();
// 同一 URL 只让第一个失败的组件尝试原生 Image 兜底，避免重复请求慢 CDN
const nativeFailed: Set<string> = new Set();
const DISK_CACHE_DIR: string = 'network_image_cache';
const MAX_DISK_IMAGES: number = 300;

function hashKey(raw: string): string {
  let h1: number = 0x811c9dc5;
  let h2: number = 0x01000193;
  for (let i: number = 0; i < raw.length; i++) {
    const c: number = raw.charCodeAt(i);
    h1 = ((h1 ^ c) * 0x01000193) >>> 0;
    h2 = ((h2 + c) * 0x85ebca6b) >>> 0;
  }
  return ('00000000' + h1.toString(16)).slice(-8) + ('00000000' + h2.toString(16)).slice(-8);
}

function diskImagePath(dir: string, key: string): string {
  return dir + '/' + hashKey(key) + '.img';
}

function ensureDiskDir(dir: string): boolean {
  try {
    if (!fs.accessSync(dir)) { fs.mkdirSync(dir, true); }
    return true;
  } catch (_e) { return false; }
}

/**
 * 缓存 key 必须带解码上限，否则同一 URL 被列表按 480x720 缓存后，
 * 详情页大图会直接命中这张低清 PixelMap，单独提高上限也不生效。
 */
function makeCacheKey(raw: string, maxW: number, maxH: number): string {
  return raw + '|' + String(maxW) + 'x' + String(maxH);
}

async function loadDiskPixel(raw: string, dir: string, maxW: number, maxH: number): Promise<image.PixelMap | null> {
  const path: string = diskImagePath(dir, raw);
  try {
    if (!fs.accessSync(path)) return null;
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      const stat = fs.statSync(path);
      if (stat.size <= 0) return null;
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      fs.readSync(file.fd, buf);
      // 磁盘存的是原始字节，按调用方的上限重新解码，标准/高清互不污染
      return await decodeScaled(buf, maxW, maxH);
    } finally {
      fs.closeSync(file);
    }
  } catch (_e) { return null; }
}

function saveDiskPixel(key: string, dir: string, buf: ArrayBuffer): void {
  try {
    if (!ensureDiskDir(dir)) return;
    const path: string = diskImagePath(dir, key);
    if (fs.accessSync(path)) return;
    let count: number = 0;
    try { count = fs.listFileSync(dir).length; } catch (_e) {}
    if (count >= MAX_DISK_IMAGES) return;
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, buf);
    } finally {
      fs.closeSync(file);
    }
  } catch (_e) {} // 磁盘缓存失败不影响内存缓存与显示
}

function safeRelease(pm: image.PixelMap): void {
  try { pm.release(); } catch (_eRel) {}
}

function retirePixel(pm: image.PixelMap): void {
  const refs: number = activeRefs.get(pm) ?? 0;
  if (refs > 0) {
    pendingRelease.add(pm);
  } else {
    safeRelease(pm);
  }
}

function touchCache(key: string, pm: image.PixelMap): void {
  pixelCache.delete(key);
  pixelCache.set(key, pm);
}

function trimCache(keepKey?: string): void {
  let over: number = pixelCache.size - MAX_CACHE;
  if (over <= 0) return;
  const keys: string[] = Array.from(pixelCache.keys());
  for (const key of keys) {
    if (over <= 0) break;
    if (keepKey !== undefined && key === keepKey) continue;
    const pm: image.PixelMap | undefined = pixelCache.get(key);
    if (!pm) continue;
    pixelCache.delete(key);
    retirePixel(pm);
    over--;
  }
}

function putCache(key: string, pm: image.PixelMap): void {
  const old: image.PixelMap | undefined = pixelCache.get(key);
  if (old === pm) {
    touchCache(key, pm);
  } else {
    pixelCache.delete(key);
    pixelCache.set(key, pm);
    if (old) retirePixel(old);
  }
  trimCache(key);
}

/** 从缓存取得并持有引用（LRU 置尾） */
function acquirePixel(key: string): image.PixelMap | null {
  const pm: image.PixelMap | undefined = pixelCache.get(key);
  if (!pm) return null;
  touchCache(key, pm);
  activeRefs.set(pm, (activeRefs.get(pm) ?? 0) + 1);
  pendingRelease.delete(pm);
  return pm;
}

/** 取得请求结果并持有引用（若已不在缓存则重新放回） */
function bindPixel(key: string, pm: image.PixelMap): image.PixelMap {
  const cached: image.PixelMap | undefined = pixelCache.get(key);
  if (cached === pm) {
    touchCache(key, pm);
  } else if (cached === undefined) {
    pixelCache.set(key, pm);
    trimCache(key);
  } else {
    // 同 key 已被另一版本替换：当前调用方仍使用 pm，不再放缓存
  }
  activeRefs.set(pm, (activeRefs.get(pm) ?? 0) + 1);
  pendingRelease.delete(pm);
  return pm;
}

function releasePixel(pm: image.PixelMap): void {
  const refs: number = activeRefs.get(pm) ?? 0;
  if (refs <= 1) {
    activeRefs.delete(pm);
    if (pendingRelease.has(pm)) {
      pendingRelease.delete(pm);
      safeRelease(pm);
    }
    trimCache();
  } else {
    activeRefs.set(pm, refs - 1);
  }
}

class Semaphore {
  private running: number = 0;
  private queue: Array<() => void> = [];
  private limit: number = MAX_CONCURRENCY;

  async acquire(): Promise<void> {
    if (this.running < this.limit) {
      this.running++;
      return;
    }
    await new Promise<void>((resolve: () => void): void => { this.queue.push(resolve); });
    this.running++;
  }

  release(): void {
    this.running--;
    const next: (() => void) | undefined = this.queue.shift();
    if (next) { next(); }
  }
}
const httpSem: Semaphore = new Semaphore();

async function decodeScaled(buf: ArrayBuffer, maxW: number, maxH: number): Promise<image.PixelMap> {
  const src: image.ImageSource = image.createImageSource(buf);
  try {
    let desired: image.DecodingOptions | undefined = undefined;
    try {
      const info: image.ImageInfo = await src.getImageInfo();
      const w: number = info.size.width;
      const h: number = info.size.height;
      if (w > 0 && h > 0) {
        const scale: number = Math.min(1, maxW / w, maxH / h);
        if (scale < 1) {
          desired = {
            desiredSize: {
              width: Math.max(1, Math.round(w * scale)),
              height: Math.max(1, Math.round(h * scale))
            }
          };
        }
      }
    } catch (_eInfo) {}
    if (desired !== undefined) {
      return await src.createPixelMap(desired);
    }
    return await src.createPixelMap();
  } finally {
    try { await src.release(); } catch (_eSrc) {}
  }
}

@Component
export struct NetworkImage {
  @Prop @Watch('onImageUrlChange') imageUrl: string = '';
  referer: string = '';
  radius: number = 4;
  imageFit: ImageFit = ImageFit.Cover;
  /** 解码上限：默认 480x720 给列表缩略图；详情页大图可传 1280x1920 等更高值 */
  maxDecodeWidth: number = DS.thumbDecodeWidth;
  maxDecodeHeight: number = DS.thumbDecodeHeight;
  @State pixel: image.PixelMap | null = null;
  @State failed: boolean = false;
  @State useNativeImage: boolean = false;
  private lastLoadedUrl: string = '';
  private heldPm: image.PixelMap | null = null;

  /** 缓存 key 带解码上限，避免列表低清图污染详情页大图 */
  private cacheKey(raw: string): string {
    return makeCacheKey(raw, this.maxDecodeWidth, this.maxDecodeHeight);
  }

  private imageCacheDir(): string {
    try {
      const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      return ctx.cacheDir + '/' + DISK_CACHE_DIR;
    } catch (_e) { return ''; }
  }

  private releaseHeld(): void {
    if (this.heldPm) {
      releasePixel(this.heldPm);
      this.heldPm = null;
    }
  }

  aboutToAppear(): void {
    this.lastLoadedUrl = this.imageUrl;
    this.decideLoadStrategy();
  }

  aboutToDisappear(): void {
    this.releaseHeld();
  }

  onImageUrlChange(): void {
    if (this.imageUrl === this.lastLoadedUrl) return;
    this.releaseHeld();
    this.lastLoadedUrl = this.imageUrl;
    this.pixel = null;
    this.failed = false;
    this.useNativeImage = false;
    this.decideLoadStrategy();
  }

  private realUrl(raw: string): string {
    const at = raw.indexOf('@');
    if (at > 8) {
      return raw.substring(0, at);
    }
    return raw;
  }

  private needsCustomHeader(raw: string, url: string): boolean {
    if (raw.includes('@Referer=') || raw.includes('@User-Agent=') || raw.includes('@Cookie=')) return true;
    if (this.referer && this.referer.length > 0) return true;
    if (url.includes('doubanio.com') || url.includes('douban.com')) return true;
    return false;
  }

  private async decideLoadStrategy(): Promise<void> {
    const raw: string = this.imageUrl;
    if (!raw || raw.length === 0) { this.failed = true; return; }
    const url: string = this.realUrl(raw);
    if (!url.startsWith('http')) { this.failed = true; return; }

    const key: string = this.cacheKey(raw);
    const cached: image.PixelMap | null = acquirePixel(key);
    if (cached) {
      this.releaseHeld();
      this.heldPm = cached;
      this.pixel = cached;
      hilog.info(DOMAIN_IMG, TAG_IMG, 'memory cache hit: %{public}s', url);
      return;
    }

    const dir: string = this.imageCacheDir();
    if (dir.length > 0) {
      // 注意：磁盘文件名用原始 URL（字节共享），但解码/绑定必须用带尺寸的 key
      const diskPm: image.PixelMap | null = await loadDiskPixel(raw, dir, this.maxDecodeWidth, this.maxDecodeHeight);
      if (raw !== this.imageUrl) {
        if (diskPm !== null) { releasePixel(diskPm); }
        return;
      }
      if (diskPm !== null) {
        this.releaseHeld();
        bindPixel(key, diskPm);
        this.heldPm = diskPm;
        this.pixel = diskPm;
        hilog.info(DOMAIN_IMG, TAG_IMG, 'disk cache hit: %{public}s', url);
        return;
      }
    }
    this.loadImageWithHeaders(raw, url);
  }

  private parseHeaders(raw: string, realUrl: string): Record<string, string> {
    const header: Record<string, string> = {
      'User-Agent': 'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36'
    };
    if (raw.includes('@User-Agent=')) {
      header['User-Agent'] = raw.split('@User-Agent=')[1].split('@')[0];
    }
    if (raw.includes('@Cookie=')) {
      header['Cookie'] = raw.split('@Cookie=')[1].split('@')[0];
    }
    let ref: string = this.referer;
    if (raw.includes('@Referer=')) {
      ref = raw.split('@Referer=')[1].split('@')[0];
    } else if (ref.length === 0 && (realUrl.includes('doubanio.com') || realUrl.includes('douban.com'))) {
      ref = 'https://movie.douban.com/';
    }
    if (ref.length > 0) {
      header['Referer'] = ref;
    }
    return header;
  }

  private async loadImageWithHeaders(raw: string, url: string): Promise<void> {
    const key: string = this.cacheKey(raw);
    let promise: Promise<image.PixelMap | null> | undefined = inflight.get(key);
    const fromInflight: boolean = promise !== undefined;
    if (!promise) {
      promise = this.doFetchWithSem(raw, url);
      inflight.set(key, promise);
      promise.finally((): void => { inflight.delete(key); });
    }
    const pm: image.PixelMap | null = await promise;
    if (raw !== this.imageUrl) return;
    if (pm) {
      this.releaseHeld();
      bindPixel(key, pm);
      this.heldPm = pm;
      this.pixel = pm;
      hilog.info(DOMAIN_IMG, TAG_IMG, 'loaded ok inflight=%{public}s: %{public}s', String(fromInflight), url);
    } else {
      if (!nativeFailed.has(raw)) {        // 失败集合只增不减，长时间滑动会把 URL 全攒在内存里
        if (nativeFailed.size > 500) nativeFailed.clear();
        nativeFailed.add(raw);
        this.useNativeImage = true;
      }
      hilog.warn(DOMAIN_IMG, TAG_IMG, 'fetch null native fallback: %{public}s', url);
    }
  }

  private async doFetchWithSem(raw: string, url: string): Promise<image.PixelMap | null> {
    await httpSem.acquire();
    try {
      return await this.doFetch(raw, url);
    } finally {
      httpSem.release();
    }
  }

  private async doFetch(raw: string, url: string): Promise<image.PixelMap | null> {
    const request = http.createHttp();
    try {
      const header = this.parseHeaders(raw, url);
      const resp = await request.request(url, {
        method: http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 25000,
        readTimeout: 25000,
        usingCache: true
      });
      if ((resp.responseCode === 200 || resp.responseCode === 206) && resp.result instanceof ArrayBuffer) {
        const buf = resp.result as ArrayBuffer;
        if (buf.byteLength > 0) {
          const dir: string = this.imageCacheDir();
          if (dir.length > 0) { saveDiskPixel(raw, dir, buf); }
          const pm = await decodeScaled(buf, this.maxDecodeWidth, this.maxDecodeHeight);
          putCache(this.cacheKey(raw), pm);
          return pm;
        }
      } else {
        hilog.warn(DOMAIN_IMG, TAG_IMG, 'img http code=%{public}d url=%{public}s', resp.responseCode, url);
      }
    } catch (e) {
      hilog.warn(DOMAIN_IMG, TAG_IMG, 'img load fail: %{public}s', JSON.stringify(e));
    } finally {
      request.destroy();
    }
    return null;
  }

  build() {
    Stack() {
      if (this.pixel) {
        Image(this.pixel)
          .width('100%')
          .height('100%')
          .objectFit(this.imageFit)
          .borderRadius(this.radius)
          .syncLoad(false)
          // Image 默认 draggable=true 会拦截父级长按/滑动等自定义手势
          .draggable(false)
      } else if (this.useNativeImage) {
        Image(this.realUrl(this.imageUrl))
          .width('100%')
          .height('100%')
          .objectFit(this.imageFit)
          .borderRadius(this.radius)
          .backgroundColor($r('app.color.comp_background_card'))
          .syncLoad(false)
          .draggable(false)
          .onError(() => { this.useNativeImage = false; })
      } else {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor($r('app.color.comp_background_card'))
          .borderRadius(this.radius)
      }
    }
    .width('100%')
    .height('100%')
    .onAppear(() => {
      if (!this.pixel && !this.failed && this.heldPm === null) {
        const cached = acquirePixel(this.cacheKey(this.imageUrl));
        if (cached) {
          this.heldPm = cached;
          this.pixel = cached;
          this.useNativeImage = false;
        }
      }
    })
  }
}

// ========== 预加载工具函数 ==========

function getRealUrl(raw: string): string {
  const at = raw.indexOf('@');
  if (at > 8) return raw.substring(0, at);
  return raw;
}

function needsHeaderFor(raw: string, url: string): boolean {
  if (raw.includes('@Referer=') || raw.includes('@User-Agent=') || raw.includes('@Cookie=')) return true;
  if (url.includes('doubanio.com') || url.includes('douban.com')) return true;
  return false;
}

function buildHeadersFor(raw: string, url: string): Record<string, string> {
  const header: Record<string, string> = {
    'User-Agent': 'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36'
  };
  if (raw.includes('@User-Agent=')) {
    header['User-Agent'] = raw.split('@User-Agent=')[1].split('@')[0];
  }
  if (raw.includes('@Cookie=')) {
    header['Cookie'] = raw.split('@Cookie=')[1].split('@')[0];
  }
  let ref: string = '';
  if (raw.includes('@Referer=')) {
    ref = raw.split('@Referer=')[1].split('@')[0];
  } else if (url.includes('doubanio.com') || url.includes('douban.com')) {
    ref = 'https://movie.douban.com/';
  }
  if (ref.length > 0) header['Referer'] = ref;
  return header;
}

async function fetchPixelMap(raw: string, url: string, maxW: number, maxH: number): Promise<image.PixelMap | null> {
  await httpSem.acquire();
  try {
    const request = http.createHttp();
    try {
      let header: Record<string, string>;
      if (needsHeaderFor(raw, url)) {
        header = buildHeadersFor(raw, url);
      } else {
        header = {
          'User-Agent': 'Mozilla/5.0 (Linux; Android 12) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36'
        };
      }
      const resp = await request.request(url, {
        method: http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 25000,
        readTimeout: 25000,
        usingCache: true
      });
      if ((resp.responseCode === 200 || resp.responseCode === 206) && resp.result instanceof ArrayBuffer) {
        const buf = resp.result as ArrayBuffer;
        if (buf.byteLength > 0) {
          const pm = await decodeScaled(buf, maxW, maxH);
          putCache(makeCacheKey(raw, maxW, maxH), pm);
          return pm;
        }
      } else {
        hilog.warn(DOMAIN_IMG, TAG_IMG, 'preload http code=%{public}d url=%{public}s', resp.responseCode, url);
      }
    } catch (e) {
      hilog.warn(DOMAIN_IMG, TAG_IMG, 'preload img fail: %{public}s', JSON.stringify(e));
    } finally {
      request.destroy();
    }
    return null;
  } finally {
    httpSem.release();
  }
}

/**
 * 预加载图片到内存缓存，使滑动时封面无缝显示。
 * 对每个 URL：若已在 pixelCache 或 inflight 中则跳过，否则异步抓取并缓存。
 */
export function preloadImages(urls: string[]): void {
  let preloaded: number = 0;
  // 只预取首屏附近的封面：整批预解码会把内存顶高并让缓存反复淘汰可见图片
  const visibleUrls: string[] = urls.slice(0, 20);
  for (const raw of visibleUrls) {
    if (!raw || raw.length === 0) continue;
    const url = getRealUrl(raw);
    if (!url.startsWith('http')) continue;
    const key: string = makeCacheKey(raw, DS.thumbDecodeWidth, DS.thumbDecodeHeight);
    if (pixelCache.has(key) || inflight.has(key)) continue;
    const promise: Promise<image.PixelMap | null> = fetchPixelMap(raw, url, DS.thumbDecodeWidth, DS.thumbDecodeHeight);
    inflight.set(key, promise);
    preloaded++;
    promise.finally((): void => { inflight.delete(key); });
  }
  hilog.info(DOMAIN_IMG, TAG_IMG, 'preloadImages: %{public}d new / %{public}d total', preloaded, visibleUrls.length);
}
