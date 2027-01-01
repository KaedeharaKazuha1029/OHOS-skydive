/**
 * 把 7maoo 托管服务端下发的 computer.* 命令流转译成 ohos 原生 toolcall JSON。
 * 输出可直接交给 agent/Actions.decodeAction(content, frameWidth, frameHeight) 解码，
 * 再交给现有 OhosDevice.execute / RunBook / RunReport 链路。
 *
 * 坐标空间统一为视频帧像素（与 decodeAction 的 width/height 保持一致），
 * 物理像素映射继续由 OhosDevice.physX/physY 完成。
 */

export interface TranslateConfig {
  frameWidth: number;
  frameHeight: number;
  /** 同点两次 click 视为 double_tap 的最大间隔（毫秒）。 */
  doubleTapWindowMs?: number;
  /** 同点两次 click 视为同一点的像素容差。 */
  doubleTapTolerance?: number;
  /** computer.ink 文本回复映射为 finish 还是 progress。 */
  inkReplyKind?: 'finish' | 'progress';
}

export interface TranslatedCall {
  json: string;
  kind: string;
  sourceCommandId: string;
}

interface ClickMemo {
  x: number;
  y: number;
  at: number;
}

const BLOCKED_KEYS: string[] = ['delete', 'del', 'forward_del', 'forwarddelete', 'forward_delete'];
const BLOCKED_MODIFIERS: string[] = ['ctrl', 'control', 'alt', 'option', 'win', 'meta', 'cmd', 'command', 'super', 'shift'];
const PHONE_KEYS: Record<string, string> = {
  'return': 'enter', 'enter': 'enter', 'esc': 'escape', 'escape': 'escape',
  'back': 'back', 'backspace': 'backspace', 'space': 'space', 'tab': 'tab',
  'home': 'home', 'up': 'up', 'down': 'down', 'left': 'left', 'right': 'right',
  'pageup': 'pageup', 'pagedown': 'pagedown'
};

function clamp(value: number, low: number, high: number): number {
  return Math.max(low, Math.min(high, value));
}

function pointInFrame(x: number, y: number, w: number, h: number): boolean {
  return Number.isInteger(x) && Number.isInteger(y) && x >= 0 && y >= 0 && x < w && y < h;
}

function safeText(text: string): boolean {
  if (text.trim().length === 0 || Array.from(text).length > 3000 || text.includes('\n') || text.includes('\t')) {
    return false;
  }
  for (const ch of text) {
    const code = ch.codePointAt(0) ?? 0;
    if (code < 0x20 || code === 0x7f || (code >= 0x80 && code <= 0x9f)) {
      return false;
    }
  }
  const lower = text.trim().toLowerCase();
  const banned: string[] = ['@ff', '@wi ', 'javascript:', 'vbscript:', 'data:', 'shell:', 'powershell:', '<script', '#!'];
  for (const p of banned) {
    if (lower.startsWith(p)) {
      return false;
    }
  }
  return true;
}

/** 逐项映射表：ohos 原生 toolcall 在托管命令流下的可模拟性。 */
export const TOOLCALL_SUPPORT: Record<string, string> = {
  'tap': 'computer.click',
  'double_tap': '300ms 内同点两次 computer.click 合并',
  'long_press': 'computer.drag 无终点 + computer.release 同点，或 hold(left)+release 同点',
  'swipe': 'computer.drag 有终点 / computer.scroll',
  'press_key': 'computer.press(key)',
  'input_text': 'computer.text / computer.press(character)',
  'inspect': '服务端无对应协议，需端侧自主放大（不经过服务端工具声明）',
  'ui_tree': '服务端无对应协议，需端侧自主附带（本会话不经过服务端工具声明）',
  'web_search': '服务端 tools 为空，无法由模型调用；需端侧自主增强',
  'web_fetch': '服务端 tools 为空，无法由模型调用；需端侧自主增强',
  'progress': 'computer.safety.* / computer.label.updated / computer.ink 文本',
  'wait': '无命令到达时保持等待',
  'ask': 'computer.confirm 转交用户确认（不自动放行）',
  'finish': 'computer.ink text1 文本回复（可配置为 finish / progress）'
};

