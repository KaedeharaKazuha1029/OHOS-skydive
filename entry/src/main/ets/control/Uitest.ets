/**
 * `uitest` command channel (OpenHarmony UiTest CLI).
 *
 * Reference: UiTest 命令行能力 (uitest screenCap / dumpLayout / uiInput) and
 * the uitest implementation in openharmony/testfwk_arkxtest:
 *   - uitest uiInput click|doubleClick|longClick <x> <y>   (x,y must be > 0)
 *   - uitest uiInput swipe|drag <x1> <y1> <x2> <y2> [speed 200..40000]
 *   - uitest uiInput fling <x1> <y1> <x2> <y2> [speed] [stepLength]
 *   - uitest uiInput dircFling <dir> [speed] [stepLength]
 *   - uitest uiInput inputText <x> <y> <text>
 *   - uitest uiInput text <text>            (API 18+, focused field)
 *   - uitest uiInput keyEvent <keyCode...>  (up to 3 keys, modifiers first)
 * Successful uiInput prints the driver message "No error"; failures can still
 * exit with code 0, so the textual receipt is authoritative.
 */
import { shQuote } from './HdcText';
import { ParseReceipt } from '../model/Types';

export function uitestVersion(): string {
  return 'uitest --version';
}

export function uitestHelp(): string {
  return 'uitest help';
}

export function uiClick(x: number, y: number): string {
  return `uitest uiInput click ${x} ${y}`;
}

export function uiDoubleClick(x: number, y: number): string {
  return `uitest uiInput doubleClick ${x} ${y}`;
}

export function uiLongClick(x: number, y: number): string {
  return `uitest uiInput longClick ${x} ${y}`;
}

export function uiDrag(x1: number, y1: number, x2: number, y2: number, velocity: number): string {
  return `uitest uiInput drag ${x1} ${y1} ${x2} ${y2} ${velocity}`;
}

export function uiSwipe(x1: number, y1: number, x2: number, y2: number, velocity: number): string {
  return `uitest uiInput swipe ${x1} ${y1} ${x2} ${y2} ${velocity}`;
}

export function uiFling(x1: number, y1: number, x2: number, y2: number, velocity: number): string {
  return `uitest uiInput fling ${x1} ${y1} ${x2} ${y2} ${velocity}`;
}

export function uiDircFling(direction: number, velocity: number): string {
  return `uitest uiInput dircFling ${direction} ${velocity}`;
}

export function uiInputText(x: number, y: number, text: string): string {
  return `uitest uiInput inputText ${x} ${y} ${shQuote(text)}`;
}

export function uiText(text: string): string {
  return `uitest uiInput text ${shQuote(text)}`;
}

/**
 * `uitest uiInput text` only injects per-character key events for printable
 * ASCII up to 200 bytes; everything else falls back to its own test-server
 * clipboard + Ctrl+V, which is unreliable on some devices/apps. For those
 * texts we set the clipboard ourselves via Pasteboard and inject the paste
 * shortcut / paste key.
 */
export function needsClipboardPaste(text: string): boolean {
  if (text.length > 200) {
    return true;
  }
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (c < 0x20 || c > 0x7e) {
      return true;
    }
  }
  return false;
}

/** Ctrl+V chord: KeyCode CTRL=2072, V=2038 (uitest treats two IDs as a chord). */
export function uiPasteShortcut(): string {
  return 'uitest uiInput keyEvent 2072 2038';
}

/** Semantic PASTE key: KeyCode PASTE=2622. */
export function uiPasteKey(): string {
  return 'uitest uiInput keyEvent 2622';
}

export function uiKeyEvent(codes: number[]): string {
  return `uitest uiInput keyEvent ${codes.join(' ')}`;
}

export function uiScreenCap(remotePath: string): string {
  return `uitest screenCap -p ${remotePath}`;
}

export function uiDumpLayout(remotePath: string): string {
  return `uitest dumpLayout -p ${remotePath}`;
}

/** Interprets stdout of `uitest uiInput ...`. */
export function parseUiInputReceipt(output: string): ParseReceipt {
  const r = new ParseReceipt();
  const text = output.trim();
  const lower = text.toLowerCase();
  if (text.length === 0 || lower.includes('no error')) {
    return r;
  }
  r.ok = false;
  if (lower.includes('missing parameter')) {
    r.detail = 'uitest 参数不足';
  } else if (lower.includes('too many parameters')) {
    r.detail = 'uitest 参数过多';
  } else if (lower.includes('please confirm that the coordinate')) {
    r.detail = '坐标超出屏幕范围';
  } else if (lower.includes('invalid parameters')) {
    r.detail = 'uitest 参数无效';
  } else if (lower.includes('inaccessible or not found') || text.includes('[Fail]')) {
    r.detail = 'uitest 不可用或指令执行失败';
  } else {
    r.detail = 'uitest 执行失败';
  }
  return r;
}

/** Interprets stdout of `uitest --version`. */
export function parseUitestVersion(output: string): string {
  const lines = output.split('\n');
  for (const raw of lines) {
    const line = raw.trim();
    if (line.length > 0 && !line.includes('[Fail]') && /\d/.test(line)) {
      return line;
    }
  }
  return '';
}
