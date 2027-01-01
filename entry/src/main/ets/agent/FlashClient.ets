/**
 * DeepSeek Flash client for the on-device loop. Ported from
 * client/src/flash.rs (decide_with_context, request_once) using the
 * HarmonyOS Network Kit streaming HTTP client.
 */
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { ActionErrorInfo, Decision, Metrics } from '../model/Types';
import { ActionFormatError } from './Actions';
import { Reply, metricsOf } from './FlashStream';
import { GUIDE_PROMPT, SYSTEM_PROMPT } from './Prompt';
import { Zoom } from './Zoom';
import { formatWebFetch, formatWebSearch, webError, WebToolOutcome } from './WebTools';

const ENDPOINT = 'https://api.deepseek.com/chat/completions';
const FOCUS_ABORT_MESSAGE = '前景窗口已切换';

export class FlashContext {
  preview: boolean = false;
  zoom: Zoom | null = null;
  notes: string[] = [];
  actionError: ActionErrorInfo | null = null;
  systemPrompt: string = '';
  /** Compact numbered control tree (same pixel space as the screenshot) or ''. */
  uiTree: string = '';
  /** Runtime system-prompt hint describing whether/how ui_tree is available. */
  uiTreeHint: string = '';
  /** Skydive thinking depth: off | low | high | max. */
  thinkingEffort: string = 'off';
  /** Last web tool result attached to the next observation (web_result) or ''. */
  webResult: string = '';
  /** Runtime system-prompt hint for web tools. */
  webHint: string = '';
}

/** One text-only chat message for the DSH background loop. */
export interface ChatTextMessage {
  role: string;
  content: string;
}

interface ImageUrl {
  url: string;
}

interface ContentPart {
  type: string;
  text?: string;
  image_url?: ImageUrl;
}

interface ChatMessage {
  role: string;
  content: string | ContentPart[];
}

interface ThinkingConfig {
  type: string;
}

interface ResponseFormat {
  type: string;
}

interface StreamOptions {
  include_usage: boolean;
}

interface RequestBody {
  model: string;
  thinking: ThinkingConfig;
  reasoning_effort?: string;
  response_format: ResponseFormat;
  stream: boolean;
  stream_options: StreamOptions;
  max_tokens: number;
  messages: ChatMessage[];
}

interface TextRequestBody {
  model: string;
  thinking: ThinkingConfig;
  reasoning_effort?: string;
  response_format: ResponseFormat;
  stream: boolean;
  max_tokens: number;
  messages: ChatTextMessage[];
}

interface TextResponseMessage {
  content?: string;
  reasoning_content?: string;
}

interface TextResponseChoice {
  finish_reason?: string;
  message?: TextResponseMessage;
}

interface TextResponse {
  choices?: TextResponseChoice[];
}

interface Observation {
  task: string;
  width: number;
  height: number;
  recent_results: string[];
  ui_tree?: string;
  web_result?: string;
}

interface ExtraNotes {
  recent_notes: string[];
  inspected_control: string;
}

interface ErrorPayload {
  last_action_error: ActionErrorInfo;
}

function now(): number {
  return Date.now();
}

function httpFailure(code: number): string {
  let reason = '请求失败';
  if (code === 400 || code === 422) {
    reason = '请求参数无效，请检查模型和图片格式';
  } else if (code === 401) {
    reason = '身份验证失败，请检查 API Key';
  } else if (code === 402) {
    reason = '账户余额不足';
  } else if (code === 403) {
    reason = '访问被拒绝，请检查账户权限';
  } else if (code === 413) {
    reason = '截图或请求内容过大';
  } else if (code === 429) {
    reason = '请求频率过高，请稍后再试';
  } else if (code >= 500 && code <= 599) {
    reason = '服务暂时不可用，请稍后再试';
  }
  return `DeepSeek HTTP ${code}，${reason}`;
}

export class FlashClient {
  private key: string = '';

  static fromKey(key: string): FlashClient {
    if (key.length === 0 || /\s/.test(key)) {
      throw new Error('DeepSeek API Key 为空或含有无效字符');
    }
    const c = new FlashClient();
    c.key = key;
    return c;
  }

  /** Warms TLS/DNS during start-up. No screenshot or model input is sent. */
  async warmup(): Promise<void> {
    const req = http.createHttp();
    try {
      let code = 0;
      try {
        const resp = await req.request('https://api.deepseek.com/models', {
          method: http.RequestMethod.GET,
          header: { 'Authorization': `Bearer ${this.key}` } as Record<string, string>,
          connectTimeout: 4000,
          readTimeout: 4000,
          expectDataType: http.HttpDataType.STRING,
          usingCache: false
        });
        code = resp.responseCode;
      } catch (e) {
        throw new Error('warmup failed');
      }
      if (code < 200 || code >= 300) {
        throw new Error('模型列表暂不可用');
      }
    } finally {
      req.destroy();
    }
  }

