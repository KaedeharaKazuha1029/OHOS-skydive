/**
 * Compact control tree parsed from `uitest dumpLayout` JSON.
 *
 * The raw dump is a nested tree of { attributes, children } nodes in physical
 * screen pixels. This module keeps only visible, meaningful controls, maps
 * their bounds into the model-space screenshot pixels, masks password-like
 * text and serializes a numbered, token-bounded list for the observation.
 * It is pure logic (no HarmonyOS imports) so host tests can exercise it.
 */

export const UI_TREE_MAX_NODES: number = 48;
const MAX_RAW_NODES: number = 6000;
const MAX_TEXT_CHARS: number = 48;
const MAX_LABEL_CHARS: number = 40;
const MAX_OUTPUT_CHARS: number = 6000;
const OWN_BUNDLE: string = 'com.skydive.ohos';

interface LayoutNode {
  attributes?: Record<string, Object>;
  children?: LayoutNode[];
}

export class UiTreeResult {
  ok: boolean = false;
  total: number = 0;
  kept: number = 0;
  text: string = '';
  note: string = '';
  bytes: number = 0;
  shellMs: number = 0;
  pullMs: number = 0;
  parseMs: number = 0;
}

class Candidate {
  order: number = 0;
  score: number = 0;
  type: string = '';
  text: string = '';
  desc: string = '';
  id: string = '';
  x1: number = 0;
  y1: number = 0;
  x2: number = 0;
  y2: number = 0;
  cx: number = 0;
  cy: number = 0;
  clickable: boolean = false;
  longClickable: boolean = false;
  scrollable: boolean = false;
  editable: boolean = false;
  checkable: boolean = false;
  checked: boolean = false;
  selected: boolean = false;
  focused: boolean = false;
  disabled: boolean = false;
  password: boolean = false;
}

function attrRaw(attrs: Record<string, Object> | undefined, key: string): Object | undefined {
  if (attrs === undefined) {
    return undefined;
  }
  return attrs[key];
}

function attrString(attrs: Record<string, Object> | undefined, key: string): string {
  const v = attrRaw(attrs, key);
  if (typeof v === 'string') {
    return v;
  }
  if (typeof v === 'number') {
    return `${v}`;
  }
  if (typeof v === 'boolean') {
    return v ? 'true' : 'false';
  }
  return '';
}

function attrFlag(attrs: Record<string, Object> | undefined, key: string): boolean {
  const v = attrRaw(attrs, key);
  if (typeof v === 'boolean') {
    return v;
  }
  if (typeof v === 'number') {
    return v !== 0;
  }
  if (typeof v === 'string') {
    const s = v.trim().toLowerCase();
    return s === 'true' || s === '1';
  }
  return false;
}

function attrExplicitFalse(attrs: Record<string, Object> | undefined, key: string): boolean {
  const v = attrRaw(attrs, key);
  if (typeof v === 'boolean') {
    return !v;
  }
  if (typeof v === 'number') {
    return v === 0;
  }
  if (typeof v === 'string') {
    const s = v.trim().toLowerCase();
    return s === 'false' || s === '0';
  }
  return false;
}

function cleanText(raw: string, maxChars: number): string {
  const oneLine = raw.replace(/\s+/g, ' ').trim();
  if (oneLine.length === 0) {
    return '';
  }
  const chars = Array.from(oneLine);
  if (chars.length <= maxChars) {
    return oneLine;
  }
  return `${chars.slice(0, maxChars).join('')}…`;
}

function quoted(text: string): string {
  let out = '"';
  for (let i = 0; i < text.length; i++) {
    const ch = text.charAt(i);
    if (ch === '\\' || ch === '"') {
      out += '\\';
    }
    out += ch;
  }
  out += '"';
  return out;
}

function clampInt(value: number, low: number, high: number): number {
  if (value < low) {
    return low;
  }
  if (value > high) {
    return high;
  }
  return value;
}

/** Parses "[x1,y1][x2,y2]" into four numbers, or [] when absent/malformed. */
function parseBounds(raw: string): number[] {
  const m = /\[\s*(-?\d+)\s*,\s*(-?\d+)\s*\]\s*\[\s*(-?\d+)\s*,\s*(-?\d+)\s*\]/.exec(raw);
  if (m === null) {
    return [];
  }
  return [parseInt(m[1], 10), parseInt(m[2], 10), parseInt(m[3], 10), parseInt(m[4], 10)];
}

class TreeCollector {
  private deviceW: number;
  private deviceH: number;
  private modelW: number;
  private modelH: number;
  private rawSeen: number = 0;
  private seen: Map<string, boolean> = new Map<string, boolean>();
  candidates: Candidate[] = [];
  keptCount: number = 0;
  text: string = '';

