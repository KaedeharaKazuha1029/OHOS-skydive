/**
 * System floating ball entry (闪控球) for the voice input experiment.
 * Requires ohos.permission.USE_FLOAT_BALL (granted by the project's own
 * auto-signed debug profile; never reused from another project's signing).
 *
 * Tap once: caller starts speech recognition and updates title/content.
 * Tap again: caller stops recognition, fills the task box and submits it.
 * Visual modes: listening (red), sent/queued (green, shown for a few seconds),
 * running (light blue, voice input now interjects into the running task).
 */
import { floatingBall } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { RunLog } from '../util/RunLog';

/** Truncates text to at most maxBytes UTF-8 bytes (floating ball limit is 64). */
function utf8Limit(text: string, maxBytes: number): string {
  let out = '';
  let used = 0;
  for (const ch of text) {
    const cp = ch.codePointAt(0) ?? 0;
    const len = cp < 0x80 ? 1 : cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4;
    if (used + len > maxBytes) {
      break;
    }
    out += ch;
    used += len;
  }
  return out;
}

export class FlashBall {
  private log: RunLog;
  private controller: floatingBall.FloatingBallController | null = null;
  private clickHandler: (() => void) | null = null;
  private stopHandler: (() => void) | null = null;
  private active: boolean = false;
  lastError: string = '';

  private readonly onClick = (): void => {
    const handler = this.clickHandler;
    if (handler !== null) {
      handler();
    }
  };

  private readonly onStateChange = (state: floatingBall.FloatingBallState): void => {
    if (state === floatingBall.FloatingBallState.STOPPED) {
      const wasActive = this.active;
      this.active = false;
      const handler = this.stopHandler;
      this.stopHandler = null;
      if (wasActive && handler !== null) {
        handler();
      }
    }
  };

  private readonly onDestroy = (_command: string): void => {
    if (this.active) {
      this.active = false;
      const handler = this.stopHandler;
      this.stopHandler = null;
      if (handler !== null) {
        handler();
      }
    }
  };

  constructor(log: RunLog) {
    this.log = log;
  }

  isSupported(): boolean {
    try {
      return floatingBall.isFloatingBallEnabled();
    } catch (e) {
      return false;
    }
  }

  isActive(): boolean {
    return this.active;
  }

  async show(ctx: common.UIAbilityContext, onClick: () => void, onStopped: () => void): Promise<boolean> {
    if (this.active) {
      return true;
    }
    this.lastError = '';
    try {
      if (!floatingBall.isFloatingBallEnabled()) {
        this.lastError = '设备未启用闪控球能力';
        this.log.error(`闪控球不可用 · ${this.lastError}`);
        return false;
      }
      this.clickHandler = onClick;
      this.stopHandler = onStopped;
      const controller = await floatingBall.create({ context: ctx });
      this.controller = controller;
      controller.on('click', this.onClick);
      controller.on('stateChange', this.onStateChange);
      controller.onDestroy(this.onDestroy);
      await controller.startFloatingBall({
        template: floatingBall.FloatingBallTemplate.NORMAL,
        title: '语音输入',
        content: '点击开始',
        backgroundColor: '#2F6BFF'
      });
      this.active = true;
      return true;
    } catch (e) {
      const err = e as BusinessError;
      const code = err.code !== undefined ? `${err.code}` : '';
      const raw = err.message !== undefined ? `${err.message}` : (e as Error).message;
      this.lastError = code.length > 0 ? `${raw}（${code}）` : raw;
      this.log.error(`闪控球启动失败 · ${this.lastError}`);
      this.active = false;
      this.controller = null;
      return false;
    }
  }

  async update(mode: string, detail: string): Promise<void> {
    const controller = this.controller;
    if (controller === null || !this.active) {
      return;
    }
    let title = '语音输入';
    let color = '#2F6BFF';
    let fallback = '点击开始';
    if (mode === 'listening') {
      title = '正在聆听';
      color = '#D93025';
      fallback = '再次点击结束并发送';
    } else if (mode === 'sent') {
      title = '发送成功';
      color = '#1F9D55';
      fallback = '任务已提交';
    } else if (mode === 'queued') {
      title = '插队成功';
      color = '#1F9D55';
      fallback = '已并入当前任务';
    } else if (mode === 'running') {
      title = '执行中';
      color = '#3B9CFF';
      fallback = '再点可语音插队';
    }
    const content = detail.length > 0 ? detail : fallback;
    try {
      await controller.updateFloatingBall({
        template: floatingBall.FloatingBallTemplate.NORMAL,
        title: title,
        content: utf8Limit(content, 60),
        backgroundColor: color
      });
    } catch (e) {
      this.log.debug(`更新闪控球失败 · ${(e as Error).message}`);
    }
  }

  async hide(): Promise<void> {
    const controller = this.controller;
    const wasActive = this.active;
    this.controller = null;
    this.active = false;
    this.clickHandler = null;
    this.stopHandler = null;
    if (controller !== null) {
      try {
        controller.off('click', this.onClick);
      } catch (e) {
        // ignore
      }
      try {
        controller.off('stateChange', this.onStateChange);
      } catch (e) {
        // ignore
      }
      try {
        controller.offDestroy(this.onDestroy);
      } catch (e) {
        // ignore
      }
      if (wasActive) {
        try {
          await controller.stopFloatingBall();
        } catch (e) {
          // already stopped
        }
      }
    }
  }
}