  async decide(task: string, jpeg: Uint8Array, width: number, height: number, history: string[],
    debug: (line: string) => void, context: FlashContext, abort: () => boolean): Promise<[Decision, Metrics]> {
    let viewJpeg = jpeg;
    let viewWidth = width;
    let viewHeight = height;
    if (context.zoom !== null) {
      if (context.zoom.fullWidth !== width || context.zoom.fullHeight !== height) {
        throw new Error('放大后屏幕布局已变化');
      }
      viewJpeg = context.zoom.jpeg;
      viewWidth = context.zoom.width;
      viewHeight = context.zoom.height;
    }
    const body = this.buildBody(task, viewJpeg, viewWidth, viewHeight, history, context);
    const outcome: [Decision, Metrics] = await this.requestOnce(body, viewWidth, viewHeight, debug, abort);
    if (context.zoom !== null) {
      return [restoreZoom(context.zoom, outcome[0]), outcome[1]];
    }
    return outcome;
  }

  private buildBody(task: string, jpeg: Uint8Array, width: number, height: number, history: string[],
    context: FlashContext): string {
    if (task.trim().length === 0) {
      throw new Error('Empty task');
    }
    const base64 = new util.Base64Helper().encodeToStringSync(jpeg);
    let system = context.systemPrompt.trim().length > 0 ? context.systemPrompt : SYSTEM_PROMPT;
    if (context.preview) {
      system = system + '\n' + GUIDE_PROMPT;
    }
    if (context.zoom !== null) {
      system = system +
        '\nThis is a close-up. Use pixels of this image only. Do not rescale or add offsets. For an off-crop target, return wait to see the full phone screen again.';
    }
    if (context.uiTreeHint.length > 0) {
      system = system + '\n' + context.uiTreeHint;
    }
    if (context.webHint.length > 0) {
      system = system + '\n' + context.webHint;
    }
    const recent: string[] = history.length > 8 ? history.slice(history.length - 8) : history.slice();
    const observation: Observation = { task: task, width: width, height: height, recent_results: recent };
    if (context.uiTree.trim().length > 0) {
      observation.ui_tree = context.uiTree;
    }
    if (context.webResult.trim().length > 0) {
      observation.web_result = context.webResult;
    }
    const parts: ContentPart[] = [];
    parts.push({ type: 'text', text: JSON.stringify(observation) });
    if (context.notes.length > 0 || context.zoom !== null) {
      const notes = context.notes.length > 6 ? context.notes.slice(context.notes.length - 6) : context.notes.slice();
      const hint = context.zoom !== null ? context.zoom.hint : '';
      const extra: ExtraNotes = { recent_notes: notes, inspected_control: hint };
      parts.push({ type: 'text', text: JSON.stringify(extra) });
    }
    if (context.actionError !== null) {
      const payload: ErrorPayload = { last_action_error: context.actionError };
      parts.push({ type: 'text', text: JSON.stringify(payload) });
    }
    parts.push({ type: 'image_url', image_url: { url: `data:image/jpeg;base64,${base64}` } });
    const effort = context.thinkingEffort === 'low' || context.thinkingEffort === 'high' ||
      context.thinkingEffort === 'max' ? context.thinkingEffort : '';
    const body: RequestBody = {
      model: 'deepseek-flash',
      thinking: effort.length > 0 ? { type: 'enabled' } : { type: 'disabled' },
      response_format: { type: 'json_object' },
      stream: true,
      stream_options: { include_usage: true },
      max_tokens: effort.length > 0 ? 8192 : 6144,
      messages: [
        { role: 'system', content: system },
        { role: 'user', content: parts }
      ]
    };
    if (effort.length > 0) {
      body.reasoning_effort = effort;
    }
    return JSON.stringify(body);
  }

