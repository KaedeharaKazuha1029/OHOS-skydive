/**
 * In-memory + on-disk run log. Mirrors the skydive-flash journal contract:
 * timing, filtered action output and receipts are recorded, but raw
 * screenshots, API keys and typed text are never written.
 */
import { fileIo } from '@kit.CoreFileKit';
import { RunReport, TrajectoryTurn } from '../agent/RunBook';

export class LogLine {
  time: string;
  tag: string;
  text: string;

  constructor(time: string, tag: string, text: string) {
    this.time = time;
    this.tag = tag;
    this.text = text;
  }
}

function two(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

function clockText(d: Date): string {
  return `${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`;
}

export function kindLabel(kind: string): string {
  if (kind === 'act') {
    return '操作';
  }
  if (kind === 'inspect') {
    return '查看';
  }
  if (kind === 'web') {
    return '联网';
  }
  if (kind === 'progress') {
    return '进度';
  }
  if (kind === 'wait') {
    return '等待';
  }
  if (kind === 'finish') {
    return '完成';
  }
  if (kind === 'ask') {
    return '提问';
  }
  if (kind === 'error') {
    return '异常';
  }
  if (kind === 'supplement') {
    return '追加';
  }
  return kind;
}

export class RunLog implements RunReport {
  private lines: LogLine[] = [];
  private onChange: () => void = () => {};
  private logFile: string = '';
  private maxLines: number = 2000;
  private hook: (tag: string, text: string) => void = (_tag: string, _text: string) => {};

  configure(filesDir: string): void {
    const dir = `${filesDir}/logs`;
    try {
      fileIo.mkdirSync(dir, true);
    } catch (e) {
      // exists
    }
    const d = new Date();
    const stamp = `${d.getFullYear()}${two(d.getMonth() + 1)}${two(d.getDate())}_${two(d.getHours())}${two(d.getMinutes())}${two(d.getSeconds())}`;
    this.logFile = `${dir}/run_${stamp}.txt`;
  }

  setListener(listener: () => void): void {
    this.onChange = listener;
  }

  setHook(hook: (tag: string, text: string) => void): void {
    this.hook = hook;
  }

  clear(): void {
    this.lines = [];
    this.onChange();
  }

  items(): LogLine[] {
    return this.lines;
  }

  filePath(): string {
    return this.logFile;
  }

  private add(tag: string, text: string, persist: boolean = true): void {
    const line = new LogLine(clockText(new Date()), tag, text);
    this.lines.push(line);
    if (this.lines.length > this.maxLines) {
      this.lines.shift();
    }
    if (persist) {
      this.writeDisk(line);
    }
    try {
      this.hook(tag, text);
    } catch (e) {
      // hook must never break logging
    }
    this.onChange();
  }

  private writeDisk(line: LogLine): void {
    if (this.logFile.length === 0) {
      return;
    }
    try {
      const f = fileIo.openSync(this.logFile,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.APPEND);
      try {
        fileIo.writeSync(f.fd, `${line.time} [${line.tag}] ${line.text}\n`);
      } finally {
        fileIo.closeSync(f);
      }
    } catch (e) {
      // logging must never break the task
    }
  }

  status(text: string): void {
    this.add('状态', text);
  }

  debug(text: string): void {
    this.add('调试', text);
  }

  timing(text: string): void {
    this.add('计时', text);
  }

  action(label: string, ok: boolean, elapsedMs: number): void {
    this.add('动作', `${ok ? '成功' : '失败'} · ${label} · ${elapsedMs} ms`);
  }

  /** Complete semantic trajectory log line (no screenshots or image data). */
  turn(step: TrajectoryTurn): void {
    const parts: string[] = [`第 ${step.turn} 轮`, kindLabel(step.kind)];
    if (step.action.length > 0) {
      parts.push(step.action.replace(/\s+/g, ' '));
    }
    if (step.kind === 'act' || step.kind === 'error') {
      parts.push(step.ok ? '成功' : '失败');
    }
    if (step.elapsed_ms > 0) {
      parts.push(`${step.elapsed_ms} ms`);
    }
    if (step.detail.length > 0) {
      parts.push(step.detail.replace(/\s+/g, ' '));
    }
    this.add('轨迹', parts.join(' · '));
  }

  info(text: string): void {
    this.add('信息', text);
  }

  error(text: string): void {
    this.add('错误', text);
  }
}
