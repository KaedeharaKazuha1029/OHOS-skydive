/**
 * Hosted Skydive transport facade.
 *
 * Native @ohos/webrtc carries the real screen-capture video, audio and
 * DataChannel; this class exists only so HostBridge keeps a small injected
 * transport contract and so the app has one shared transport instance.
 */
import { HostTransport } from './HostBridge';
import { RelayNative, RelayStartOptions } from './RelayNative';

export { RelayStartOptions };

export class RelayTransport implements HostTransport {
  private static shared: RelayTransport | null = null;
  private native: RelayNative = new RelayNative();
  onEvent: ((raw: string) => void) | null = null;
  onLog: ((line: string) => void) | null = null;
  started: boolean = false;

  static get(): RelayTransport {
    if (RelayTransport.shared === null) {
      RelayTransport.shared = new RelayTransport();
    }
    return RelayTransport.shared;
  }

  private constructor() {
    this.native.onEvent = (raw: string): void => {
      if (this.onEvent !== null) {
        this.onEvent(raw);
      }
    };
    this.native.onLog = (line: string): void => {
      if (this.onLog !== null) {
        this.onLog(line);
      }
    };
  }

  start(options: RelayStartOptions): void {
    this.started = true;
    this.native.start(options).then((): void => {}, (e: Error): void => {
      this.log(`relay start failed: ${e.message}`);
    });
  }

  send(raw: string): boolean {
    return this.native.send(raw);
  }

  close(): void {
    this.started = false;
    this.native.close();
  }

  setMicPaused(paused: boolean): void {
    this.native.setMicPaused(paused);
  }

  private log(line: string): void {
    if (this.onLog !== null) {
      this.onLog(line);
    }
  }
}
