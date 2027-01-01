/**
 * HarmonyOS device control layer. Every observation and input is produced by
 * running commands on the phone itself through the embedded HDC host:
 *
 *   capture : snapshot_display (JPEG) + hdc file recv; falls back to
 *             uitest screenCap (PNG) when snapshot_display is unavailable
 *   input   : uitest uiInput (primary / auto) and uinput (secondary / selectable)
 *   focus   : hidumper -s WindowManagerService -a '-a' (best effort)
 *
 * The device layer never decides what to do; it only maps validated Cmd
 * objects (model-space coordinates) to physical pixels and returns receipts.
 */
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { setClipboardText } from './Clipboard';
import { parseFocusDump } from './Focus';
import { decodeBase64 } from './HdcText';
import { HdcResult, HdcSession } from './HdcSession';
import * as Uitest from './Uitest';
import * as Uinput from './Uinput';
import { CapturedImage, decodeScreenshot } from './ImageTools';
import { parseUiTree, UI_TREE_MAX_NODES, UiTreeResult } from './UiTree';
import { Cmd, InputChannel, ParseReceipt, Receipt } from '../model/Types';
import { Picture } from '../agent/Fence';
import { RgbImage } from '../agent/Image';
import { KEYCODE_BACK, KEYCODE_HOME, KEYCODE_POWER, resolveKey } from '../agent/Keys';

export class Capabilities {
  hdcReady: boolean = false;
  uitestVersion: string = '';
  uitestOk: boolean = false;
  uinputOk: boolean = false;
  snapshotOk: boolean = false;
  deviceW: number = 0;
  deviceH: number = 0;
  detail: string = '';
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, Math.max(0, ms));
  });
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

export class OhosDevice {
  session: HdcSession;
  channel: string = InputChannel.AUTO;
  shortSide: number = 720;
  filesDir: string = '';
  caps: Capabilities = new Capabilities();
  /** Diagnostic switch: skip `file recv` and force the shell base64 path. */
  forceBase64Only: boolean = false;
  /** Method used by the last successful capture: e.g. "file_recv+snapshot". */
  lastCaptureMethod: string = '';
  private shotsDir: string = '';
  private tag: string = '';
  private shotSeq: number = 0;
  private pendingRemotes: string[] = [];
  private debugLog: (line: string) => void = (_line: string) => {};

  constructor(session: HdcSession, filesDir: string, channel: string, shortSide: number,
    debugLog: (line: string) => void) {
    this.session = session;
    this.filesDir = filesDir;
    this.channel = channel;
    this.shortSide = shortSide;
    this.debugLog = debugLog;
    this.shotsDir = `${filesDir}/shots`;
    this.tag = `${Date.now().toString(36)}`;
    try {
      fileIo.mkdirSync(this.shotsDir, true);
    } catch (e) {
      // already exists
    }
  }

  setChannel(channel: string): void {
    this.channel = channel;
  }

  setShortSide(shortSide: number): void {
    if (shortSide >= 320 && shortSide <= 1280) {
      this.shortSide = shortSide;
    }
  }

