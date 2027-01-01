/**
 * Native hosted Skydive transport on OHOS, built on @ohos/webrtc 1.0.5.
 *
 * Video comes from OH_AVScreenCapture through getDisplayMedia; audio is the
 * native microphone track; commands use an ordered in-band DCEP channel on the
 * same native PeerConnection. ArkWeb/HDC screenshots are not used here.
 */
import webrtc, { Logging, LoggingSeverity } from '@ohos/webrtc';
import { http } from '@kit.NetworkKit';
import { buildHostOfferBody, checkOfferSdp } from './HostProfile';

export interface RelayStartOptions {
  key: string;
  endpoint: string;
  width: number;
  height: number;
  deviceWidth: number;
  deviceHeight: number;
  reasoningEffort: string;
}

interface HostedSessionResponse {
  session?: SessionId;
  transport?: SessionTransport;
  error?: string;
  message?: string;
}

interface SessionId {
  id?: string;
}

interface SessionTransport {
  sdp?: string;
  type?: string;
}

interface RtpStatView {
  kind?: string;
  bytesSent?: number;
  framesEncoded?: number;
  frameWidth?: number;
  frameHeight?: number;
  width?: number;
  height?: number;
}

interface NativeTransportEvent {
  type: string;
}

interface NativeErrorInfo {
  code: string;
  message: string;
}

interface NativeErrorEvent {
  type: string;
  error: NativeErrorInfo;
}

export class RelayNative {
  onEvent: ((raw: string) => void) | null = null;
  onLog: ((line: string) => void) | null = null;
  started: boolean = false;
  private closed: boolean = false;
  private open: boolean = false;
  private generation: number = 0;
  private factory: webrtc.PeerConnectionFactory | null = null;
  private pc: webrtc.RTCPeerConnection | null = null;
  private channel: webrtc.RTCDataChannel | null = null;
  private stream: webrtc.MediaStream | null = null;
  private videoTrack: webrtc.VideoTrack | null = null;
  private videoSource: webrtc.VideoSource | null = null;
  private audioSource: webrtc.AudioSource | null = null;
  private audioTrack: webrtc.AudioTrack | null = null;
  private statsTimer: number = -1;

  private log(line: string): void {
    if (this.onLog !== null) {
      this.onLog(line);
    }
  }

