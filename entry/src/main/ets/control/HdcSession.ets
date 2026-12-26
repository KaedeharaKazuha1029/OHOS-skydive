/**
 * HDC session managed entirely on the phone.
 *
 * The native module `libskydive_hdc.so` embeds the official OpenHarmony HDC
 * host (developtools_hdc) and exposes a loopback control port to this file.
 * `connect()` registers the phone's own wireless-debugging endpoint (the
 * IP:port shown in Developer options) with the embedded host via `hdc tconn`.
 * All later shell / file commands run inside the app process: no computer.
 */
import hdc from 'libskydive_hdc.so';
import { connection } from '@kit.NetworkKit';
import { parseEndpoint } from './HdcText';

export class HdcResult {
  code: number = 0;
  output: string = '';

  constructor(code: number, output: string) {
    this.code = code;
    this.output = output;
  }
}

export class HdcSession {
  static readonly DEFAULT_PORT: number = 18710;
  private endpoint: string = '';
  private connected: boolean = false;
  private serverPort: number = HdcSession.DEFAULT_PORT;
  private filesDir: string = '';
  private queue: Promise<void> = Promise.resolve();

  init(filesDir: string, port: number): void {
    this.filesDir = filesDir;
    this.serverPort = port > 0 ? port : HdcSession.DEFAULT_PORT;
    const rc = hdc.start(filesDir, this.serverPort);
    if (rc !== 0) {
      throw new Error(`内嵌 HDC 宿主启动失败（${rc}）`);
    }
  }

  isReady(): boolean {
    return hdc.ready();
  }

  /**
   * Best-effort detection of this phone's wireless-debugging port by reading
   * wildcard LISTEN sockets from /proc/net/tcp(6). Returns '' when the kernel
   * view is unreadable (then the user fills the port manually).
   */
  detectWirelessPort(): string {
    try {
      const raw = hdc.wirelessPort();
      return raw !== undefined && raw !== null ? raw : '';
    } catch (e) {
      return '';
    }
  }

  isConnected(): boolean {
    return this.connected;
  }

  getEndpoint(): string {
    return this.endpoint;
  }

  /** Runs one hdc CLI command through the embedded host. Serialized. */
  rawExec(connectKey: string, command: string, timeoutMs: number = 15000): Promise<HdcResult> {
    const previous = this.queue;
    let release: () => void = () => {};
    this.queue = new Promise<void>((resolve: () => void) => {
      release = resolve;
    });
    return previous.then(async (): Promise<HdcResult> => {
      try {
        return await this.invoke(connectKey, command, timeoutMs);
      } finally {
        release();
      }
    });
  }

