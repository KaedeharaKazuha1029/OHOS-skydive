/**
 * Shared data types for the on-device HarmonyOS agent.
 * Action commands follow HarmonyOS phone touch semantics (tap, double_tap,
 * long_press, swipe, press_key, input_text), not Windows desktop actions.
 */

/** One phone action validated from the model output. */
export class Cmd {
  type: string = ''; // tap | double_tap | long_press | swipe | press_key | input_text
  x: number = 0;
  y: number = 0;
  toX: number = 0;
  toY: number = 0;
  durationMs: number = 300;
  key: string = '';
  text: string = '';

  clone(): Cmd {
    const c = new Cmd();
    c.type = this.type;
    c.x = this.x;
    c.y = this.y;
    c.toX = this.toX;
    c.toY = this.toY;
    c.durationMs = this.durationMs;
    c.key = this.key;
    c.text = this.text;
    return c;
  }

  toJson(): Record<string, Object> {
    const o: Record<string, Object> = {};
    o['type'] = this.type;
    if (this.type === 'tap' || this.type === 'double_tap' || this.type === 'long_press') {
      o['x'] = this.x;
      o['y'] = this.y;
    }
    if (this.type === 'swipe') {
      o['from'] = [this.x, this.y];
      o['to'] = [this.toX, this.toY];
      o['duration_ms'] = this.durationMs;
    }
    if (this.type === 'press_key') {
      o['key'] = this.key;
    }
    if (this.type === 'input_text') {
      o['text'] = this.text;
    }
    return o;
  }
}

export class Decision {
  kind: string = 'wait'; // act | inspect | progress | wait | finish | ask
  cmd: Cmd | null = null;
  x: number = 0;
  y: number = 0;
  step: string = '';
  note: string = '';
  text: string = '';
}

export class Metrics {
  headers_ms: number = 0;
  first_content_ms: number = 0;
  total_ms: number = 0;
  completion_tokens: number = -1;
  cache_hit_tokens: number = -1;
  cache_miss_tokens: number = -1;
}

/** Action payload forwarded to the device layer; the executor turns it into
 *  uitest / uinput shell commands and returns a receipt. */
export class Receipt {
  command_id: string = '';
  status: string = 'failed'; // succeeded | failed
  code: string = '';
  detail: string = '';

  ok(): boolean {
    return this.status === 'succeeded';
  }

  toJson(): Record<string, Object> {
    const o: Record<string, Object> = {};
    o['command_id'] = this.command_id;
    o['status'] = this.status;
    if (this.code.length > 0) {
      o['code'] = this.code;
    }
    if (this.detail.length > 0) {
      o['detail'] = this.detail;
    }
    return o;
  }
}

export class ActionErrorInfo {
  code: string = '';
  detail: string = '';
  attempt: number = 0;
  partial: boolean = false;
  cmd: Cmd | null = null;
}

export class ParseReceipt {
  ok: boolean = true;
  detail: string = '';
}

export class InputChannel {
  static readonly AUTO: string = 'auto';
  static readonly UITEST: string = 'uitest';
  static readonly UINPUT: string = 'uinput';
}

export class AppSettings {
  apiKey: string = '';
  endpoint: string = '';
  channel: string = InputChannel.AUTO;
  hdcPort: number = 18710;
  shortSide: number = 720;
  maxTurns: number = 512;
  /** Wait after each executed action before the next screenshot (milliseconds). */
  actionDelayMs: number = 200;
  /** Editable system prompt; empty string means use the built-in default. */
  systemPrompt: string = '';
  /** Manual switch: attach a compact UI control tree to each observation. */
  uiTreeEnabled: boolean = true;
  /** Skydive thinking depth: off | low | high | max. */
  thinkingEffort: string = 'off';
  /** Allow web_search / web_fetch tools in Skydive mode. */
  webToolsEnabled: boolean = true;
  /** Main page agent mode: skydive | dsh. */
  agentMode: string = 'skydive';
  /** Two backend families: deepseek (on-device Skydive / DSH) | relay (hosted Skydive). */
  backendMode: string = 'deepseek';
  /** API key for the hosted Skydive relay (7maoo), separate from the DeepSeek key. */
  relayKey: string = '';
  /** Base URL of the hosted Skydive relay. */
  relayEndpoint: string = 'https://api.7maoo.com';
}
