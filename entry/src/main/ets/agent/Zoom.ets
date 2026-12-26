/**
 * Close-up inspection: one magnified view with its own pixel space for
 * exactly one model response, then all coordinates are mapped back.
 * Ported from client/src/flash/zoom.rs (native Windows crop omitted: the
 * original high-resolution screenshot is not available over snapshot_display).
 */
import { Point, RgbImage } from './Image';

export class ZoomView {
  jpeg: Uint8Array = new Uint8Array(0);
  width: number = 0;
  height: number = 0;
}

export class ZoomRestore {
  ok: boolean = false;
  x: number = 0;
  y: number = 0;
  toX: number = 0;
  toY: number = 0;
  radius: number = 0;
  dragTooShort: boolean = false;
}

const SCALE = 3;

export class Zoom {
  originX: number = 0;
  originY: number = 0;
  fullWidth: number = 0;
  fullHeight: number = 0;
  width: number = 0;
  height: number = 0;
  image: RgbImage;
  jpeg: Uint8Array = new Uint8Array(0);
  hint: string = '';

  constructor(frame: RgbImage, x: number, y: number) {
    const w = frame.width;
    const h = frame.height;
    if (x >= w) {
      x = w - 1;
    }
    if (y >= h) {
      y = h - 1;
    }
    const cw = Math.min(w, 320);
    const ch = Math.min(h, 220);
    const left = Math.min(Math.max(0, x - Math.floor(cw / 2)), w - cw);
    const top = Math.min(Math.max(0, y - Math.floor(ch / 2)), h - ch);
    this.originX = left;
    this.originY = top;
    this.fullWidth = w;
    this.fullHeight = h;
    this.width = cw * SCALE;
    this.height = ch * SCALE;
    this.image = frame.crop(left, top, cw, ch).upscaleNearest(SCALE);
  }

  point(x: number, y: number): Point | null {
    if (x < 0 || y < 0 || x >= this.width || y >= this.height) {
      return null;
    }
    return new Point(this.originX + Math.floor(x / SCALE), this.originY + Math.floor(y / SCALE));
  }

  restorePoint(x: number, y: number): Point | null {
    return this.point(x, y);
  }
}