  private invoke(connectKey: string, command: string, timeoutMs: number): Promise<HdcResult> {
    return new Promise<HdcResult>((resolve: (r: HdcResult) => void, reject: (e: Error) => void) => {
      let settled = false;
      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          reject(new Error(`HDC 命令超时（${timeoutMs} ms）`));
        }
      }, timeoutMs);
      try {
        hdc.exec(connectKey, command, (code: number, output: string) => {
          if (settled) {
            return;
          }
          settled = true;
          clearTimeout(timer);
          resolve(new HdcResult(code, output));
        });
      } catch (e) {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          reject(new Error(`HDC 调用异常：${(e as Error).message}`));
        }
      }
    });
  }

  /**
   * Returns this device's own non-loopback IPv4 address (prefers Wi-Fi/WLAN
   * interfaces) so the user only has to fill in the wireless-debugging port.
   */
  async getLocalIpv4(): Promise<string> {
    let fallback = '';
    try {
      const nets = await connection.getAllNets();
      for (const net of nets) {
        try {
          const props = await connection.getConnectionProperties(net);
          const iface = props.interfaceName.toLowerCase();
          for (const link of props.linkAddresses) {
            const addr = link.address.address;
            if (!/^\d+\.\d+\.\d+\.\d+$/.test(addr) || addr === '127.0.0.1' || addr.startsWith('169.254.')) {
              continue;
            }
            if (iface.includes('wlan') || iface.includes('wifi')) {
              return addr;
            }
            if (fallback.length === 0) {
              fallback = addr;
            }
          }
        } catch (e) {
          // skip nets without readable properties
        }
      }
    } catch (e) {
      return '';
    }
    return fallback;
  }

  /** Checks that endpoint.host is one of this device's own IPv4 addresses. */
  async isLocalAddress(host: string): Promise<boolean> {
    if (host === '127.0.0.1') {
      return true;
    }
    try {
      const nets = await connection.getAllNets();
      for (const net of nets) {
        try {
          const props = await connection.getConnectionProperties(net);
          for (const link of props.linkAddresses) {
            const addr = link.address.address;
            if (addr === host) {
              return true;
            }
          }
        } catch (e) {
          // skip nets without readable properties
        }
      }
    } catch (e) {
      return false;
    }
    return false;
  }

  /**
   * Registers the phone's own wireless-debugging endpoint with the embedded
   * host. The first connection triggers the HarmonyOS "trust this device"
   * dialog; the user accepts it on the phone.
   */
  async connect(endpoint: string): Promise<void> {
    const parts = parseEndpoint(endpoint);
    if (!parts.valid) {
      throw new Error(parts.error);
    }
    const local = await this.isLocalAddress(parts.host);
    if (!local) {
      throw new Error('安全限制：只允许连接本机无线调试地址（请填写本机开发者选项中的 IP:端口）');
    }
    const address = `${parts.host}:${parts.port}`;
    // First connection waits for the user to accept the system trust dialog.
    const r = await this.rawExec('', `tconn ${address}`, 60000);
    const out = r.output;
    const ok = out.includes('Connect OK') || out.includes('Target is connected');
    if (!ok) {
      throw new Error(`HDC 连接失败：${this.firstLine(out)}`);
    }
    this.endpoint = address;
    this.connected = true;
  }

  /** Removes a previously registered endpoint (best effort). */
  async disconnect(): Promise<void> {
    if (this.endpoint.length > 0) {
      try {
        await this.rawExec('', `tconn ${this.endpoint} -remove`, 5000);
      } catch (e) {
        // ignore
      }
    }
    this.connected = false;
    this.endpoint = '';
  }

  /** Executes a command on the device shell via `hdc -t <endpoint> shell`. */
  async shell(remoteCommand: string, timeoutMs: number = 15000): Promise<HdcResult> {
    if (!this.connected || this.endpoint.length === 0) {
      throw new Error('HDC 尚未连接，请先填写本机无线调试地址并连接');
    }
    // Server-side `shell` passes everything after "shell " verbatim to the
    // device sh -c; do not wrap it in extra quotes here.
    return this.rawExec(this.endpoint, `shell ${remoteCommand}`, timeoutMs);
  }

  /** Pulls a remote file into the app sandbox. */
  async fileRecv(remotePath: string, localPath: string, timeoutMs: number = 20000): Promise<HdcResult> {
    if (!this.connected || this.endpoint.length === 0) {
      throw new Error('HDC 尚未连接');
    }
    return this.rawExec(this.endpoint, `file recv ${remotePath} ${localPath}`, timeoutMs);
  }

  /** Sends a local sandbox file to the device. */
  async fileSend(localPath: string, remotePath: string, timeoutMs: number = 20000): Promise<HdcResult> {
    if (!this.connected || this.endpoint.length === 0) {
      throw new Error('HDC 尚未连接');
    }
    return this.rawExec(this.endpoint, `file send ${localPath} ${remotePath}`, timeoutMs);
  }

  async listTargets(): Promise<string> {
    const r = await this.rawExec('', 'list targets -v', 8000);
    return r.output;
  }

  firstLine(text: string): string {
    const lines = text.split('\n');
    for (const raw of lines) {
      const line = raw.trim();
      if (line.length > 0 && !line.startsWith('[') && !line.includes('Connect server failed')) {
        return line.length > 160 ? line.substring(0, 160) : line;
      }
    }
    const first = lines.length > 0 ? lines[0].trim() : '';
    return first.length > 0 ? first.substring(0, 160) : '无输出';
  }
}