  /** DeepSeek Search API for the Skydive/DSH web_search tool. Never throws. */
  async webSearch(query: string): Promise<WebToolOutcome> {
    const req = http.createHttp();
    try {
      const resp = await req.request('https://api.deepseek.com/v1/tools/search', {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'application/json',
          'Authorization': `Bearer ${this.key}`
        } as Record<string, string>,
        extraData: JSON.stringify({ query: query, count: 5, ori_question: query, need_content: false }),
        connectTimeout: 10000,
        readTimeout: 40000,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false
      });
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        return webError('web_search', query, httpFailure(resp.responseCode));
      }
      const raw = typeof resp.result === 'string' ? resp.result : JSON.stringify(resp.result);
      return formatWebSearch(query, raw);
    } catch (e) {
      return webError('web_search', query, `网络请求失败：${(e as Error).message ?? '未知错误'}`);
    } finally {
      req.destroy();
    }
  }

  /** DeepSeek Fetch API for the Skydive/DSH web_fetch tool. Never throws. */
  async webFetch(url: string): Promise<WebToolOutcome> {
    const req = http.createHttp();
    try {
      const resp = await req.request('https://api.deepseek.com/v1/tools/fetch', {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'application/json',
          'Authorization': `Bearer ${this.key}`
        } as Record<string, string>,
        extraData: JSON.stringify({ url: url }),
        connectTimeout: 10000,
        readTimeout: 50000,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false
      });
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        return webError('web_fetch', url, httpFailure(resp.responseCode));
      }
      const raw = typeof resp.result === 'string' ? resp.result : JSON.stringify(resp.result);
      return formatWebFetch(url, raw);
    } catch (e) {
      return webError('web_fetch', url, `网络请求失败：${(e as Error).message ?? '未知错误'}`);
    } finally {
      req.destroy();
    }
  }

  /** Non-streaming text-only JSON completion used by the DSH background loop. */
  async completeText(messages: ChatTextMessage[], thinkingEffort: string, debug: (line: string) => void,
    abort: () => boolean): Promise<string> {
    const effort = thinkingEffort === 'low' || thinkingEffort === 'high' || thinkingEffort === 'max' ?
      thinkingEffort : '';
    const body: TextRequestBody = {
      model: 'deepseek-flash',
      thinking: effort.length > 0 ? { type: 'enabled' } : { type: 'disabled' },
      response_format: { type: 'json_object' },
      stream: false,
      max_tokens: effort.length > 0 ? 8192 : 4096,
      messages: messages
    };
    if (effort.length > 0) {
      body.reasoning_effort = effort;
    }
    const req = http.createHttp();
    try {
      debug(`DSH 请求发出 · deepseek-flash · 文本输入 · 思考 ${effort.length > 0 ? effort : '关闭'}`);
      const resp = await req.request(ENDPOINT, {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'application/json',
          'Authorization': `Bearer ${this.key}`
        } as Record<string, string>,
        extraData: JSON.stringify(body),
        connectTimeout: 10000,
        readTimeout: 90000,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false
      });
      if (abort()) {
        throw new Error(FOCUS_ABORT_MESSAGE);
      }
      if (resp.responseCode < 200 || resp.responseCode >= 300) {
        throw new Error(httpFailure(resp.responseCode));
      }
      const raw = typeof resp.result === 'string' ? resp.result : JSON.stringify(resp.result);
      let parsed: TextResponse;
      try {
        parsed = JSON.parse(raw) as TextResponse;
      } catch (e) {
        throw new Error('Invalid DeepSeek response');
      }
      const choices = parsed.choices ?? [];
      if (choices.length !== 1) {
        throw new Error('Invalid DeepSeek response');
      }
      const choice = choices[0];
      const reason = choice.finish_reason ?? '';
      if (reason === 'length') {
        throw new Error('输出过长被截断，请缩短回答');
      }
      if (reason !== 'stop') {
        throw new Error('Incomplete DeepSeek response');
      }
      const content = choice.message?.content ?? '';
      if (content.trim().length === 0) {
        throw new Error('Empty DeepSeek response');
      }
      debug(`DSH 响应完成 · ${Array.from(content).length} 字符`);
      return content;
    } finally {
      req.destroy();
    }
  }

  private async requestOnce(body: string, width: number, height: number,
    debug: (line: string) => void, abort: () => boolean): Promise<[Decision, Metrics]> {
    const req = http.createHttp();
    const start = now();
    const elapsed = (): number => now() - start;
    const reply = new Reply();
    let headersMs = 0;
    let streamError: Error | null = null;
    let finished = false;
    let resolveDone: () => void = () => {};
    const done = new Promise<void>((resolve: () => void) => {
      resolveDone = resolve;
    });
    const settle = (): void => {
      if (!finished) {
        finished = true;
        resolveDone();
      }
    };
    const timer = setTimeout(() => {
      if (!finished) {
        streamError = new Error('网络请求失败：读取响应超时');
        req.destroy();
        settle();
      }
    }, 90000);
    req.on('headersReceive', (_header: Object) => {
      if (headersMs === 0) {
        headersMs = elapsed();
        debug(`HTTP 响应头 ${headersMs} ms`);
      }
    });
    req.on('dataReceive', (data: ArrayBuffer) => {
      if (finished || streamError !== null) {
        return;
      }
      if (abort()) {
        streamError = new Error(FOCUS_ABORT_MESSAGE);
        req.destroy();
        settle();
        return;
      }
      try {
        const bytes = new Uint8Array(data);
        const before = reply.firstContentMs();
        const wasDone = reply.push(bytes, elapsed());
        if (before < 0 && reply.firstContentMs() >= 0) {
          debug(`首段正文 ${reply.firstContentMs()} ms`);
        }
        if (wasDone) {
          settle();
        }
      } catch (e) {
        streamError = e as Error;
        req.destroy();
        settle();
      }
    });
    req.on('dataEnd', () => {
      settle();
    });
    debug('请求发出 · deepseek-flash · 图片输入 · 非思考模式 · SSE');
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'application/json',
          'Authorization': `Bearer ${this.key}`,
          'Accept': 'text/event-stream'
        } as Record<string, string>,
        extraData: body,
        connectTimeout: 10000,
        readTimeout: 60000,
        usingCache: false
      };
      let responseCode = 0;
      try {
        responseCode = await req.requestInStream(ENDPOINT, options);
      } catch (e) {
        if (streamError !== null) {
          throw new Error((streamError as Error).message);
        }
        if (abort()) {
          throw new Error(FOCUS_ABORT_MESSAGE);
        }
        throw new Error(`网络请求失败：${(e as Error).message ?? '未知错误'}`);
      }
      if (responseCode < 200 || responseCode >= 300) {
        throw new Error(httpFailure(responseCode));
      }
      if (streamError !== null) {
        throw new Error((streamError as Error).message);
      }
      if (abort()) {
        throw new Error(FOCUS_ABORT_MESSAGE);
      }
      await done;
      if (streamError !== null) {
        throw new Error((streamError as Error).message);
      }
      if (abort()) {
        throw new Error(FOCUS_ABORT_MESSAGE);
      }
      if (headersMs === 0) {
        headersMs = elapsed();
      }
      const cache = reply.cache();
      const finishedReply: [Decision, number, number] = reply.finish(width, height);
      const total = elapsed();
      const metrics = metricsOf(headersMs, finishedReply[1], total, finishedReply[2], cache[0], cache[1]);
      debug(`决策完成 · 正文 ${finishedReply[1]} ms · 总 ${total} ms`);
      return [finishedReply[0], metrics];
    } finally {
      finished = true;
      clearTimeout(timer);
      req.off('dataReceive');
      req.off('dataEnd');
      req.off('headersReceive');
      req.destroy();
    }
  }
}

