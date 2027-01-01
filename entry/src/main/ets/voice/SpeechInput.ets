/**
 * On-device offline Chinese speech input (CoreSpeechKit speechRecognizer +
 * AudioKit AudioCapturer).
 *
 * - zh-CN offline short-speech model (max 60 s per engine session).
 * - Captures 16 kHz / mono / 16-bit PCM and feeds 640-byte chunks (20 ms)
 *   into the recognizer.
 * - Tap once to start, tap again to finish. The short-speech engine ends a
 *   segment by itself after silence, so finished segments are accumulated and
 *   a fresh engine session is started transparently until the user taps again
 *   (or cancels). Partial text is streamed through onPartial and the merged
 *   text is delivered once through onFinal.
 * - Each segment is rotated at 50 s so it stays below the 60 s engine limit.
 */
import { speechRecognizer } from '@kit.CoreSpeechKit';
import { audio } from '@kit.AudioKit';
import { abilityAccessCtrl, common, PermissionRequestResult, Permissions } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';

const SAMPLE_RATE = 16000;
const CHUNK_BYTES = 640;
const MAX_SEGMENT_MS = 50000;
/** Pause duration that commits a streaming segment during an active task. */
const STREAM_IDLE_COMMIT_MS = 1800;
const RESTART_DELAY_MS = 80;
const FINISH_TIMEOUT_MS = 2500;
const START_ACK_TIMEOUT_MS = 2500;
const PERMISSION_WAIT_MS = 30000;