export class ToolCallTranslator {
  private cfg: TranslateConfig;
  private lastClick: ClickMemo | null = null;
  private pendingDrag: { x: number; y: number } | null = null;
  private pendingHold: { x: number; y: number } | null = null;

  constructor(cfg: TranslateConfig) {
    this.cfg = cfg;
  }

  private point(cmd: Record<string, Object>, keyX: string, keyY: string): { x: number; y: number } | null {
    const x = cmd[keyX];
    const y = cmd[keyY];
    if (typeof x !== 'number' || typeof y !== 'number') {
      return null;
    }
    const ix = Math.round(x);
    const iy = Math.round(y);
    if (!pointInFrame(ix, iy, this.cfg.frameWidth, this.cfg.frameHeight)) {
      return null;
    }
    return { x: ix, y: iy };
  }

  private make(kind: string, payload: Record<string, Object>, sourceCommandId: string): TranslatedCall {
    return { json: JSON.stringify(payload), kind: kind, sourceCommandId: sourceCommandId };
  }

  /** 输入一条服务端 ready 命令，输出 0..N 条 ohos toolcall JSON。 */
  translate(command: Record<string, Object>, commandId: string, nowMs: number = Date.now()): TranslatedCall[] {
    const type = typeof command['type'] === 'string' ? command['type'] as string : '';
    const w = this.cfg.frameWidth;
    const h = this.cfg.frameHeight;
    const windowMs = this.cfg.doubleTapWindowMs ?? 300;
    const tol = this.cfg.doubleTapTolerance ?? 20;
    const out: TranslatedCall[] = [];

    if (type === 'computer.move') {
      return out;
    }

    if (type === 'computer.click') {
      const button = command['button'];
      if (button !== undefined && button !== null && button !== 'left') {
        return out;
      }
      const p = this.point(command, 'x', 'y');
      if (p === null) {
        return out;
      }
      const prev = this.lastClick;
      if (prev !== null && nowMs - prev.at <= windowMs &&
        Math.abs(prev.x - p.x) <= tol && Math.abs(prev.y - p.y) <= tol) {
        this.lastClick = null;
        out.push(this.make('double_tap', { action: 'double_tap', x: p.x, y: p.y }, commandId));
      } else {
        this.lastClick = { x: p.x, y: p.y, at: nowMs };
        out.push(this.make('tap', { action: 'tap', x: p.x, y: p.y }, commandId));
      }
      return out;
    }

    if (type === 'computer.drag') {
      const from = command['from'] as Record<string, Object> | undefined;
      const p = from !== undefined && from !== null ? this.point(from, 'x', 'y') : null;
      const to = command['to'] as Record<string, Object> | undefined;
      const q = to !== undefined && to !== null ? this.point(to, 'x', 'y') : null;
      if (p !== null && q !== null) {
        if (p.x !== q.x || p.y !== q.y) {
          out.push(this.make('swipe', {
            action: 'swipe', from_x: p.x, from_y: p.y, to_x: q.x, to_y: q.y, duration_ms: 300
          }, commandId));
        }
      } else if (p !== null) {
        this.pendingDrag = p;
      }
      return out;
    }

    if (type === 'computer.hold') {
      const button = command['button'];
      const p = this.point(command, 'x', 'y');
      if ((button === undefined || button === null || button === 'left') && p !== null) {
        this.pendingHold = p;
      }
      return out;
    }

    if (type === 'computer.release') {
      const end = this.point(command, 'x', 'y');
      if (this.pendingDrag !== null) {
        const start = this.pendingDrag;
        this.pendingDrag = null;
        if (end !== null && Math.abs(start.x - end.x) <= tol && Math.abs(start.y - end.y) <= tol) {
          out.push(this.make('long_press', { action: 'long_press', x: start.x, y: start.y }, commandId));
        } else if (end !== null && (start.x !== end.x || start.y !== end.y)) {
          out.push(this.make('swipe', {
            action: 'swipe', from_x: start.x, from_y: start.y, to_x: end.x, to_y: end.y, duration_ms: 400
          }, commandId));
        }
      }
      if (this.pendingHold !== null) {
        const start = this.pendingHold;
        this.pendingHold = null;
        if (end === null || (Math.abs(start.x - end.x) <= tol && Math.abs(start.y - end.y) <= tol)) {
          out.push(this.make('long_press', { action: 'long_press', x: start.x, y: start.y }, commandId));
        }
      }
      return out;
    }

    if (type === 'computer.scroll') {
      const dx = typeof command['delta_x'] === 'number' ? command['delta_x'] as number : 0;
      const dy = typeof command['delta_y'] === 'number' ? command['delta_y'] as number : 0;
      if (dx === 0 && dy === 0) {
        return out;
      }
      const cx = Math.floor(w / 2);
      const cy = Math.floor(h / 2);
      const sx = dx === 0 ? 0 : clamp(Math.round(Math.abs(dx) / 120) * 25, 25, 180);
      const sy = dy === 0 ? 0 : clamp(Math.round(Math.abs(dy) / 120) * 60, 30, 420);
      const fromX = clamp(cx - Math.sign(dx) * sx, 0, w - 1);
      const fromY = clamp(cy - Math.sign(dy) * sy, 0, h - 1);
      const toX = clamp(cx + Math.sign(dx) * sx, 0, w - 1);
      const toY = clamp(cy + Math.sign(dy) * sy, 0, h - 1);
      out.push(this.make('swipe', {
        action: 'swipe', from_x: fromX, from_y: fromY, to_x: toX, to_y: toY, duration_ms: 320
      }, commandId));
      return out;
    }

    if (type === 'computer.press') {
      const key = command['key'];
      if (typeof key === 'string' && key.length > 0 && command['character'] === undefined) {
        const lower = key.trim().toLowerCase();
        if (BLOCKED_KEYS.includes(lower) || BLOCKED_MODIFIERS.includes(lower)) {
          return out;
        }
        const mapped = PHONE_KEYS[lower];
        if (mapped !== undefined) {
          out.push(this.make('press_key', { action: 'press_key', key: mapped }, commandId));
        }
        return out;
      }
      const ch = command['character'];
      const text = typeof ch === 'string' ? ch : (typeof command['text'] === 'string' ? command['text'] as string : '');
      return this.textCall(text, commandId);
    }

    if (type === 'computer.text') {
      const text = typeof command['text'] === 'string' ? command['text'] as string : '';
      return this.textCall(text, commandId);
    }

    if (type === 'computer.confirm') {
      const text = typeof command['text'] === 'string' ? command['text'] as string : '需要用户确认后继续';
      out.push(this.make('ask', { action: 'ask', text: text.substring(0, 512) }, commandId));
      return out;
    }

    if (type === 'computer.ink') {
      const text = typeof command['text'] === 'string' ? command['text'] as string : '';
      if (safeText(text)) {
        if (this.cfg.inkReplyKind === 'finish') {
          out.push(this.make('finish', { action: 'finish', text: text.substring(0, 512) }, commandId));
        } else {
          out.push(this.make('progress', {
            action: 'progress', step: text.substring(0, 100), note: ''
          }, commandId));
        }
      }
      return out;
    }

    if (type === 'computer.safety.started' || type === 'computer.safety.finished' || type === 'computer.label.updated') {
      const label = typeof command['label'] === 'string' ? command['label'] as string : type;
      out.push(this.make('progress', { action: 'progress', step: label.substring(0, 100), note: '' }, commandId));
      return out;
    }

    return out;
  }

  private textCall(text: string, commandId: string): TranslatedCall[] {
    if (!safeText(text)) {
      return [];
    }
    return [this.make('input_text', { action: 'input_text', text: text }, commandId)];
  }
}
