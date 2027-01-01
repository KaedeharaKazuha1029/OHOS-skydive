/**
 * Formatting helpers for the web tools (DeepSeek Search/Fetch API).
 * Pure logic (no HarmonyOS imports) so host tests can exercise it.
 */

export class WebToolOutcome {
  ok: boolean = false;
  text: string = '';
}

interface SearchItemRaw {
  title?: string;
  url?: string;
  snippet?: string;
  summary?: string;
}

interface SearchRaw {
  results?: SearchItemRaw[];
}

interface FetchRaw {
  title?: string;
  content?: string;
}

interface WebResultItem {
  title: string;
  url: string;
  snippet: string;
  summary: string;
}

interface SearchOut {
  tool: string;
  query: string;
  results: WebResultItem[];
  note?: string;
}

interface FetchOut {
  tool: string;
  url: string;
  title: string;
  content: string;
  truncated?: boolean;
}

interface WebErrorOut {
  tool: string;
  target: string;
  error: string;
}

function clip(text: string, maxChars: number): string {
  const oneLine = text.replace(/\s+/g, ' ').trim();
  const chars = Array.from(oneLine);
  if (chars.length <= maxChars) {
    return oneLine;
  }
  return `${chars.slice(0, maxChars).join('')}…`;
}

export function webError(tool: string, target: string, detail: string): WebToolOutcome {
  const out = new WebToolOutcome();
  const payload: WebErrorOut = { tool: tool, target: target, error: detail };
  out.text = JSON.stringify(payload);
  out.ok = false;
  return out;
}

/** Formats a DeepSeek Search API response into a compact JSON observation. */
export function formatWebSearch(query: string, rawJson: string): WebToolOutcome {
  const out = new WebToolOutcome();
  let parsed: SearchRaw;
  try {
    parsed = JSON.parse(rawJson) as SearchRaw;
  } catch (e) {
    return webError('web_search', query, '搜索响应不是有效 JSON');
  }
  const rawItems: SearchItemRaw[] = parsed.results !== undefined && Array.isArray(parsed.results) ?
    parsed.results : [];
  const items: WebResultItem[] = [];
  let used = 0;
  for (let i = 0; i < rawItems.length && items.length < 5; i++) {
    const r = rawItems[i];
    if (r === null || r === undefined) {
      continue;
    }
    const title = clip(typeof r.title === 'string' ? r.title : '', 160);
    const url = clip(typeof r.url === 'string' ? r.url : '', 300);
    if (title.length === 0 && url.length === 0) {
      continue;
    }
    const item: WebResultItem = {
      title: title,
      url: url,
      snippet: clip(typeof r.snippet === 'string' ? r.snippet : '', 260),
      summary: clip(typeof r.summary === 'string' ? r.summary : '', 500)
    };
    const line = JSON.stringify(item);
    if (used + line.length > 4200 && items.length > 0) {
      break;
    }
    used += line.length;
    items.push(item);
  }
  const payload: SearchOut = { tool: 'web_search', query: query, results: items };
  if (items.length === 0) {
    payload.note = '没有找到结果';
  }
  out.text = JSON.stringify(payload);
  out.ok = items.length > 0;
  return out;
}

/** Formats a DeepSeek Fetch API response into a bounded Markdown observation. */
export function formatWebFetch(url: string, rawJson: string): WebToolOutcome {
  let parsed: FetchRaw;
  try {
    parsed = JSON.parse(rawJson) as FetchRaw;
  } catch (e) {
    return webError('web_fetch', url, '网页响应不是有效 JSON');
  }
  const title = clip(typeof parsed.title === 'string' ? parsed.title : '', 200);
  const raw = typeof parsed.content === 'string' ? parsed.content.trim() : '';
  if (raw.length === 0) {
    return webError('web_fetch', url, '网页没有可提取的正文');
  }
  const chars = Array.from(raw);
  const truncated = chars.length > 5000;
  const content = truncated ? `${chars.slice(0, 5000).join('')}\n…（已截断）` : chars.join('');
  const payload: FetchOut = { tool: 'web_fetch', url: url, title: title, content: content };
  if (truncated) {
    payload.truncated = true;
  }
  const out = new WebToolOutcome();
  out.text = JSON.stringify(payload);
  out.ok = true;
  return out;
}