function restoreZoom(zoom: Zoom, decision: Decision): Decision {
  if (decision.kind === 'inspect') {
    const p = zoom.restorePoint(decision.x, decision.y);
    if (p === null) {
      throw new ActionFormatError('放大图中的动作无法映射到屏幕，请按新截图重新定位', '');
    }
    decision.x = p.x;
    decision.y = p.y;
    return decision;
  }
  if (decision.kind !== 'act' || decision.cmd === null) {
    return decision;
  }
  const cmd = decision.cmd;
  const mapPoint = (x: number, y: number): boolean => {
    const p = zoom.restorePoint(x, y);
    if (p === null) {
      return false;
    }
    cmd.x = p.x;
    cmd.y = p.y;
    return true;
  };
  if (cmd.type === 'swipe') {
    const fromOk = mapPoint(cmd.x, cmd.y);
    const toPoint = zoom.restorePoint(cmd.toX, cmd.toY);
    if (!fromOk || toPoint === null) {
      throw new ActionFormatError('放大图中的动作无法映射到屏幕，请按新截图重新定位', '');
    }
    cmd.toX = toPoint.x;
    cmd.toY = toPoint.y;
    if (cmd.x === cmd.toX && cmd.y === cmd.toY) {
      throw new ActionFormatError('缩放后滑动距离不足', '');
    }
  } else if (cmd.type === 'tap' || cmd.type === 'double_tap' || cmd.type === 'long_press') {
    if (!mapPoint(cmd.x, cmd.y)) {
      throw new ActionFormatError('放大图中的动作无法映射到屏幕，请按新截图重新定位', '');
    }
  }
  return decision;
}
