/**
 * Model-space RGB image and the pixel sampling heuristics from
 * client/src/desktop.rs (Picture::pixels_changed, DisplayFrameFence).
 */
export class Point {
  x: number;
  y: number;

  constructor(x: number, y: number) {
    this.x = x;
    this.y = y;
  }
}

export class RgbImage {
  width: number;
  height: number;
  data: Uint8Array; // tightly packed RGB24

  constructor(width: number, height: number, data: Uint8Array) {
    this.width = width;
    this.height = height;
    this.data = data;
  }

  static solid(width: number, height: number, r: number, g: number, b: number): RgbImage {
    const data = new Uint8Array(width * height * 3);
    for (let i = 0; i < width * height; i++) {
      data[i * 3] = r;
      data[i * 3 + 1] = g;
      data[i * 3 + 2] = b;
    }
    return new RgbImage(width, height, data);
  }

  clone(): RgbImage {
    return new RgbImage(this.width, this.height, this.data.slice());
  }

  /** Checks whether the given pixel differs by more than 32 in any channel. */
  differs(x: number, y: number, other: RgbImage): boolean {
    if (x < 0 || y < 0 || x >= this.width || y >= this.height || x >= other.width || y >= other.height) {
      return false;
    }
    const i = 3 * (y * this.width + x);
    const j = 3 * (y * other.width + x);
    return Math.abs(this.data[i] - other.data[j]) > 32 || Math.abs(this.data[i + 1] - other.data[j + 1]) > 32 ||
      Math.abs(this.data[i + 2] - other.data[j + 2]) > 32;
  }

  /** Counts sampled pixels that differ inside [x0,x1) x [y0,y1). */
  changedRegion(other: RgbImage, x0: number, x1: number, y0: number, y1: number, stride: number, pct: number): boolean {
    if (other.width !== this.width || other.height !== this.height) {
      return true;
    }
    const w = this.width;
    const h = this.height;
    const ax0 = Math.max(0, Math.min(w, x0));
    const ax1 = Math.max(ax0, Math.min(w, x1));
    const ay0 = Math.max(0, Math.min(h, y0));
    const ay1 = Math.max(ay0, Math.min(h, y1));
    let total = 0;
    let diff = 0;
    for (let y = ay0; y < ay1; y += stride) {
      for (let x = ax0; x < ax1; x += stride) {
        total++;
        if (this.differs(x, y, other)) {
          diff++;
        }
      }
    }
    return total === 0 || diff * 100 > total * pct;
  }

  /** Grid diff used to tell "same screen" from "meaningful change". */
  gridChanged(other: RgbImage, layout: boolean): boolean {
    if (this.width !== other.width || this.height !== other.height) {
      return true;
    }
    const w = this.width;
    const h = this.height;
    const threshold = layout ? Math.max(12, Math.floor((Math.ceil(w / 8) * Math.ceil(h / 8)) / 200)) : 12;
    let changes = 0;
    for (let y = 0; y < h; y += 8) {
      for (let x = 0; x < w; x += 8) {
        if (this.differs(x, y, other)) {
          changes++;
          if (changes >= threshold) {
            return true;
          }
        }
      }
    }
    return false;
  }

  samePixels(other: RgbImage): boolean {
    if (this.width !== other.width || this.height !== other.height) {
      return false;
    }
    const a = this.data;
    const b = other.data;
    if (a.length !== b.length) {
      return false;
    }
    for (let i = 0; i < a.length; i++) {
      if (a[i] !== b[i]) {
        return false;
      }
    }
    return true;
  }

  /** Extracts a patch, clamped to the image bounds. */
  crop(left: number, top: number, cw: number, ch: number): RgbImage {
    const out = new Uint8Array(cw * ch * 3);
    const w = this.width;
    const h = this.height;
    for (let y = 0; y < ch; y++) {
      const sy = Math.max(0, Math.min(h - 1, top + y));
      for (let x = 0; x < cw; x++) {
        const sx = Math.max(0, Math.min(w - 1, left + x));
        const si = 3 * (sy * w + sx);
        const di = 3 * (y * cw + x);
        out[di] = this.data[si];
        out[di + 1] = this.data[si + 1];
        out[di + 2] = this.data[si + 2];
      }
    }
    return new RgbImage(cw, ch, out);
  }

  /** Bilinear upscale for close-up inspection. */
  upscaleNearest(factor: number): RgbImage {
    const nw = this.width * factor;
    const nh = this.height * factor;
    const out = new Uint8Array(nw * nh * 3);
    for (let y = 0; y < nh; y++) {
      const sy = Math.floor(y / factor);
      for (let x = 0; x < nw; x++) {
        const sx = Math.floor(x / factor);
        const si = 3 * (sy * this.width + sx);
        const di = 3 * (y * nw + x);
        out[di] = this.data[si];
        out[di + 1] = this.data[si + 1];
        out[di + 2] = this.data[si + 2];
      }
    }
    return new RgbImage(nw, nh, out);
  }
}

/** Converts RGBA_8888 buffer (HarmonyOS PixelMap readback) to RGB24. */
export function rgbaToRgb(rgba: Uint8Array, width: number, height: number): RgbImage {
  const rgb = new Uint8Array(width * height * 3);
  const pixels = width * height;
  for (let i = 0; i < pixels; i++) {
    const s = i * 4;
    const d = i * 3;
    rgb[d] = rgba[s];
    rgb[d + 1] = rgba[s + 1];
    rgb[d + 2] = rgba[s + 2];
  }
  return new RgbImage(width, height, rgb);
}

function evenSize(v: number): number {
  const r = Math.max(2, Math.round(v));
  return r % 2 === 0 ? r : r + 1;
}

/**
 * Model-space image size: the shorter side equals `shortSide` px (default 720,
 * the skydive-flash desktop height convention extended to portrait phones).
 */
export function modelSize(deviceW: number, deviceH: number, shortSide: number): number[] {
  const side = shortSide > 0 ? shortSide : 720;
  const scale = side / Math.min(deviceW, deviceH);
  return [evenSize(deviceW * scale), evenSize(deviceH * scale)];
}