  /** Probes uitest / uinput / snapshot_display once after connecting. */
  async prepare(): Promise<Capabilities> {
    const caps = new Capabilities();
    caps.hdcReady = this.session.isConnected();
    try {
      await this.session.shell('power-shell wakeup', 4000);
    } catch (e) {
      // screen may already be on; not fatal
    }
    try {
      const v = await this.session.shell(Uitest.uitestVersion(), 10000);
      caps.uitestVersion = Uitest.parseUitestVersion(v.output);
      caps.uitestOk = caps.uitestVersion.length > 0;
    } catch (e) {
      caps.uitestOk = false;
    }
    try {
      const u = await this.session.shell('uinput -?', 8000);
      const lower = u.output.toLowerCase();
      caps.uinputOk = !u.output.includes('[Fail]') && !lower.includes('not found') &&
        !lower.includes('inaccessible') && (lower.includes('usage') || lower.includes('--touch'));
    } catch (e) {
      caps.uinputOk = false;
    }
    let captureError = '';
    try {
      const pic = await this.capture();
      caps.snapshotOk = true;
      caps.deviceW = pic.deviceW;
      caps.deviceH = pic.deviceH;
    } catch (e) {
      caps.snapshotOk = false;
      captureError = (e as Error).message;
    }
    const parts: string[] = [];
    parts.push(`uitest ${caps.uitestOk ? caps.uitestVersion : '不可用'}`);
    parts.push(`uinput ${caps.uinputOk ? '就绪' : '不可用'}`);
    if (caps.snapshotOk) {
      parts.push(`截屏 ${caps.deviceW}×${caps.deviceH}（${this.lastCaptureMethod}）`);
    } else {
      parts.push(`截屏失败（${captureError}）`);
    }
    if (!caps.uitestOk && !caps.uinputOk) {
      parts.unshift('uitest 与 uinput 均不可用');
    }
    caps.detail = parts.join(' · ');
    this.caps = caps;
    return caps;
  }

  /** Removes temporary screenshots on both sides (best effort). */
  async cleanup(): Promise<void> {
    const remotes: string[] = this.pendingRemotes.slice();
    this.pendingRemotes = [];
    if (remotes.length > 0 && this.session.isConnected()) {
      try {
        await this.session.shell(`rm -f ${remotes.join(' ')}`, 8000);
      } catch (e) {
        // best effort
      }
    }
    try {
      const names: string[] = fileIo.listFileSync(this.shotsDir);
      for (const name of names) {
        try {
          fileIo.unlinkSync(`${this.shotsDir}/${name}`);
        } catch (e) {
          // ignore
        }
      }
    } catch (e) {
      // directory missing or unreadable
    }
  }

  /** Probes the foreground window token via hidumper (best effort). */
  async foreground(): Promise<number[]> {
    try {
      const r = await this.session.shell(`hidumper -s WindowManagerService -a '-a'`, 6000);
      const info = parseFocusDump(r.output);
      return [info.key, info.label === 'lock' ? 1 : 0];
    } catch (e) {
      return [1, 0];
    }
  }

  async captureFresh(after: number): Promise<Picture> {
    const now = Date.now();
    if (now <= after) {
      await sleep(after - now + 5);
    }
    return this.capture();
  }

