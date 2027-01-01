/**
 * Pure protocol helpers for the embedded DSH engine (dsh web loopback API).
 *
 * Nothing here imports HarmonyOS kits so the same code runs in the host-side
 * Node tests. Wire formats follow dsh-Go's `dsh_client` Dart package:
 *   - unary RPC: POST /api/<endpoint> with a client-request envelope
 *   - streams:   WebSocket /api/remote.mux frames open/item/end/error/cancel
 *   - follow:    session/follow items: snapshot | event | assistant-stream
 *   - host:      $events items: ready | emit | waterfall | cancel
 */

export class RpcErrorInfo {
  code: string = 'rpc_error';
  message: string = '';
}

export class RpcOutcome {
  ok: boolean = false;
  valueJson: string = '';
  error: RpcErrorInfo | null = null;
}

export function buildRpcRequest(rpcId: string, method: string, argsJson: string): string {
  return `{"type":"client-request","rpcId":${JSON.stringify(rpcId)},"method":${JSON.stringify(method)},"payload":{"args":${argsJson}}}`;
}

export function buildMuxOpen(streamId: string, endpoint: string, argsJson: string): string {
  return `{"type":"open","streamId":${JSON.stringify(streamId)},"endpoint":${JSON.stringify(endpoint)},"payload":{"args":${argsJson}}}`;
}

export function buildMuxCancel(streamId: string): string {
  return `{"type":"cancel","streamId":${JSON.stringify(streamId)}}`;
}

interface WireRpcError {
  code?: string;
  message?: string;
}

interface WireRpcResult {
  ok?: boolean;
  value?: Object | null;
  error?: WireRpcError;
}

interface WireRpcResponse {
  type?: string;
  rpcId?: string;
  result?: WireRpcResult;
}

/** Parses one HTTP RPC response body; throws on envelope-level protocol errors. */
export function parseRpcResponse(raw: string, rpcId: string): RpcOutcome {
  const outcome = new RpcOutcome();
  let decoded: WireRpcResponse | null = null;
  try {
    decoded = JSON.parse(raw) as WireRpcResponse;
  } catch (_e) {
    throw new Error('DSH 响应不是有效 JSON');
  }
  if (decoded === null || decoded.type !== 'server-response' || decoded.result === undefined || decoded.result === null) {
    throw new Error('DSH 响应信封无效');
  }
  const result = decoded.result;
  if (result.ok === true) {
    if (decoded.rpcId !== undefined && decoded.rpcId !== rpcId) {
      throw new Error('DSH 响应 rpcId 不匹配');
    }
    outcome.ok = true;
    outcome.valueJson = result.value === undefined || result.value === null ? '' : JSON.stringify(result.value);
    return outcome;
  }
  if (result.ok === false) {
    const err = new RpcErrorInfo();
    if (result.error !== undefined && result.error !== null) {
      err.code = result.error.code !== undefined && result.error.code.length > 0 ? result.error.code : 'rpc_error';
      err.message = result.error.message !== undefined ? result.error.message : '';
    } else {
      err.message = '未知错误';
    }
    outcome.ok = false;
    outcome.error = err;
    return outcome;
  }
  throw new Error('DSH 响应缺少 ok 标记');
}

export class MuxFrame {
  type: string = '';
  streamId: string = '';
  endpoint: string = '';
  valueJson: string = '';
  errorCode: string = '';
  errorMessage: string = '';
}

interface WireMuxError {
  code?: string;
  message?: string;
}

interface WireMuxFrame {
  type?: string;
  streamId?: string;
  endpoint?: string;
  value?: Object | null;
  error?: WireMuxError;
}

/** Parses one `/api/remote.mux` text frame; returns null for malformed frames. */
export function parseMuxFrame(raw: string): MuxFrame | null {
  let decoded: WireMuxFrame | null = null;
  try {
    decoded = JSON.parse(raw) as WireMuxFrame;
  } catch (_e) {
    return null;
  }
  if (decoded === null || decoded.type === undefined || decoded.streamId === undefined || decoded.streamId.length === 0) {
    return null;
  }
  const frame = new MuxFrame();
  frame.type = decoded.type;
  frame.streamId = decoded.streamId;
  if (decoded.endpoint !== undefined) {
    frame.endpoint = decoded.endpoint;
  }
  if (decoded.value !== undefined && decoded.value !== null) {
    frame.valueJson = JSON.stringify(decoded.value);
  }
  if (decoded.error !== undefined && decoded.error !== null) {
    frame.errorCode = decoded.error.code !== undefined ? decoded.error.code : 'stream_error';
    frame.errorMessage = decoded.error.message !== undefined ? decoded.error.message : '';
  }
  return frame;
}

