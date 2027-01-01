/**
 * DataChannel frame parsing and command-batch assembly for hosted Skydive.
 * 与 client/docs/protocol.md 的 computer.commands 语义一致：
 * 只执行 op === 'ready' 的更新，并按 command_id 去重。
 */

export interface HostPoint {
  x: number;
  y: number;
}

export interface HostSessionInfo {
  id: string;
  computer?: Record<string, Object>;
}

export interface HostErrorInfo {
  code?: string;
  message?: string;
  client_event_id?: string;
}

export interface HostGenericEvent {
  type: string;
}

export interface HostCommand {
  type: string;
  x?: number;
  y?: number;
  from?: HostPoint;
  to?: HostPoint;
  delta_x?: number;
  delta_y?: number;
  button?: string;
  key?: string;
  character?: string;
  text?: string;
  tool?: string;
  points?: string[];
  size?: number;
  color?: string;
}

export interface HostCommandUpdate {
  op: string;
  command_id: string;
  command_type?: string;
  field?: string;
  append?: string;
  command?: HostCommand;
  input_video_capture_ntp_ms?: number;
  preview?: HostCommand;
}

export interface HostCommandsFrame {
  type: 'computer.commands';
  batch_seq: number;
  updates: HostCommandUpdate[];
}

export interface HostSessionCreated {
  type: 'session.created';
  session: HostSessionInfo;
}

export interface HostInputAccepted {
  type: 'input.accepted';
  client_event_id: string;
  delivery?: string;
}

export interface HostErrorFrame {
  type: 'error';
  error: HostErrorInfo;
}

export type HostEvent = HostCommandsFrame | HostSessionCreated | HostInputAccepted | HostErrorFrame | HostGenericEvent;

export function parseHostEvent(raw: string): HostEvent | null {
  let value: Object;
  try {
    value = JSON.parse(raw) as Object;
  } catch (_e) {
    return null;
  }
  if (value === null || typeof value !== 'object' || Array.isArray(value)) {
    return null;
  }
  const obj = value as Record<string, Object>;
  if (typeof obj.type !== 'string') {
    return null;
  }
  return value as HostEvent;
}

export interface ReadyCommand {
  command_id: string;
  command: HostCommand;
}

/** 归并 begin/delta/ready 批次，输出本批可执行的 ready 命令（去重）。 */
export class HostCommandAccumulator {
  private seen: Set<string> = new Set<string>();

  apply(frame: HostCommandsFrame): ReadyCommand[] {
    const ready: ReadyCommand[] = [];
    const updates = frame.updates ?? [];
    for (const u of updates) {
      if (u.op === 'ready') {
        if (this.seen.has(u.command_id)) {
          continue;
        }
        this.seen.add(u.command_id);
        if (u.command !== undefined && u.command !== null) {
          ready.push({ command_id: u.command_id, command: u.command });
        }
      }
    }
    return ready;
  }

  size(): number {
    return this.seen.size;
  }
}

export interface HostCommandResult {
  command_id: string;
  status: string;
  code?: string;
  timestamp: number;
}

export function buildInputAppend(text: string, eventId: string, submissionId: string): string {
  return JSON.stringify({
    event_id: eventId,
    type: 'input.text.append',
    text: text,
    source: 'typed',
    submission_id: submissionId
  });
}

export function buildCommandResults(results: HostCommandResult[], timestampUs: number, eventId: string = `evt_results_${timestampUs}`): string {
  return JSON.stringify({
    event_id: eventId,
    type: 'computer.command.results',
    results: results,
    held_modifiers: []
  });
}
