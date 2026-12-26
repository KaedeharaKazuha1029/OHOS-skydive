/**
 * Frame data passed through the uninterrupted phone loop. The old desktop
 * DisplayFrameFence / LastAction checks are intentionally removed: a model
 * decision is executed immediately and never discarded for frame changes.
 */
import { RgbImage } from './Image';

export class Picture {
  started: number = 0; // Date.now() when the capture command was issued
  image: RgbImage;
  deviceW: number = 0;
  deviceH: number = 0;
  focus: number = 1;
  focusLabel: string = 'screen';
  jpeg: Uint8Array | null = null;

  constructor(image: RgbImage, started: number) {
    this.image = image;
    this.started = started;
  }

  ageMs(now: number): number {
    return now - this.started;
  }

  visuallyChanged(next: Picture): boolean {
    return this.focus !== next.focus || this.pixelsChanged(next, false);
  }

  layoutChanged(next: Picture): boolean {
    return this.focus !== next.focus || this.pixelsChanged(next, true);
  }

  pixelsChanged(next: Picture, layout: boolean): boolean {
    if (this.image.samePixels(next.image)) {
      return false;
    }
    return this.image.gridChanged(next.image, layout);
  }
}
