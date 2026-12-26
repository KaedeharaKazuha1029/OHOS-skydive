/**
 * HarmonyOS @ohos.multimodalInput.keyCode mapping for the on-device executor.
 * Values follow the official @ohos.multimodalInput.keyCode reference
 * (letters A-Z 2017..2042, digits 0-9 2000..2009, modifiers 2045..2077, ...).
 */

export class KeyInfo {
  name: string;
  code: number;
  isModifier: boolean;

  constructor(name: string, code: number, isModifier: boolean = false) {
    this.name = name;
    this.code = code;
    this.isModifier = isModifier;
  }
}

const LETTER_A = 2017;
const DIGIT_0 = 2000;

export const KEYCODE_HOME = 1;
export const KEYCODE_BACK = 2;
export const KEYCODE_POWER = 18;
export const KEYCODE_VOLUME_UP = 16;
export const KEYCODE_VOLUME_DOWN = 17;
export const KEYCODE_VOLUME_MUTE = 22;

export const KEYCODE_ALT_LEFT = 2045;
export const KEYCODE_SHIFT_LEFT = 2047;
export const KEYCODE_CTRL_LEFT = 2072;
export const KEYCODE_META_LEFT = 2076;
export const KEYCODE_ENTER = 2054;
export const KEYCODE_BACKSPACE = 2055;
export const KEYCODE_TAB = 2049;
export const KEYCODE_SPACE = 2050;
export const KEYCODE_ESCAPE = 2070;

/** Names that are always refused, mirroring the Windows Delete/Del policy. */
export function isBlockedKeyName(raw: string): boolean {
  const lower = raw.trim().toLowerCase();
  return lower === 'delete' || lower === 'del' || lower === 'forward_del' || lower === 'forwarddelete' ||
    lower === 'forward_delete';
}

/** Normalizes common aliases into the canonical name used for lookups. */
export function normalizeKeyName(raw: string): string {
  const lower = raw === ' ' ? 'space' : raw.trim().toLowerCase();
  const key = lower.length > 0 ? lower : '';
  if (key === 'control') {
    return 'ctrl';
  }
  if (key === 'option') {
    return 'alt';
  }
  if (key === 'windows' || key === 'super' || key === 'logo' || key === 'command' || key === 'cmd' || key === 'win') {
    return 'meta';
  }
  if (key === 'lwin' || key === 'left_win' || key === 'meta_left') {
    return 'meta';
  }
  if (key === 'return') {
    return 'enter';
  }
  if (key === 'esc') {
    return 'escape';
  }
  if (key === 'arrowup' || key === 'dpad_up') {
    return 'up';
  }
  if (key === 'arrowdown' || key === 'dpad_down') {
    return 'down';
  }
  if (key === 'arrowleft' || key === 'dpad_left') {
    return 'left';
  }
  if (key === 'arrowright' || key === 'dpad_right') {
    return 'right';
  }
  if (key === 'page_up' || key === 'pgup') {
    return 'pageup';
  }
  if (key === 'page_down' || key === 'pgdn') {
    return 'pagedown';
  }
  if (key === 'volumeup' || key === 'volume_increase') {
    return 'volume_up';
  }
  if (key === 'volumedown' || key === 'volume_decrease') {
    return 'volume_down';
  }
  if (key === 'volumemute' || key === 'mute') {
    return 'volume_mute';
  }
  if (key === 'printscreen' || key === 'print_screen' || key === 'prtsc') {
    return 'printscreen';
  }
  if (key === 'capslock') {
    return 'caps_lock';
  }
  if (key === 'numlock') {
    return 'num_lock';
  }
  if (key === 'rwin' || key === 'right_win') {
    return 'meta_right';
  }
  return key;
}

