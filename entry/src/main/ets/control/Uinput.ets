/**
 * `uinput` command channel (multi-modal input event injection tool).
 *
 * Reference: HarmonyOS guide "uinput" (developer.huawei.com/consumer/cn/doc/
 * harmonyos-guides/uinput), 2026-09-20 revision:
 *   touch:    uinput -T -c <x> <y> [interval]
 *             uinput -T -d <x> <y> ... -i <ms> ... -u <x> <y>
 *             uinput -T -m <x1> <y1> <x2> <y2> [-k keepMs] [smoothMs]
 *             uinput -T -g <x1> <y1> <x2> <y2> [pressMs] [totalMs]
 *   keyboard: uinput -K -d <keyCode> / -u <keyCode> / -i <ms> / -t <ascii text>
 *   mouse:    uinput -M -c <button> / -m <x> <y> -s <scrollUnits> / -g ...
 * All coordinates are physical screen pixels from the top-left corner.
 */
import { shQuote } from './HdcText';
import { ParseReceipt } from '../model/Types';

export function uiTouchClick(x: number, y: number): string {
  return `uinput -T -c ${x} ${y}`;
}

export function uiTouchDoubleClick(x: number, y: number): string {
  return `uinput -T -c ${x} ${y} -i 120 -c ${x} ${y}`;
}

export function uiTouchLongPress(x: number, y: number, holdMs: number): string {
  return `uinput -T -d ${x} ${y} -i ${holdMs} -u ${x} ${y}`;
}

export function uiTouchSwipe(x1: number, y1: number, x2: number, y2: number, smoothMs: number): string {
  // Syntax: -m x1 y1 x2 y2 [-k keep time] [smooth time]; pass -k 0 explicitly.
  return `uinput -T -m ${x1} ${y1} ${x2} ${y2} -k 0 ${smoothMs}`;
}

export function uiTouchDrag(x1: number, y1: number, x2: number, y2: number, pressMs: number, totalMs: number): string {
  return `uinput -T -g ${x1} ${y1} ${x2} ${y2} ${pressMs} ${totalMs}`;
}

export function uiKeyChord(codes: number[], intervalMs: number): string {
  const parts: string[] = ['uinput', '-K'];
  for (const code of codes) {
    parts.push('-d');
    parts.push(`${code}`);
  }
  parts.push('-i');
  parts.push(`${intervalMs}`);
  for (let i = codes.length - 1; i >= 0; i--) {
    parts.push('-u');
    parts.push(`${codes[i]}`);
  }
  return parts.join(' ');
}

export function uiKeyText(text: string): string {
  return `uinput -K -t ${shQuote(text)}`;
}

export function uiMouseMove(x: number, y: number): string {
  return `uinput -M -m ${x} ${y}`;
}

export function uiMouseClick(buttonId: number): string {
  return `uinput -M -c ${buttonId}`;
}

export function uiMouseScroll(x: number, y: number, units: number): string {
  return `uinput -M -m ${x} ${y} -s ${units}`;
}

/** uinput prints usage/errors on invalid parameters and stays silent on success. */
export function parseUinputReceipt(output: string): ParseReceipt {
  const r = new ParseReceipt();
  const text = output.trim();
  const lower = text.toLowerCase();
  if (text.length === 0) {
    return r;
  }
  if (text.includes('[Fail]')) {
    r.ok = false;
    r.detail = 'uinput 指令执行失败';
    return r;
  }
  const markers: string[] = ['usage', 'invalid', 'error', 'illegal', 'fail', 'not support', 'unsupport', 'please', 'unknown'];
  for (const m of markers) {
    if (lower.includes(m)) {
      r.ok = false;
      r.detail = 'uinput 参数或设备不支持该输入事件';
      return r;
    }
  }
  return r;
}

/** uinput -K -t only accepts ASCII (max 2000 chars). */
export function isUinputTextSupported(text: string): boolean {
  if (text.length === 0 || text.length > 2000) {
    return false;
  }
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (c < 0x20 || c > 0x7e) {
      return false;
    }
  }
  return true;
}
