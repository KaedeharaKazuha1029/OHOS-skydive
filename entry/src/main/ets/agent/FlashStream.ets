/**
 * Incremental DeepSeek Chat Completions transport (SSE + JSON fallback).
 * Ported from client/src/flash/stream.rs. No action leaves this module until
 * the single choice has stopped and the stream's [DONE] event has arrived.
 */
import { util } from '@kit.ArkTS';
import { Decision, Metrics } from '../model/Types';
import { ActionFormatError, decodeAction } from './Actions';

const MAX_WIRE_BYTES = 4 * 1024 * 1024;
const MAX_ACTION_BYTES = 64 * 1024;

interface RawUsage {
  completion_tokens?: number;
  prompt_cache_hit_tokens?: number;
  prompt_cache_miss_tokens?: number;
}

interface RawDelta {
  content?: string | null;
  reasoning_content?: string | null;
}

interface RawChoice {
  index?: number;
  delta?: RawDelta;
  finish_reason?: string | null;
}

interface RawChunk {
  choices?: RawChoice[];
  usage?: RawUsage;
}

interface RawMessage {
  content?: string | null;
}

interface RawCompletionChoice {
  finish_reason?: string;
  message?: RawMessage;
}

interface RawCompletion {
  choices?: RawCompletionChoice[];
  usage?: RawUsage;
}

function checkStop(reason: string): void {
  if (reason === 'length') {
    throw new ActionFormatError('输出过长被截断，请缩短为一个完整动作', '');
  }
  if (reason !== 'stop') {
    throw new Error('Incomplete DeepSeek response');
  }
}

function decodeUtf8(bytes: number[]): string {
  const decoder = util.TextDecoder.create('utf-8');
  return decoder.decodeToString(new Uint8Array(bytes));
}

export class Reply {
  private isJson: boolean = false;
  private formatKnown: boolean = false;
  private received: number = 0;
  private buffer: number[] = [];
  private afterCr: boolean = false;
  private data: number[] = [];
  private content: string = '';
  private firstMs: number = -1;
  private tokens: number = -1;
  private hit: number = -1;
  private miss: number = -1;
  private stopped: boolean = false;
  private done: boolean = false;

  firstContentMs(): number {
    return this.formatKnown && !this.isJson ? this.firstMs : -1;
  }

  /** Feeds raw HTTP bytes; returns true once the [DONE] sentinel has arrived. */
  push(bytes: Uint8Array, elapsedMs: number): boolean {
    this.received += bytes.length;
    if (this.received > MAX_WIRE_BYTES) {
      throw new Error('Oversized DeepSeek response');
    }
    if (!this.formatKnown) {
      for (let i = 0; i < bytes.length; i++) {
        const b = bytes[i];
        if (b === 0x20 || b === 0x09 || b === 0x0a || b === 0x0d) {
          continue;
        }
        this.isJson = b === 0x7b;
        this.formatKnown = true;
        break;
      }
      if (!this.formatKnown) {
        return false;
      }
    }
    if (this.isJson) {
      if (this.received > MAX_ACTION_BYTES) {
        throw new Error('Oversized DeepSeek message');
      }
      for (let i = 0; i < bytes.length; i++) {
        this.buffer.push(bytes[i]);
      }
      this.firstMs = elapsedMs;
      return false;
    }
    for (let i = 0; i < bytes.length; i++) {
      const b = bytes[i];
      if (this.done) {
        if (!(b === 0x20 || b === 0x09 || b === 0x0a || b === 0x0d)) {
          throw new Error('Unexpected data after DeepSeek stream');
        }
        continue;
      }
      if (b === 0x0a && this.afterCr) {
        this.afterCr = false;
        continue;
      }
      this.afterCr = b === 0x0d;
      if (b === 0x0d || b === 0x0a) {
        this.line(elapsedMs);
        this.buffer = [];
      } else {
        this.buffer.push(b);
      }
    }
    return this.done;
  }

  private line(elapsedMs: number): void {
    if (this.buffer.length === 0) {
      if (this.data.length > 0) {
        this.event(elapsedMs);
        this.data = [];
      }
      return;
    }
    const text = decodeUtf8(this.buffer);
    if (text.startsWith('data:')) {
      const value = text.substring(5);
      const payload = value.startsWith(' ') ? value.substring(1) : value;
      if (this.data.length > 0) {
        this.data.push(0x0a);
      }
      const payloadBytes = util.TextEncoder.create('utf-8').encodeInto(payload);
      for (let i = 0; i < payloadBytes.length; i++) {
        this.data.push(payloadBytes[i]);
      }
    } else if (text.startsWith('event:')) {
      const ev = text.substring(6).trim();
      if (ev !== 'message') {
        throw new Error('Unexpected DeepSeek event');
      }
    } else if (!(text.startsWith(':') || text.startsWith('id:') || text.startsWith('retry:'))) {
      throw new Error('Invalid DeepSeek stream field');
    }
  }

