export interface SkydiveCaptureState {
  started: boolean;
  width: number;
  height: number;
  fps: number;
  frames: number;
  lastPtsNs: number;
}

export interface SkydiveCaptureConfig {
  width: number;
  height: number;
  fps: number;
  bitrate: number;
}

export const start: (config: SkydiveCaptureConfig,
  onFrame: (data: ArrayBuffer, captureNtpNs: number, width: number, height: number) => void) => boolean;
export const stop: () => boolean;
export const getState: () => SkydiveCaptureState;
