/**
 * Extracts the text that Skydive "says" to the user (screen replies, labels,
 * streamed text deltas and confirmation prompts) from hosted DataChannel events.
 *
 * Only user-facing text is extracted: computer.text (typing into an app),
 * coordinates and internal command metadata are never treated as speech.
 */

interface DeltaFrameView {
  op?: string;
  field?: string;
  append?: string;
  text?: string;
}

export function isSkydiveReplyCommand(command: Record<string, Object>): boolean {
  const rawType = typeof command['type'] === 'string' ? command['type'] as string : '';
  const shortType = rawType.split('.').pop() ?? rawType;
  if (shortType === 'ink' && command['tool'] === 'text1') {
    return true;
  }
  if (shortType === 'text1') {
    return true;
  }
  return false;
}

export function cleanSpeechText(value: Object | undefined): string {
  if (typeof value !== 'string') {
    return '';
  }
  const text = (value as string).trim();
  if (text.length === 0) {
    return '';
  }
  // Strip the Freefall label hint prefix from visible replies.
  return text.startsWith('@label ') ? text.substring(7).trim() : text;
}

export function extractSpeechFromCommand(command: Record<string, Object>): string {
  const rawType = typeof command['type'] === 'string' ? command['type'] as string : '';
  const shortType = rawType.split('.').pop() ?? rawType;
  if (isSkydiveReplyCommand(command)) {
    return cleanSpeechText(command['text']);
  }
  if (shortType === 'label' || rawType === 'annotations.label') {
    return cleanSpeechText(command['text'] ?? command['label'] ?? command['title']);
  }
  if (rawType === 'computer.confirm') {
    const title = cleanSpeechText(command['title'] ?? command['message'] ?? command['text']);
    return title.length > 0 ? `请确认：${title}` : '请确认后继续';
  }
  return '';
}

/**
 * Feed one DataChannel JSON frame and return newly spoken text (delta or ready
 * command). `partialIds` tracks command_ids whose text already arrived via delta
 * so the later `ready` command is not repeated verbatim.
 */
export class SkydiveSpeechExtractor {
  private streamedIds: Set<string> = new Set<string>();
  private streamedText: Map<string, string> = new Map<string, string>();
  private seenLabels: string[] = [];

  feed(raw: string): string {
    let obj: Record<string, Object>;
    try {
      obj = JSON.parse(raw) as Record<string, Object>;
    } catch (_e) {
      return '';
    }
    const type = typeof obj['type'] === 'string' ? obj['type'] as string : '';
    if (type === 'computer.label.updated') {
      const label = cleanSpeechText(obj['title'] ?? obj['text'] ?? obj['label']);
      if (label.length === 0) {
        return '';
      }
      // Labels update continuously while typing; only surface distinct non-trivial updates.
      if (this.seenLabels.includes(label)) {
        return '';
      }
      this.seenLabels.push(label);
      if (this.seenLabels.length > 24) {
        this.seenLabels.shift();
      }
      return label;
    }
    if (type !== 'computer.commands') {
      return '';
    }
    const updates = obj['updates'] as Object[] | undefined;
    if (!Array.isArray(updates)) {
      return '';
    }
    const pieces: string[] = [];
    for (const entry of updates) {
      if (entry === null || typeof entry !== 'object') {
        continue;
      }
      const u = entry as Record<string, Object>;
      const op = typeof u['op'] === 'string' ? u['op'] as string : '';
      const id = typeof u['command_id'] === 'string' ? u['command_id'] as string : '';
      if (op === 'delta' && u['field'] === 'text' && typeof u['append'] === 'string') {
        const add = u['append'] as string;
        if (id.length > 0) {
          this.streamedIds.add(id);
          this.streamedText.set(id, (this.streamedText.get(id) ?? '') + add);
        }
        if (add.trim().length > 0) {
          pieces.push(add);
        }
      } else if (op === 'ready') {
        const cmd = u['command'] as Record<string, Object> | undefined;
        if (cmd !== undefined && cmd !== null && typeof cmd === 'object') {
          const text = extractSpeechFromCommand(cmd);
          if (id.length > 0 && this.streamedIds.has(id)) {
            const prior = (this.streamedText.get(id) ?? '').trim();
            this.streamedIds.delete(id);
            this.streamedText.delete(id);
            // If ready carries only what was already streamed, skip duplicate.
            if (text.length > 0 && text !== prior && !text.includes(prior.substring(0, Math.min(8, prior.length)))) {
              pieces.push(text);
            }
          } else if (text.length > 0) {
            pieces.push(text);
          }
        }
      }
    }
    return pieces.join('');
  }
}
