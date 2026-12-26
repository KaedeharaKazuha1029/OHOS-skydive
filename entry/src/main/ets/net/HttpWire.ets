/**
 * Pure HTTP/1.1 wire helpers and LAN gate rules for the phone-hosted service.
 *
 * Mirrors skydive-flash client/src/desktop/lan.rs:
 * - only private / loopback IPv4 peers,
 * - Host must equal the bound authority, Origin (if present) must be the
 *   same https origin,
 * - 64 KiB request body limit,
 * - Cache-Control no-store + CSP + nosniff + no-referrer on every reply.
 *
 * No HarmonyOS kit imports here so the host-side logic tests can cover it.
 */

export const LAN_PORT = 48231;
export const MAX_BODY_BYTES = 64 * 1024;
export const MAX_HEADER_BYTES = 16 * 1024;
export const SECURITY_CSP = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'";

export class HttpHead {
  method: string = '';
  target: string = '';
  version: string = '';
  headers: Map<string, string> = new Map<string, string>();
}

export class ErrorBody {
  error: string = '';

  constructor(message: string) {
    this.error = message;
  }
}

export function utf8Encode(text: string): Uint8Array {
  const out: number[] = [];
  for (let i = 0; i < text.length; i++) {
    let code = text.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        code = 0x10000 + ((code - 0xd800) << 10) + (next - 0xdc00);
        i += 1;
      }
    }
    if (code < 0x80) {
      out.push(code);
    } else if (code < 0x800) {
      out.push(0xc0 | (code >> 6));
      out.push(0x80 | (code & 0x3f));
    } else if (code < 0x10000) {
      out.push(0xe0 | (code >> 12));
      out.push(0x80 | ((code >> 6) & 0x3f));
      out.push(0x80 | (code & 0x3f));
    } else {
      out.push(0xf0 | (code >> 18));
      out.push(0x80 | ((code >> 12) & 0x3f));
      out.push(0x80 | ((code >> 6) & 0x3f));
      out.push(0x80 | (code & 0x3f));
    }
  }
  return new Uint8Array(out);
}

export function utf8Length(text: string): number {
  let length = 0;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code < 0x80) {
      length += 1;
    } else if (code < 0x800) {
      length += 2;
    } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        length += 4;
        i += 1;
      } else {
        length += 3;
      }
    } else {
      length += 3;
    }
  }
  return length;
}

/** Number of Unicode code points, matching Rust `chars().count()`. */
export function charCount(text: string): number {
  let count = 0;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        i += 1;
      }
    }
    count += 1;
  }
  return count;
}

function decodeStep(bytes: Uint8Array, start: number): number {
  // Returns the code point at `start`, or -1 when the sequence is malformed.
  const b = bytes[start];
  if (b < 0x80) {
    return b;
  }
  let needed = 0;
  let cp = 0;
  let min = 0;
  if (b >= 0xc2 && b <= 0xdf) {
    needed = 1;
    cp = b & 0x1f;
    min = 0x80;
  } else if (b >= 0xe0 && b <= 0xef) {
    needed = 2;
    cp = b & 0x0f;
    min = 0x800;
  } else if (b >= 0xf0 && b <= 0xf4) {
    needed = 3;
    cp = b & 0x07;
    min = 0x10000;
  } else {
    return -1;
  }
  if (start + needed >= bytes.length) {
    return -1;
  }
  for (let k = 1; k <= needed; k++) {
    const nb = bytes[start + k];
    if ((nb & 0xc0) !== 0x80) {
      return -1;
    }
    cp = (cp << 6) | (nb & 0x3f);
  }
  if (cp < min || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) {
    return -1;
  }
  return cp;
}

function sequenceLength(b: number): number {
  if (b < 0x80) {
    return 1;
  }
  if (b >= 0xc2 && b <= 0xdf) {
    return 2;
  }
  if (b >= 0xe0 && b <= 0xef) {
    return 3;
  }
  if (b >= 0xf0 && b <= 0xf4) {
    return 4;
  }
  return 0;
}

export function isValidUtf8(bytes: Uint8Array): boolean {
  let i = 0;
  while (i < bytes.length) {
    const length = sequenceLength(bytes[i]);
    if (length === 0) {
      return false;
    }
    if (decodeStep(bytes, i) < 0) {
      return false;
    }
    i += length;
  }
  return true;
}

export function utf8Decode(bytes: Uint8Array): string {
  let out = '';
  let i = 0;
  while (i < bytes.length) {
    const cp = decodeStep(bytes, i);
    if (cp < 0) {
      out += '\ufffd';
      i += 1;
      continue;
    }
    const length = sequenceLength(bytes[i]);
    i += length;
    if (cp <= 0xffff) {
      out += String.fromCharCode(cp);
    } else {
      const v = cp - 0x10000;
      out += String.fromCharCode(0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff));
    }
  }
  return out;
}

/** Returns the byte offset just after the CRLFCRLF head terminator, or -1. */
export function findHeaderEnd(bytes: Uint8Array): number {
  for (let i = 0; i + 3 < bytes.length; i++) {
    if (bytes[i] === 0x0d && bytes[i + 1] === 0x0a && bytes[i + 2] === 0x0d && bytes[i + 3] === 0x0a) {
      return i + 4;
    }
  }
  return -1;
}

