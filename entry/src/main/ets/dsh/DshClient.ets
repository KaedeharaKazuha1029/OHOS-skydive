/**
 * Loopback HTTP + WebSocket client for the embedded DSH engine.
 *
 * Transport only: login exchanges the launch token for the authority-bound
 * `dsh-auth-*` cookie, unary calls POST a client-request envelope to
 * `/api/<endpoint>`, and `/api/remote.mux` multiplexes logical streams
 * (`$events`, `session/follow`, ...) over one WebSocket.
 */
import { http, webSocket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import {
  buildMuxCancel,
  buildMuxOpen,
  buildRpcRequest,
  HostEventFrame,
  MuxFrame,
  parseHostEvent,
  parseMuxFrame,
  parseRpcResponse,
  RpcOutcome
} from './DshProtocol';

const HTTP_CONNECT_TIMEOUT_MS = 15000;
const HTTP_READ_TIMEOUT_MS = 120000;
const WS_READY_TIMEOUT_MS = 15000;

export class DshRpcError extends Error {
  code: string;

  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}

function findAuthCookie(text: string): string {
  const match = /(dsh-auth-[A-Za-z0-9_-]+)=([^;,\s]+)/.exec(text);
  if (match === null) {
    return '';
  }
  return `${match[1]}=${match[2]}`;
}

function decodeMessage(data: string | ArrayBuffer): string {
  if (typeof data === 'string') {
    return data as string;
  }
  try {
    const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
    return decoder.decodeToString(new Uint8Array(data as ArrayBuffer));
  } catch (_e) {
    return '';
  }
}

function clipForError(text: string): string {
  const chars = Array.from(text.replace(/\s+/g, ' ').trim());
  if (chars.length <= 200) {
    return chars.join('');
  }
  return `${chars.slice(0, 199).join('')}…`;
}

export interface DshStreamHandler {
  onItem(valueJson: string): void;
  onError(code: string, message: string): void;
  onEnd(): void;
}

export interface DshHostEventHandler {
  onHostEvent(frame: HostEventFrame): void;
  onDisconnected(reason: string): void;
}

export class DshHostClient {
  readonly baseUrl: string;
  private token: string;
  private cookie: string = '';

  constructor(baseUrl: string, token: string) {
    this.baseUrl = baseUrl.replace(/\/+$/, '');
    this.token = token;
  }

  /** Cookie header value after login; empty before login. */
  sessionCookie(): string {
    return this.cookie;
  }

  /** Exchanges the launch token for the session cookie (idempotent). */
  async login(): Promise<void> {
    if (this.cookie.length > 0) {
      return;
    }
    const url = `${this.baseUrl}/?token=${encodeURIComponent(this.token)}`;
    const req = http.createHttp();
    try {
      const resp = await req.request(url, {
        method: http.RequestMethod.GET,
        header: { 'Accept': '*/*' } as Record<string, string>,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        maxRedirects: 0,
        connectTimeout: HTTP_CONNECT_TIMEOUT_MS,
        readTimeout: HTTP_CONNECT_TIMEOUT_MS
      });
      const status = resp.responseCode as number;
      let cookie = '';
      if (typeof resp.cookies === 'string' && resp.cookies.length > 0) {
        cookie = findAuthCookie(resp.cookies);
      }
      if (cookie.length === 0 && resp.header !== undefined && resp.header !== null) {
        cookie = findAuthCookie(JSON.stringify(resp.header));
      }
      if (cookie.length === 0) {
        throw new Error(`DSH 引擎登录失败（HTTP ${status}）`);
      }
      this.cookie = cookie;
    } finally {
      req.destroy();
    }
  }

  /** Calls one unary endpoint; returns the raw JSON text of `result.value` ('' for void). */
  async call(endpoint: string, argsJson: string): Promise<string> {
    await this.login();
    const rpcId = util.generateRandomUUID(false);
    const body = buildRpcRequest(rpcId, endpoint, argsJson);
    const req = http.createHttp();
    try {
      const resp = await req.request(`${this.baseUrl}/api/${endpoint}`, {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          'Cookie': this.cookie
        } as Record<string, string>,
        extraData: body,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        maxRedirects: 0,
        connectTimeout: HTTP_CONNECT_TIMEOUT_MS,
        readTimeout: HTTP_READ_TIMEOUT_MS
      });
      const status = resp.responseCode as number;
      const text = typeof resp.result === 'string' ? resp.result as string : JSON.stringify(resp.result);
      if (status !== 200) {
        throw new DshRpcError(`http_${status}`, `DSH 引擎返回 HTTP ${status}：${clipForError(text)}`);
      }
      const outcome: RpcOutcome = parseRpcResponse(text, rpcId);
      if (!outcome.ok) {
        const err = outcome.error;
        const code = err !== null ? err.code : 'rpc_error';
        const message = err !== null && err.message.length > 0 ? err.message : 'DSH 调用失败';
        throw new DshRpcError(code, message);
      }
      return outcome.valueJson;
    } finally {
      req.destroy();
    }
  }
}

