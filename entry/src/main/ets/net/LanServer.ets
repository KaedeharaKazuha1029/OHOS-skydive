/**
 * HTTPS LAN service on the phone: same scheme as skydive-flash's desktop LAN
 * companion (client/src/desktop/lan.rs), reversed so the computer drives the
 * phone. Listens on a private IPv4 address at port 48231 with a per-start
 * self-signed certificate, serves the same mobile.html, GET /api/state and
 * POST /api/command.
 */
import { socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { SelfSignedCert, CertBundle } from './SelfSignedCert';
import { LanHub, HubError, validateCommandShape } from './LanHub';
import {
  HttpHead, parseHttpHead, findHeaderEnd, utf8Decode, utf8Encode, utf8Length, isValidUtf8,
  buildResponse, jsonBody, errorResponse, okResponse, gateAllows,
  MAX_BODY_BYTES, MAX_HEADER_BYTES, statusReason
} from './HttpWire';

const ALLOWED_FIELDS: string[] = ['action', 'engine', 'text', 'id', 'request_id'];

export class LanInfo {
  url: string = '';
  fingerprint: string = '';
  ip: string = '';
}

class ConnState {
  conn: socket.TLSSocketConnection;
  buffer: number[] = [];
  remoteIp: string = '';
  busy: boolean = false;
  handled: boolean = false;
  closed: boolean = false;
  logged: boolean = false;
  timer: number = -1;

  constructor(conn: socket.TLSSocketConnection) {
    this.conn = conn;
  }
}

export class LanServer {
  private hub: LanHub;
  private ip: string;
  private port: number;
  private page: string;
  private onLog: (line: string) => void;
  private authority: string = '';
  private server: socket.TLSSocketServer | null = null;
  private stopped: boolean = true;
  private requests: string[] = [];
  private conns: ConnState[] = [];
  private onConnect = (conn: socket.TLSSocketConnection): void => {
    this.accept(conn);
  };
  private onServerError = (err: BusinessError): void => {
    if (err === undefined || err === null) {
      return;
    }
    const detail = `${err.code} ${err.message}`;
    if (detail === 'undefined undefined' || detail.trim().length === 0) {
      return;
    }
    this.onLog(`局域网服务错误 · ${detail}`);
  };

  constructor(hub: LanHub, ip: string, port: number, page: string, onLog: (line: string) => void) {
    this.hub = hub;
    this.ip = ip;
    this.port = port;
    this.page = page;
    this.onLog = onLog;
  }

  async start(): Promise<LanInfo> {
    this.stopped = false;
    const bundle: CertBundle = await SelfSignedCert.generate(this.ip);
    this.authority = `${this.ip}:${this.port}`;
    const server: socket.TLSSocketServer = socket.constructTLSSocketServerInstance();
    this.server = server;
    const options: socket.TLSConnectOptions = {
      address: { address: this.ip, port: this.port, family: 1 },
      secureOptions: {
        cert: bundle.certPem,
        key: bundle.keyPem,
        protocols: [socket.Protocol.TLSv12, socket.Protocol.TLSv13],
        useRemoteCipherPrefer: true
      },
      ALPNProtocols: ['http/1.1']
    };
    try {
      await server.listen(options);
      // HarmonyOS requires subscribing to TLSSocketServer events after listen().
      server.on('connect', this.onConnect);
      server.on('error', this.onServerError);
    } catch (e) {
      this.stopped = true;
      this.server = null;
      throw e as Error;
    }
    const info = new LanInfo();
    info.ip = this.ip;
    info.url = `https://${this.authority}/`;
    info.fingerprint = bundle.fingerprint;
    this.onLog(`局域网服务已监听 ${info.url} · SHA-256 ${info.fingerprint}`);
    return info;
  }

  async stop(): Promise<void> {
    if (this.stopped && this.server === null) {
      return;
    }
    this.stopped = true;
    const open = this.conns.slice();
    for (const state of open) {
      this.closeState(state);
    }
    const server = this.server;
    this.server = null;
    if (server !== null) {
      try {
        server.off('connect', this.onConnect);
      } catch (e) {
        // ignore
      }
      try {
        server.off('error', this.onServerError);
      } catch (e) {
        // ignore
      }
      try {
        await server.close();
      } catch (e) {
        this.onLog(`关闭局域网监听失败：${(e as Error).message}`);
      }
    }
  }

  private accept(conn: socket.TLSSocketConnection): void {
    if (this.stopped) {
      conn.close().catch((_e: Object): void => {
      });
      return;
    }
    const state = new ConnState(conn);
    this.conns.push(state);
    state.timer = setTimeout((): void => {
      this.closeState(state);
    }, 15000);
    conn.on('message', (info: socket.SocketMessageInfo): void => {
      if (state.handled || state.closed) {
        return;
      }
      if (info.remoteInfo !== undefined && info.remoteInfo.address !== undefined) {
        state.remoteIp = info.remoteInfo.address;
      }
      const chunk = new Uint8Array(info.message);
      for (let i = 0; i < chunk.length; i++) {
        state.buffer.push(chunk[i]);
      }
      if (state.buffer.length > MAX_HEADER_BYTES + MAX_BODY_BYTES + 16) {
        this.fail(state, 413, '消息过长');
        return;
      }
      this.pump(state);
    });
    conn.on('close', (): void => {
      this.markClosed(state);
    });
    conn.on('error', (_err: BusinessError): void => {
      this.markClosed(state);
    });
  }

  private pump(state: ConnState): void {
    if (state.busy || state.handled || state.closed) {
      return;
    }
    const bytes = new Uint8Array(state.buffer);
    const headEnd = findHeaderEnd(bytes);
    if (headEnd < 0) {
      if (bytes.length > MAX_HEADER_BYTES) {
        this.fail(state, 431, '请求头过大');
      }
      return;
    }
    if (headEnd > MAX_HEADER_BYTES) {
      this.fail(state, 431, '请求头过大');
      return;
    }
    let head: HttpHead;
    try {
      head = parseHttpHead(utf8Decode(bytes.subarray(0, headEnd - 4)));
    } catch (e) {
      this.fail(state, 400, '请求格式不正确');
      return;
    }
    let bodyLength = 0;
    const rawLength = head.headers.get('content-length');
    if (rawLength !== undefined) {
      if (!/^\d{1,9}$/.test(rawLength)) {
        this.fail(state, 400, '请求格式不正确');
        return;
      }
      bodyLength = parseInt(rawLength, 10);
      if (bodyLength > MAX_BODY_BYTES) {
        this.fail(state, 413, '消息过长');
        return;
      }
    }
    if (bytes.length < headEnd + bodyLength) {
      return;
    }
    state.busy = true;
    state.handled = true;
    const body = bytes.subarray(headEnd, headEnd + bodyLength);
    this.dispatch(state, head, body);
  }

  private fail(state: ConnState, status: number, message: string): void {
    if (state.busy || state.closed) {
      return;
    }
    state.busy = true;
    state.handled = true;
    this.respondFail(state, status, message);
  }

  private async respondFail(state: ConnState, status: number, message: string): Promise<void> {
    try {
      await this.sendResponse(state, status, 'application/json; charset=utf-8', errorResponse(status, message));
    } catch (e) {
      // connection already gone
    } finally {
      this.closeState(state);
    }
  }

  private async dispatch(state: ConnState, head: HttpHead, body: Uint8Array): Promise<void> {
    try {
      if (!gateAllows(head, state.remoteIp, this.authority)) {
        await this.sendResponse(state, 403, 'application/json; charset=utf-8', errorResponse(403, '访问被拒绝'));
        return;
      }
      const query = head.target.indexOf('?');
      const path = query >= 0 ? head.target.substring(0, query) : head.target;
      if (path === '/') {
        if (head.method === 'GET') {
          await this.sendResponse(state, 200, 'text/html; charset=utf-8', utf8Encode(this.page));
        } else {
          await this.sendResponse(state, 405, 'application/json; charset=utf-8',
            errorResponse(405, '方法不允许'), ['Allow: GET']);
        }
        return;
      }
      if (path === '/api/state') {
        if (head.method === 'GET') {
          await this.sendResponse(state, 200, 'application/json; charset=utf-8',
            jsonBody(this.hub.snapshot()));
        } else {
          await this.sendResponse(state, 405, 'application/json; charset=utf-8',
            errorResponse(405, '方法不允许'), ['Allow: GET']);
        }
        return;
      }
      if (path === '/api/command') {
        if (head.method === 'POST') {
          await this.handleCommand(state, head, body);
        } else {
          await this.sendResponse(state, 405, 'application/json; charset=utf-8',
            errorResponse(405, '方法不允许'), ['Allow: POST']);
        }
        return;
      }
      await this.sendResponse(state, 404, 'application/json; charset=utf-8', errorResponse(404, '未找到'));
    } catch (e) {
      const message = e instanceof Error ? e.message : '内部错误';
      this.onLog(`局域网请求处理失败 · ${head.method} ${head.target} · ${message}`);
      try {
        await this.sendResponse(state, 500, 'application/json; charset=utf-8',
          errorResponse(500, message));
      } catch (sendError) {
        // connection already gone
      }
    } finally {
      this.closeState(state);
    }
  }

  private async handleCommand(state: ConnState, head: HttpHead, body: Uint8Array): Promise<void> {
    const contentType = head.headers.get('content-type');
    if (contentType === undefined || !contentType.toLowerCase().startsWith('application/json')) {
      await this.sendResponse(state, 415, 'application/json; charset=utf-8', errorResponse(415, '请求格式不正确'));
      return;
    }
    if (!isValidUtf8(body)) {
      await this.sendResponse(state, 400, 'application/json; charset=utf-8', errorResponse(400, '请求格式不正确'));
      return;
    }
    let parsed: Object | null = null;
    try {
      parsed = JSON.parse(utf8Decode(body)) as Object | null;
    } catch (e) {
      await this.sendResponse(state, 400, 'application/json; charset=utf-8', errorResponse(400, '请求格式不正确'));
      return;
    }
    if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
      await this.sendResponse(state, 400, 'application/json; charset=utf-8', errorResponse(400, '请求格式不正确'));
      return;
    }
    const record = parsed as Record<string, Object>;
    const keys = Object.keys(record);
    for (const key of keys) {
      if (!ALLOWED_FIELDS.includes(key)) {
        await this.sendResponse(state, 400, 'application/json; charset=utf-8', errorResponse(400, '请求格式不正确'));
        return;
      }
    }
    if (!keys.includes('action') || typeof record['action'] !== 'string') {
      await this.sendResponse(state, 400, 'application/json; charset=utf-8', errorResponse(400, '请求格式不正确'));
      return;
    }
    if (!keys.includes('request_id') || typeof record['request_id'] !== 'string') {
      await this.sendResponse(state, 400, 'application/json; charset=utf-8', errorResponse(400, '缺少消息编号'));
      return;
    }
    const action = record['action'] as string;
    const requestId = record['request_id'] as string;
    let engine: string | null = null;
    if (keys.includes('engine')) {
      if (typeof record['engine'] !== 'string') {
        await this.sendResponse(state, 400, 'application/json; charset=utf-8', errorResponse(400, '请求格式不正确'));
        return;
      }
      engine = record['engine'] as string;
    }
    let text = '';
    if (keys.includes('text')) {
      if (typeof record['text'] !== 'string') {
        await this.sendResponse(state, 400, 'application/json; charset=utf-8', errorResponse(400, '请求格式不正确'));
        return;
      }
      text = record['text'] as string;
    }
    let id = '';
    if (keys.includes('id')) {
      if (typeof record['id'] !== 'string') {
        await this.sendResponse(state, 400, 'application/json; charset=utf-8', errorResponse(400, '请求格式不正确'));
        return;
      }
      id = record['id'] as string;
    }
    try {
      validateCommandShape(action, engine);
    } catch (e) {
      const hubError = e as HubError;
      await this.sendResponse(state, 400, 'application/json; charset=utf-8',
        errorResponse(400, hubError.message));
      return;
    }
    const idBytes = utf8Length(requestId);
    if (idBytes < 8 || idBytes > 96) {
      await this.sendResponse(state, 400, 'application/json; charset=utf-8', errorResponse(400, '缺少消息编号'));
      return;
    }
    if (this.requests.includes(requestId)) {
      await this.sendResponse(state, 409, 'application/json; charset=utf-8', errorResponse(409, '此消息已提交'));
      return;
    }
    if (this.requests.length >= 256) {
      this.requests.shift();
    }
    this.requests.push(requestId);
    if (this.stopped) {
      await this.sendResponse(state, 503, 'application/json; charset=utf-8', errorResponse(503, '局域网服务已关闭'));
      return;
    }
    try {
      this.hub.submit(action, text, id, engine);
      await this.sendResponse(state, 200, 'application/json; charset=utf-8', okResponse());
    } catch (e) {
      if (e instanceof HubError) {
        await this.sendResponse(state, e.status, 'application/json; charset=utf-8',
          errorResponse(e.status, e.message));
      } else {
        const message = e instanceof Error ? e.message : '指令失败';
        await this.sendResponse(state, 500, 'application/json; charset=utf-8',
          errorResponse(500, message));
      }
    }
  }

  private async sendResponse(state: ConnState, status: number, contentType: string,
    body: Uint8Array, extraHeaders?: string[]): Promise<void> {
    const wire = buildResponse(status, contentType, body, extraHeaders);
    const buffer = new ArrayBuffer(wire.length);
    const view = new Uint8Array(buffer);
    view.set(wire);
    await state.conn.send(buffer);
  }

  private closeState(state: ConnState): void {
    if (state.closed) {
      return;
    }
    state.closed = true;
    if (state.timer >= 0) {
      clearTimeout(state.timer);
      state.timer = -1;
    }
    const index = this.conns.indexOf(state);
    if (index >= 0) {
      this.conns.splice(index, 1);
    }
    state.conn.close().catch((_e: Object): void => {
    });
  }

  private markClosed(state: ConnState): void {
    if (state.closed) {
      return;
    }
    state.closed = true;
    if (state.timer >= 0) {
      clearTimeout(state.timer);
      state.timer = -1;
    }
    const index = this.conns.indexOf(state);
    if (index >= 0) {
      this.conns.splice(index, 1);
    }
  }
}

/** Reason phrase helper exported for tests/diagnostics. */
export function reasonOf(status: number): string {
  return statusReason(status);
}
