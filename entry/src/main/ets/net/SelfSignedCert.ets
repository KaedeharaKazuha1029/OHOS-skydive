/**
 * Per-start self-signed X.509 certificate for the phone LAN service,
 * generated on device with CryptoArchitectureKit (no bundled private key):
 * RSA-2048 + SHA-256 (PKCS#1 v1.5), SAN = phone LAN IP, SHA-256 fingerprint
 * shown on the phone screen exactly like the desktop panel.
 */
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { utf8Encode } from './HttpWire';

export class CertBundle {
  certPem: string = '';
  keyPem: string = '';
  fingerprint: string = '';
  certDer: Uint8Array = new Uint8Array(0);
}

function concat(parts: number[][]): number[] {
  const out: number[] = [];
  for (const part of parts) {
    for (const byte of part) {
      out.push(byte);
    }
  }
  return out;
}

function derLength(length: number): number[] {
  if (length < 0x80) {
    return [length];
  }
  if (length < 0x100) {
    return [0x81, length];
  }
  if (length < 0x10000) {
    return [0x82, (length >> 8) & 0xff, length & 0xff];
  }
  if (length < 0x1000000) {
    return [0x83, (length >> 16) & 0xff, (length >> 8) & 0xff, length & 0xff];
  }
  return [0x84, (length >>> 24) & 0xff, (length >> 16) & 0xff, (length >> 8) & 0xff, length & 0xff];
}

function tlv(tag: number, content: number[]): number[] {
  return concat([[tag], derLength(content.length), content]);
}

function seq(parts: number[][]): number[] {
  return tlv(0x30, concat(parts));
}

function set(parts: number[][]): number[] {
  return tlv(0x31, concat(parts));
}

function oid(bytes: number[]): number[] {
  return tlv(0x06, bytes);
}

function derInteger(raw: number[]): number[] {
  let start = 0;
  while (start < raw.length - 1 && raw[start] === 0) {
    start += 1;
  }
  const body = raw.slice(start);
  if (body.length === 0) {
    return tlv(0x02, [0]);
  }
  if ((body[0] & 0x80) !== 0) {
    body.unshift(0);
  }
  return tlv(0x02, body);
}

function derUtf8(text: string): number[] {
  const bytes = utf8Encode(text);
  const out: number[] = [];
  for (const b of bytes) {
    out.push(b);
  }
  return tlv(0x0c, out);
}

function derOctetString(content: number[]): number[] {
  return tlv(0x04, content);
}

function derBitString(content: number[], unusedBits: number): number[] {
  const body: number[] = [unusedBits];
  for (const b of content) {
    body.push(b);
  }
  return tlv(0x03, body);
}

function derBoolean(value: boolean): number[] {
  return tlv(0x01, [value ? 0xff : 0x00]);
}

function asciiBytes(text: string): number[] {
  const out: number[] = [];
  for (let i = 0; i < text.length; i++) {
    out.push(text.charCodeAt(i) & 0x7f);
  }
  return out;
}

function pad2(value: number): string {
  return value < 10 ? `0${value}` : `${value}`;
}

function utcTime(ms: number): number[] {
  const d = new Date(ms);
  const text = `${pad2(d.getUTCFullYear() % 100)}${pad2(d.getUTCMonth() + 1)}${pad2(d.getUTCDate())}` +
    `${pad2(d.getUTCHours())}${pad2(d.getUTCMinutes())}${pad2(d.getUTCSeconds())}Z`;
  return tlv(0x17, asciiBytes(text));
}

function ipv4Bytes(ip: string): number[] {
  const parts = ip.split('.');
  if (parts.length !== 4) {
    throw new Error(`无效的 IPv4 地址：${ip}`);
  }
  const out: number[] = [];
  for (const part of parts) {
    const n = parseInt(part, 10);
    if (!(n >= 0 && n <= 255)) {
      throw new Error(`无效的 IPv4 地址：${ip}`);
    }
    out.push(n);
  }
  return out;
}

function derFromBytes(bytes: Uint8Array): number[] {
  const out: number[] = [];
  for (const b of bytes) {
    out.push(b);
  }
  return out;
}

function pemWrap(label: string, der: Uint8Array): string {
  const helper = new util.Base64Helper();
  const b64 = helper.encodeToStringSync(der).replace(/\s+/g, '');
  let out = `-----BEGIN ${label}-----\n`;
  for (let i = 0; i < b64.length; i += 64) {
    out += `${b64.substring(i, i + 64)}\n`;
  }
  out += `-----END ${label}-----\n`;
  return out;
}

function dataBlob(bytes: Uint8Array): cryptoFramework.DataBlob {
  const blob: cryptoFramework.DataBlob = { data: bytes };
  return blob;
}