/** Resolves a key name to a HarmonyOS keyCode. Returns null when unknown. */
export function resolveKey(raw: string): KeyInfo | null {
  const key = normalizeKeyName(raw);
  if (key.length === 0) {
    return null;
  }
  if (key.length === 1) {
    const ch = key.charAt(0);
    const code = ch.charCodeAt(0);
    if (code >= 97 && code <= 122) {
      return new KeyInfo(key, LETTER_A + (code - 97));
    }
    if (code >= 48 && code <= 57) {
      return new KeyInfo(key, DIGIT_0 + (code - 48));
    }
  }
  const fixed: Record<string, number> = {
    'home': KEYCODE_HOME,
    'back': KEYCODE_BACK,
    'backspace': KEYCODE_BACKSPACE,
    'power': KEYCODE_POWER,
    'volume_up': KEYCODE_VOLUME_UP,
    'volume_down': KEYCODE_VOLUME_DOWN,
    'volume_mute': KEYCODE_VOLUME_MUTE,
    'enter': KEYCODE_ENTER,
    'tab': KEYCODE_TAB,
    'space': KEYCODE_SPACE,
    'escape': KEYCODE_ESCAPE,
    'up': 2012,
    'down': 2013,
    'left': 2014,
    'right': 2015,
    'center': 2016,
    'dpad_center': 2016,
    'star': 2010,
    'pound': 2011,
    'comma': 2043,
    'period': 2044,
    'alt': KEYCODE_ALT_LEFT,
    'alt_left': KEYCODE_ALT_LEFT,
    'alt_right': 2046,
    'shift': KEYCODE_SHIFT_LEFT,
    'shift_left': KEYCODE_SHIFT_LEFT,
    'shift_right': 2048,
    'sym': 2051,
    'grave': 2056,
    'backquote': 2056,
    'minus': 2057,
    'equal': 2058,
    'equals': 2058,
    'left_bracket': 2059,
    'bracketleft': 2059,
    'right_bracket': 2060,
    'bracketright': 2060,
    'backslash': 2061,
    'semicolon': 2062,
    'apostrophe': 2063,
    'quote': 2063,
    'slash': 2064,
    'at': 2065,
    'plus': 2066,
    'menu': 2067,
    'pageup': 2068,
    'pagedown': 2069,
    'forward_del': 2071,
    'forward_delete': 2071,
    'ctrl': KEYCODE_CTRL_LEFT,
    'ctrl_left': KEYCODE_CTRL_LEFT,
    'ctrl_right': 2073,
    'caps_lock': 2074,
    'scroll_lock': 2075,
    'meta': KEYCODE_META_LEFT,
    'meta_left': KEYCODE_META_LEFT,
    'meta_right': 2077,
    'function': 2078,
    'move_home': 2081,
    'move_end': 2082,
    'insert': 2083,
    'num_lock': 2102,
    'back_key': KEYCODE_BACK,
    'system_back': KEYCODE_BACK,
    'system_home': KEYCODE_HOME,
    'system_power': KEYCODE_POWER,
    'volume-up': KEYCODE_VOLUME_UP,
    'volume-down': KEYCODE_VOLUME_DOWN
  };
  const code = fixed[key];
  if (code !== undefined) {
    const modifier = key === 'shift' || key === 'shift_left' || key === 'shift_right' || key === 'ctrl' ||
      key === 'ctrl_left' || key === 'ctrl_right' || key === 'alt' || key === 'alt_left' || key === 'alt_right' ||
      key === 'meta' || key === 'meta_left' || key === 'meta_right';
    return new KeyInfo(key, code, modifier);
  }
  if (key.length >= 2 && key.charAt(0) === 'f') {
    const n = Number.parseInt(key.substring(1), 10);
    if (!Number.isNaN(n) && n >= 1 && n <= 12) {
      return new KeyInfo(key, 2089 + n);
    }
  }
  return null;
}

/** Modifiers accepted in chords (name -> left keyCode). */
export function modifierCode(name: string): number {
  const key = normalizeKeyName(name);
  if (key === 'ctrl') {
    return KEYCODE_CTRL_LEFT;
  }
  if (key === 'shift') {
    return KEYCODE_SHIFT_LEFT;
  }
  if (key === 'alt') {
    return KEYCODE_ALT_LEFT;
  }
  if (key === 'meta') {
    return KEYCODE_META_LEFT;
  }
  return 0;
}

export function isModifierName(raw: string): boolean {
  return modifierCode(raw) !== 0;
}

/** Human readable label for a key name, used in receipts/descriptions. */
export function keyLabel(name: string): string {
  const key = normalizeKeyName(name);
  return key.length > 0 ? key : name;
}
