/**
 * Coordinates one hosted Skydive (relay) session:
 *   native display capture -> H.264 -> native WebRTC -> 7maoo hosted session
 *   DataChannel computer.* -> HostCommandMapper -> OhosDevice -> results
 */
import { display } from '@kit.ArkUI';
import { systemDateTime } from '@kit.BasicServicesKit';
import { OhosDevice } from '../control/OhosDevice';
import { RunReport, TrajectoryTurn } from '../agent/RunBook';
import { Cmd as OhosCmd } from '../model/Types';
import { Cmd } from './HostCommandMapper';
import { HostBridge, DeviceExecutor, HostReceipt, TrajectorySink, TrajectoryStep } from './HostBridge';
import { HostCommandMapper, MapperConfig } from './HostCommandMapper';
import { RelayTransport, RelayStartOptions } from './RelayTransport';

export interface RelayConfig {
  key: string;
  endpoint: string;
  reasoningEffort: string;
  width: number;
  height: number;
}

export class RelaySession {
  private transport: RelayTransport = RelayTransport.get();
  private bridge: HostBridge | null = null;
  private mapper: HostCommandMapper | null = null;
  private device: OhosDevice | null = null;
  private report: RunReport | null = null;
  private startWallMs: number = 0;
  private captureStarted: boolean = false;
  onSpeech: ((text: string) => void) | null = null;
  lastError: string = '';
  private clockNow(): string {
    const d = new Date();
    const two = (n: number): string => n < 10 ? `0${n}` : `${n}`;
    return `${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`;
  }

  isRunning(): boolean {
    return this.bridge !== null && !this.bridge.stopped;
  }

  isCaptureStarted(): boolean {
    return this.captureStarted || (this.bridge !== null && !this.bridge.stopped && this.bridge.sessionId.length > 0);
  }

  start(task: string, device: OhosDevice, report: RunReport, config: RelayConfig): void {
    this.stop();
    this.lastError = '';
    this.captureStarted = false;
    this.device = device;
    this.report = report;
    this.startWallMs = Date.now();
    let uptimeStartNs = -1;
    try {
      uptimeStartNs = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP, true);
    } catch (_e) {
      uptimeStartNs = -1;
    }
    const screen = display.getDefaultDisplaySync();
    const cfg: MapperConfig = {
      frameWidth: config.width > 0 ? config.width : 720,
      frameHeight: config.height > 0 ? config.height : 1634,
      deviceWidth: screen.width,
      deviceHeight: screen.height,
      renderInk: false
    };
    const mapper = new HostCommandMapper(cfg);
    this.mapper = mapper;
    const executor = new RelayExecutor(device);
    const sink = new RelaySink(this.report, (): string => this.clockNow());
    const bridge = new HostBridge(this.transport, executor, mapper, sink, (): number => {
      if (uptimeStartNs >= 0) {
        try {
          // Protocol timestamps are integer microseconds since session's monotonic
          // start. Uptime includes deep sleep and is independent of wall-clock edits.
          return Math.max(1, Math.round((systemDateTime.getUptime(systemDateTime.TimeType.STARTUP, true) - uptimeStartNs) / 1000));
        } catch (_e) {
          // Fall through to wall-clock elapsed if uptime fails after startup.
        }
      }
        return Math.max(1, Math.round((Date.now() - this.startWallMs) * 1000));
    });
    this.bridge = bridge;
    bridge.onSpeech = (text: string): void => {
      if (this.onSpeech !== null) {
        this.onSpeech(text);
      }
    };
    this.transport.onEvent = (raw: string): void => {
      let obj: Record<string, Object> | null = null;
      try {
        obj = JSON.parse(raw) as Record<string, Object>;
      } catch (_e) {
        obj = null;
      }
      if (obj !== null && (obj['type'] === 'transport.closed' || obj['type'] === 'error')) {
        const err = obj['error'] as Record<string, Object> | undefined;
        const code = err !== undefined && typeof err['code'] === 'string' ? err['code'] as string : '';
        if (obj['type'] === 'transport.closed' || code.startsWith('http_') || code === 'no_webrtc') {
          // Prefer the concrete server error reported over DataChannel (e.g.
          // invalid_session ...) over the bare socket-close notification.
          const serverDetail = bridge.errors.length > 0 ? bridge.errors[bridge.errors.length - 1] : '';
          this.lastError = serverDetail.length > 0 ? serverDetail : (code.length > 0 ? code : 'transport.closed');
          if (this.report !== null) {
            this.report.debug(`中转站会话终止：${this.lastError}`);
          }
          this.stop();
          return;
        }
      }
      if (obj !== null && obj['type'] === 'transport.open') {
        this.captureStarted = true;
        bridge.transportOpen();
        return;
      }
      bridge.handleEvent(raw).catch((e: Error): void => {
        if (this.report !== null) {
          this.report.debug(`中转站事件处理失败：${e.message}`);
        }
      });
    };
    this.transport.onLog = (line: string): void => {
      if (this.report !== null) {
        this.report.debug(`中转站 WebRTC：${line}`);
      }
    };
    if (this.report !== null) {
      this.report.status('中转站 Skydive · 正在建立 WebRTC 会话');
    }
    const startOpts: RelayStartOptions = {
      key: config.key,
      endpoint: config.endpoint,
      width: cfg.frameWidth,
      height: cfg.frameHeight,
      deviceWidth: cfg.deviceWidth,
      deviceHeight: cfg.deviceHeight,
      reasoningEffort: config.reasoningEffort
    };
    this.transport.start(startOpts);
    bridge.submitTask(task);
  }

  /** Submit a follow-up or voice interjection to the active hosted session. */
  supplement(text: string): void {
    if (this.bridge !== null && !this.bridge.stopped && text.trim().length > 0) {
      this.bridge.submitTask(text.trim());
    }
  }

  setMicPaused(paused: boolean): void {
    if (this.bridge !== null && !this.bridge.stopped) {
      this.transport.setMicPaused(paused);
    }
  }

  stop(): void {
    const bridge = this.bridge;
    this.bridge = null;
    if (bridge !== null) {
      bridge.stop();
    } else {
      this.transport.close();
    }
    this.mapper = null;
    this.device = null;
    this.report = null;
  }
}

class RelayExecutor implements DeviceExecutor {
  private device: OhosDevice;

  constructor(device: OhosDevice) {
    this.device = device;
  }

  async execute(cmd: Cmd, id: string): Promise<HostReceipt> {
    const receipt = await this.device.executePhysical(cmd as OhosCmd, `relay_${id}`, cmd.x, cmd.y, cmd.toX, cmd.toY);
    const out = new RelayReceipt();
    out.status = receipt.status;
    out.detail = receipt.detail;
    out.code = receipt.code;
    return out;
  }
}

class RelayReceipt implements HostReceipt {
  status: string = '';
  detail?: string;
  code?: string;
}

class RelaySink implements TrajectorySink {
  private report: RunReport | null;
  private clock: () => string;

  constructor(report: RunReport | null, clock: () => string) {
    this.report = report;
    this.clock = clock;
  }

  turn(step: TrajectoryStep): void {
    const t = new TrajectoryTurn();
    t.turn = step.turn;
    t.kind = step.kind;
    t.action = step.action;
    t.ok = step.ok;
    t.elapsed_ms = step.elapsedMs;
    t.detail = step.detail;
    t.time = this.clock();
    if (this.report !== null) {
      this.report.turn(t);
    }
  }
}
