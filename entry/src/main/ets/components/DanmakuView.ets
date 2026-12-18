/**
 * DanmakuView - ArkUI Canvas 弹幕渲染层
 * 参考 danmaku-lite (MIT) 的数据模型与轨道思路，独立实现 ArkTS 版本。
 */
import { DanmakuItem } from '../utils/DanmakuService';

const DANMAKU_DURATION: number = 8.0;
const FRAME_MS: number = 16;

interface DanmakuActive {
  item: DanmakuItem;
  x: number;
  y: number;
  width: number;
  lane: number;
}

function colorCss(value: number): string {
  const r: number = (value >> 16) & 0xFF;
  const g: number = (value >> 8) & 0xFF;
  const b: number = value & 0xFF;
  return 'rgb(' + r + ',' + g + ',' + b + ')';
}

function hashOf(text: string): number {
  let h: number = 0;
  for (let i: number = 0; i < text.length; i++) {
    h = (h * 31 + text.charCodeAt(i)) | 0;
  }
  return h < 0 ? -h : h;
}

const RANDOM_COLORS: number[] = [
  0xFFFFFF, 0xFF6B6B, 0xFFD93D, 0x6BCB77, 0x4D96FF, 0xFF6FD8,
  0x9D4EDD, 0x00E5FF, 0xFF9F1C, 0xB8FF5C, 0xFFB3C7, 0x7CFFCB
];

function randomColorFor(item: DanmakuItem): number {
  return RANDOM_COLORS[hashOf(item.id + item.text) % RANDOM_COLORS.length];
}

@ComponentV2
export struct DanmakuView {
  @Param items: DanmakuItem[] = [];
  @Param mediaPosition: number = 0;
  @Param playing: boolean = true;
  @Param visible: boolean = true;
  @Param dmOpacity: number = 1;
  @Param dmFontSize: number = 25;
  @Param dmSpeed: number = 1;
  @Param dmArea: number = 0.75;
  @Param dmRandomColor: boolean = false;

  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private timerId: number = -1;
  private canvasW: number = 0;
  private canvasH: number = 0;
  private active: DanmakuActive[] = [];
  private widthCache: Map<string, number> = new Map<string, number>();
  private lastMediaPos: number = -1;
  private lastWallMs: number = 0;
  private currentMedia: number = 0;

  aboutToAppear(): void {
    this.timerId = setInterval((): void => { this.tick(); }, FRAME_MS);
  }

  aboutToDisappear(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }

  private tick(): void {
    if (!this.visible || this.canvasW <= 0 || this.canvasH <= 0) return;
    const now: number = Date.now();
    const incoming: number = this.mediaPosition;
    if (incoming !== this.lastMediaPos) {
      const jump: boolean = this.lastMediaPos < 0 ||
        Math.abs(incoming - this.currentMedia) > 1.5;
      this.lastMediaPos = incoming;
      this.currentMedia = incoming;
      this.lastWallMs = now;
      if (jump) {
        this.active = [];
      }
    } else if (this.playing) {
      this.currentMedia += (now - this.lastWallMs) / 1000;
      this.lastWallMs = now;
    } else {
      this.lastWallMs = now;
    }
    this.rebuildActive();
    this.draw();
  }

  private rebuildActive(): void {
    const size: number = Math.max(12, this.dmFontSize);
    const laneCount: number = Math.max(3, Math.floor((this.canvasH * this.dmArea) / (size + 10)));
    const topLaneCount: number = Math.max(1, Math.floor(laneCount / 3));
    const duration: number = DANMAKU_DURATION / Math.max(0.25, this.dmSpeed);
    const next: DanmakuActive[] = [];
    let lo: number = 0;
    let hi: number = this.items.length;
    const fromTime: number = this.currentMedia - duration;
    while (lo < hi) {
      const mid: number = (lo + hi) >> 1;
      if (this.items[mid].time < fromTime) lo = mid + 1;
      else hi = mid;
    }
    this.ctx.font = Math.round(size) + 'px sans-serif';
    const widthKeySuffix: string = '|' + Math.round(size);
    for (let i: number = lo; i < this.items.length; i++) {
      const item: DanmakuItem = this.items[i];
      if (item.time > this.currentMedia) break;
      const elapsed: number = this.currentMedia - item.time;
      if (elapsed < 0 || elapsed > duration) continue;
      const widthKey: string = item.id + widthKeySuffix;
      let textWidth: number | undefined = this.widthCache.get(widthKey);
      if (textWidth === undefined) {
        textWidth = this.ctx.measureText(item.text).width;
        this.widthCache.set(widthKey, textWidth);
      }
      const lane: number = hashOf(item.id + item.text) % laneCount;
      let x: number = 0;
      let y: number = 0;
      if (item.mode === 5) {
        x = (this.canvasW - textWidth) / 2;
        y = 12 + (lane % topLaneCount) * (size + 10);
      } else if (item.mode === 4) {
        x = (this.canvasW - textWidth) / 2;
        y = this.canvasH * this.dmArea - (size + 10) - (lane % topLaneCount) * (size + 10);
      } else {
        const travel: number = this.canvasW + textWidth;
        x = this.canvasW - elapsed * travel / duration;
        y = 12 + lane * (size + 10);
        if (y > this.canvasH * this.dmArea - size) y = 12 + (lane % laneCount) * (size + 10);
      }
      if (x + textWidth >= -10 && x <= this.canvasW + 10) {
        const active: DanmakuActive = { item: item, x: x, y: y, width: textWidth, lane: lane };
        next.push(active);
      }
    }
    this.active = next;
  }

  private draw(): void {
    const ctx: CanvasRenderingContext2D = this.ctx;
    try {
      ctx.clearRect(0, 0, this.canvasW, this.canvasH);
      ctx.globalAlpha = Math.max(0, Math.min(1, this.dmOpacity));
      ctx.textBaseline = 'top';
      ctx.lineWidth = 2;
      ctx.strokeStyle = '#000000';
      ctx.font = Math.round(Math.max(12, this.dmFontSize)) + 'px sans-serif';
      for (let i: number = 0; i < this.active.length; i++) {
        const a: DanmakuActive = this.active[i];
        ctx.fillStyle = colorCss(this.dmRandomColor ? randomColorFor(a.item) : a.item.color);
        ctx.strokeText(a.item.text, a.x, a.y);
        ctx.fillText(a.item.text, a.x, a.y);
      }
      ctx.globalAlpha = 1;
    } catch (_e) {
      // 绘制失败不影响播放
    }
  }

  build() {
    Canvas(this.ctx)
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.Transparent)
      .onReady((): void => {
        this.canvasW = this.ctx.width;
        this.canvasH = this.ctx.height;
      })
      .onAreaChange((_old: Area, area: Area): void => {
        this.canvasW = Number(area.width);
        this.canvasH = Number(area.height);
      })
  }
}