/** One `/api/remote.mux` WebSocket with logical streams. */
export class DshMuxConnection {
  private baseUrl: string;
  private cookie: string;
  private ws: webSocket.WebSocket | null = null;
  private streams: Map<string, DshStreamHandler> = new Map<string, DshStreamHandler>();
  private eventsStreamId: string = '';
  private hostHandler: DshHostEventHandler | null = null;
  private readyResolve: ((clientId: string) => void) | null = null;
  private readyReject: ((error: Error) => void) | null = null;
  private readyPromise: Promise<string> | null = null;
  private closed: boolean = false;

  constructor(baseUrl: string, cookie: string) {
    this.baseUrl = baseUrl.replace(/\/+$/, '');
    this.cookie = cookie;
  }

  /** Opens the socket, subscribes to `$events` and waits for its `ready` item. */
  async connect(hostHandler: DshHostEventHandler, timeoutMs: number = WS_READY_TIMEOUT_MS): Promise<string> {
    this.hostHandler = hostHandler;
    const wsUrl = `${this.baseUrl.replace(/^http/i, 'ws')}/api/remote.mux`;
    const ws = webSocket.createWebSocket();
    this.ws = ws;
    ws.on('open', (_err: BusinessError, _value: Object): void => {
      // connection established; frames flow through 'message'
    });
    ws.on('message', (_err: BusinessError, data: string | ArrayBuffer): void => {
      this.handleMessage(decodeMessage(data));
    });
    ws.on('close', (_err: BusinessError, value: webSocket.CloseResult): void => {
      const code = value !== undefined && value !== null ? value.code : 0;
      this.handleClosed(`WebSocket 已关闭（code=${code}）`);
    });
    ws.on('error', (err: BusinessError): void => {
      const message = err !== undefined && err !== null && err.message !== undefined ? err.message : '未知错误';
      this.handleClosed(`WebSocket 错误：${message}`);
    });
    this.readyPromise = new Promise<string>((resolve: (clientId: string) => void, reject: (error: Error) => void): void => {
      this.readyResolve = resolve;
      this.readyReject = reject;
    });
    const options: webSocket.WebSocketRequestOptions = {
      header: { 'Cookie': this.cookie } as Record<string, string>
    };
    let connected = false;
    try {
      connected = await ws.connect(wsUrl, options);
    } catch (e) {
      const err = e as BusinessError;
      throw new Error(`无法连接 DSH 引擎的本地 WebSocket：${err.message !== undefined ? err.message : '连接失败'}`);
    }
    if (!connected) {
      throw new Error('无法连接 DSH 引擎的本地 WebSocket');
    }
    this.eventsStreamId = util.generateRandomUUID(false);
    await ws.send(buildMuxOpen(this.eventsStreamId, '$events', '{}'));
    return await this.waitReady(timeoutMs);
  }

