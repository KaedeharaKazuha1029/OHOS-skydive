/**
 * Screenshot decoding, model-space scaling and JPEG encoding via Image Kit.
 *
 * The observation handed to the model keeps the shorter side at 720 px
 * (same convention as skydive-flash's 720 px desktop height, extended to
 * portrait phone screens so UI text stays legible). Device coordinates are
 * mapped back to physical pixels by OhosDevice before injection.
 */
import { image } from '@kit.ImageKit';
import { fileIo } from '@kit.CoreFileKit';
import { RgbImage, modelSize, rgbaToRgb } from '../agent/Image';

export class CapturedImage {
  rgb: RgbImage;
  jpeg: Uint8Array;
  width: number;
  height: number;
  deviceW: number;
  deviceH: number;

  constructor(rgb: RgbImage, jpeg: Uint8Array, deviceW: number, deviceH: number) {
    this.rgb = rgb;
    this.jpeg = jpeg;
    this.width = rgb.width;
    this.height = rgb.height;
    this.deviceW = deviceW;
    this.deviceH = deviceH;
  }
}

/** Decodes a screenshot file and produces model-space RGB, JPEG and physical size. */
export async function decodeScreenshot(path: string, shortSide: number): Promise<CapturedImage> {
  const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
  let source: image.ImageSource | null = null;
  let pixelMap: image.PixelMap | null = null;
  let packer: image.ImagePacker | null = null;
  try {
    source = image.createImageSource(file.fd);
    const info: image.ImageInfo = await source.getImageInfo();
    const deviceW = info.size.width;
    const deviceH = info.size.height;
    if (!(deviceW > 0 && deviceH > 0)) {
      throw new Error('截图尺寸异常');
    }
    const size = modelSize(deviceW, deviceH, shortSide);
    const mw: number = size[0];
    const mh: number = size[1];
    const decodeOptions: image.DecodingOptions = {
      desiredSize: { width: mw, height: mh },
      desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
      editable: false
    };
    pixelMap = await source.createPixelMap(decodeOptions);
    const decodedInfo: image.ImageInfo = await pixelMap.getImageInfo();
    const outW = decodedInfo.size.width;
    const outH = decodedInfo.size.height;
    if (!(outW > 0 && outH > 0)) {
      throw new Error('解码尺寸异常');
    }
    const rgba = new Uint8Array(outW * outH * 4);
    await pixelMap.readPixelsToBuffer(rgba.buffer);
    const rgb = rgbaToRgb(rgba, outW, outH);
    packer = image.createImagePacker();
    const packOptions: image.PackingOption = { format: 'image/jpeg', quality: 80 };
    const packed = await packer.packToData(pixelMap, packOptions);
    const jpeg = new Uint8Array(packed);
    return new CapturedImage(rgb, jpeg, deviceW, deviceH);
  } finally {
    if (packer !== null) {
      try {
        await packer.release();
      } catch (e) {
        // ignore
      }
    }
    if (pixelMap !== null) {
      try {
        await pixelMap.release();
      } catch (e) {
        // ignore
      }
    }
    if (source !== null) {
      try {
        await source.release();
      } catch (e) {
        // ignore
      }
    }
    try {
      fileIo.closeSync(file);
    } catch (e) {
      // ignore
    }
  }
}

/** Encodes an RGB24 image as JPEG (used for close-up inspection). */
export async function encodeRgbJpeg(rgb: RgbImage, quality: number): Promise<Uint8Array> {
  const rgba = new Uint8Array(rgb.width * rgb.height * 4);
  const n = rgb.width * rgb.height;
  for (let i = 0; i < n; i++) {
    const s = i * 3;
    const d = i * 4;
    rgba[d] = rgb.data[s];
    rgba[d + 1] = rgb.data[s + 1];
    rgba[d + 2] = rgb.data[s + 2];
    rgba[d + 3] = 255;
  }
  let pixelMap: image.PixelMap | null = null;
  let packer: image.ImagePacker | null = null;
  try {
    const initOptions: image.InitializationOptions = {
      size: { width: rgb.width, height: rgb.height },
      pixelFormat: image.PixelMapFormat.RGBA_8888,
      editable: false
    };
    pixelMap = await image.createPixelMap(rgba.buffer, initOptions);
    packer = image.createImagePacker();
    const packOptions: image.PackingOption = { format: 'image/jpeg', quality: quality };
    const packed = await packer.packToData(pixelMap, packOptions);
    return new Uint8Array(packed);
  } finally {
    if (packer !== null) {
      try {
        await packer.release();
      } catch (e) {
        // ignore
      }
    }
    if (pixelMap !== null) {
      try {
        await pixelMap.release();
      } catch (e) {
        // ignore
      }
    }
  }
}
