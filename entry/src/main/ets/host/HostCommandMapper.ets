/**
 * Maps hosted Skydive `computer.*` commands onto HarmonyOS phone `Cmd` objects.
 * 语义移植自 client/src/backend/android.rs，并复用 ohos 的 Cmd 字段与按键策略。
 */

export interface Cmd {
  type: string;
  x: number;
  y: number;
  toX: number;
  toY: number;
  durationMs: number;
  key: string;
  text: string;
}

export function makeCmd(): Cmd {
  return { type: '', x: 0, y: 0, toX: 0, toY: 0, durationMs: 300, key: '', text: '' };
}

export interface Point {
  x: number;
  y: number;
}

export interface MappedAction {
  kind: 'cmd' | 'noop' | 'unsupported' | 'ink' | 'reply' | 'wait' | 'confirm';
  cmd?: Cmd;
  reason?: string;
  waitMs?: number;
}

export interface MapperConfig {
  frameWidth: number;
  frameHeight: number;
  /** 手机目标像素空间：OhosDevice.execute 直接使用，不再二次缩放。 */
  deviceWidth: number;
  deviceHeight: number;
  /** 是否把 computer.ink 渲染为本地叠加层；当前仅保留接口，尚未实现。 */
  renderInk?: boolean;
}

const BLOCKED_KEYS: string[] = ['delete', 'del', 'forward_del', 'forwarddelete', 'forward_delete'];
const BLOCKED_MODIFIERS: string[] = ['ctrl', 'control', 'alt', 'option', 'win', 'meta', 'cmd', 'command', 'super', 'shift'];
const PHONE_KEYS: Record<string, string> = {
  'return': 'enter',
  'enter': 'enter',
  'esc': 'escape',
  'escape': 'escape',
  'back': 'back',
  'backspace': 'backspace',
  'space': 'space',
  'tab': 'tab',
  'home': 'home',
  'up': 'up',
  'down': 'down',
  'left': 'left',
  'right': 'right',
  'pageup': 'pageup',
  'pagedown': 'pagedown'
};

function clamp(value: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, value));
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

export class HostCommandMapper {
  private cfg: MapperConfig;
  private cursor: Point;
  private pendingDrag: Point | null = null;

  constructor(cfg: MapperConfig) {
    this.cfg = cfg;
    this.cursor = { x: Math.floor(cfg.frameWidth / 2), y: Math.floor(cfg.frameHeight / 2) };
  }

  /** 以实际截图物理尺寸校准坐标目标；display 元数据可能和设备像素尺寸不同。 */
  setDeviceSize(width: number, height: number): void {
    if (width > 0 && height > 0) {
      this.cfg.deviceWidth = width;
      this.cfg.deviceHeight = height;
    }
  }

  private toDevice(p: Point): Point {
    const x = clamp(Math.round(p.x * this.cfg.deviceWidth / this.cfg.frameWidth), 1, this.cfg.deviceWidth - 1);
    const y = clamp(Math.round(p.y * this.cfg.deviceHeight / this.cfg.frameHeight), 1, this.cfg.deviceHeight - 1);
    return { x: x, y: y };
  }

  private target(cmd: Record<string, Object>, base: Point | null): Point | null {
    const startX = base !== null ? base.x : this.cursor.x;
    const startY = base !== null ? base.y : this.cursor.y;
    const x = this.axis(cmd['x'], startX, this.cfg.frameWidth, cmd['dx']);
    const y = this.axis(cmd['y'], startY, this.cfg.frameHeight, cmd['dy']);
    if (x === null && y === null) {
      // If a move/click explicitly carried coordinates but none were numeric,
      // report invalid rather than silently clicking the stale cursor.
      const carriesCoords = cmd['x'] !== undefined || cmd['y'] !== undefined ||
        cmd['dx'] !== undefined || cmd['dy'] !== undefined;
      return carriesCoords ? null : base;
    }
    const ix = x !== null ? clamp(Math.round(x), 0, this.cfg.frameWidth - 1) : clamp(startX, 0, this.cfg.frameWidth - 1);
    const iy = y !== null ? clamp(Math.round(y), 0, this.cfg.frameHeight - 1) : clamp(startY, 0, this.cfg.frameHeight - 1);
    return { x: ix, y: iy };
  }

