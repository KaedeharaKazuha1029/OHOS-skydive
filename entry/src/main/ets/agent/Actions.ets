/**
 * Model action decoding + validation for HarmonyOS phone usage.
 * The action vocabulary is phone-native: tap / double_tap / long_press /
 * swipe / press_key / input_text plus inspect / progress / wait / ask / finish.
 * It does not use Windows desktop actions (mouse buttons, wheel notches,
 * modifier clicks, hotkey chords or pointer moves).
 */
import { Cmd, Decision } from '../model/Types';
import { isBlockedKeyName, resolveKey } from './Keys';

export class ActionFormatError extends Error {
  detail: string;
  kind: string;

  constructor(detail: string, kind: string = '') {
    super(`模型返回的动作${detail}，未执行此步。`);
    this.name = 'ActionFormatError';
    this.detail = detail;
    this.kind = kind;
  }
}

interface RawAction {
  action?: string;
  x?: number;
  y?: number;
  from_x?: number;
  from_y?: number;
  to_x?: number;
  to_y?: number;
  duration_ms?: number;
  key?: string;
  text?: string;
  step?: string;
  note?: string;
  query?: string;
  url?: string;
}

function isObjectValue(v: object | null | undefined): boolean {
  return v !== null && v !== undefined && typeof v === 'object' && !Array.isArray(v);
}

function checkKeys(raw: RawAction, allowed: string[]): void {
  const obj = raw as Record<string, Object>;
  const present = Object.keys(obj);
  for (const name of present) {
    if (!allowed.includes(name)) {
      throw new ActionFormatError('包含额外或未知字段', '');
    }
  }
}

function checkText(text: string): void {
  const count = Array.from(text).length;
  let bad = text.trim().length === 0 || count > 512;
  if (!bad) {
    for (const ch of text) {
      const code = ch.codePointAt(0) ?? 0;
      if (code < 0x20 || code === 0x7f || (code >= 0x80 && code <= 0x9f) ||
        (code >= 0x2028 && code <= 0x202e) || (code >= 0x2066 && code <= 0x2069)) {
        bad = true;
        break;
      }
    }
  }
  if (bad) {
    throw new ActionFormatError('Invalid action text', '');
  }
}

