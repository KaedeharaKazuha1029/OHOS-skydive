/**
 * Pure text helpers for the HDC control layer (endpoint validation and
 * device-shell quoting). Kept free of HarmonyOS kit imports so the same code
 * runs in host-side logic tests.
 */
export class EndpointParts {
  host: string = '';
  port: number = 0;
  valid: boolean = false;
  error: string = '';
}

export function parseEndpoint(endpoint: string): EndpointParts {
  const parts = new EndpointParts();
  const text = endpoint.trim();
  const idx = text.lastIndexOf(':');
  if (idx <= 0 || idx === text.length - 1) {
    parts.error = '无线调试地址格式应为 IP:端口（例如 192.168.1.20:41049）';
    return parts;
  }
  const host = text.substring(0, idx).trim();
  const portText = text.substring(idx + 1).trim();
  const port = Number.parseInt(portText, 10);
  if (!/^\d+$/.test(portText) || Number.isNaN(port) || port <= 0 || port > 65535) {
    parts.error = '无线调试端口无效';
    return parts;
  }
  const octets = host.split('.');
  if (octets.length !== 4) {
    parts.error = '请填写本机 IPv4 无线调试地址，例如 192.168.1.20:41049';
    return parts;
  }
  for (const o of octets) {
    if (!/^\d+$/.test(o)) {
      parts.error = 'IP 地址格式不正确';
      return parts;
    }
    const n = Number.parseInt(o, 10);
    if (n < 0 || n > 255) {
      parts.error = 'IP 地址格式不正确';
      return parts;
    }
  }
  parts.host = host;
  parts.port = port;
  parts.valid = true;
  return parts;
}

/** POSIX single-quote escaping for an argument executed by the device sh. */
export function shQuote(text: string): string {
  return `'${text.replace(/'/g, "'\\''")}'`;
}

/** Wraps a device command so `hdc shell "<cmd>"` passes it through one token. */
export function shellArgument(command: string): string {
  const escaped = command.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\$/g, '\\$').replace(/`/g, '\\`');
  return `"${escaped}"`;
}

/**
 * Decodes standard Base64 text, ignoring line breaks and spaces produced by
 * the device `base64` tool. Throws on any non-Base64 character.
 */
export function decodeBase64(text: string): Uint8Array {
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  const table: Int16Array = new Int16Array(128);
  for (let i = 0; i < table.length; i++) {
    table[i] = -1;
  }
  for (let i = 0; i < alphabet.length; i++) {
    table[alphabet.charCodeAt(i)] = i;
  }
  let symbols = 0;
  let padding = 0;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (c === 0x20 || c === 0x09 || c === 0x0a || c === 0x0d) {
      continue;
    }
    if (c === 0x3d) {
      padding++;
      continue;
    }
    if (padding > 0) {
      throw new Error('base64 填充位置错误');
    }
    if (c >= 128 || table[c] < 0) {
      throw new Error('base64 输出包含无效字符');
    }
    symbols++;
  }
  if (padding > 2 || (symbols + padding) % 4 !== 0) {
    throw new Error('base64 长度无效');
  }
  const out = new Uint8Array(Math.floor(symbols * 6 / 8));
  let acc = 0;
  let bits = 0;
  let outIndex = 0;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (c === 0x3d || c === 0x20 || c === 0x09 || c === 0x0a || c === 0x0d) {
      continue;
    }
    const value = c < 128 ? table[c] : -1;
    if (value < 0) {
      throw new Error('base64 输出包含无效字符');
    }
    acc = (acc << 6) | value;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out[outIndex] = (acc >>> bits) & 0xff;
      outIndex++;
      if (bits > 0) {
        acc &= (1 << bits) - 1;
      } else {
        acc = 0;
      }
    }
  }
  return out;
}
