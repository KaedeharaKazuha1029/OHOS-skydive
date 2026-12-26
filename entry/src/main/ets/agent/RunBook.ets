/**
 * Minimal run state for the uninterrupted phone loop: history, milestones,
 * notes and the latest action error feedback. No replay blocking, click-stall
 * blocking, launch deferral or re-plan count limit.
 */
import { ActionErrorInfo, Cmd, Receipt } from '../model/Types';
import { describe, isInput } from './Actions';

export class QuestionError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'QuestionError';
  }
}

export class StoppedError extends Error {
  constructor() {
    super('已停止');
    this.name = 'StoppedError';
  }
}

/** One semantic step of the agent trajectory (tool call / decision / note). */
export class TrajectoryTurn {
  run: number = 0;       // run sequence inside the session
  turn: number = 0;      // model round inside the run
  kind: string = 'act';  // act | inspect | progress | wait | finish | ask | error | supplement
  action: string = '';
  ok: boolean = true;
  elapsed_ms: number = 0;
  detail: string = '';
  time: string = '';

  clone(): TrajectoryTurn {
    const t = new TrajectoryTurn();
    t.run = this.run;
    t.turn = this.turn;
    t.kind = this.kind;
    t.action = this.action;
    t.ok = this.ok;
    t.elapsed_ms = this.elapsed_ms;
    t.detail = this.detail;
    t.time = this.time;
    return t;
  }
}

export interface RunReport {
  status(text: string): void;
  debug(text: string): void;
  timing(text: string): void;
  action(label: string, ok: boolean, elapsedMs: number): void;
  /** Structured per-round trajectory entry (also logged, never contains images). */
  turn(step: TrajectoryTurn): void;
}

export class RunBook {
  private history: string[] = [];
  private notes: string[] = [];
  private milestones: string[] = [];
  private inspections: number = 0;
  private inflight: boolean = false;
  private actionErrorValue: ActionErrorInfo | null = null;

  recent(): string[] {
    const out = this.history.slice();
    if (this.inflight) {
      out.push('Last action interrupted before receipt. Check the new screenshot before continuing. Never repeat a submission.');
      this.inflight = false;
    }
    return out;
  }

  context(): string[] {
    const out = this.milestones.slice();
    for (const note of this.notes) {
      out.push(note);
    }
    return out;
  }

  progress(step: string, note: string): void {
    if (step.trim().length > 0) {
      this.milestones.push(step);
      if (this.milestones.length > 8) {
        this.milestones.shift();
      }
    }
    if (note.trim().length > 0 && !this.notes.includes(note) && this.notes.length < 64) {
      this.notes.push(note);
    }
  }

  /** Notes visible to the LAN state snapshot (model notes + user notes). */
  notesList(): string[] {
    return this.notes.slice();
  }

  /** Adds a user note without the model-note de-duplication, capped at 64. */
  addNote(text: string): boolean {
    if (this.notes.length >= 64) {
      return false;
    }
    this.notes.push(text);
    return true;
  }

  pending(cmd: Cmd): void {
    this.inflight = true;
  }

  actionError(): ActionErrorInfo | null {
    return this.actionErrorValue;
  }

  setActionError(error: ActionErrorInfo): void {
    this.inflight = false;
    this.actionErrorValue = error;
  }

  clearActionError(): void {
    this.actionErrorValue = null;
  }

  receipt(cmd: Cmd, ok: boolean): void {
    this.inflight = false;
    if (ok && isInput(cmd)) {
      this.actionErrorValue = null;
    }
    let info: string;
    if (!ok) {
      info = cmd.type;
    } else if (cmd.type === 'input_text') {
      info = describe(cmd);
    } else {
      info = describe(cmd);
    }
    this.history.push(`Input ${ok ? 'delivered' : 'failed or unconfirmed, check for partial effects'}: ${info}`);
    if (this.history.length > 12) {
      this.history.shift();
    }
  }

  inspectAllowed(): boolean {
    this.inspections += 1;
    return this.inspections <= 3;
  }

  progressed(): void {
    this.inspections = 0;
  }
}

export class Failure {
  code: string;
  detail: string;
  partial: boolean;

  private constructor(code: string, detail: string, partial: boolean) {
    this.code = code;
    this.detail = detail;
    this.partial = partial;
  }

  static rejected(code: string, detail: string, partial: boolean = false): Failure {
    return new Failure(code, detail, partial);
  }

  /** Maps an executor receipt to a recognized failure, never echoing raw text. */
  static fromReceipt(ack: Receipt, id: string): Failure {
    if (ack.command_id !== id || ack.status !== 'failed' || ack.code !== 'execution_failed') {
      return Failure.rejected('unknown_receipt', '执行回执状态未知，请核对屏幕后再操作', true);
    }
    const known: string[] = [
      '坐标超出屏幕范围', 'uitest 参数不足', 'uitest 参数过多', 'uitest 参数无效', 'uitest 不可用或指令执行失败',
      'uitest 执行失败', 'uinput 参数或设备不支持该输入事件', 'uinput 指令执行失败', 'uinput 文本仅支持 ASCII 字符，请改用 uitest 通道',
      '按键无效或不受支持', '文字输入失败', 'hdc 命令失败', '截屏失败', 'HDC 命令超时'
    ];
    let reason = 'HarmonyOS 执行动作失败，请核对目标、焦点及画面';
    for (const s of known) {
      if (ack.detail.includes(s)) {
        reason = s;
        break;
      }
    }
    return new Failure('execution_failed', reason, true);
  }

  toErrorInfo(cmd: Cmd | null, attempt: number): ActionErrorInfo {
    const info = new ActionErrorInfo();
    info.code = this.code;
    info.detail = this.detail;
    info.attempt = attempt;
    info.partial = this.partial;
    info.cmd = cmd !== null ? cmd.clone() : null;
    return info;
  }
}

/** Mirrors work::transient: request/transport failures worth retrying. */
export function transient(err: Error): boolean {
  const message = err.message;
  const needles: string[] = [
    'DeepSeek HTTP 429', 'DeepSeek HTTP 5', 'Interrupted DeepSeek stream', 'DeepSeek stream ended before stop',
    'Invalid DeepSeek stream chunk', 'Empty DeepSeek response', 'Invalid DeepSeek response', '网络请求失败', 'timeout',
    'timed out', '连接超时'
  ];
  for (const n of needles) {
    if (message.includes(n)) {
      return true;
    }
  }
  return false;
}