function isSafeInputText(text: string): void {
  const banned: string[] = [
    '@ff', '@wi ', 'javascript:', 'vbscript:', 'data:', 'shell:', 'mshta:', '<script', '#!', '@echo ',
    'powershell:', 'file:'
  ];
  const bannedExec: string[] = [
    'cmd', 'powershell', 'pwsh', 'wscript', 'cscript', 'mshta', 'rundll32', 'regsvr32', 'bash', 'wsl', 'sh',
    'python', 'python3', 'node'
  ];
  const bannedExt: string[] = ['.exe', '.bat', '.cmd', '.ps1', '.vbs', '.hta', '.scr', '.lnk'];
  for (const line of text.split('\n')) {
    const lower = line.trim().toLowerCase();
    const tokens = lower.split(/\s+/);
    const head = (tokens.length > 0 ? tokens[0] : '').replace(/^["']+|["']+$/g, '');
    const parts = head.split(/[\\/]/);
    const executable = parts.length > 0 ? parts[parts.length - 1] : '';
    for (const p of banned) {
      if (lower.startsWith(p)) {
        throw new Error('已拦截脚本、程序或本地动作');
      }
    }
    if (bannedExec.includes(executable)) {
      throw new Error('已拦截脚本、程序或本地动作');
    }
    if (!head.startsWith('http')) {
      for (const ext of bannedExt) {
        if (executable.endsWith(ext)) {
          throw new Error('已拦截脚本、程序或本地动作');
        }
      }
    }
  }
}

/** Validates computer-text input for a phone text field (single line). */
function validateInputText(raw: string): string {
  const text = raw.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
  isSafeInputText(text);
  const chars = Array.from(text);
  if (chars.length > 3000) {
    throw new ActionFormatError('单次输入超过 3000 个字符，请分段输入，每次先核对已输入的内容', 'input_text');
  }
  for (const ch of text) {
    if (ch === '\t') {
      throw new ActionFormatError('输入包含制表符，请用空格缩进，不要发送 Tab 按键', 'input_text');
    }
    const code = ch.codePointAt(0) ?? 0;
    if (code < 0x20 || code === 0x7f || (code >= 0x80 && code <= 0x9f)) {
      if (ch !== '\n') {
        throw new ActionFormatError('输入包含不支持的控制字符，请使用普通文字', 'input_text');
      }
    }
    if ((code >= 0x2028 && code <= 0x202e) || (code >= 0x2066 && code <= 0x2069)) {
      throw new ActionFormatError('输入包含特殊分隔符或方向控制符，请使用普通文字', 'input_text');
    }
  }
  if (text.includes('\n')) {
    throw new ActionFormatError('手机输入框通常为单行：请去掉换行，将内容分成多次输入，每次输入后先观察界面', 'input_text');
  }
  if (text.trim().length === 0) {
    throw new ActionFormatError('输入为空或只有空白，请输入非空文字', 'input_text');
  }
  return text;
}

function keyName(raw: string, kind: string): string {
  if (raw === ' ') {
    return 'space';
  }
  const trimmed = raw.trim();
  if (isBlockedKeyName(trimmed)) {
    throw new Error('已拦截 Delete 删除键，本步未执行');
  }
  const info = resolveKey(trimmed);
  if (info === null) {
    throw new ActionFormatError('无法识别按键名称', kind);
  }
  return info.name;
}

/** Decodes one model JSON reply into a validated phone action. */
export function decodeAction(content: string, width: number, height: number): Decision {
  const trimmed = content.trim();
  if (!trimmed.startsWith('{')) {
    throw new ActionFormatError('不是单个 JSON 对象', '');
  }
  let parsed: RawAction;
  try {
    parsed = JSON.parse(trimmed) as RawAction;
  } catch (e) {
    throw new ActionFormatError('不是有效的 JSON，请只返回一个完整对象，字符串中的换行用 \\n、反斜杠用 \\\\ 转义', '');
  }
  if (!isObjectValue(parsed as object)) {
    throw new ActionFormatError('不是单个 JSON 对象', '');
  }
  const action = parsed.action;
  if (typeof action !== 'string' || action.length === 0) {
    throw new ActionFormatError('字段缺失或格式不匹配', '');
  }
  const point = (x: number | undefined, y: number | undefined): void => {
    if (typeof x !== 'number' || typeof y !== 'number' || !Number.isInteger(x) || !Number.isInteger(y) ||
      x < 0 || y < 0 || x >= width || y >= height) {
      throw new ActionFormatError('坐标越界，请按最新截图的像素尺寸重新定位', '');
    }
  };
  const d = new Decision();
  switch (action) {
    case 'tap': {
      checkKeys(parsed, ['action', 'x', 'y']);
      point(parsed.x, parsed.y);
      const cmd = new Cmd();
      cmd.type = 'tap';
      cmd.x = parsed.x as number;
      cmd.y = parsed.y as number;
      d.kind = 'act';
      d.cmd = cmd;
      return d;
    }
    case 'double_tap': {
      checkKeys(parsed, ['action', 'x', 'y']);
      point(parsed.x, parsed.y);
      const cmd = new Cmd();
      cmd.type = 'double_tap';
      cmd.x = parsed.x as number;
      cmd.y = parsed.y as number;
      d.kind = 'act';
      d.cmd = cmd;
      return d;
    }
    case 'long_press': {
      checkKeys(parsed, ['action', 'x', 'y']);
      point(parsed.x, parsed.y);
      const cmd = new Cmd();
      cmd.type = 'long_press';
      cmd.x = parsed.x as number;
      cmd.y = parsed.y as number;
      d.kind = 'act';
      d.cmd = cmd;
      return d;
    }
    case 'swipe': {
      checkKeys(parsed, ['action', 'from_x', 'from_y', 'to_x', 'to_y', 'duration_ms']);
      point(parsed.from_x, parsed.from_y);
      point(parsed.to_x, parsed.to_y);
      if (parsed.from_x === parsed.to_x && parsed.from_y === parsed.to_y) {
        throw new ActionFormatError('滑动起点和终点相同', 'swipe');
      }
      let duration = 300;
      if (parsed.duration_ms !== undefined) {
        if (typeof parsed.duration_ms !== 'number' || !Number.isInteger(parsed.duration_ms) ||
          parsed.duration_ms < 50 || parsed.duration_ms > 2000) {
          throw new ActionFormatError('滑动时长应在 50 到 2000 毫秒之间', 'swipe');
        }
        duration = parsed.duration_ms;
      }
      const cmd = new Cmd();
      cmd.type = 'swipe';
      cmd.x = parsed.from_x as number;
      cmd.y = parsed.from_y as number;
      cmd.toX = parsed.to_x as number;
      cmd.toY = parsed.to_y as number;
      cmd.durationMs = duration;
      d.kind = 'act';
      d.cmd = cmd;
      return d;
    }
    case 'press_key': {
      checkKeys(parsed, ['action', 'key']);
      if (typeof parsed.key !== 'string' || parsed.key.trim().length === 0) {
        throw new ActionFormatError('字段缺失或格式不匹配', 'press_key');
      }
      const key = keyName(parsed.key, 'press_key');
      const cmd = new Cmd();
      cmd.type = 'press_key';
      cmd.key = key;
      d.kind = 'act';
      d.cmd = cmd;
      return d;
    }
    case 'input_text':
    case 'type_text': {
      checkKeys(parsed, ['action', 'text']);
      if (typeof parsed.text !== 'string') {
        throw new ActionFormatError('字段缺失或格式不匹配', 'input_text');
      }
      let text: string;
      try {
        text = validateInputText(parsed.text);
      } catch (e) {
        if (e instanceof ActionFormatError) {
          throw e;
        }
        throw new ActionFormatError((e as Error).message, 'input_text');
      }
      const cmd = new Cmd();
      cmd.type = 'input_text';
      cmd.text = text;
      d.kind = 'act';
      d.cmd = cmd;
      return d;
    }
    case 'inspect': {
      checkKeys(parsed, ['action', 'x', 'y']);
      point(parsed.x, parsed.y);
      d.kind = 'inspect';
      d.x = parsed.x as number;
      d.y = parsed.y as number;
      return d;
    }
    case 'web_search': {
      checkKeys(parsed, ['action', 'query']);
      if (typeof parsed.query !== 'string') {
        throw new ActionFormatError('字段缺失或格式不匹配', 'web_search');
      }
      const query = parsed.query.trim();
      if (query.length === 0 || Array.from(query).length > 1000) {
        throw new ActionFormatError('搜索词为空或超过 1000 字', 'web_search');
      }
      for (const ch of query) {
        const code = ch.codePointAt(0) ?? 0;
        if (code < 0x20 || code === 0x7f) {
          throw new ActionFormatError('搜索词包含控制字符', 'web_search');
        }
      }
      d.kind = 'web_search';
      d.text = query;
      return d;
    }
    case 'web_fetch': {
      checkKeys(parsed, ['action', 'url']);
      if (typeof parsed.url !== 'string') {
        throw new ActionFormatError('字段缺失或格式不匹配', 'web_fetch');
      }
      const url = parsed.url.trim();
      if (!/^https?:\/\/[^\s]+$/i.test(url) || url.length > 2000) {
        throw new ActionFormatError('网页地址无效（仅支持 http/https，最长 2000 字符）', 'web_fetch');
      }
      d.kind = 'web_fetch';
      d.text = url;
      return d;
    }
    case 'progress': {
      checkKeys(parsed, ['action', 'step', 'note']);
      if (typeof parsed.step !== 'string' || typeof parsed.note !== 'string') {
        throw new ActionFormatError('字段缺失或格式不匹配', '');
      }
      checkText(parsed.step);
      checkText(parsed.note);
      if (Array.from(parsed.step).length > 100 || Array.from(parsed.note).length > 240) {
        throw new ActionFormatError('进度摘要过长', '');
      }
      d.kind = 'progress';
      d.step = parsed.step;
      d.note = parsed.note;
      return d;
    }
    case 'wait':
      checkKeys(parsed, ['action']);
      d.kind = 'wait';
      return d;
    case 'ui_tree':
      checkKeys(parsed, ['action']);
      d.kind = 'ui_tree';
      return d;
    case 'finish': {
      checkKeys(parsed, ['action', 'text']);
      if (typeof parsed.text !== 'string') {
        throw new ActionFormatError('字段缺失或格式不匹配', '');
      }
      checkText(parsed.text);
      d.kind = 'finish';
      d.text = parsed.text;
      return d;
    }
    case 'ask': {
      checkKeys(parsed, ['action', 'text']);
      if (typeof parsed.text !== 'string') {
        throw new ActionFormatError('字段缺失或格式不匹配', '');
      }
      checkText(parsed.text);
      d.kind = 'ask';
      d.text = parsed.text;
      return d;
    }
    default:
      throw new ActionFormatError('字段缺失或格式不匹配，手机端仅支持 tap/double_tap/long_press/swipe/press_key/input_text/inspect/ui_tree/web_search/web_fetch/progress/wait/ask/finish', '');
  }
}

export function describe(cmd: Cmd): string {
  switch (cmd.type) {
    case 'tap':
      return `点击 (${cmd.x}, ${cmd.y})`;
    case 'double_tap':
      return `双击 (${cmd.x}, ${cmd.y})`;
    case 'long_press':
      return `长按 (${cmd.x}, ${cmd.y})`;
    case 'swipe':
      return `滑动 (${cmd.x}, ${cmd.y}) → (${cmd.toX}, ${cmd.toY}) · ${cmd.durationMs} ms`;
    case 'press_key':
      return `按键 ${cmd.key}`;
    case 'input_text':
      return `输入 ${Array.from(cmd.text).length} 个字符`;
    default:
      return '未知动作';
  }
}

export function isInput(cmd: Cmd): boolean {
  return cmd.type === 'tap' || cmd.type === 'double_tap' || cmd.type === 'long_press' ||
    cmd.type === 'swipe' || cmd.type === 'press_key' || cmd.type === 'input_text';
}

/** Stable fingerprint used in history diagnostics (never includes raw text). */
export function fingerprint(cmd: Cmd): string {
  switch (cmd.type) {
    case 'tap':
      return `tap:${cmd.x},${cmd.y}`;
    case 'double_tap':
      return `double_tap:${cmd.x},${cmd.y}`;
    case 'long_press':
      return `long_press:${cmd.x},${cmd.y}`;
    case 'swipe':
      return `swipe:${cmd.x},${cmd.y},${cmd.toX},${cmd.toY},${cmd.durationMs}`;
    case 'press_key':
      return `press_key:${cmd.key}`;
    case 'input_text':
      return `input_text:${Array.from(cmd.text).length}`;
    default:
      return cmd.type;
  }
}