function isAsciiAlnum(code: number): boolean {
  return (code >= 48 && code <= 57) || (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
}

/** Joins recognized segments: Chinese joins directly, ASCII words get a space. */
function joinSpeechText(base: string, addition: string): string {
  const a = base.trim();
  const b = addition.trim();
  if (a.length === 0) {
    return b;
  }
  if (b.length === 0) {
    return a;
  }
  const needSpace = isAsciiAlnum(a.charCodeAt(a.length - 1)) && isAsciiAlnum(b.charCodeAt(0));
  return needSpace ? `${a} ${b}` : `${a}${b}`;
}

function charCount(text: string): number {
  return Array.from(text).length;
}

export class SpeechInput implements speechRecognizer.RecognitionListener {
  private engine: speechRecognizer.SpeechRecognitionEngine | null = null;
  private capturer: audio.AudioCapturer | null = null;
  private sessionId: string = '';
  private sessionSeq: number = 0;
  // User intent: true from start until the second tap / cancel.
  private listening: boolean = false;
  // User asked to stop; waiting for the engine's final result.
  private finishing: boolean = false;
  // A recognizer segment is open and accepts audio.
  private segmentActive: boolean = false;
  // engine.finish() has been sent for the current segment (user stop or rotation).
  private segmentClosing: boolean = false;
  // Whole gesture completed (final delivered or cancelled).
  private completed: boolean = true;
  private accumulated: string = '';
  private partial: string = '';
  private finalText: string = '';
  private segmentTimer: number = -1;
  private finishTimer: number = -1;
  private rotateTimer: number = -1;
  private startAck: ((ok: boolean) => void) | null = null;
  private readAbort: boolean = false;
  private readBytes: number = 0;
  private notifyState: (state: string, detail: string) => void;
  private notifyPartial: (text: string) => void;
  private notifyFinal: (text: string) => void;
  private notifyError: (message: string) => void;
  private notifyLog: (line: string) => void;
  /** 执行中开启流式补充：说话停顿后不点第二次也自动交付当前累积文本并继续聆听。 */
  private streamingSupplement: boolean = false;
  private streamCommitTimer: number = -1;
  private committedOffset: number = 0;
  private onStreamingSupplement: ((text: string) => void) | null = null;

  constructor(onState: (state: string, detail: string) => void,
    onPartial: (text: string) => void,
    onFinal: (text: string) => void,
    onError: (message: string) => void,
    onLog: (line: string) => void,
    onStreamingSupplement?: (text: string) => void) {
    this.notifyState = onState;
    this.notifyPartial = onPartial;
    this.notifyFinal = onFinal;
    this.notifyError = onError;
    this.notifyLog = onLog;
    this.onStreamingSupplement = onStreamingSupplement !== undefined ? onStreamingSupplement : null;
  }

  /** 切换流式补充模式：true 时，执行中每说完一段停顿即自动发出。 */
  setStreamingSupplement(enabled: boolean): void {
    this.streamingSupplement = enabled;
    if (!enabled) {
      this.clearStreamCommitTimer();
    } else {
      this.scheduleStreamCommit();
    }
  }

  isStreamingSupplement(): boolean {
    return this.streamingSupplement;
  }

  isListening(): boolean {
    return this.listening || this.finishing;
  }

  isSupported(): boolean {
    try {
      return canIUse('SystemCapability.AI.SpeechRecognizer');
    } catch (e) {
      return false;
    }
  }

  /** Ensures the microphone permission has been granted (dialog on first use). */
  async ensurePermission(ctx: common.UIAbilityContext): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const permissions: Array<Permissions> = ['ohos.permission.MICROPHONE'];
      const request: Promise<PermissionRequestResult> = atManager.requestPermissionsFromUser(ctx, permissions);
      return await new Promise<boolean>((resolve: (value: boolean) => void) => {
        let settled = false;
        const finish = (value: boolean): void => {
          if (!settled) {
            settled = true;
            resolve(value);
          }
        };
        request.then((result: PermissionRequestResult): void => {
          finish(result.authResults.length > 0 && result.authResults[0] === 0);
        }).catch((_e: Object): void => {
          finish(false);
        });
        setTimeout((): void => {
          finish(false);
        }, PERMISSION_WAIT_MS);
      });
    } catch (e) {
      this.notifyLog(`申请麦克风权限失败 · ${(e as Error).message}`);
      return false;
    }
  }

  private async ensureEngine(): Promise<speechRecognizer.SpeechRecognitionEngine> {
    if (this.engine !== null) {
      return this.engine;
    }
    const extraParams: Record<string, Object> = { 'locate': 'CN', 'recognizerMode': 'short' };
    const params: speechRecognizer.CreateEngineParams = {
      language: 'zh-CN',
      online: 1,
      extraParams: extraParams
    };
    const engine = await speechRecognizer.createEngine(params);
    engine.setListener(this);
    this.engine = engine;
    this.notifyLog('离线语音识别引擎已就绪（zh-CN · 短语音）');
    return engine;
  }

  private async createCapturer(): Promise<audio.AudioCapturer> {
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };
    const capturerInfo: audio.AudioCapturerInfo = {
      source: audio.SourceType.SOURCE_TYPE_MIC,
      capturerFlags: 0
    };
    const options: audio.AudioCapturerOptions = {
      streamInfo: streamInfo,
      capturerInfo: capturerInfo
    };
    return await audio.createAudioCapturer(options);
  }

  /** Starts one voice input gesture. Returns true once mic capture is running. */
  async start(ctx: common.UIAbilityContext): Promise<boolean> {
    if (this.listening || this.finishing) {
      return true;
    }
    this.notifyState('starting', '正在准备语音识别');
    if (!this.isSupported()) {
      this.notifyError('当前设备不支持离线语音识别（CoreSpeechKit）');
      return false;
    }
    const granted = await this.ensurePermission(ctx);
    if (!granted) {
      this.notifyError('未授予麦克风权限，请在系统权限中允许后重试');
      return false;
    }
    let engine: speechRecognizer.SpeechRecognitionEngine;
    try {
      engine = await this.ensureEngine();
    } catch (e) {
      const err = e as BusinessError;
      const message = err.message !== undefined ? err.message : (e as Error).message;
      this.notifyError(`语音识别引擎初始化失败：${message}`);
      return false;
    }
    try {
      this.resetGesture();
      const capturer = await this.createCapturer();
      this.capturer = capturer;
      await capturer.start();
      const started = await this.beginSegment(engine);
      if (!started || this.completed) {
        this.abortStart('语音识别启动失败，请重试');
        return false;
      }
      this.listening = true;
      this.readAbort = false;
      this.runReadLoop(capturer, engine);
      this.notifyState('listening', '正在聆听，再点一次结束并发送');
      return true;
    } catch (e) {
      const err = e as BusinessError;
      const message = err.message !== undefined ? err.message : (e as Error).message;
      this.abortStart(`无法开始语音输入：${message}`);
      return false;
    }
  }

  /** Tap again: stop capture, ask the engine for the final result. */
  stop(): void {
    if (this.completed || this.finishing || !this.listening) {
      return;
    }
    this.listening = false;
    this.finishing = true;
    this.notifyState('stopping', '正在结束语音识别');
    if (this.rotateTimer >= 0) {
      clearTimeout(this.rotateTimer);
      this.rotateTimer = -1;
    }
    if (!this.segmentActive) {
      this.finishAll('识别完成');
      return;
    }
    if (this.segmentTimer >= 0) {
      clearTimeout(this.segmentTimer);
      this.segmentTimer = -1;
    }
    const capturer = this.capturer;
    if (capturer !== null) {
      try {
        capturer.stop().catch((_e: Object): void => {
        });
      } catch (e) {
        // ignore
      }
    }
    const sessionId = this.sessionId;
    if (this.segmentClosing) {
      if (this.finishTimer < 0) {
        this.finishTimer = setTimeout((): void => {
          this.finishTimer = -1;
          if (!this.completed) {
            this.finishAll('识别完成（等待最终结果超时）');
          }
        }, FINISH_TIMEOUT_MS);
      }
      return;
    }
    const engine = this.engine;
    if (engine === null) {
      this.finishAll('识别结束');
      return;
    }
    try {
      engine.finish(sessionId);
      this.segmentClosing = true;
    } catch (e) {
      this.notifyLog(`结束识别失败 · ${(e as Error).message}`);
      this.finishAll('识别结束');
      return;
    }
    this.finishTimer = setTimeout((): void => {
      this.finishTimer = -1;
      if (!this.completed) {
        this.finishAll('识别完成（等待最终结果超时）');
      }
    }, FINISH_TIMEOUT_MS);
  }

  /** Discards the current gesture without delivering text. */
  cancel(): void {
    if (this.completed) {
      return;
    }
    const sessionId = this.sessionId;
    const engine = this.engine;
    if (engine !== null && sessionId.length > 0) {
      try {
        engine.cancel(sessionId);
      } catch (e) {
        // ignore
      }
    }
    this.completed = true;
    this.listening = false;
    this.finishing = false;
    this.segmentActive = false;
    this.segmentClosing = false;
    this.accumulated = '';
    this.partial = '';
    this.finalText = '';
    this.clearTimers();
    this.releaseCapturer(false);
    this.notifyState('idle', '已取消语音输入');
  }

  shutdown(): void {
    this.cancel();
    const engine = this.engine;
    this.engine = null;
    if (engine !== null) {
      try {
        engine.shutdown();
      } catch (e) {
        // ignore
      }
    }
  }

  private resetGesture(): void {
    this.clearTimers();
    this.clearStreamCommitTimer();
    this.listening = false;
    this.finishing = false;
    this.segmentActive = false;
    this.segmentClosing = false;
    this.completed = false;
    this.accumulated = '';
    this.partial = '';
    this.finalText = '';
    this.readAbort = false;
    this.readBytes = 0;
    this.committedOffset = 0;
  }

  private clearStreamCommitTimer(): void {
    if (this.streamCommitTimer >= 0) {
      clearTimeout(this.streamCommitTimer);
      this.streamCommitTimer = -1;
    }
  }

  /** 有新实时文字时防抖 1.8s，停顿到达即把未提交部分发出去，持续聆听不中断。 */
  private scheduleStreamCommit(): void {
    this.clearStreamCommitTimer();
    if (!this.streamingSupplement || !this.listening || this.finishing || this.completed ||
      this.onStreamingSupplement === null) {
      return;
    }
    this.streamCommitTimer = setTimeout((): void => {
      this.streamCommitTimer = -1;
      this.commitStreamingChunk();
    }, STREAM_IDLE_COMMIT_MS);
  }

  private commitStreamingChunk(): void {
    if (!this.streamingSupplement || this.completed || this.finishing || this.onStreamingSupplement === null) {
      return;
    }
    const live = (this.finalText.length > 0 ? this.finalText : this.partial).trim();
    const combined = joinSpeechText(this.accumulated, live);
    const offset = Math.min(this.committedOffset, combined.length);
    const chunk = combined.substring(offset).trim();
    // Avoid sending a 1-char punctuation noise (e.g. "。" from environment noise).
    const meaningful = Array.from(chunk).filter((ch: string): boolean => /[A-Za-z0-9一-龥]/.test(ch)).length;
    if (meaningful >= 2) {
      this.committedOffset = combined.length;
      this.onStreamingSupplement(chunk);
      this.notifyLog(`流式语音补充已自动发送（${chunk.length} 字，无需点第二次）`);
    }
  }

  private abortStart(message: string): void {
    this.completed = true;
    this.listening = false;
    this.finishing = false;
    this.segmentActive = false;
    this.segmentClosing = false;
    this.accumulated = '';
    this.partial = '';
    this.finalText = '';
    this.clearTimers();
    this.clearStreamCommitTimer();
    this.releaseCapturer(false);
    this.notifyError(message);
  }

  private async beginSegment(engine: speechRecognizer.SpeechRecognitionEngine): Promise<boolean> {
    this.sessionSeq += 1;
    const sessionId = `skydive_voice_${Date.now()}_${this.sessionSeq}`;
    this.sessionId = sessionId;
    this.partial = '';
    this.finalText = '';
    this.segmentActive = true;
    this.segmentClosing = false;
    const ack = new Promise<boolean>((resolve: (ok: boolean) => void) => {
      this.startAck = resolve;
    });
    const audioInfo: speechRecognizer.AudioInfo = {
      audioType: 'pcm',
      sampleRate: SAMPLE_RATE,
      soundChannel: 1,
      sampleBit: 16
    };
    const startParams: speechRecognizer.StartParams = {
      sessionId: sessionId,
      audioInfo: audioInfo
    };
    try {
      engine.startListening(startParams);
    } catch (e) {
      this.segmentActive = false;
      this.startAck = null;
      this.notifyLog(`启动语音段落失败 · ${(e as Error).message}`);
      return false;
    }
    const started = await this.waitStartAck(ack);
    if (!started) {
      this.segmentActive = false;
      try {
        engine.cancel(sessionId);
      } catch (e) {
        // ignore
      }
      if (this.sessionId === sessionId) {
        this.sessionId = '';
      }
      return false;
    }
    this.scheduleSegmentTimer();
    return true;
  }

  private async waitStartAck(ack: Promise<boolean>): Promise<boolean> {
    return await new Promise<boolean>((resolve: (ok: boolean) => void) => {
      let settled = false;
      const finish = (value: boolean): void => {
        if (!settled) {
          settled = true;
          this.startAck = null;
          resolve(value);
        }
      };
      ack.then((ok: boolean): void => {
        finish(ok);
      });
      setTimeout((): void => {
        finish(false);
      }, START_ACK_TIMEOUT_MS);
    });
  }

  private scheduleSegmentTimer(): void {
    if (this.segmentTimer >= 0) {
      clearTimeout(this.segmentTimer);
      this.segmentTimer = -1;
    }
    this.segmentTimer = setTimeout((): void => {
      this.segmentTimer = -1;
      if (this.completed || this.finishing || !this.listening || !this.segmentActive) {
        return;
      }
      const sessionId = this.sessionId;
      const engine = this.engine;
      this.notifyLog('单段接近 60 秒上限，自动续接下一段');
      this.segmentClosing = true;
      if (engine === null) {
        this.handleSegmentEnd(sessionId, '本段识别结束');
        return;
      }
      try {
        engine.finish(sessionId);
      } catch (e) {
        this.handleSegmentEnd(sessionId, '本段识别结束');
        return;
      }
      this.finishTimer = setTimeout((): void => {
        this.finishTimer = -1;
        if (!this.completed && this.segmentActive && this.sessionId === sessionId) {
          this.handleSegmentEnd(sessionId, '本段识别结束');
        }
      }, FINISH_TIMEOUT_MS);
    }, MAX_SEGMENT_MS);
  }

  private mergeCurrentSegment(): void {
    const text = (this.finalText.length > 0 ? this.finalText : this.partial).trim();
    if (text.length > 0) {
      this.accumulated = joinSpeechText(this.accumulated, text);
    }
    this.partial = '';
    this.finalText = '';
    // Segment boundary commits immediately in streaming-supplement mode.
    if (this.streamingSupplement && this.listening && !this.finishing && !this.completed) {
      this.commitStreamingChunk();
    }
  }

  /**
   * Called when an engine segment ends (silence VAD, timeout rotation or user
   * stop). While the user still wants to listen, the accumulated text is kept
   * and a new segment is opened transparently.
   */
  private handleSegmentEnd(sessionId: string, detail: string): void {
    if (this.completed || sessionId !== this.sessionId || !this.segmentActive) {
      return;
    }
    this.segmentActive = false;
    this.segmentClosing = false;
    if (this.finishTimer >= 0) {
      clearTimeout(this.finishTimer);
      this.finishTimer = -1;
    }
    if (this.segmentTimer >= 0) {
      clearTimeout(this.segmentTimer);
      this.segmentTimer = -1;
    }
    this.mergeCurrentSegment();
    if (this.finishing || !this.listening) {
      this.finishAll(detail);
      return;
    }
    this.notifyPartial(this.accumulated);
    this.notifyLog(`${detail} · 自动续接下一段`);
    this.scheduleSegmentRestart();
  }

  private scheduleSegmentRestart(): void {
    if (this.rotateTimer >= 0) {
      clearTimeout(this.rotateTimer);
      this.rotateTimer = -1;
    }
    this.rotateTimer = setTimeout((): void => {
      this.rotateTimer = -1;
      if (this.completed || this.finishing || !this.listening) {
        return;
      }
      this.restartSegment();
    }, RESTART_DELAY_MS);
  }

  private restartSegment(): void {
    const engine = this.engine;
    if (engine === null) {
      this.finishAll('识别结束');
      return;
    }
    this.beginSegment(engine).then((started: boolean): void => {
      if (this.completed) {
        if (started) {
          try {
            engine.cancel(this.sessionId);
          } catch (e) {
            // ignore
          }
        }
        return;
      }
      if (!started) {
        this.finishAll('语音续接失败');
        return;
      }
      if (this.finishing || !this.listening) {
        return;
      }
      this.notifyLog('语音段落已续接，继续聆听');
      this.notifyState('listening', '正在聆听，再点一次结束并发送');
    }).catch((_e: Object): void => {
      if (!this.completed) {
        this.finishAll('语音续接失败');
      }
    });
  }

  private finishAll(detail: string): void {
    if (this.completed) {
      return;
    }
    this.completed = true;
    this.listening = false;
    this.finishing = false;
    this.segmentActive = false;
    this.segmentClosing = false;
    this.mergeCurrentSegment();
    const text = this.accumulated.trim();
    this.accumulated = '';
    this.partial = '';
    this.finalText = '';
    this.clearTimers();
    this.releaseCapturer(true);
    this.clearStreamCommitTimer();
    this.notifyState('idle', text.length > 0 ? '识别完成' : '未识别到内容');
    this.notifyLog(`${detail} · 识别 ${charCount(text)} 字`);
    this.notifyFinal(text);
  }

  private clearTimers(): void {
    if (this.segmentTimer >= 0) {
      clearTimeout(this.segmentTimer);
      this.segmentTimer = -1;
    }
    if (this.finishTimer >= 0) {
      clearTimeout(this.finishTimer);
      this.finishTimer = -1;
    }
    if (this.rotateTimer >= 0) {
      clearTimeout(this.rotateTimer);
      this.rotateTimer = -1;
    }
  }

  private audioSink(): boolean {
    return this.listening && !this.finishing && this.segmentActive && !this.segmentClosing &&
      this.sessionId.length > 0;
  }

  private releaseCapturer(logSession: boolean): void {
    this.readAbort = true;
    const capturer = this.capturer;
    this.capturer = null;
    if (capturer !== null) {
      try {
        capturer.release().catch((_e: Object): void => {
        });
      } catch (e) {
        // ignore
      }
    }
    if (logSession && this.sessionId.length > 0) {
      this.notifyLog(`语音会话结束 · 音频 ${this.readBytes} 字节`);
    }
  }

  private async runReadLoop(capturer: audio.AudioCapturer,
    engine: speechRecognizer.SpeechRecognitionEngine): Promise<void> {
    while (!this.readAbort && !this.completed) {
      let buffer: ArrayBuffer;
      try {
        buffer = await capturer.read(CHUNK_BYTES, true);
      } catch (e) {
        if (this.readAbort || this.completed || this.finishing) {
          break;
        }
        this.notifyLog(`读取麦克风失败 · ${(e as Error).message}`);
        if (this.listening) {
          this.stop();
        }
        break;
      }
      if (buffer.byteLength === 0) {
        continue;
      }
      this.readBytes += buffer.byteLength;
      if (!this.audioSink()) {
        continue;
      }
      const sessionId = this.sessionId;
      const bytes = new Uint8Array(buffer);
      try {
        if (bytes.byteLength === CHUNK_BYTES || bytes.byteLength === CHUNK_BYTES * 2) {
          engine.writeAudio(sessionId, bytes);
        } else {
          for (let offset = 0; offset + CHUNK_BYTES <= bytes.byteLength; offset += CHUNK_BYTES) {
            engine.writeAudio(sessionId, bytes.subarray(offset, offset + CHUNK_BYTES));
          }
        }
      } catch (e) {
        if (this.readAbort || this.completed) {
          break;
        }
        if (this.audioSink() && this.sessionId === sessionId) {
          this.notifyLog(`写入音频失败 · ${(e as Error).message}`);
          this.handleSegmentEnd(sessionId, '写入音频中断');
        }
      }
    }
  }

  // ---- speechRecognizer.RecognitionListener ----

  onStart(sessionId: string, _eventMessage: string): void {
    if (sessionId === this.sessionId && this.startAck !== null) {
      const ack = this.startAck;
      this.startAck = null;
      ack(true);
    }
  }

  onEvent(sessionId: string, eventCode: number, _eventMessage: string): void {
    if (sessionId !== this.sessionId) {
      return;
    }
    this.notifyLog(`语音事件 ${eventCode === 1 ? '开始说话' : eventCode === 3 ? '说话停止' : eventCode}`);
  }

  onResult(sessionId: string, result: speechRecognizer.SpeechRecognitionResult): void {
    if (this.completed || sessionId !== this.sessionId || !this.segmentActive) {
      return;
    }
    const text = result.result !== undefined && result.result !== null ? result.result : '';
    if (text.length > 0) {
      if (result.isFinal) {
        this.finalText = text;
      } else {
        this.partial = text;
      }
      if (!this.finishing && this.listening) {
        const live = this.finalText.length > 0 ? this.finalText : this.partial;
        this.notifyPartial(joinSpeechText(this.accumulated, live));
        this.scheduleStreamCommit();
      }
    }
    if (result.isLast) {
      if (text.length > 0) {
        this.finalText = text;
      }
      this.handleSegmentEnd(sessionId, '本段识别结束');
    }
  }

  onComplete(sessionId: string, _eventMessage: string): void {
    if (this.completed || sessionId !== this.sessionId || !this.segmentActive) {
      return;
    }
    this.handleSegmentEnd(sessionId, '本段识别结束');
  }

  onError(sessionId: string, errorCode: number, errorMessage: string): void {
    if (sessionId.length > 0 && sessionId !== this.sessionId) {
      return;
    }
    if (this.startAck !== null) {
      const ack = this.startAck;
      this.startAck = null;
      this.notifyLog(`语音启动错误 · ${errorCode} ${errorMessage}`);
      ack(false);
      return;
    }
    if (this.completed || !this.segmentActive) {
      return;
    }
    this.segmentActive = false;
    this.segmentClosing = false;
    this.notifyLog(`语音识别错误 · ${errorCode} ${errorMessage}`);
    // Keep any text recognized before failing.
    this.mergeCurrentSegment();
    const text = this.accumulated.trim();
    this.completed = true;
    this.listening = false;
    this.finishing = false;
    this.accumulated = '';
    this.partial = '';
    this.finalText = '';
    this.clearTimers();
    this.clearStreamCommitTimer();
    this.releaseCapturer(true);
    if (text.length > 0) {
      this.notifyState('idle', `识别中断，保留已识别内容 · ${errorMessage}`);
      this.notifyLog(`识别 ${charCount(text)} 字`);
      this.notifyFinal(text);
    } else {
      this.notifyState('error', `语音识别失败 · ${errorCode} ${errorMessage}`);
      this.notifyError(`语音识别失败（${errorCode}）：${errorMessage}`);
    }
  }
}
