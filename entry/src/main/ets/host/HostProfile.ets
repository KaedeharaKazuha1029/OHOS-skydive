/**
 * Tool-call declaration for the 7maoo hosted Skydive endpoint.
 *
 *实测结论：
 * - platform 只能声明 macos / windows；android 虽返回 201，但 DataChannel 在 open 前被服务端关闭。
 * - 服务端覆盖 keyboard.keys 与 capabilities，客户端无法裁剪工具集；
 *   传 drawing 时 style_profile=ink，不传时 style_profile=original。
 * - 因此手机侧必须在端侧做 computer.* → 触屏动作映射，并用 context 引导模型行为。
 */

export interface HostTiming {
  sleep_mode: string;
  client_monotonic: boolean;
  client_action_freshness: boolean;
}

export interface HostDrawing {
  supported: string[];
}

export interface HostComputer {
  platform: string;
  drawing?: HostDrawing;
  reasoning_effort?: string;
  timing?: HostTiming;
  command_extensions?: string[];
}

export interface HostSession {
  type: string;
  computer?: HostComputer;
  context?: string;
}

export interface HostTransport {
  type: string;
  dcid: number;
  sdp: string;
}

export interface HostOfferBody {
  session: HostSession;
  transport: HostTransport;
}

export interface HostProfileOptions {
  platform?: string;
  reasoningEffort?: string;
  /** 传 true 时声明 ink 绘图（服务端 style_profile=ink）；否则不声明 drawing（style_profile=original）。 */
  declareInk?: boolean;
  /** 手机物理分辨率（用于 context 说明）。 */
  deviceWidth: number;
  deviceHeight: number;
  /** 推流视频帧分辨率（用于 context 说明）。 */
  videoWidth: number;
  videoHeight: number;
}

export const PHONE_CONTEXT: string =
  'You are controlling a HarmonyOS phone by touch. No mouse, no wheel, no hover, no trackpad, no desktop shortcuts. ' +
  'Use click/tap at coordinates for touching the screen, and swipe or drag gestures to scroll. ' +
  'Prefer tapping visible controls over keyboard shortcuts. Use only Back/Enter/Home/space/backspace keys; ' +
  'never use ctrl/alt/win/delete keys or multi-key chords. Do not draw or annotate on the screen. ' +
  'Return replies as short on-screen text only when necessary.';

export function phoneContext(deviceW: number, deviceH: number, videoW: number, videoH: number): string {
  return `${PHONE_CONTEXT} Physical screen ${deviceW}x${deviceH}; video frames ${videoW}x${videoH}.`;
}

/** 构造 POST /v1/skydive/hosted/sessions 的请求体。 */
export function buildHostOfferBody(sdp: string, opts: HostProfileOptions): HostOfferBody {
  const computer: HostComputer = {
    platform: opts.platform === 'macos' ? 'macos' : 'windows',
    reasoning_effort: opts.reasoningEffort === 'low' || opts.reasoningEffort === 'high' || opts.reasoningEffort === 'max'
      ? opts.reasoningEffort : 'low',
    timing: {
      sleep_mode: 'relative',
      client_monotonic: true,
      // Required by the hosted endpoint (false is rejected with invalid_session).
      client_action_freshness: true
    },
    command_extensions: []
  };
  if (opts.declareInk === true) {
    computer.drawing = { supported: ['ink', 'annotations.clear'] };
  }
  return {
    session: {
      type: 'skydive',
      computer: computer,
      context: phoneContext(opts.deviceWidth, opts.deviceHeight, opts.videoWidth, opts.videoHeight)
    },
    transport: { type: 'webrtc', dcid: 0, sdp: sdp }
  };
}

/** 校验 Offer 中服务端强制要求的媒体与通道声明（本地模拟测试用）。 */
export function checkOfferSdp(sdp: string): string[] {
  const errors: string[] = [];
  if (!/a=rtpmap:\d+ H264\/90000/.test(sdp)) {
    errors.push('video 缺少 H264/90000（仅 VP8 会返回 400 Bad Request）');
  }
  if (!/a=fmtp:\d+[^\r\n]*packetization-mode=1/.test(sdp)) {
    errors.push('video 缺少 packetization-mode=1');
  }
  if (!/a=rtpmap:\d+ opus\/48000\/2/i.test(sdp)) {
    errors.push('audio 缺少 opus/48000/2');
  }
  if (!/^m=application .+ webrtc-datachannel/m.test(sdp)) {
    errors.push('缺少 m=application ... webrtc-datachannel（不创建 DataChannel 会返回 400）');
  }
  if (!/typ srflx/.test(sdp)) {
    errors.push('缺少 srflx 候选（需配置 STUN，否则 ICE 不稳定）');
  }
  return errors;
}
