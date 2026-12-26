/**
 * Picture-in-Picture voice entry.
 *
 * PiP custom UI is display-only (system gestures/controls handle touch), so
 * the microphone control from the VIDEO_CALL control group is the toggle:
 * tap the PiP mic button once to start listening, tap it again to stop, fill
 * and send. While the task runs, the same mic button sends a voice
 * interjection ("插队") into the running task.
 *
 * Visual modes: listening (red), sent/queued (green for a few seconds),
 * running (light blue border) — mirrored on the custom UI border and pill.
 */
import { PiPWindow, BuilderNode, NodeController, FrameNode, UIContext } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { RunLog } from '../util/RunLog';

export class VoicePipState {
  title: string = '语音输入';
  status: string = '点击画中画麦克风开始';
  transcript: string = '';
  mode: string = 'idle';

  constructor(title: string = '语音输入', status: string = '', transcript: string = '',
    mode: string = 'idle') {
    this.title = title;
    this.status = status;
    this.transcript = transcript;
    this.mode = mode;
  }
}

function pipAccent(mode: string): string {
  if (mode === 'sent' || mode === 'queued') {
    return '#1F9D55';
  }
  if (mode === 'running') {
    return '#3B9CFF';
  }
  if (mode === 'listening') {
    return '#D93025';
  }
  return '#2F6BFF';
}

@Builder
function voicePipView(p: VoicePipState) {
  Column() {
    Row() {
      Text('MIC')
        .fontSize(10)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')
        .backgroundColor(pipAccent(p.mode))
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        .borderRadius(6)
      Text(p.title)
        .fontSize(12)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ left: 5 })
        .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)

    if (p.status.length > 0) {
      Text(p.status)
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF')
        .padding({ left: 8, right: 8, top: 3, bottom: 3 })
        .border({ width: 1.5, color: pipAccent(p.mode) })
        .borderRadius(10)
        .backgroundColor('#33FFFFFF')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 4 })
        .width('100%')
    }
    if (p.transcript.length > 0) {
      Text(p.transcript)
        .fontSize(11)
        .fontColor('#FFFFFF')
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 4 })
        .width('100%')
    } else {
      Text('再点一次结束并自动发送；执行中点麦克风可插队')
        .fontSize(11)
        .fontColor('#B8C4D9')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 4 })
        .width('100%')
    }
  }
  .width('100%')
  .height('100%')
  .padding({ left: 9, right: 9, top: 6, bottom: 6 })
  .backgroundColor('#E6000000')
  .border({ width: 2, color: pipAccent(p.mode) })
  .alignItems(HorizontalAlign.Start)
  .justifyContent(FlexAlign.Center)
}

class VoicePipNodeController extends NodeController {
  private builder: BuilderNode<[VoicePipState]> | null = null;
  private state: VoicePipState = new VoicePipState();

  makeNode(uiContext: UIContext): FrameNode | null {
    this.builder = new BuilderNode<[VoicePipState]>(uiContext);
    this.builder.build(wrapBuilder<[VoicePipState]>(voicePipView), this.state);
    return this.builder.getFrameNode();
  }

  update(state: VoicePipState): void {
    this.state = state;
    if (this.builder !== null) {
      this.builder.update(state);
    }
  }

  disposeNode(): void {
    if (this.builder !== null) {
      this.builder.dispose();
      this.builder = null;
    }
  }
}

export class VoicePip {
  private log: RunLog;
  private controller: PiPWindow.PiPController | null = null;
  private node: VoicePipNodeController = new VoicePipNodeController();
  private active: boolean = false;
  private closingBySelf: boolean = false;
  private controlHandler: (() => void) | null = null;
  private closeHandler: (() => void) | null = null;
  lastError: string = '';

  private readonly onControlEvent = (event: PiPWindow.ControlEventParam): void => {
    if (event.controlType === PiPWindow.PiPControlType.MICROPHONE_SWITCH) {
      const handler = this.controlHandler;
      if (handler !== null) {
        handler();
      }
      return;
    }
    if (event.controlType === PiPWindow.PiPControlType.HANG_UP_BUTTON) {
      const handler = this.closeHandler;
      if (handler !== null) {
        handler();
      }
    }
  };

  private readonly onStateChange = (state: PiPWindow.PiPState, _reason: string): void => {
    if (state === PiPWindow.PiPState.STOPPED || state === PiPWindow.PiPState.ERROR) {
      if (this.closingBySelf) {
        return;
      }
      const wasActive = this.active;
      this.active = false;
      this.controller = null;
      this.controlHandler = null;
      const handler = this.closeHandler;
      this.closeHandler = null;
      if (wasActive && handler !== null) {
        handler();
      }
    }
  };

  constructor(log: RunLog) {
    this.log = log;
  }

  isActive(): boolean {
    return this.active;
  }

  async start(ctx: common.UIAbilityContext, xController: XComponentController, initial: VoicePipState,
    onMicToggle: () => void, onClosed: () => void): Promise<boolean> {
    if (this.active) {
      return true;
    }
    this.lastError = '';
    this.controlHandler = onMicToggle;
    this.closeHandler = onClosed;
    this.closingBySelf = false;
    try {
      if (!PiPWindow.isPiPEnabled()) {
        this.lastError = '系统画中画未开启';
        return false;
      }
      this.node.update(initial);
      const config: PiPWindow.PiPConfiguration = {
        context: ctx,
        componentController: xController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_CALL,
        controlGroups: [PiPWindow.VideoCallControlGroup.MICROPHONE_SWITCH],
        contentWidth: 1280,
        contentHeight: 720,
        customUIController: this.node,
        defaultWindowSizeType: 1
      };
      const controller = await PiPWindow.create(config);
      this.controller = controller;
      controller.on('controlEvent', this.onControlEvent);
      controller.on('stateChange', this.onStateChange);
      await controller.startPiP();
      this.active = true;
      this.setListening(false);
      return true;
    } catch (e) {
      const err = e as BusinessError;
      const message = err.message !== undefined ? `${err.message}` : (e as Error).message;
      this.lastError = err.code !== undefined ? `${message}（${err.code}）` : message;
      this.log.error(`画中画语音启动失败 · ${this.lastError}`);
      this.controller = null;
      this.active = false;
      return false;
    }
  }

  update(state: VoicePipState): void {
    if (!this.active) {
      return;
    }
    try {
      this.node.update(state);
    } catch (e) {
      // UI refresh must never break recognition
    }
  }

  setListening(on: boolean): void {
    const controller = this.controller;
    if (controller === null || !this.active) {
      return;
    }
    try {
      controller.updatePiPControlStatus(PiPWindow.PiPControlType.MICROPHONE_SWITCH,
        on ? PiPWindow.PiPControlStatus.OPEN : PiPWindow.PiPControlStatus.CLOSE);
    } catch (e) {
      this.log.debug(`更新画中画麦克风状态失败 · ${(e as Error).message}`);
    }
  }

  async stop(): Promise<void> {
    const controller = this.controller;
    const wasActive = this.active;
    this.closingBySelf = true;
    this.controller = null;
    this.active = false;
    this.controlHandler = null;
    this.closeHandler = null;
    if (controller !== null) {
      try {
        controller.off('controlEvent', this.onControlEvent);
      } catch (e) {
        // ignore
      }
      try {
        controller.off('stateChange');
      } catch (e) {
        // ignore
      }
      if (wasActive) {
        try {
          await controller.stopPiP();
        } catch (e) {
          // already stopped
        }
      }
    }
    try {
      this.node.disposeNode();
    } catch (e) {
      // ignore
    }
    this.closingBySelf = false;
  }
}
