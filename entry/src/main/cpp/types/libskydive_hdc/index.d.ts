/**
 * In-app OpenHarmony HDC host (official developtools_hdc linked into the app).
 * The app talks to the phone's own hdcd over the local wireless-debugging
 * endpoint; no computer is involved.
 */
export interface SkydiveHdcNative {
  start(homeDir: string, port: number): number;
  exec(
    connectKey: string,
    command: string,
    callback: (code: number, output: string) => void
  ): void;
  ready(): boolean;
  /** Comma separated wildcard LISTEN ports from /proc/net/tcp(6); empty when unavailable. */
  wirelessPort(): string;
}

declare const hdc: SkydiveHdcNative;
export default hdc;
