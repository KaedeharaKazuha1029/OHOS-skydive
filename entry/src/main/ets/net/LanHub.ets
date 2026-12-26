/**
 * LAN service protocol adapter for the shared on-device conversation.
 *
 * Protocol and snapshot shape follow skydive-flash (client/docs/mobile-api.md
 * + client/src/desktop/lan.rs), reversed so the computer drives the phone.
 * Unlike the earlier hub that owned separate LAN-only runs, this hub delegates
 * every command to the phone's SessionBridge: the web page and the app read
 * and write the SAME conversation/session, append/correct messages interject
 * into the running loop without pausing or switching owners, and opening a
 * history entry switches the active conversation seamlessly (no forced pause).
 *
 * No kit imports here so the host-side logic tests can cover the routing.
 */
import { RunReport, TrajectoryTurn } from '../agent/RunBook';
import { charCount } from './HttpWire';

export const PHASE_IDLE = 'Idle';
export const PHASE_RUNNING = 'Running';
export const PHASE_PAUSED = 'Paused';
export const PHASE_WAITING = 'Waiting';
export const PHASE_STOPPING = 'Stopping';
export const PHASE_COMPLETED = 'Completed';
export const PHASE_FAILED = 'Failed';

export const COMMAND_ACTIONS: string[] = [
  'approve', 'deny', 'start', 'append', 'correct', 'pause', 'resume', 'stop',
  'clear_ink', 'note', 'restore', 'codex', 'cancel_codex'
];

export const MAX_TASK_CHARS = 6000;
export const MAX_NOTE_CHARS = 2000;
export const MAX_CONTEXT_CHARS = 24000;
export const MAX_NOTES = 64;
export const MAX_ACTIONS = 64;
export const HISTORY_LIMIT = 40;

export class HubError extends Error {
  status: number;

  constructor(status: number, message: string) {
    super(message);
    this.name = 'HubError';
    this.status = status;
  }
}

export class ActionView {
  label: string = '';
  ok: boolean = false;
  elapsed_ms: number = 0;
}

/** One conversation message exposed to the web page (with folded turns). */
export class MessageView {
  id: number = 0;
  role: string = 'agent'; // user | agent
  kind: string = 'text'; // text | trace | result | info | error
  title: string = '';
  text: string = '';
  time: string = '';
  lines: string[] = [];
  turns: TrajectoryTurn[] = [];

  copy(): MessageView {
    const out = new MessageView();
    out.id = this.id;
    out.role = this.role;
    out.kind = this.kind;
    out.title = this.title;
    out.text = this.text;
    out.time = this.time;
    out.lines = this.lines.slice();
    out.turns = [];
    for (const turn of this.turns) {
      out.turns.push(turn.clone());
    }
    return out;
  }
}

export class HistoryView {
  id: string = '';
  text: string = '';
  state: string = '';
  result: string = '';
  time: string = '';
  engine: string = 'flash';
  notes: string[] = [];
  messages: MessageView[] = [];

  copy(): HistoryView {
    const out = new HistoryView();
    out.id = this.id;
    out.text = this.text;
    out.state = this.state;
    out.result = this.result;
    out.time = this.time;
    out.engine = this.engine;
    out.notes = this.notes.slice();
    out.messages = [];
    for (const msg of this.messages) {
      out.messages.push(msg.copy());
    }
    return out;
  }
}

export class HubSnapshot {
  revision: number = 0;
  phase: string = PHASE_IDLE;
  mode: string = 'Desktop';
  task: string = '';
  status: string = '';
  engine: string = 'flash';
  skydive_available: boolean = false;
  skydive_confirm: Object | null = null;
  task_id: string = '';
  delegated_job: Object | null = null;
  actions: ActionView[] = [];
  desktop_preview: Object | null = null;
  timing: string = '';
  history: HistoryView[] = [];
  notes: string[] = [];
  codex: Object[] = [];
  messages: MessageView[] = [];
}

/** Phone-side shared session controller implemented by the page layer. */
export interface SessionBridge {
  /** Full state of the current app conversation + history for /api/state. */
  snapshotState(): HubSnapshot;
  /** Starts a new conversation/task; returns '' on success or a user-facing reason. */
  startTask(text: string): string;
  /** Appends/corrects the current conversation (interjecting when running); returns '' or reason. */
  followUp(text: string, correct: boolean): string;
  /** Switches the active conversation to a history entry seamlessly; returns '' or reason. */
  openSession(id: string): string;
  pauseRun(): string;
  resumeRun(): string;
  stopRun(): string;
  addNote(text: string): string;
}

