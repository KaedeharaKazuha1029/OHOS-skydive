/**
 * Hosted Skydive session bridge for the HarmonyOS client.
 * 只负责 DataChannel 事件、命令映射、回执与轨迹；WebRTC 传输与设备执行由外部注入。
 */

import {
  HostCommandAccumulator,
  buildCommandResults,
  buildInputAppend,
  parseHostEvent
} from './HostProtocol';
import type { HostCommandsFrame, HostEvent, HostSessionCreated, HostInputAccepted, HostErrorFrame, HostCommandResult } from './HostProtocol';
import { HostCommandMapper } from './HostCommandMapper';
import type { Cmd, MappedAction } from './HostCommandMapper';
import { SkydiveSpeechExtractor } from './HostSpeechText';

const MAX_OUTBOUND_MESSAGES = 64;
const MAX_OUTBOUND_MESSAGE_CHARS = 1_000_000;

export interface HostTransport {
  /** false 表示通道尚未 open；桥接保留该消息等待 transportOpen()。 */
  send(raw: string): boolean;
  close(): void;
}

export interface HostReceipt {
  status: string;
  detail?: string;
  code?: string;
}

export interface DeviceExecutor {
  execute(cmd: Cmd, id: string): Promise<HostReceipt>;
}

export interface TrajectoryStep {
  turn: number;
  kind: string;
  action: string;
  ok: boolean;
  elapsedMs: number;
  detail: string;
}

export interface TrajectorySink {
  turn(step: TrajectoryStep): void;
}

export class HostBridge {
  private transport: HostTransport;
  private device: DeviceExecutor;
  private mapper: HostCommandMapper;
  private sink: TrajectorySink;
  private accumulator: HostCommandAccumulator = new HostCommandAccumulator();
  private monotonicUs: () => number;
  private seq: number = 0;
  private turnNo: number = 0;
  private pending: Promise<void> = Promise.resolve();
  private outbox: string[] = [];
  private connected: boolean = false;
  private speechExtractor: SkydiveSpeechExtractor = new SkydiveSpeechExtractor();
  onSpeech: ((text: string) => void) | null = null;

  sessionId: string = '';
  serverComputer: Record<string, Object> = {};
  acceptedIds: string[] = [];
  errors: string[] = [];
  stopped: boolean = false;
  waitingConfirmationId: string = '';

  constructor(transport: HostTransport, device: DeviceExecutor, mapper: HostCommandMapper,
    sink: TrajectorySink, monotonicUs?: () => number) {
    this.transport = transport;
    this.device = device;
    this.mapper = mapper;
    this.sink = sink;
    const epochMs = Date.now();
    this.monotonicUs = monotonicUs ?? ((): number => Math.max(1, Math.round((Date.now() - epochMs) * 1000)));
  }

  private nextEventId(): string {
    this.seq += 1;
    return `evt_ohos_${this.seq}`;
  }

  /** 写入一条待发消息；只有传输确认已 open 时才真正 send。 */
  private enqueue(raw: string): void {
    if (this.stopped || raw.length > MAX_OUTBOUND_MESSAGE_CHARS) {
      return;
    }
    if (this.outbox.length >= MAX_OUTBOUND_MESSAGES) {
      this.emit('error', '发送队列已满', false, 0, '中转站待发消息超过上限，丢弃最旧一条');
      this.outbox.shift();
    }
    this.outbox.push(raw);
    this.flush();
  }

  private flush(): void {
    if (!this.connected || this.stopped) {
      return;
    }
    while (this.outbox.length > 0) {
      const raw = this.outbox[0];
      if (!this.transport.send(raw)) {
        return;
      }
      this.outbox.shift();
    }
  }

  /** HTML 的 DataChannel onopen 后调用；此前提交的任务、补充和回执会按顺序发出。 */
  transportOpen(): void {
    if (this.stopped) {
      return;
    }
    this.connected = true;
    this.flush();
  }

  pendingOutbound(): number {
    return this.outbox.length;
  }

  private timestampUs(): number {
    return Math.max(1, Math.round(this.monotonicUs()));
  }