  /** Reference cursor.rs: number | {absolute:n} | {relative:delta}; optional top-level dx/dy. */
  private axis(value: Object | undefined, start: number, extent: number, deltaField: Object | undefined): number | null {
    if (typeof value === 'number' && Number.isFinite(value)) {
      return value;
    }
    if (value !== undefined && value !== null && typeof value === 'object' && !Array.isArray(value)) {
      const obj = value as Record<string, Object>;
      const abs = obj['absolute'];
      if (typeof abs === 'number' && Number.isFinite(abs)) {
        return abs;
      }
      const rel = obj['relative'];
      if (typeof rel === 'number' && Number.isFinite(rel)) {
        return start + rel;
      }
    }
    if (value === undefined && typeof deltaField === 'number' && Number.isFinite(deltaField)) {
      return start + (deltaField as number);
    }
    return null;
  }

  private swipe(from: Point, to: Point, durationMs: number = 300, moveCursor: boolean = true): MappedAction {
    const a = this.toDevice(from);
    const b = this.toDevice(to);
    if (a.x === b.x && a.y === b.y) {
      return { kind: 'noop', reason: '滑动距离为零' };
    }
    const c = makeCmd();
    c.type = 'swipe';
    c.x = a.x;
    c.y = a.y;
    c.toX = b.x;
    c.toY = b.y;
    c.durationMs = clamp(durationMs, 50, 2000);
    if (moveCursor) {
      this.cursor = to;
    }
    return { kind: 'cmd', cmd: c };
  }