function explicitCodex(text: string): string | null {
  const trimmed = text.trim();
  if (trimmed.length === 0) {
    return null;
  }
  let end = trimmed.length;
  for (let i = 0; i < trimmed.length; i++) {
    const ch = trimmed.charAt(i);
    if (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r' || ch === ':' || ch === '：') {
      end = i;
      break;
    }
  }
  const head = trimmed.substring(0, end).toLowerCase();
  const rest = trimmed.substring(end);
  if (head === '/codex' || head === '@codex') {
    return rest.replace(/^[\s:：]+/, '').trim();
  }
  if (head === 'codex' && (rest.startsWith(':') || rest.startsWith('：'))) {
    return rest.replace(/^[\s:：]+/, '').trim();
  }
  return null;
}

/** Protocol-level shape checks; mirrors lan.rs `Submit::into_cmd`. */
export function validateCommandShape(action: string, engine: string | null): void {
  if (!COMMAND_ACTIONS.includes(action)) {
    throw new HubError(400, '不支持此操作');
  }
  if (action !== 'start' && engine !== null) {
    throw new HubError(400, '只有新任务可以选择引擎');
  }
  if (action === 'start' && engine !== null) {
    if (engine === 'skydive') {
      throw new HubError(400, '手机端仅支持 DeepSeek Flash');
    }
    if (engine !== 'flash') {
      throw new HubError(400, '不支持的引擎');
    }
  }
}

export class LanHub {
  private bridge: SessionBridge;
  private log: RunReport;
  private onChange: () => void;

  constructor(bridge: SessionBridge, log: RunReport, onChange: () => void) {
    this.bridge = bridge;
    this.log = log;
    this.onChange = onChange;
  }

  snapshot(): HubSnapshot {
    return this.bridge.snapshotState();
  }

  /** Executes one already shape-validated command. Throws HubError (409) on business errors. */
  submit(action: string, text: string, id: string, engine: string | null): void {
    if (action === 'start') {
      this.start(text);
      return;
    }
    if (action === 'append') {
      this.change(text, false);
      return;
    }
    if (action === 'correct') {
      this.change(text, true);
      return;
    }
    if (action === 'pause') {
      this.checked(this.bridge.pauseRun());
      this.touch();
      return;
    }
    if (action === 'resume') {
      this.checked(this.bridge.resumeRun());
      this.touch();
      return;
    }
    if (action === 'stop') {
      this.checked(this.bridge.stopRun());
      this.touch();
      return;
    }
    if (action === 'clear_ink') {
      this.log.debug('手机端没有标注层，忽略清除标注');
      return;
    }
    if (action === 'note') {
      this.validText(text, MAX_NOTE_CHARS);
      this.checked(this.bridge.addNote(text));
      this.touch();
      return;
    }
    if (action === 'restore') {
      if (id.trim().length === 0) {
        throw new HubError(409, '未找到历史任务');
      }
      this.checked(this.bridge.openSession(id.trim()));
      this.touch();
      return;
    }
    if (action === 'approve' || action === 'deny') {
      throw new HubError(409, '手机端没有待确认的请求');
    }
    if (action === 'codex') {
      throw new HubError(409, '手机端不提供后台协助');
    }
    if (action === 'cancel_codex') {
      throw new HubError(409, '任务已结束');
    }
    throw new HubError(400, '不支持此操作');
  }

  private checked(err: string): void {
    if (err.length > 0) {
      throw new HubError(409, err);
    }
  }

  private validText(text: string, max: number): void {
    if (text.trim().length === 0 || charCount(text) > max || text.includes('\u0000')) {
      throw new HubError(409, '内容为空或过长');
    }
  }

  private start(rawText: string): void {
    if (explicitCodex(rawText) !== null) {
      throw new HubError(409, '手机端不提供后台协助');
    }
    this.validText(rawText, MAX_TASK_CHARS);
    let goal = rawText;
    const trimmed = rawText.trim();
    if (trimmed.toLowerCase().startsWith('/desktop ')) {
      goal = trimmed.substring(9).trim();
    } else if (trimmed.toLowerCase() === '/desktop') {
      goal = '';
    }
    this.validText(goal, MAX_TASK_CHARS);
    this.checked(this.bridge.startTask(goal.trim()));
    this.touch();
  }

  private change(text: string, replace: boolean): void {
    if (explicitCodex(text) !== null) {
      throw new HubError(409, '手机端不提供后台协助');
    }
    this.validText(text, MAX_TASK_CHARS);
    this.checked(this.bridge.followUp(text.trim(), replace));
    this.touch();
  }

  private touch(): void {
    try {
      this.onChange();
    } catch (e) {
      // UI refresh must never break the hub
    }
  }
}