  async start(options: RelayStartOptions): Promise<void> {
    this.close();
    const generation = ++this.generation;
    this.closed = false;
    this.started = true;
    const width = options.width > 0 ? options.width : 720;
    const height = options.height > 0 ? options.height : 1634;
    const deviceWidth = options.deviceWidth > 0 ? options.deviceWidth : 1224;
    const deviceHeight = options.deviceHeight > 0 ? options.deviceHeight : 2776;

    try {
      Logging.enableLogThreads();
      Logging.enableLogTimeStamps();
      Logging.enableLogToDebugOutput(LoggingSeverity.INFO);
      this.log(`native rtc start ${width}x${height}`);

      // getDisplayMedia resolves against the process default factory. The
      // same factory must create the PeerConnection so the track belongs to
      // this call's signalling/worker threads.
      this.factory = new webrtc.PeerConnectionFactory({});
      webrtc.PeerConnectionFactory.setDefault(this.factory);
      const mediaDevices = new webrtc.MediaDevices();
      this.log('display media request (system consent required)');
      const captureStartAt = Date.now();
      const constraints: webrtc.MediaTrackConstraints = {
        width: width,
        height: height,
        ohosScreenCaptureAutoRotation: false
      };
      this.stream = await mediaDevices.getDisplayMedia({ video: constraints, audio: false });
      this.log(`getDisplayMedia resolved in ${Date.now() - captureStartAt} ms`);
      if (this.closed || generation !== this.generation) {
        return;
      }
      const videoTracks = this.stream.getVideoTracks();
      if (videoTracks.length === 0) {
        throw new Error('display stream has no video track');
      }
      this.videoTrack = videoTracks[0] as webrtc.VideoTrack;
      const sourceValue = this.videoTrack.getSource();
      if (sourceValue !== null) {
        this.videoSource = sourceValue as webrtc.VideoSource;
        this.videoSource.oncapturerstarted = (event: webrtc.VideoCapturerStartedEvent): void => {
          if (generation !== this.generation) {
            return;
          }
          this.log(`capturer started success=${event.success}`);
          if (!event.success) {
            this.emitError('capture_failed', '屏幕采集未获授权或启动失败');
          }
        };
        this.videoSource.oncapturerstopped = (_event: webrtc.Event): void => {
          if (generation === this.generation && !this.closed) {
            this.log('capturer stopped');
            this.emitError('capture_stopped', '屏幕采集已停止');
          }
        };
      }

      // The hosted profile expects a live Opus sendrecv m-line (same as the
      // working ArkWeb getUserMedia audio track). A disabled audio track sends
      // no RTP and leaves the native audio capturer waiting for running state.
      this.audioSource = this.factory.createAudioSource({
        echoCancellation: true,
        noiseSuppression: true
      });
      this.audioTrack = this.factory.createAudioTrack('audio', this.audioSource);

      const peer = this.factory.createPeerConnection({
        iceServers: [{ urls: ['stun:stun.l.google.com:19302'] }]
      });
      this.pc = peer;
      this.wirePeerEvents(peer, generation);
      peer.addTrack(this.videoTrack);
      peer.addTrack(this.audioTrack);

      const channel = peer.createDataChannel('', { ordered: true });
      this.channel = channel;
      this.wireChannel(channel, generation);

      this.log('creating offer');
      const offer = await peer.createOffer();
      await peer.setLocalDescription(offer);
      this.log(`local offer ready, gathering=${peer.iceGatheringState}`);
      await this.waitForIce(peer, 10000);
      if (this.closed || generation !== this.generation) {
        return;
      }
      const sdp = peer.localDescription?.sdp ?? '';
      this.logSdpSummary('offer', sdp);
      const body = buildHostOfferBody(sdp, {
        deviceWidth: deviceWidth,
        deviceHeight: deviceHeight,
        videoWidth: width,
        videoHeight: height,
        reasoningEffort: options.reasoningEffort
      });
      const protocolErrors = checkOfferSdp(sdp);
      if (protocolErrors.length > 0) {
        this.log(`offer check: ${protocolErrors.join('; ')}`);
      }
      this.log(`posting hosted session (${sdp.length} sdp chars)`);
      const answer = await this.postSession(options, body);
      if (this.closed || generation !== this.generation) {
        return;
      }
      const answerSdp = answer.transport?.sdp ?? '';
      this.logSdpSummary('answer', answerSdp);
      if (answerSdp.length === 0) {
        throw new Error('hosted session answer has no SDP');
      }
      await peer.setRemoteDescription({ type: 'answer', sdp: answerSdp });
      this.log(`answer applied session=${answer.session?.id ?? 'relay'}`);
      this.startStatsMonitor(peer, generation);
    } catch (e) {
      if (generation !== this.generation || this.closed) {
        return;
      }
      this.emitError('native_rtc', (e as Error).message ?? String(e));
    }
  }

