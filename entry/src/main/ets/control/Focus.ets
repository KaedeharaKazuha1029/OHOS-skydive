/**
 * Best-effort foreground window probe.
 *
 * `hidumper -s WindowManagerService -a '-a'` prints a window table and a
 * "Focus window: <WinId>" line (see the official hidumper guide). The probe
 * turns the focused window into a small opaque token so the agent loop can
 * invalidate stale decisions when the foreground window changes. When the
 * output cannot be parsed the token falls back to 1 ("screen").
 */
export class FocusInfo {
  key: number = 1;
  label: string = 'screen';
}

function hashText(text: string): number {
  let h = 5381;
  for (let i = 0; i < text.length; i++) {
    h = ((h * 33) ^ text.charCodeAt(i)) & 0x7fffffff;
  }
  if (h === 0 || h === 1) {
    h += 2;
  }
  return h;
}

export function parseFocusDump(output: string): FocusInfo {
  const info = new FocusInfo();
  const lines = output.split('\n');
  let focusId = '';
  for (const raw of lines) {
    const line = raw.trim();
    if (line.startsWith('Focus window:')) {
      const rest = line.substring('Focus window:'.length).trim();
      const num = rest.split(/\s+/)[0];
      if (/^\d+$/.test(num)) {
        focusId = num;
      }
      break;
    }
  }
  if (focusId.length === 0) {
    return info;
  }
  for (const raw of lines) {
    const line = raw.trim();
    if (line.length === 0 || line.startsWith('-') || line.startsWith('WindowName')) {
      continue;
    }
    const tokens = line.split(/\s+/);
    if (tokens.length >= 9 && tokens[3] === focusId && /^\d+$/.test(tokens[1]) && /^\d+$/.test(tokens[2])) {
      const name = tokens[0];
      if (name === 'ScreenLockWindow') {
        info.label = 'lock';
        info.key = hashText('lock');
        return info;
      }
      info.label = name;
      info.key = hashText(`${name}:${tokens[2]}:${focusId}`);
      return info;
    }
  }
  return info;
}