export class HostEventFrame {
  type: string = '';       // ready | emit | waterfall | cancel
  clientId: string = '';
  event: string = '';      // emit/waterfall event name
  eventId: string = '';
  agentId: string = '';
  argsJson: string = '';   // emit args array
  requestJson: string = ''; // waterfall request object
}

interface WireHostEvent {
  type?: string;
  clientId?: string;
  event?: string;
  eventId?: string;
  agentId?: string;
  args?: Object[];
  request?: Object | null;
}

/** Parses one `$events` stream item value. */
export function parseHostEvent(valueJson: string): HostEventFrame | null {
  let decoded: WireHostEvent | null = null;
  try {
    decoded = JSON.parse(valueJson) as WireHostEvent;
  } catch (_e) {
    return null;
  }
  if (decoded === null || decoded.type === undefined) {
    return null;
  }
  const frame = new HostEventFrame();
  frame.type = decoded.type;
  if (decoded.clientId !== undefined) {
    frame.clientId = decoded.clientId;
  }
  if (decoded.event !== undefined) {
    frame.event = decoded.event;
  }
  if (decoded.eventId !== undefined) {
    frame.eventId = decoded.eventId;
  }
  if (decoded.agentId !== undefined) {
    frame.agentId = decoded.agentId;
  }
  if (decoded.args !== undefined && decoded.args !== null) {
    frame.argsJson = JSON.stringify(decoded.args);
  }
  if (decoded.request !== undefined && decoded.request !== null) {
    frame.requestJson = JSON.stringify(decoded.request);
  }
  return frame;
}

// ---------------------------------------------------------------------------
// session/follow reducer
// ---------------------------------------------------------------------------

export class DshToolCallInfo {
  callId: string = '';
  name: string = '';
  arguments: string = '';
}

export interface DshTurnSink {
  onToolCall(call: DshToolCallInfo): void;
  onToolResult(callId: string, name: string, ok: boolean, text: string): void;
  onAssistantText(text: string, hasToolCalls: boolean): void;
  onTextDelta(draft: string, delta: string): void;
  onReasoningDelta(chars: number): void;
  onTurnEnd(kind: string, error: string): void;
  onRetry(attempt: number, message: string): void;
  onTitle(title: string): void;
}

export class NoopDshSink implements DshTurnSink {
  onToolCall(_call: DshToolCallInfo): void {}
  onToolResult(_callId: string, _name: string, _ok: boolean, _text: string): void {}
  onAssistantText(_text: string, _hasToolCalls: boolean): void {}
  onTextDelta(_draft: string, _delta: string): void {}
  onReasoningDelta(_chars: number): void {}
  onTurnEnd(_kind: string, _error: string): void {}
  onRetry(_attempt: number, _message: string): void {}
  onTitle(_title: string): void {}
}

interface WireFailure {
  code?: string;
  message?: string;
}

interface WireReason {
  kind?: string;
  error?: WireFailure | null;
  failure?: WireFailure | null;
}

interface WirePart {
  type?: string;
  text?: string;
  id?: string;
  name?: string;
  arguments?: string;
}

interface WireMessage {
  role?: string;
  content?: WirePart[];
  toolCallId?: string;
  isError?: boolean;
}

interface WireEventData {
  turn?: number;
  step?: number;
  reason?: WireReason;
  message?: WireMessage;
  callId?: string;
  name?: string;
  arguments?: string;
  title?: string;
  retry?: number;
  failure?: WireFailure;
  error?: WireFailure;
}

interface WireEvent {
  seq?: number;
  time?: number;
  type?: string;
  data?: WireEventData;
}

interface SnapshotRecord {
  event?: WireEvent;
}

interface SnapshotStream {
  revision?: number;
}

interface FollowSnapshot {
  cursor?: number;
  records?: SnapshotRecord[];
  assistantStream?: SnapshotStream;
}

interface StreamChunk {
  type?: string;
  index?: number;
  text?: string;
  blockType?: string;
  reason?: WireReason;
}

interface StreamOutcome {
  kind?: string;
  eventType?: string;
  seq?: number;
}

interface StreamFrame {
  attemptId?: string;
  revision?: number;
  type?: string;
  index?: number;
  chunk?: StreamChunk;
  outcome?: StreamOutcome;
}