  private wirePeerEvents(peer: webrtc.RTCPeerConnection, generation: number): void {
    peer.onicecandidate = (event: webrtc.RTCPeerConnectionIceEvent): void => {
      if (generation === this.generation && event.candidate !== undefined && event.candidate !== null) {
        this.log('local candidate gathered');
      }
    };
    peer.onicecandidateerror = (_event: webrtc.RTCPeerConnectionIceErrorEvent): void => {
      if (generation === this.generation) {
        this.log('ice candidate error');
      }
    };
    peer.oniceconnectionstatechange = (): void => {
      if (generation === this.generation) {
        this.log(`ice=${peer.iceConnectionState}`);
      }
    };
    peer.onicegatheringstatechange = (): void => {
      if (generation === this.generation) {
        this.log(`iceGathering=${peer.iceGatheringState}`);
      }
    };
    peer.onconnectionstatechange = (): void => {
      if (generation !== this.generation || this.closed) {
        return;
      }
      const state = peer.connectionState;
      this.log(`conn=${state}`);
      if (state === 'failed' || state === 'closed') {
        this.emitError('rtc_' + state, `WebRTC ${state}`);
      }
    };
    peer.ondatachannel = (event: webrtc.RTCDataChannelEvent): void => {
      if (generation === this.generation && event.channel !== null && event.channel !== undefined) {
        this.channel = event.channel;
        this.wireChannel(event.channel, generation);
      }
    };
  }

  private wireChannel(channel: webrtc.RTCDataChannel, generation: number): void {
    channel.onopen = (): void => {
      if (generation !== this.generation || this.closed) {
        return;
      }
      this.open = true;
      this.log('dc open');
      const opened: NativeTransportEvent = { type: 'transport.open' };
      this.emit(opened);
    };
    channel.onmessage = (event: webrtc.MessageEvent<string>): void => {
      if (generation !== this.generation || this.closed) {
        return;
      }
      const raw = typeof event.data === 'string' ? event.data : String(event.data);
      try {
        const parsed = JSON.parse(raw) as Record<string, Object>;
        if (typeof parsed['type'] !== 'string') {
          return;
        }
      } catch (_e) {
        this.log('invalid dc json');
        return;
      }
      this.emitRaw(raw);
    };
    channel.onclose = (): void => {
      if (generation !== this.generation) {
        return;
      }
      this.open = false;
      this.log('dc close');
      const closed: NativeTransportEvent = { type: 'transport.closed' };
      this.emit(closed);
    };
    channel.onerror = (_event: webrtc.RTCErrorEvent): void => {
      if (generation === this.generation) {
        this.log('dc error');
      }
    };
  }

  private logSdpSummary(tag: string, sdp: string): void {
    const lines = sdp.split(/\r?\n/).filter((line: string): boolean =>
      line.startsWith('m=') || line.startsWith('a=rtpmap:') || line.startsWith('a=setup:') ||
      line.startsWith('a=sctp-port') || line.startsWith('a=mid:') || line.startsWith('a=send') ||
      line.startsWith('a=recv') || line.startsWith('a=inactive') || line.startsWith('a=ice-lite')
    );
    this.log(`${tag} sdp: ${lines.join(' | ')}`);
  }

  private startStatsMonitor(peer: webrtc.RTCPeerConnection, generation: number): void {
    this.statsTimer = setInterval((): void => {
      if (generation !== this.generation || this.closed || peer.connectionState === 'closed') {
        this.stopStatsMonitor();
        return;
      }
      peer.getStats().then((report: webrtc.RTCStatsReport): void => {
        if (generation !== this.generation) {
          return;
        }
        report.stats.forEach((stat: webrtc.RTCStats, _key: string): void => {
          const s = stat as RtpStatView;
          if (stat.type === 'outbound-rtp') {
            this.log(`stat outbound ${s.kind ?? ''} ${s.frameWidth ?? 0}x${s.frameHeight ?? 0} bytes=${s.bytesSent ?? -1} frames=${s.framesEncoded ?? -1}`);
          } else if (stat.type === 'media-source' && s.width !== undefined && s.height !== undefined) {
            this.log(`stat source ${s.width}x${s.height}`);
          }
        });
      }).catch((_e: Error): void => {});
    }, 2000);
  }

  private stopStatsMonitor(): void {
    if (this.statsTimer >= 0) {
      clearInterval(this.statsTimer);
      this.statsTimer = -1;
    }
  }