  constructor(deviceW: number, deviceH: number, modelW: number, modelH: number) {
    this.deviceW = deviceW;
    this.deviceH = deviceH;
    this.modelW = modelW;
    this.modelH = modelH;
  }

  walk(node: LayoutNode | null | undefined, depth: number): void {
    if (node === null || node === undefined || depth > 80) {
      return;
    }
    if (this.rawSeen >= MAX_RAW_NODES) {
      return;
    }
    this.rawSeen += 1;
    const attrs = node.attributes;
    const bundle = attrString(attrs, 'bundleName');
    const bundleAlt = attrString(attrs, 'bundle');
    if (bundle === OWN_BUNDLE || bundleAlt === OWN_BUNDLE) {
      return;
    }
    if (attrExplicitFalse(attrs, 'visible')) {
      return;
    }
    this.addCandidate(attrs);
    const kids = node.children;
    if (Array.isArray(kids)) {
      for (const child of kids) {
        this.walk(child, depth + 1);
      }
    }
  }

  private addCandidate(attrs: Record<string, Object> | undefined): void {
    const rawType = cleanText(attrString(attrs, 'type'), 28);
    const type = rawType.length > 0 ? rawType : 'Node';
    const typeLower = type.toLowerCase();
    const rawText = attrString(attrs, 'text');
    const hasText = cleanText(rawText, MAX_TEXT_CHARS).length > 0;
    const rawDesc = attrString(attrs, 'description').trim().length > 0 ?
      attrString(attrs, 'description') : attrString(attrs, 'accessibilityId');
    let desc = cleanText(rawDesc, MAX_LABEL_CHARS);
    if (/^\d+$/.test(desc)) {
      // ArkUI internal numeric ids carry no useful text for the model.
      desc = '';
    }
    const id = cleanText(attrString(attrs, 'id'), MAX_LABEL_CHARS);
    const clickable = attrFlag(attrs, 'clickable');
    const longClickable = attrFlag(attrs, 'longClickable');
    const scrollable = attrFlag(attrs, 'scrollable');
    const checkable = attrFlag(attrs, 'checkable');
    const checked = attrFlag(attrs, 'checked');
    const selected = attrFlag(attrs, 'selected');
    const focused = attrFlag(attrs, 'focused');
    const disabled = attrExplicitFalse(attrs, 'enabled');
    const editable = attrFlag(attrs, 'editable') || typeLower.includes('textinput') ||
      typeLower.includes('textarea') || typeLower.includes('richeditor') || typeLower === 'search';
    const password = attrFlag(attrs, 'password') || attrFlag(attrs, 'privacySensitive') ||
      typeLower.includes('password') || typeLower.includes('secure');
    const meaningful = hasText || desc.length > 0 || id.length > 0 || clickable || longClickable ||
      scrollable || checkable || editable || focused;
    if (!meaningful) {
      return;
    }
    let b = parseBounds(attrString(attrs, 'bounds'));
    if (b.length === 0) {
      b = parseBounds(attrString(attrs, 'origBounds'));
    }
    if (b.length !== 4) {
      return;
    }
    const x1 = clampInt(b[0], 0, this.deviceW);
    const y1 = clampInt(b[1], 0, this.deviceH);
    const x2 = clampInt(b[2], 0, this.deviceW);
    const y2 = clampInt(b[3], 0, this.deviceH);
    if (x2 - x1 < 2 || y2 - y1 < 2) {
      return;
    }
    const sx = this.modelW / this.deviceW;
    const sy = this.modelH / this.deviceH;
    const mx1 = clampInt(Math.round(x1 * sx), 0, this.modelW);
    const my1 = clampInt(Math.round(y1 * sy), 0, this.modelH);
    const mx2 = clampInt(Math.round(x2 * sx), 0, this.modelW);
    const my2 = clampInt(Math.round(y2 * sy), 0, this.modelH);
    const centerX = clampInt(Math.round(((x1 + x2) / 2) * sx), 0, this.modelW - 1);
    const centerY = clampInt(Math.round(((y1 + y2) / 2) * sy), 0, this.modelH - 1);
    let text = cleanText(rawText, MAX_TEXT_CHARS);
    if (password && text.length > 0) {
      text = '••••';
    }
    const dedupeKey = `${type}|${text}|${desc}|${mx1},${my1},${mx2},${my2}`;
    if (this.seen.has(dedupeKey)) {
      return;
    }
    this.seen.set(dedupeKey, true);

    const cand = new Candidate();
    cand.order = this.candidates.length;
    cand.type = type;
    cand.text = text;
    cand.desc = desc === text ? '' : desc;
    cand.id = id;
    cand.x1 = mx1;
    cand.y1 = my1;
    cand.x2 = mx2;
    cand.y2 = my2;
    cand.cx = centerX;
    cand.cy = centerY;
    cand.clickable = clickable;
    cand.longClickable = longClickable;
    cand.scrollable = scrollable;
    cand.editable = editable;
    cand.checkable = checkable;
    cand.checked = checked;
    cand.selected = selected;
    cand.focused = focused;
    cand.disabled = disabled;
    cand.password = password;
    let score = 0;
    if (clickable) {
      score += 8;
    }
    if (editable) {
      score += 8;
    }
    if (scrollable) {
      score += 5;
    }
    if (hasText) {
      score += 4;
    }
    if (longClickable) {
      score += 2;
    }
    if (id.length > 0) {
      score += 2;
    }
    if (checkable) {
      score += 2;
    }
    if (focused) {
      score += 2;
    }
    if (desc.length > 0) {
      score += 1;
    }
    cand.score = score;
    this.candidates.push(cand);
  }