interface FollowFrame {
  type?: string;
  event?: WireEvent;
  frame?: StreamFrame;
  cursor?: number;
  records?: SnapshotRecord[];
  assistantStream?: SnapshotStream;
}

/** Folds one session/follow item stream into readable turn state. */
export class DshTurnState {
  lastSeq: number = -1;
  assistantRevision: number = -1;
  snapshotSeen: boolean = false;
  draftText: string = '';
  reasoningChars: number = 0;
  lastAssistantText: string = '';
  toolCalls: number = 0;
  turnEnded: boolean = false;
  turnEndKind: string = '';
  turnEndError: string = '';
  private toolNames: Map<string, string> = new Map<string, string>();

  consume(valueJson: string, sink: DshTurnSink): void {
    let frame: FollowFrame | null = null;
    try {
      frame = JSON.parse(valueJson) as FollowFrame;
    } catch (_e) {
      return;
    }
    if (frame === null || frame.type === undefined) {
      return;
    }
    if (frame.type === 'snapshot') {
      this.applySnapshot(frame);
      return;
    }
    if (frame.type === 'event') {
      if (frame.event !== undefined && frame.event !== null) {
        this.applyEvent(frame.event, sink);
      }
      return;
    }
    if (frame.type === 'assistant-stream') {
      if (frame.frame !== undefined && frame.frame !== null) {
        this.applyStream(frame.frame, sink);
      }
    }
  }

  /** Best final answer text seen so far (last committed assistant text, else draft). */
  answer(): string {
    const committed = this.lastAssistantText.trim();
    if (committed.length > 0) {
      return committed;
    }
    return this.draftText.trim();
  }

  private applySnapshot(frame: FollowFrame): void {
    this.snapshotSeen = true;
    this.lastSeq = frame.cursor !== undefined ? frame.cursor : -1;
    if (frame.assistantStream !== undefined && frame.assistantStream !== null &&
      frame.assistantStream.revision !== undefined) {
      this.assistantRevision = frame.assistantStream.revision;
    }
    // Snapshot records are history before this turn; only later events count.
  }

  private applyEvent(event: WireEvent, sink: DshTurnSink): void {
    const seq = event.seq !== undefined ? event.seq : -1;
    if (seq >= 0 && seq <= this.lastSeq) {
      return;
    }
    if (seq >= 0) {
      this.lastSeq = seq;
    }
    const type = event.type !== undefined ? event.type : '';
    const data: WireEventData = event.data !== undefined && event.data !== null ? event.data : {};
    if (type === 'assistant/message') {
      this.draftText = '';
      const message: WireMessage = data.message !== undefined && data.message !== null ? data.message : {};
      const parts: WirePart[] = message.content !== undefined && Array.isArray(message.content) ? message.content : [];
      let text = '';
      let hasToolCalls = false;
      for (const part of parts) {
        const partType = part.type !== undefined ? part.type : '';
        if (partType === 'text' && part.text !== undefined) {
          text += part.text;
        } else if (partType === 'tool-call') {
          hasToolCalls = true;
        }
      }
      if (text.trim().length > 0) {
        this.lastAssistantText = text;
        sink.onAssistantText(text, hasToolCalls);
      }
      return;
    }
    if (type === 'tool/call') {
      const call = new DshToolCallInfo();
      call.callId = data.callId !== undefined ? data.callId : '';
      call.name = data.name !== undefined ? data.name : '';
      call.arguments = data.arguments !== undefined ? data.arguments : '';
      if (call.callId.length > 0) {
        this.toolNames.set(call.callId, call.name);
      }
      this.toolCalls += 1;
      sink.onToolCall(call);
      return;
    }
    if (type === 'tool/result') {
      const message: WireMessage = data.message !== undefined && data.message !== null ? data.message : {};
      const callId = message.toolCallId !== undefined ? message.toolCallId : '';
      const name = this.toolNames.get(callId) ?? '';
      const parts: WirePart[] = message.content !== undefined && Array.isArray(message.content) ? message.content : [];
      let text = '';
      for (const part of parts) {
        if ((part.type ?? '') === 'text' && part.text !== undefined) {
          text += part.text;
        }
      }
      const ok = message.isError !== true && (data.error === undefined || data.error === null);
      sink.onToolResult(callId, name, ok, text);
      return;
    }
    if (type === 'turn/end') {
      const reason: WireReason = data.reason !== undefined && data.reason !== null ? data.reason : {};
      const kind = reason.kind !== undefined ? reason.kind : 'unknown';
      let error = '';
      if (reason.error !== undefined && reason.error !== null) {
        const code = reason.error.code !== undefined ? reason.error.code : '';
        const message = reason.error.message !== undefined ? reason.error.message : '';
        error = code.length > 0 && message.length > 0 ? `${code}: ${message}` : (message.length > 0 ? message : code);
      }
      this.turnEnded = true;
      this.turnEndKind = kind;
      this.turnEndError = error;
      sink.onTurnEnd(kind, error);
      return;
    }
    if (type === 'llm/retry') {
      const retry = data.retry !== undefined ? data.retry : 0;
      let message = '';
      if (data.failure !== undefined && data.failure !== null) {
        message = `${data.failure.code ?? ''} ${data.failure.message ?? ''}`.trim();
      }
      sink.onRetry(retry, message);
      return;
    }
    if (type === 'session/title') {
      if (data.title !== undefined) {
        sink.onTitle(data.title);
      }
    }
  }