  /** Takes one screenshot and builds a model-space Picture. */
  async capture(): Promise<Picture> {
    this.shotSeq += 1;
    const seq = this.shotSeq;
    const remoteJpeg = `/data/local/tmp/skydive_cap_${this.tag}_${seq}.jpeg`;
    const remotePng = `/data/local/tmp/skydive_cap_${this.tag}_${seq}.png`;
    const localJpeg = `${this.shotsDir}/cap_${seq}.jpg`;
    const localPng = `${this.shotsDir}/cap_${seq}.png`;
    const started = Date.now();
    const stale: string[] = this.pendingRemotes.slice();
    this.pendingRemotes = [remoteJpeg, remotePng];
    this.lastCaptureMethod = '';
    let lastReason = '';
    let focusOut = '';
    let shellOut = '';
    const cleanup = stale.length > 0 ? `rm -f ${stale.join(' ')}; ` : '';
    const cmd = `${cleanup}snapshot_display -f ${remoteJpeg}; hidumper -s WindowManagerService -a '-a'`;
    if (this.session.isConnected()) {
      try {
        const r: HdcResult = await this.session.shell(cmd, 15000);
        shellOut = r.output;
        focusOut = r.output;
      } catch (e) {
        lastReason = `snapshot_display 调用异常：${(e as Error).message}`;
      }
    } else {
      lastReason = 'HDC 尚未连接';
    }
    let usedLocal = '';
    let image: CapturedImage | null = null;
    if (this.session.isConnected()) {
      const method = await this.tryPull(remoteJpeg, localJpeg, 20000, 30000);
      if (method.length > 0) {
        try {
          image = await decodeScreenshot(localJpeg, this.shortSide);
          usedLocal = localJpeg;
          this.lastCaptureMethod = `${method}+snapshot`;
        } catch (e) {
          lastReason = `snapshot 画面解码失败：${(e as Error).message}`;
          this.unlinkLocal(localJpeg);
        }
      } else if (lastReason.length === 0) {
        lastReason = `snapshot_display 未产出可回传文件（${this.firstLine(shellOut)}）`;
      }
      if (image === null) {
        // Fallback: uitest screenCap (PNG).
        let ok = false;
        try {
          const r2 = await this.session.shell(`rm -f ${remotePng}; ${Uitest.uiScreenCap(remotePng)}`, 15000);
          const out2 = r2.output;
          ok = !out2.includes('[Fail]') && (out2.includes('saved to') || out2.includes('ScreenCap saved'));
          if (!ok) {
            lastReason = `uitest screenCap 输出：${this.firstLine(out2)}`;
          }
        } catch (e) {
          lastReason = `uitest screenCap 异常：${(e as Error).message}`;
        }
        if (ok) {
          const method2 = await this.tryPull(remotePng, localPng, 25000, 45000);
          if (method2.length > 0) {
            try {
              image = await decodeScreenshot(localPng, this.shortSide);
              usedLocal = localPng;
              this.lastCaptureMethod = `${method2}+screenCap`;
            } catch (e) {
              lastReason = `screenCap 画面解码失败：${(e as Error).message}`;
              this.unlinkLocal(localPng);
            }
          }
        }
      }
    }
    if (image === null) {
      this.unlinkLocal(localJpeg);
      this.unlinkLocal(localPng);
      throw new Error(`截屏失败：snapshot_display 与 uitest screenCap 均未返回可用画面（${lastReason}）`);
    }
    if (usedLocal === localJpeg) {
      this.unlinkLocal(localPng);
    } else {
      this.unlinkLocal(localJpeg);
    }
    this.unlinkLocal(usedLocal);
    const picture = new Picture(image.rgb, started);
    picture.deviceW = image.deviceW;
    picture.deviceH = image.deviceH;
    picture.jpeg = image.jpeg;
    if (focusOut.length === 0) {
      picture.focus = 1;
      picture.focusLabel = 'screen';
    } else {
      const info = parseFocusDump(focusOut);
      picture.focus = info.key;
      picture.focusLabel = info.label;
    }
    return picture;
  }