  private event(elapsedMs: number): void {
    const payload = decodeUtf8(this.data);
    if (payload === '[DONE]') {
      if (!this.stopped) {
        throw new Error('DeepSeek stream ended before stop');
      }
      this.done = true;
      return;
    }
    let chunk: RawChunk;
    try {
      chunk = JSON.parse(payload) as RawChunk;
    } catch (e) {
      throw new Error('Invalid DeepSeek stream chunk');
    }
    const usage = chunk.usage;
    if (usage !== undefined && usage !== null) {
      if (usage.completion_tokens !== undefined) {
        this.tokens = usage.completion_tokens;
      }
      if (usage.prompt_cache_hit_tokens !== undefined) {
        this.hit = usage.prompt_cache_hit_tokens;
      }
      if (usage.prompt_cache_miss_tokens !== undefined) {
        this.miss = usage.prompt_cache_miss_tokens;
      }
    }
    const choices = chunk.choices ?? [];
    if (choices.length === 0) {
      if (!(this.stopped && usage !== undefined && usage !== null)) {
        throw new Error('Missing DeepSeek choice');
      }
      return;
    }
    if (choices.length !== 1) {
      throw new Error('Multiple DeepSeek choices');
    }
    const choice = choices[0];
    if (this.stopped || (choice.index ?? 0) !== 0) {
      throw new Error('Unexpected DeepSeek choice');
    }
    const text = choice.delta?.content;
    if (typeof text === 'string' && text.length > 0) {
      if (this.content.length + text.length > MAX_ACTION_BYTES) {
        throw new Error('Oversized DeepSeek action');
      }
      if (this.firstMs < 0) {
        this.firstMs = elapsedMs;
      }
      this.content += text;
    }
    const reason = choice.finish_reason;
    if (reason !== undefined && reason !== null && reason.length > 0) {
      checkStop(reason);
      this.stopped = true;
    }
  }

  cache(): number[] {
    if (this.isJson) {
      try {
        const reply = JSON.parse(decodeUtf8(this.buffer)) as RawCompletion;
        const usage = reply.usage;
        if (usage !== undefined && usage !== null) {
          return [usage.prompt_cache_hit_tokens ?? -1, usage.prompt_cache_miss_tokens ?? -1];
        }
      } catch (e) {
        // fallthrough
      }
    }
    return [this.hit, this.miss];
  }

  output(): string {
    if (this.isJson) {
      try {
        const reply = JSON.parse(decodeUtf8(this.buffer)) as RawCompletion;
        const choices = reply.choices ?? [];
        return choices.length > 0 ? (choices[0].message?.content ?? '') : '';
      } catch (e) {
        return '';
      }
    }
    return this.done ? this.content : '';
  }

  finish(width: number, height: number): [Decision, number, number] {
    if (this.firstMs < 0) {
      throw new Error('Empty DeepSeek response');
    }
    if (this.isJson) {
      let reply: RawCompletion;
      try {
        reply = JSON.parse(decodeUtf8(this.buffer)) as RawCompletion;
      } catch (e) {
        throw new Error('Invalid DeepSeek response');
      }
      const choices = reply.choices ?? [];
      let decision: Decision;
      let tokens = -1;
      if (choices.length === 1) {
        const choice = choices[0];
        checkStop(choice.finish_reason ?? '');
        decision = decodeAction(choice.message?.content ?? '', width, height);
        tokens = reply.usage?.completion_tokens ?? -1;
      } else {
        throw new Error('Invalid DeepSeek response');
      }
      return [decision, this.firstMs, tokens];
    }
    if (!this.done) {
      throw new Error('Interrupted DeepSeek stream');
    }
    return [decodeAction(this.content, width, height), this.firstMs, this.tokens];
  }
}

export function metricsOf(headersMs: number, firstMs: number, totalMs: number, tokens: number,
  hit: number, miss: number): Metrics {
  const m = new Metrics();
  m.headers_ms = headersMs;
  m.first_content_ms = firstMs;
  m.total_ms = totalMs;
  m.completion_tokens = tokens;
  m.cache_hit_tokens = hit;
  m.cache_miss_tokens = miss;
  return m;
}