  private emit(kind: string, action: string, ok: boolean, elapsedMs: number, detail: string): void {
    this.turnNo += 1;
    this.sink.turn({
      turn: this.turnNo,
      kind: kind,
      action: action,
      ok: ok,
      elapsedMs: elapsedMs,
      detail: detail
    });
  }

  private notifySpeech(text: string): void {
    const clean = text.trim();
    if (clean.length > 0 && this.onSpeech !== null) {
      this.onSpeech(clean);
    }
  }

  /** 提交任务或运行中插队补充，协议层统一为 input.text.append。 */
  submitTask(text: string): string {
    const eventId = this.nextEventId();
    this.enqueue(buildInputAppend(text, eventId, `sub_${this.seq}`));
    this.emit('progress', '已提交任务', true, 0, text.length > 120 ? `${text.substring(0, 120)}…` : text);
    return eventId;
  }

  /** 串行处理 DataChannel 事件，保证命令回执顺序。 */
  handleEvent(raw: string): Promise<void> {
    if (this.stopped) {
      return Promise.resolve();
    }
    const task = this.pending.then(() => this.process(raw));
    this.pending = task.catch((_e: Error) => {});
    return task;
  }

  waitIdle(): Promise<void> {
    return this.pending;
  }

  private async process(raw: string): Promise<void> {
    if (this.stopped) {
      return;
    }
    const spoken = this.speechExtractor.feed(raw);
    if (spoken.trim().length > 0) {
      this.notifySpeech(spoken.trim());
    }
    const event: HostEvent | null = parseHostEvent(raw);
    if (event === null) {
      return;
    }
    if (event.type === 'computer.confirm.cancel') {
      this.waitingConfirmationId = '';
      this.emit('inspect', '确认请求已取消', true, 0, '');
      return;
    }
    if (event.type === 'session.created') {
      this.sessionId = (event as HostSessionCreated).session.id;
      const computer = (event as HostSessionCreated).session.computer;
      if (computer !== undefined) {
        this.serverComputer = computer;
      }
      this.emit('inspect', '会话已建立', true, 0, this.sessionId);
      return;
    }
    if (event.type === 'input.accepted') {
      this.acceptedIds.push((event as HostInputAccepted).client_event_id);
      this.emit('inspect', '输入已送达', true, 0, this.acceptedIds[this.acceptedIds.length - 1]);
      return;
    }
    if (event.type === 'error') {
      const err = (event as HostErrorFrame).error;
      const detail = `${err.code ?? ''} ${err.message ?? ''}`.trim();
      this.errors.push(detail);
      this.emit('error', '服务端错误', false, 0, detail);
      return;
    }
    if (event.type === 'computer.commands') {
      await this.handleCommands(event as HostCommandsFrame);
    }
  }