  private waitForIce(peer: webrtc.RTCPeerConnection, timeoutMs: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      if (peer.iceGatheringState === 'complete') {
        resolve();
        return;
      }
      const startedAt = Date.now();
      const check = (): void => {
        if (peer.iceGatheringState === 'complete' || Date.now() - startedAt >= timeoutMs || this.closed) {
          resolve();
          return;
        }
        setTimeout(check, 100);
      };
      check();
    });
  }

  private async postSession(options: RelayStartOptions, body: object): Promise<HostedSessionResponse> {
    const url = options.endpoint.replace(/\/+$/, '') + '/v1/skydive/hosted/sessions';
    const req = http.createHttp();
    try {
      const response = await req.request(url, {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer ' + options.key
        } as Record<string, string>,
        extraData: JSON.stringify(body),
        connectTimeout: 15000,
        readTimeout: 45000,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false
      });
      const status = response.responseCode;
      const raw = typeof response.result === 'string' ? response.result : JSON.stringify(response.result);
      let parsed: HostedSessionResponse = {};
      try {
        parsed = JSON.parse(raw) as HostedSessionResponse;
      } catch (_e) {
        parsed = {};
      }
      if (status !== 201) {
        const detail = parsed.message ?? parsed.error ?? raw.substring(0, 200);
        throw new Error(`http_${status} ${detail}`);
      }
      return parsed;
    } finally {
      req.destroy();
    }
  }

  private emit(event: NativeTransportEvent | NativeErrorEvent): void {
    this.emitRaw(JSON.stringify(event));
  }

  private emitRaw(raw: string): void {
    if (this.onEvent !== null && !this.closed) {
      this.onEvent(raw);
    }
  }

  private emitError(code: string, message: string): void {
    const info: NativeErrorInfo = { code: code, message: message };
    const event: NativeErrorEvent = { type: 'error', error: info };
    this.emit(event);
  }

  /** Sends one already-built JSON on the native ordered channel; false until open. */
  send(raw: string): boolean {
    if (this.closed || !this.open || this.channel === null || this.channel.readyState !== 'open') {
      return false;
    }
    try {
      this.channel.send(raw);
      return true;
    } catch (e) {
      this.log('dc send failed: ' + ((e as Error).message ?? String(e)));
      return false;
    }
  }

  /**
   * Yield microphone to on-device speech recognizer while listening; restore
   * WebRTC capture afterwards. Voice track stays alive (SDP unchanged).
   */
  setMicPaused(paused: boolean): void {
    try {
      if (this.pc !== null && this.pc.connectionState !== 'closed') {
        this.pc.setAudioRecording(!paused);
      }
      if (this.audioTrack !== null) {
        this.audioTrack.enabled = !paused;
      }
      this.log(paused ? 'mic yielded to local recognizer' : 'mic restored to WebRTC');
    } catch (e) {
      this.log('setMicPaused failed: ' + ((e as Error).message ?? String(e)));
    }
  }

  close(): void {
    this.closed = true;
    this.stopStatsMonitor();
    this.started = false;
    this.open = false;
    this.generation += 1;
    const channel = this.channel;
    this.channel = null;
    if (channel !== null) {
      try {
        channel.close();
      } catch (_e) {
        // best effort while closing
      }
    }
    const videoTrack = this.videoTrack;
    const audioTrack = this.audioTrack;
    const peer = this.pc;
    this.videoTrack = null;
    this.audioTrack = null;
    this.pc = null;
    if (videoTrack !== null) {
      try {
        videoTrack.stop();
      } catch (_e) {
        // best effort while closing
      }
    }
    if (audioTrack !== null) {
      try {
        audioTrack.stop();
      } catch (_e) {
        // best effort while closing
      }
    }
    if (peer !== null) {
      try {
        peer.close();
      } catch (_e) {
        // best effort while closing
      }
    }
    this.stream = null;
    this.videoSource = null;
    this.audioSource = null;
    this.factory = null;
  }
}
