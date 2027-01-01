/**
 * Display-only Picture-in-Picture window for Skydive's spoken text replies.
 *
 * Voice input is exclusively handled by the floating ball (FlashBall); this PiP
 * never has microphone controls or voice entry callbacks. It stays on top while
 * Skydive runs and shows what Skydive is saying (streamed text / text1 replies),
 * plus a compact status line.
 */
import { PiPWindow, BuilderNode, NodeController, FrameNode, UIContext } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';

export class PipProgress {
  title: string = 'Skydive';
  status: string = '';
  actions: string[] = [];
  result: string = '';
  hint: string = '';
  speech: string = '';

  constructor(title: string = 'Skydive', status: string = '', actions: string[] = [],
    result: string = '', hint: string = '', speech: string = '') {
    this.title = title;
    this.status = status;
    this.actions = actions;
    this.result = result;
    this.hint = hint;
    this.speech = speech;
  }
}

@Builder
function pipView(p: PipProgress) {
  Column() {
    Row() {
      Text(p.title)
        .fontSize(11)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      if (p.status.length > 0) {
        Text(p.status)
          .fontSize(9)
          .fontColor('#8CC4FF')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ left: 6 })
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)

    if (p.speech.length > 0) {
      Text(p.speech)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF')
        .maxLines(5)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 5 })
        .width('100%')
    } else if (p.result.length > 0) {
      Text(p.result)
        .fontSize(12)
        .fontColor('#FFFFFF')
        .maxLines(5)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 5 })
        .width('100%')
    } else {
      Text('Skydive 说话时会在画中画显示')
        .fontSize(11)
        .fontColor('#B8C4D9')
        .margin({ top: 5 })
        .width('100%')
    }
  }
  .width('100%')
  .height('100%')
  .padding({ left: 10, right: 10, top: 8, bottom: 8 })
  .backgroundColor('#E6141A26')
  .alignItems(HorizontalAlign.Start)
  .justifyContent(FlexAlign.Center)
}

class PipNodeController extends NodeController {
  private builder: BuilderNode<[PipProgress]> | null = null;
  private state: PipProgress = new PipProgress();

  makeNode(uiContext: UIContext): FrameNode | null {
    this.builder = new BuilderNode<[PipProgress]>(uiContext);
    this.builder.build(wrapBuilder<[PipProgress]>(pipView), this.state);
    return this.builder.getFrameNode();
  }

  update(state: PipProgress): void {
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

export class PipOverlay {
  private controller: PiPWindow.PiPController | null = null;
  private node: PipNodeController = new PipNodeController();
  private active: boolean = false;
  private current: PipProgress = new PipProgress();
  private starting: boolean = false;
  lastError: string = '';

  isActive(): boolean {
    return this.active || this.starting;
  }

  async start(context: common.UIAbilityContext, xController: XComponentController,
    initial: PipProgress): Promise<boolean> {
    if (this.active || this.starting) {
      this.update(initial);
      return this.active || this.starting;
    }
    this.starting = true;
    try {
      if (!PiPWindow.isPiPEnabled()) {
        this.lastError = '系统画中画未开启';
        this.starting = false;
        return false;
      }
      this.current = initial;
      this.node.update(initial);
      const config: PiPWindow.PiPConfiguration = {
        context: context,
        componentController: xController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_PLAY,
        contentWidth: 1280,
        contentHeight: 720,
        customUIController: this.node,
        defaultWindowSizeType: 1
      };
      const controller = await PiPWindow.create(config);
      this.controller = controller;
      controller.on('stateChange', (state: PiPWindow.PiPState, _reason: string) => {
        if (state === PiPWindow.PiPState.STOPPED) {
          this.active = false;
        }
      });
      await controller.startPiP();
      this.active = true;
      this.starting = false;
      return true;
    } catch (e) {
      this.lastError = (e as Error).message;
      this.controller = null;
      this.starting = false;
      return false;
    }
  }

  update(progress: PipProgress): void {
    this.current = progress;
    if (this.active) {
      try {
        this.node.update(progress);
      } catch (e) {
        // update must never break the task
      }
    }
  }

  async stop(): Promise<void> {
    this.starting = false;
    const c = this.controller;
    this.controller = null;
    this.active = false;
    if (c !== null) {
      try {
        await c.stopPiP();
      } catch (e) {
        // already stopped
      }
      try {
        c.off('stateChange');
      } catch (e) {
        // ignore
      }
    }
    try {
      this.node.disposeNode();
    } catch (e) {
      // ignore
    }
  }
}