  private async handleCommands(frame: HostCommandsFrame): Promise<void> {
    const ready = this.accumulator.apply(frame);
    const results: HostCommandResult[] = [];
    let denied = false;
    for (const item of ready) {
      const started = Date.now();
      const id = item.command_id;
      const command: Record<string, Object> = JSON.parse(JSON.stringify(item.command)) as Record<string, Object>;
      const kind = typeof command['type'] === 'string' ? command['type'] as string : '';
      if (kind === 'computer.confirm.cancel') {
        this.waitingConfirmationId = '';
      }
      if ((denied || this.waitingConfirmationId.length > 0) && kind !== 'computer.confirm.cancel' && kind !== 'computer.release' &&
        kind !== 'computer.stop' && kind !== 'computer.hangup') {
        const skipped = `等待确认 ${this.waitingConfirmationId}，未执行 ${kind}`;
        this.emit('inspect', `已跳过 · ${kind}`, false, 0, skipped);
        results.push({ command_id: id, status: 'failed', code: 'execution_failed', timestamp: this.timestampUs() });
        continue;
      }
      const action: MappedAction = this.mapper.map(command);
      let ok = true;
      let code = '';
      let detail = action.reason ?? '';
      if (action.kind === 'cmd' && action.cmd !== undefined) {
        if (this.stopped) {
          return;
        }
        const cmd: Cmd = action.cmd;
        const receipt = await this.device.execute(cmd, id);
        if (this.stopped) {
          return;
        }
        ok = receipt.status === 'succeeded';
        code = ok ? '' : (receipt.code ?? 'execution_failed');
        detail = receipt.detail ?? (ok ? 'succeeded' : 'failed');
        this.emit('act', describeCmd(cmd), ok, Date.now() - started, detail);
      } else if (action.kind === 'ink') {
        ok = false;
        code = 'execution_failed';
        this.emit('inspect', '屏幕标注', false, 0, detail);
      } else if (action.kind === 'reply') {
        // Text replies are shown in PiP/chat via onSpeech; acknowledge to the model.
        const replyText = typeof command['text'] === 'string' ? command['text'] as string : '';
        ok = true;
        detail = replyText.length > 80 ? `已显示文字回复（${replyText.length} 字）` : `文字回复：${replyText}`;
        this.emit('act', detail, true, 0, '');
      } else if (action.kind === 'confirm') {
        const title = typeof command['title'] === 'string' ? command['title'] as string
          : (typeof command['message'] === 'string' ? command['message'] as string : '需要用户确认');
        this.waitingConfirmationId = id;
        ok = false;
        code = 'execution_failed';
        detail = `需要用户确认：${title}`;
        this.emit('ask', '等待用户确认', false, 0, detail);
        denied = true;
      } else if (action.kind === 'wait') {
        const ms = Math.max(0, Math.min(2000, action.waitMs ?? 0));
        if (ms > 0) {
          await this.pause(ms);
        }
        ok = !this.stopped;
        if (!ok) {
          code = 'execution_failed';
          detail = '等待被会话停止中断';
        }
        this.emit('wait', `等待 ${ms} ms`, ok, Date.now() - started, ok ? detail : '会话已停止，未继续执行');
      } else if (action.kind === 'noop') {
        this.emit('inspect', '无需操作', true, 0, kind === 'computer.move' ? `${detail} [${this.coordBrief(command)}]` : detail);
      } else {
        ok = false;
        code = 'execution_failed';
        this.emit('inspect', `不支持命令 · ${kind}`, false, 0, `${detail} [${this.coordBrief(command)}]`);
      }
      if (this.stopped) {
        return;
      }
      const result: HostCommandResult = { command_id: id, status: ok ? 'succeeded' : 'failed', timestamp: this.timestampUs() };
      if (!ok) {
        result.code = code.length > 0 ? code : 'execution_failed';
      }
      results.push(result);
    }
    if (results.length > 0) {
      const now = this.timestampUs();
      const eventId = `evt_results_${this.nextEventId()}`;
      this.enqueue(buildCommandResults(results, now, eventId));
    }
  }

  private coordBrief(command: Record<string, Object>): string {
    try {
      const brief: Record<string, Object> = {};
      for (const k of ['x', 'y', 'dx', 'dy', 'from', 'to', 'delta_x', 'delta_y']) {
        const v = command[k];
        if (v !== undefined) {
          brief[k] = v;
        }
      }
      return JSON.stringify(brief).substring(0, 200);
    } catch (_e) {
      return '';
    }
  }

  /** Wait for a UI update, but wake up promptly when the session is stopped. */
  private pause(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      const deadline = Date.now() + ms;
      const poll = (): void => {
        const remaining = deadline - Date.now();
        if (this.stopped || remaining <= 0) {
          resolve();
          return;
        }
        setTimeout(poll, Math.min(25, remaining));
      };
      setTimeout(poll, Math.min(25, ms));
    });
  }

  /** 停止会话：直接关闭 WebRTC 连接，不依赖 computer.hangup（服务端会拒为 invalid_event）。 */
  stop(): void {
    this.stopped = true;
    this.transport.close();
  }
}

function describeCmd(cmd: Cmd): string {
  switch (cmd.type) {
    case 'tap':
      return `点击物理 (${cmd.x}, ${cmd.y})`;
    case 'swipe':
      return `滑动物理 (${cmd.x}, ${cmd.y}) → (${cmd.toX}, ${cmd.toY})`;
    case 'press_key':
      return `按键 ${cmd.key}`;
    case 'input_text':
      return `输入 ${Array.from(cmd.text).length} 个字符`;
    default:
      return cmd.type;
  }
}