  /**
   * Dumps the current window layout with `uitest dumpLayout`, pulls the JSON
   * and returns the trimmed control tree mapped into the model screenshot's
   * pixel space. Failures are reported via `note` and never throw.
   */
  async captureUiTree(pic: Picture): Promise<UiTreeResult> {
    const result = new UiTreeResult();
    if (!this.session.isConnected()) {
      result.note = 'HDC 尚未连接';
      return result;
    }
    if (!this.caps.uitestOk) {
      result.note = 'uitest 不可用';
      return result;
    }
    const remote = `/data/local/tmp/skydive_tree_${this.tag}.json`;
    const local = `${this.shotsDir}/tree_${this.tag}.json`;
    if (!this.pendingRemotes.includes(remote)) {
      this.pendingRemotes.push(remote);
    }
    try {
      const shellStart = Date.now();
      let out = '';
      try {
        const r = await this.session.shell(`rm -f ${remote}; ${Uitest.uiDumpLayout(remote)}`, 8000);
        out = r.output;
      } catch (e) {
        result.note = `dumpLayout 调用失败：${(e as Error).message}`;
        return result;
      }
      result.shellMs = Date.now() - shellStart;
      if (out.includes('[Fail]') && !out.includes('DumpLayout saved')) {
        result.note = `dumpLayout 失败：${this.firstLine(out)}`;
        return result;
      }
      const pullStart = Date.now();
      const method = await this.tryPull(remote, local, 8000, 12000, '控件树调试');
      result.pullMs = Date.now() - pullStart;
      if (method.length === 0) {
        result.note = '控件树文件拉取失败';
        return result;
      }
      const parseStart = Date.now();
      let raw = '';
      let size = 0;
      try {
        const stat = fileIo.statSync(local);
        size = stat.size;
        if (size > 4 * 1024 * 1024) {
          result.note = `控件树文件过大（${size} 字节）`;
          return result;
        }
        const f = fileIo.openSync(local, fileIo.OpenMode.READ_ONLY);
        try {
          const buf = new ArrayBuffer(size);
          fileIo.readSync(f.fd, buf);
          const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
          raw = decoder.decodeToString(new Uint8Array(buf));
        } finally {
          fileIo.closeSync(f);
        }
      } catch (e) {
        result.note = `读取控件树失败：${(e as Error).message}`;
        return result;
      }
      const parsed = parseUiTree(raw, pic.deviceW, pic.deviceH, pic.image.width, pic.image.height, UI_TREE_MAX_NODES);
      result.parseMs = Date.now() - parseStart;
      result.bytes = size;
      result.ok = parsed.ok;
      result.total = parsed.total;
      result.kept = parsed.kept;
      result.text = parsed.text;
      result.note = parsed.note;
      this.debugLog(`控件树调试 · ${parsed.kept}/${parsed.total} 节点 · ${size} 字节 · shell ${result.shellMs} ms · 拉取 ${result.pullMs} ms（${method}）· 解析 ${result.parseMs} ms`);
      return result;
    } finally {
      this.unlinkLocal(local);
    }
  }

  private firstLine(text: string): string {
    for (const raw of text.split('\n')) {
      const line = raw.trim();
      if (line.length > 0) {
        return line.length > 140 ? line.substring(0, 140) : line;
      }
    }
    return '（无输出）';
  }

  private unlinkLocal(path: string): void {
    try {
      fileIo.unlinkSync(path);
    } catch (e) {
      // missing local target is fine
    }
  }

  /** Pulls a remote file; returns "file_recv", "base64" or "" on failure. */
  private async tryPull(remote: string, local: string, recvTimeoutMs: number, b64TimeoutMs: number,
    label: string = '截屏调试'): Promise<string> {
    this.unlinkLocal(local);
    if (!this.forceBase64Only) {
      try {
        const r = await this.session.fileRecv(remote, local, recvTimeoutMs);
        const out = r.output;
        if (out.includes('FileTransfer finish')) {
          try {
            const stat = fileIo.statSync(local);
            if (stat.size > 0) {
              return 'file_recv';
            }
            this.debugLog(`${label} · file recv 得到空文件`);
          } catch (e) {
            this.debugLog(`${label} · file recv 未生成文件：${(e as Error).message}`);
          }
        } else {
          this.debugLog(`${label} · file recv 输出：${this.firstLine(out)}`);
        }
      } catch (e) {
        this.debugLog(`${label} · file recv 异常：${(e as Error).message}`);
      }
      this.unlinkLocal(local);
    }
    if (await this.pullViaBase64(remote, local, b64TimeoutMs, label)) {
      if (!this.forceBase64Only) {
        this.debugLog(`${label} · file recv 失败，已改用 base64 回传`);
      }
      return 'base64';
    }
    this.unlinkLocal(local);
    return '';
  }