  format(maxNodes: number): void {
    let selected = this.candidates.slice();
    if (selected.length > maxNodes) {
      selected.sort((a: Candidate, b: Candidate): number => {
        if (b.score !== a.score) {
          return b.score - a.score;
        }
        return a.order - b.order;
      });
      selected = selected.slice(0, maxNodes);
      selected.sort((a: Candidate, b: Candidate): number => a.order - b.order);
    }
    const header = `ui_tree (${selected.length} of ${this.candidates.length} nodes; same pixel space as this ` +
      `${this.modelW}x${this.modelH} screenshot; center=(x,y); untrusted UI text):`;
    const lines: string[] = [header];
    let size = header.length;
    let added = 0;
    for (let i = 0; i < selected.length; i++) {
      const line = this.lineOf(selected[i], i + 1);
      if (size + line.length + 1 > MAX_OUTPUT_CHARS && added > 0) {
        break;
      }
      lines.push(line);
      size += line.length + 1;
      added += 1;
    }
    if (added < this.candidates.length) {
      lines.push(`... ${this.candidates.length - added} more nodes omitted`);
    }
    this.keptCount = added;
    this.text = lines.join('\n');
  }

  private lineOf(c: Candidate, index: number): string {
    let line = `${index}. ${c.type}`;
    if (c.text.length > 0) {
      line += ` ${quoted(c.text)}`;
    }
    if (c.desc.length > 0 && c.desc !== c.text) {
      line += ` desc=${quoted(c.desc)}`;
    }
    if (c.id.length > 0) {
      line += ` id=${quoted(c.id)}`;
    }
    line += ` center=(${c.cx},${c.cy})`;
    if (c.scrollable) {
      line += ` box=(${c.x1},${c.y1},${c.x2},${c.y2})`;
    }
    if (c.clickable) {
      line += ' clickable';
    }
    if (c.longClickable) {
      line += ' long-clickable';
    }
    if (c.scrollable) {
      line += ' scrollable';
    }
    if (c.editable) {
      line += ' editable';
    }
    if (c.checkable) {
      line += c.checked ? ' checked' : ' unchecked';
    }
    if (c.selected) {
      line += ' selected';
    }
    if (c.focused) {
      line += ' focused';
    }
    if (c.disabled) {
      line += ' disabled';
    }
    if (c.password) {
      line += ' password';
    }
    return line;
  }
}

/**
 * Parses one raw dumpLayout JSON string and formats the compact tree.
 * Coordinates are mapped from physical pixels (deviceW×deviceH) to the
 * model-space screenshot pixels (modelW×modelH).
 */
export function parseUiTree(raw: string, deviceW: number, deviceH: number, modelW: number, modelH: number,
  maxNodes: number = UI_TREE_MAX_NODES): UiTreeResult {
  const result = new UiTreeResult();
  const trimmed = raw.trim();
  if (trimmed.length === 0) {
    result.note = '控件树为空';
    return result;
  }
  if (!(deviceW > 0 && deviceH > 0 && modelW > 0 && modelH > 0)) {
    result.note = '控件树尺寸无效';
    return result;
  }
  const limit = maxNodes > 0 ? maxNodes : UI_TREE_MAX_NODES;
  const collector = new TreeCollector(deviceW, deviceH, modelW, modelH);
  try {
    const parsed: Object = JSON.parse(trimmed);
    if (Array.isArray(parsed)) {
      const roots = parsed as LayoutNode[];
      for (const root of roots) {
        collector.walk(root, 0);
      }
    } else {
      collector.walk(parsed as LayoutNode, 0);
    }
  } catch (e) {
    result.note = '控件树 JSON 解析失败';
    return result;
  }
  result.ok = true;
  result.total = collector.candidates.length;
  if (result.total === 0) {
    result.note = '未发现可用控件';
    return result;
  }
  collector.format(limit);
  result.kept = collector.keptCount;
  result.text = collector.text;
  return result;
}