async function generateRsaKeyPair(): Promise<cryptoFramework.KeyPair> {
  const names: string[] = ['RSA2048', 'RSA2048|PRIMES_2'];
  let lastError: Error | null = null;
  for (const name of names) {
    try {
      const generator = cryptoFramework.createAsyKeyGenerator(name);
      return await generator.generateKeyPair();
    } catch (e) {
      lastError = e as Error;
    }
  }
  throw new Error(`生成 RSA2048 密钥失败：${lastError !== null ? lastError.message : '未知错误'}`);
}

function publicKeyDer(key: cryptoFramework.PubKey): Uint8Array {
  try {
    return key.getEncodedDer('X509').data;
  } catch (e) {
    return key.getEncoded().data;
  }
}

function privateKeyPem(key: cryptoFramework.PriKey): string {
  let pem = '';
  try {
    pem = key.getEncodedPem('PKCS8');
  } catch (e) {
    pem = pemWrap('PRIVATE KEY', key.getEncoded().data);
  }
  if (pem.length > 0 && !pem.endsWith('\n')) {
    pem += '\n';
  }
  return pem;
}

async function sha256Fingerprint(der: Uint8Array): Promise<string> {
  const md = cryptoFramework.createMd('SHA256');
  await md.update(dataBlob(der));
  const digest = await md.digest();
  let out = '';
  for (let i = 0; i < digest.data.length; i++) {
    let hex = digest.data[i].toString(16).toUpperCase();
    if (hex.length < 2) {
      hex = `0${hex}`;
    }
    out += i > 0 ? `:${hex}` : hex;
  }
  return out;
}

export class SelfSignedCert {
  static async generate(ip: string): Promise<CertBundle> {
    const pair = await generateRsaKeyPair();
    const now = Date.now();
    const serial: number[] = [];
    for (let i = 0; i < 8; i++) {
      serial.push(Math.floor(Math.random() * 256));
    }
    serial[0] = (serial[0] & 0x7f) | 0x40;

    // AlgorithmIdentifier: sha256WithRSAEncryption (1.2.840.113549.1.1.11) + NULL
    const sha256Rsa = seq([
      oid([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b]),
      [0x05, 0x00]
    ]);
    // Name: CN=Skydive OHOS
    const commonName = seq([oid([0x55, 0x04, 0x03]), derUtf8('Skydive OHOS')]);
    const name = seq([set([commonName])]);
    const validity = seq([utcTime(now - 24 * 3600 * 1000), utcTime(now + 365 * 24 * 3600 * 1000)]);
    const spki = derFromBytes(publicKeyDer(pair.pubKey));

    // Extensions: basicConstraints CA:TRUE, keyUsage digitalSignature+keyEncipherment,
    // extKeyUsage serverAuth, subjectAltName IP + DNS:localhost.
    const extBasic = seq([
      oid([0x55, 0x1d, 0x13]),
      derBoolean(true),
      derOctetString(seq([derBoolean(true)]))
    ]);
    const extKeyUsage = seq([
      oid([0x55, 0x1d, 0x0f]),
      derBoolean(true),
      derOctetString(derBitString([0xa0], 5))
    ]);
    const extEku = seq([
      oid([0x55, 0x1d, 0x25]),
      derOctetString(seq([oid([0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01])]))
    ]);
    const sanIp = tlv(0x87, ipv4Bytes(ip));
    const sanDns = tlv(0x82, asciiBytes('localhost'));
    const extSan = seq([
      oid([0x55, 0x1d, 0x11]),
      derOctetString(seq([sanIp, sanDns]))
    ]);
    const extensions = tlv(0xa3, seq([extBasic, extKeyUsage, extEku, extSan]));

    const tbs = seq([
      tlv(0xa0, derInteger([2])),
      derInteger(serial),
      sha256Rsa,
      name,
      validity,
      name,
      spki,
      extensions
    ]);
    const tbsBytes = new Uint8Array(tbs);

    let signer = cryptoFramework.createSign('RSA2048|PKCS1|SHA256');
    await signer.init(pair.priKey);
    const signature = await signer.sign(dataBlob(tbsBytes));
    const certDer = new Uint8Array(seq([tbs, sha256Rsa, derBitString(derFromBytes(signature.data), 0)]));

    const bundle = new CertBundle();
    bundle.certDer = certDer;
    bundle.certPem = pemWrap('CERTIFICATE', certDer);
    bundle.keyPem = privateKeyPem(pair.priKey);
    bundle.fingerprint = await sha256Fingerprint(certDer);
    return bundle;
  }
}