  map(command: Record<string, Object>): MappedAction {
    const type = typeof command['type'] === 'string' ? command['type'] as string : '';

    if (type === 'computer.move') {
      const p = this.target(command, this.cursor);
      if (p !== null) {
        this.cursor = p;
        return { kind: 'noop', reason: `移动光标到 (${p.x}, ${p.y})` };
      }
      return { kind: 'unsupported', reason: '光标坐标格式无效' };
    }

    if (type === 'computer.release') {
      const p = this.target(command, this.cursor);
      if (p !== null) {
        this.cursor = p;
      }
      const start = this.pendingDrag;
      this.pendingDrag = null;
      if (start !== null) {
        return this.swipe(start, this.cursor, 400);
      }
      return { kind: 'noop', reason: '无挂起拖拽' };
    }

    // A held drag may only be continued by move and ended by release.
    // Otherwise an old gesture would become a surprise swipe on a later command.
    if (this.pendingDrag !== null) {
      this.pendingDrag = null;
      return { kind: 'unsupported', reason: '挂起的拖拽被其他命令中断' };
    }

    if (type === 'computer.click') {
      const button = command['button'];
      if (button !== undefined && button !== null && button !== 'left') {
        return { kind: 'unsupported', reason: '手机触屏不支持非左键点击' };
      }
      const p = this.target(command, this.cursor);
      if (p === null) {
        return { kind: 'unsupported', reason: '点击缺少坐标' };
      }
      this.cursor = p;
      const d = this.toDevice(p);
      const c = makeCmd();
      c.type = 'tap';
      c.x = d.x;
      c.y = d.y;
      return { kind: 'cmd', cmd: c };
    }

    if (type === 'computer.drag') {
      const fromObj = command['from'] as Record<string, Object> | undefined;
      const fromPoint = fromObj !== undefined && fromObj !== null ? this.target(fromObj, this.cursor) : this.cursor;
      if (fromPoint === null) {
        return { kind: 'unsupported', reason: '拖拽缺少起点' };
      }
      const toObj = command['to'] as Record<string, Object> | undefined;
      if (toObj !== undefined && toObj !== null && (typeof toObj['x'] === 'number' || typeof toObj['y'] === 'number')) {
        const toPoint = this.target(toObj, fromPoint);
        if (toPoint === null) {
          return { kind: 'unsupported', reason: '拖拽缺少终点' };
        }
        return this.swipe(fromPoint, toPoint, 400);
      }
      this.pendingDrag = fromPoint;
      this.cursor = fromPoint;
      return { kind: 'noop', reason: '等待跨批次拖拽释放' };
    }

    if (type === 'computer.scroll') {
      const dx = typeof command['delta_x'] === 'number' ? command['delta_x'] as number : 0;
      const dy = typeof command['delta_y'] === 'number' ? command['delta_y'] as number : 0;
      if (dx === 0 && dy === 0) {
        return { kind: 'noop', reason: '滚动量为零' };
      }
      const center: Point = { x: Math.floor(this.cfg.frameWidth / 2), y: Math.floor(this.cfg.frameHeight / 2) };
      const scaleX = dx === 0 ? 0 : clamp(Math.round(Math.abs(dx) / 120) * 25, 25, 180);
      const scaleY = dy === 0 ? 0 : clamp(Math.round(Math.abs(dy) / 120) * 60, 30, 420);
      const from: Point = { x: center.x - Math.sign(dx) * scaleX, y: center.y - Math.sign(dy) * scaleY };
      const to: Point = { x: center.x + Math.sign(dx) * scaleX, y: center.y + Math.sign(dy) * scaleY };
      return this.swipe(from, to, 320, false);
    }

    if (type === 'computer.press') {
      const key = command['key'];
      if (typeof key === 'string' && key.length > 0 &&
        (command['character'] === undefined || command['character'] === null)) {
        const lower = key.trim().toLowerCase();
        if (BLOCKED_KEYS.includes(lower)) {
          return { kind: 'unsupported', reason: '已拦截删除键' };
        }
        if (BLOCKED_MODIFIERS.includes(lower)) {
          return { kind: 'unsupported', reason: '手机不支持桌面修饰键或组合快捷键' };
        }
        const mapped = PHONE_KEYS[lower];
        if (mapped === undefined) {
          return { kind: 'unsupported', reason: `不支持的按键 ${lower}` };
        }
        const c = makeCmd();
        c.type = 'press_key';
        c.key = mapped;
        return { kind: 'cmd', cmd: c };
      }
      const ch = command['character'];
      const text = typeof ch === 'string' ? ch : (typeof command['text'] === 'string' ? command['text'] as string : '');
      return this.mapText(text);
    }

    if (type === 'computer.text') {
      const text = typeof command['text'] === 'string' ? command['text'] as string : '';
      return this.mapText(text);
    }

    if (type === 'computer.ink') {
      const tool = typeof command['tool'] === 'string' ? command['tool'] as string : '';
      if (tool === 'text1' || tool === '') {
        return { kind: 'reply', reason: '文字回复' };
      }
      return { kind: 'ink', reason: '图形标注在手机端不注入屏幕，已在 PiP/轨迹提示' };
    }

    if (type === 'text1' || type === 'computer.text1' || type === 'annotations.label') {
      return { kind: 'reply', reason: '文字回复' };
    }

    if (type === 'computer.hold') {
      return { kind: 'unsupported', reason: '手机无持续按键或按住状态' };
    }

    if (type === 'computer.confirm') {
      return { kind: 'confirm', reason: '确认弹窗必须交由用户处理，不能映射为自动点击' };
    }

    if (type === 'computer.confirm.cancel') {
      return { kind: 'noop', reason: '当前没有待处理的确认请求' };
    }

    if (type === 'computer.wait' || type === 'computer.sleep') {
      const duration = typeof command['duration'] === 'number' ? command['duration'] as number : -1;
      const seconds = typeof command['seconds'] === 'number' ? command['seconds'] as number : -1;
      const millis = typeof command['ms'] === 'number' ? command['ms'] as number : -1;
      let waitMs = 0;
      if (duration >= 0) {
        waitMs = duration * 1000;
      } else if (seconds >= 0) {
        waitMs = seconds * 1000;
      } else if (millis >= 0) {
        waitMs = millis;
      } else {
        waitMs = type === 'computer.sleep' ? 100 : 250;
      }
      return { kind: 'wait', waitMs: clamp(Math.round(waitMs), 0, 2000), reason: '等待界面更新' };
    }

    return { kind: 'unsupported', reason: `不支持的服务端命令 ${type}` };
  }

  private mapText(text: string): MappedAction {
    if (!safeText(text)) {
      return { kind: 'unsupported', reason: '输入文本非法、含控制字符或超长' };
    }
    const c = makeCmd();
    c.type = 'input_text';
    c.text = text;
    return { kind: 'cmd', cmd: c };
  }
}