  /** Opens one logical stream; its handler receives raw item value JSON. */
  openStream(endpoint: string, argsJson: string, handler: DshStreamHandler): string {
    const streamId = util.generateRandomUUID(false);
    this.streams.set(streamId, handler);
    const ws = this.ws;
    if (ws !== null) {
      ws.send(buildMuxOpen(streamId, endpoint, argsJson)).catch((_e: Object): void => {
        if (this.streams.has(streamId)) {
          this.streams.delete(streamId);
          handler.onError('send_failed', '无法发送 DSH 流请求');
        }
      });
    }
    return streamId;
  }

  cancelStream(streamId: string): void {
    if (streamId.length === 0) {
      return;
    }
    this.streams.delete(streamId);
    const ws = this.ws;
    if (ws !== null && !this.closed) {
      ws.send(buildMuxCancel(streamId)).catch((_e: Object): void => {});
    }
  }

  isClosed(): boolean {
    return this.closed;
  }

  async close(): Promise<void> {
    if (this.closed) {
      return;
    }
    this.closed = true;
    const ws = this.ws;
    this.ws = null;
    this.streams.clear();
    this.rejectReady(new Error('DSH 连接已关闭'));
    if (ws !== null) {
      try {
        await ws.close();
      } catch (_e) {
        // already closed
      }
    }
  }

  private waitReady(timeoutMs: number): Promise<string> {
    const ready = this.readyPromise;
    if (ready === null) {
      return Promise.reject(new Error('DSH 连接尚未建立'));
    }
    return new Promise<string>((resolve: (clientId: string) => void, reject: (error: Error) => void): void => {
      let settled = false;
      const timer = setTimeout((): void => {
        if (!settled) {
          settled = true;
          reject(new Error('DSH 引擎 WebSocket 未在限定时间内就绪'));
        }
      }, Math.max(1000, timeoutMs));
      ready.then((clientId: string): void => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          resolve(clientId);
        }
      }, (error: Error): void => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          reject(error);
        }
      });
    });
  }

  private rejectReady(error: Error): void {
    const reject = this.readyReject;
    this.readyResolve = null;
    this.readyReject = null;
    if (reject !== null) {
      reject(error);
    }
  }

  private handleMessage(text: string): void {
    if (this.closed || text.length === 0) {
      return;
    }
    const frame: MuxFrame | null = parseMuxFrame(text);
    if (frame === null) {
      return;
    }
    if (frame.streamId === this.eventsStreamId) {
      this.handleEventsFrame(frame);
      return;
    }
    const handler = this.streams.get(frame.streamId);
    if (handler === undefined) {
      return;
    }
    if (frame.type === 'item') {
      handler.onItem(frame.valueJson);
    } else if (frame.type === 'error') {
      this.streams.delete(frame.streamId);
      handler.onError(frame.errorCode, frame.errorMessage);
    } else if (frame.type === 'end') {
      this.streams.delete(frame.streamId);
      handler.onEnd();
    }
  }

  private handleEventsFrame(frame: MuxFrame): void {
    if (frame.type === 'item') {
      const event = parseHostEvent(frame.valueJson);
      if (event === null) {
        return;
      }
      if (event.type === 'ready') {
        const resolve = this.readyResolve;
        this.readyResolve = null;
        this.readyReject = null;
        if (resolve !== null) {
          resolve(event.clientId);
        }
      }
      if (this.hostHandler !== null) {
        this.hostHandler.onHostEvent(event);
      }
      return;
    }
    if (frame.type === 'error' || frame.type === 'end') {
      this.handleClosed('$events 流已结束');
    }
  }

  private handleClosed(reason: string): void {
    if (this.closed) {
      return;
    }
    this.closed = true;
    const ws = this.ws;
    this.ws = null;
    this.rejectReady(new Error(reason));
    const handlers = Array.from(this.streams.values());
    this.streams.clear();
    for (const handler of handlers) {
      handler.onError('disconnected', reason);
    }
    if (this.hostHandler !== null) {
      this.hostHandler.onDisconnected(reason);
    }
    if (ws !== null) {
      try {
        ws.close().catch((_e: Object): void => {});
      } catch (_e) {
        // already closed
      }
    }
  }
}