  private applyStream(frame: StreamFrame, sink: DshTurnSink): void {
    const revision = frame.revision !== undefined ? frame.revision : -1;
    if (revision >= 0) {
      this.assistantRevision = revision;
    }
    const frameType = frame.type !== undefined ? frame.type : '';
    if (frameType === 'start') {
      this.draftText = '';
      return;
    }
    if (frameType === 'chunk') {
      const chunk: StreamChunk = frame.chunk !== undefined && frame.chunk !== null ? frame.chunk : {};
      const chunkType = chunk.type !== undefined ? chunk.type : '';
      if (chunkType === 'text-delta' && chunk.text !== undefined && chunk.text.length > 0) {
        this.draftText += chunk.text;
        sink.onTextDelta(this.draftText, chunk.text);
      } else if (chunkType === 'reasoning-delta' && chunk.text !== undefined && chunk.text.length > 0) {
        this.reasoningChars += chunk.text.length;
        sink.onReasoningDelta(chunk.text.length);
      }
      return;
    }
    if (frameType === 'end') {
      const outcome: StreamOutcome = frame.outcome !== undefined && frame.outcome !== null ? frame.outcome : {};
      if (outcome.kind !== 'committed') {
        this.draftText = '';
      }
    }
  }
}

/** Reads a string field from a JSON object text; empty when absent or invalid. */
export function jsonStringField(json: string, key: string): string {
  if (json.length === 0) {
    return '';
  }
  try {
    const parsed = JSON.parse(json) as Record<string, Object>;
    const value = parsed[key];
    return typeof value === 'string' ? value as string : '';
  } catch (_e) {
    return '';
  }
}

/** Reads a JSON array of strings (or mixed values stringified) from text. */
export function jsonStringArray(json: string): string[] {
  const out: string[] = [];
  if (json.length === 0) {
    return out;
  }
  try {
    const parsed: Object = JSON.parse(json);
    if (Array.isArray(parsed)) {
      const items = parsed as Object[];
      for (const item of items) {
        out.push(typeof item === 'string' ? item as string : JSON.stringify(item));
      }
    }
  } catch (_e) {
    // malformed args are treated as empty
  }
  return out;
}

/** Short human-readable hint for a tool call's raw JSON arguments. */
export function summarizeToolArgs(argsJson: string): string {
  if (argsJson.trim().length === 0) {
    return '';
  }
  try {
    const parsed = JSON.parse(argsJson) as Record<string, Object>;
    const keys: string[] = ['command', 'cmd', 'query', 'url', 'path', 'file_path', 'filePath', 'pattern', 'description'];
    for (const key of keys) {
      const value = parsed[key];
      if (typeof value === 'string' && (value as string).trim().length > 0) {
        return clipText((value as string).trim(), 120);
      }
    }
    return clipText(argsJson.replace(/\s+/g, ' ').trim(), 120);
  } catch (_e) {
    return clipText(argsJson.replace(/\s+/g, ' ').trim(), 120);
  }
}

/** Clamps text to `limit` characters, appending an ellipsis when cut. */
export function clipText(text: string, limit: number): string {
  const chars = Array.from(text);
  if (chars.length <= limit) {
    return text;
  }
  return `${chars.slice(0, Math.max(0, limit - 1)).join('')}…`;
}

/** Maps the app's thinking depth setting to the engine's reasoning effort id. */
export function dshReasoningEffort(thinkingEffort: string): string {
  if (thinkingEffort === 'low' || thinkingEffort === 'high' || thinkingEffort === 'max') {
    return thinkingEffort;
  }
  return 'off';
}