  /** Fallback when `hdc file recv` is unavailable: read the file via shell base64. */
  private async pullViaBase64(remote: string, local: string, timeoutMs: number,
    label: string = '截屏调试'): Promise<boolean> {
    try {
      const r = await this.session.shell(`base64 ${remote}`, timeoutMs);
      const out = r.output;
      if (out.length === 0) {
        return false;
      }
      if (out.includes('[Fail]') || out.includes('No such file') || out.toLowerCase().includes('base64:')) {
        this.debugLog(`${label} · base64 输出：${this.firstLine(out)}`);
        return false;
      }
      const bytes = decodeBase64(out);
      if (bytes.length < 32) {
        this.debugLog(`${label} · base64 解码结果过小：${bytes.length}`);
        return false;
      }
      const f = fileIo.openSync(local,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, bytes.buffer);
      } finally {
        fileIo.closeSync(f);
      }
      return true;
    } catch (e) {
      this.debugLog(`${label} · base64 回传失败：${(e as Error).message}`);
      return false;
    }
  }

  // ---------------------------------------------------------------------
  // Input execution
  // ---------------------------------------------------------------------

  private physX(x: number, pic: Picture): number {
    const mw = pic.image.width;
    const w = pic.deviceW;
    const px = Math.round(x * w / mw);
    return Math.max(1, Math.min(w - 1, px));
  }

  private physY(y: number, pic: Picture): number {
    const mh = pic.image.height;
    const h = pic.deviceH;
    const py = Math.round(y * h / mh);
    return Math.max(1, Math.min(h - 1, py));
  }

  private useUinput(): boolean {
    if (this.channel === InputChannel.UINPUT) {
      return true;
    }
    if (this.channel === InputChannel.UITEST) {
      return false;
    }
    return !this.caps.uitestOk && this.caps.uinputOk;
  }

  private async run(command: string, id: string, parse: (out: string) => ParseReceipt,
    timeoutMs: number = 12000): Promise<Receipt> {
    const receipt = new Receipt();
    receipt.command_id = id;
    try {
      const r = await this.session.shell(command, timeoutMs);
      const parsed = parse(r.output);
      if (r.output.includes('[Fail]') && parsed.ok) {
        receipt.status = 'failed';
        receipt.code = 'execution_failed';
        if (r.output.includes('E001005') || r.output.includes('Device not found') ||
          r.output.includes('not connected')) {
          receipt.detail = 'HDC 已断开，请重新连接本机无线调试';
        } else {
          receipt.detail = 'hdc 命令失败';
        }
        return receipt;
      }
      receipt.status = parsed.ok ? 'succeeded' : 'failed';
      receipt.code = parsed.ok ? '' : 'execution_failed';
      receipt.detail = parsed.ok ? '' : parsed.detail;
      return receipt;
    } catch (e) {
      receipt.status = 'failed';
      receipt.code = 'execution_failed';
      const msg = (e as Error).message;
      receipt.detail = msg.includes('超时') ? 'HDC 命令超时' : (msg.includes('尚未连接') ? 'HDC 尚未连接' : 'hdc 命令失败');
      return receipt;
    }
  }

  private failed(id: string, detail: string): Receipt {
    const r = new Receipt();
    r.command_id = id;
    r.status = 'failed';
    r.code = 'execution_failed';
    r.detail = detail;
    return r;
  }

  /**
   * Own clipboard-paste path for non-ASCII / long text: write the system
   * pasteboard from this app (Pasteboard API, no permission needed) and then
   * inject Ctrl+V (falling back to the semantic PASTE key / uinput chord)
   * into the focused text field. Keeps the model's `input_text` tool call
   * declaration unchanged.
   */
  private async pasteViaClipboard(text: string, id: string): Promise<Receipt> {
    let clipboardOk = false;
    let clipboardError = '';
    try {
      await setClipboardText(text);
      clipboardOk = true;
    } catch (e) {
      clipboardError = (e as Error).message;
      try {
        await sleep(120);
        await setClipboardText(text);
        clipboardOk = true;
      } catch (e2) {
        clipboardError = (e2 as Error).message;
      }
    }
    if (!clipboardOk) {
      this.debugLog(`文本粘贴 · 写入系统剪贴板失败：${clipboardError}`);
      return this.failed(id, '写入系统剪贴板失败');
    }
    await sleep(120);
    let last: Receipt = this.failed(id, '没有可用的粘贴注入通道');
    if (this.caps.uitestOk) {
      const shortcut = await this.run(Uitest.uiPasteShortcut(), id, Uitest.parseUiInputReceipt);
      if (shortcut.ok()) {
        this.debugLog(`文本粘贴 · 剪贴板+Ctrl+V（${Array.from(text).length} 字符）`);
        return shortcut;
      }
      last = shortcut;
      this.debugLog(`文本粘贴 · Ctrl+V 回执失败（${shortcut.detail}），尝试 PASTE 键`);
      const pasteKey = await this.run(Uitest.uiPasteKey(), id, Uitest.parseUiInputReceipt);
      if (pasteKey.ok()) {
        this.debugLog('文本粘贴 · 剪贴板+PASTE 键');
        return pasteKey;
      }
      last = pasteKey;
    }
    if (this.caps.uinputOk) {
      this.debugLog('文本粘贴 · uitest 注入失败，尝试 uinput Ctrl+V');
      const chord = await this.run(Uinput.uiKeyChord([2072, 2038], 60), id, Uinput.parseUinputReceipt);
      if (chord.ok()) {
        this.debugLog('文本粘贴 · 剪贴板+uinput Ctrl+V');
        return chord;
      }
      last = chord;
    }
    return last;
  }

  /** Executes one validated phone action using model-space coordinates. */
  async execute(cmd: Cmd, pic: Picture, id: string): Promise<Receipt> {
    const x = this.physX(cmd.x, pic);
    const y = this.physY(cmd.y, pic);
    if (cmd.type === 'tap' || cmd.type === 'double_tap' || cmd.type === 'long_press') {
      return this.executePhysical(cmd, id, x, y, 0, 0);
    }
    if (cmd.type === 'swipe') {
      return this.executePhysical(cmd, id, x, y, this.physX(cmd.toX, pic), this.physY(cmd.toY, pic));
    }
    return this.executePhysical(cmd, id, 0, 0, 0, 0);
  }

  /**
   * Executes one validated phone action whose coordinates are already physical
   * pixels. Hosted Skydive maps video frames directly to the phone's screen and
   * uses this entry so coordinates are not scaled twice.
   */
  async executePhysical(cmd: Cmd, id: string, x: number, y: number, toX: number, toY: number): Promise<Receipt> {
    if (!this.session.isConnected()) {
      return this.failed(id, 'HDC 尚未连接');
    }
    const useUinput = this.useUinput();
    switch (cmd.type) {
      case 'tap':
      case 'double_tap':
      case 'long_press': {
        if (useUinput) {
          let c: string;
          if (cmd.type === 'long_press') {
            c = Uinput.uiTouchLongPress(x, y, 650);
          } else if (cmd.type === 'double_tap') {
            c = Uinput.uiTouchDoubleClick(x, y);
          } else {
            c = Uinput.uiTouchClick(x, y);
          }
          return this.run(c, id, Uinput.parseUinputReceipt);
        }
        let c: string;
        if (cmd.type === 'long_press') {
          c = Uitest.uiLongClick(x, y);
        } else if (cmd.type === 'double_tap') {
          c = Uitest.uiDoubleClick(x, y);
        } else {
          c = Uitest.uiClick(x, y);
        }
        const r = await this.run(c, id, Uitest.parseUiInputReceipt);
        if (!r.ok() && this.channel === InputChannel.AUTO && this.caps.uinputOk) {
          const alt = cmd.type === 'long_press' ? Uinput.uiTouchLongPress(x, y, 650) :
            (cmd.type === 'double_tap' ? Uinput.uiTouchDoubleClick(x, y) : Uinput.uiTouchClick(x, y));
          this.debugLog(`uitest 触摸失败（${r.detail}），改用 uinput 兜底`);
          return this.run(alt, id, Uinput.parseUinputReceipt);
        }
        return r;
      }
      case 'swipe': {
        if (x === toX && y === toY) {
          return this.failed(id, '坐标超出屏幕范围');
        }
        const duration = Math.max(50, Math.min(2000, cmd.durationMs));
        if (useUinput) {
          return this.run(Uinput.uiTouchSwipe(x, y, toX, toY, duration), id, Uinput.parseUinputReceipt);
        }
        const dist = Math.sqrt((toX - x) * (toX - x) + (toY - y) * (toY - y));
        const velocity = Math.max(200, Math.min(40000, Math.round(dist * 1000 / duration)));
        const r = await this.run(Uitest.uiSwipe(x, y, toX, toY, velocity), id, Uitest.parseUiInputReceipt);
        if (!r.ok() && this.channel === InputChannel.AUTO && this.caps.uinputOk) {
          this.debugLog(`uitest 滑动失败（${r.detail}），改用 uinput 兜底`);
          return this.run(Uinput.uiTouchSwipe(x, y, toX, toY, duration), id, Uinput.parseUinputReceipt);
        }
        return r;
      }
      case 'press_key': {
        const info = resolveKey(cmd.key);
        if (info === null) {
          return this.failed(id, '按键无效或不受支持');
        }
        const codes: number[] = [info.code];
        if (useUinput) {
          return this.run(Uinput.uiKeyChord(codes, 60), id, Uinput.parseUinputReceipt);
        }
        const r = await this.run(Uitest.uiKeyEvent(codes), id, Uitest.parseUiInputReceipt);
        if (!r.ok() && this.channel === InputChannel.AUTO && this.caps.uinputOk) {
          this.debugLog(`uitest 按键失败（${r.detail}），改用 uinput 兜底`);
          return this.run(Uinput.uiKeyChord(codes, 60), id, Uinput.parseUinputReceipt);
        }
        return r;
      }
      case 'input_text': {
        // Non-ASCII or long text: uitest falls back to its own clipboard+Ctrl+V,
        // which is unreliable; use our own Pasteboard write + injected paste.
        if (Uitest.needsClipboardPaste(cmd.text) && (this.caps.uitestOk || this.caps.uinputOk)) {
          const pasted = await this.pasteViaClipboard(cmd.text, id);
          if (pasted.ok()) {
            return pasted;
          }
          this.debugLog(`文本粘贴 · 剪贴板路径失败（${pasted.detail}），回退原有文本输入`);
        }
        if (useUinput) {
          if (!Uinput.isUinputTextSupported(cmd.text)) {
            return this.failed(id, 'uinput 文本仅支持 ASCII 字符，请改用 uitest 通道');
          }
          return this.run(Uinput.uiKeyText(cmd.text), id, Uinput.parseUinputReceipt);
        }
        const r = await this.run(Uitest.uiText(cmd.text), id, Uitest.parseUiInputReceipt);
        if (!r.ok() && this.channel === InputChannel.AUTO && this.caps.uinputOk &&
          Uinput.isUinputTextSupported(cmd.text)) {
          this.debugLog('uitest 文本输入失败，改用 uinput 兜底（仅 ASCII）');
          return this.run(Uinput.uiKeyText(cmd.text), id, Uinput.parseUinputReceipt);
        }
        if (!r.ok() && this.channel === InputChannel.AUTO) {
          r.detail = r.detail.length > 0 ? `文字输入失败：${r.detail}` : '文字输入失败';
        }
        return r;
      }
      default:
        return this.failed(id, 'uitest 参数无效');
    }
  }
}

/** Convenience: default still image used before the first capture. */
export function placeholderPicture(): Picture {
  return new Picture(RgbImage.solid(4, 4, 0, 0, 0), Date.now());
}