/** Parses the request line and headers. Throws Error('bad request') when malformed. */
export function parseHttpHead(text: string): HttpHead {
  const lines = text.split('\r\n');
  if (lines.length === 0) {
    throw new Error('bad request');
  }
  const first = lines[0].split(' ');
  if (first.length !== 3 || first[0].length === 0 || first[1].length === 0 || !first[2].startsWith('HTTP/')) {
    throw new Error('bad request');
  }
  const head = new HttpHead();
  head.method = first[0];
  head.target = first[1];
  head.version = first[2];
  for (let i = 1; i < lines.length; i++) {
    const line = lines[i];
    if (line.length === 0) {
      break;
    }
    const colon = line.indexOf(':');
    if (colon <= 0) {
      throw new Error('bad request');
    }
    const key = line.substring(0, colon).trim().toLowerCase();
    const value = line.substring(colon + 1).trim();
    const existing = head.headers.get(key);
    head.headers.set(key, existing === undefined ? value : `${existing}, ${value}`);
  }
  return head;
}

export function normalizeIpv4(ip: string): string {
  let value = ip.trim();
  if (value.startsWith('::ffff:')) {
    value = value.substring(7);
  }
  return value;
}

function parseIpv4(ip: string): number[] | null {
  const parts = normalizeIpv4(ip).split('.');
  if (parts.length !== 4) {
    return null;
  }
  const out: number[] = [];
  for (const part of parts) {
    if (!/^\d{1,3}$/.test(part)) {
      return null;
    }
    const n = parseInt(part, 10);
    if (n < 0 || n > 255) {
      return null;
    }
    out.push(n);
  }
  return out;
}

/** RFC 1918 private IPv4 only (10/8, 172.16/12, 192.168/16). */
export function isPrivateIpv4(ip: string): boolean {
  const p = parseIpv4(ip);
  if (p === null) {
    return false;
  }
  if (p[0] === 10) {
    return true;
  }
  if (p[0] === 172 && p[1] >= 16 && p[1] <= 31) {
    return true;
  }
  return p[0] === 192 && p[1] === 168;
}

/** Rust `Ipv4Addr::is_private() || is_loopback()`. */
export function isPrivateOrLoopback(ip: string): boolean {
  const p = parseIpv4(ip);
  if (p === null) {
    return false;
  }
  return p[0] === 127 || isPrivateIpv4(ip);
}

export function gateAllows(head: HttpHead, remoteIp: string, authority: string): boolean {
  if (!isPrivateOrLoopback(remoteIp)) {
    return false;
  }
  const host = head.headers.get('host');
  if (host === undefined || host !== authority) {
    return false;
  }
  const origin = head.headers.get('origin');
  if (origin !== undefined && origin !== `https://${authority}`) {
    return false;
  }
  return true;
}

export function statusReason(status: number): string {
  if (status === 200) {
    return 'OK';
  }
  if (status === 400) {
    return 'Bad Request';
  }
  if (status === 403) {
    return 'Forbidden';
  }
  if (status === 404) {
    return 'Not Found';
  }
  if (status === 405) {
    return 'Method Not Allowed';
  }
  if (status === 409) {
    return 'Conflict';
  }
  if (status === 413) {
    return 'Payload Too Large';
  }
  if (status === 415) {
    return 'Unsupported Media Type';
  }
  if (status === 422) {
    return 'Unprocessable Content';
  }
  if (status === 431) {
    return 'Request Header Fields Too Large';
  }
  if (status === 503) {
    return 'Service Unavailable';
  }
  return 'Internal Server Error';
}

export function buildResponse(status: number, contentType: string, body: Uint8Array,
  extraHeaders?: string[]): Uint8Array {
  let head = `HTTP/1.1 ${status} ${statusReason(status)}\r\n`;
  head += `Content-Type: ${contentType}\r\n`;
  head += `Content-Length: ${body.length}\r\n`;
  head += 'Cache-Control: no-store\r\n';
  head += `Content-Security-Policy: ${SECURITY_CSP}\r\n`;
  head += 'Referrer-Policy: no-referrer\r\n';
  head += 'X-Content-Type-Options: nosniff\r\n';
  head += 'Connection: close\r\n';
  if (extraHeaders !== undefined) {
    for (const line of extraHeaders) {
      head += `${line}\r\n`;
    }
  }
  head += '\r\n';
  const headBytes = utf8Encode(head);
  const out = new Uint8Array(headBytes.length + body.length);
  out.set(headBytes, 0);
  out.set(body, headBytes.length);
  return out;
}

export function jsonBody(value: Object): Uint8Array {
  return utf8Encode(JSON.stringify(value));
}

export function errorResponse(status: number, message: string): Uint8Array {
  return jsonBody(new ErrorBody(message));
}

export class OkBody {
  ok: boolean = true;
}

export function okResponse(): Uint8Array {
  return jsonBody(new OkBody());
}
