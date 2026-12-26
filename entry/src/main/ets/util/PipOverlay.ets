/**
 * Picture-in-Picture live progress window. While the task runs in background
 * (controlling other apps), this small system PiP window stays visible on top
 * with the live action trajectory; after the task ends it shows the agent's
 * final reply for a few seconds before closing.
 *
 * The window asks the system for the small PiP preset (defaultWindowSizeType
 * = 1) and uses a compact layout to occupy as little of the screen as
 * possible. (HarmonyOS forbids calling startPiP while the app is in the
 * background, so the window cannot be stopped/restarted around screenshots.)
 */
import { PiPWindow, BuilderNode, NodeController, FrameNode, UIContext } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';

export class PipProgress {
  title: string = 'Skydive OHOS';
  status: string = '';
  actions: string[] = [];
  result: string = '';
  hint: string = '';

  constructor(title: string = 'Skydive OHOS', status: string = '', actions: string[] = [],
    result: string = '', hint: string = '') {
    this.title = title;
    this.status = status;
    this.actions = actions;
    this.result = result;
    this.hint = hint;
  }
}

@Builder
function pipView(p: PipProgress) {
  Column() {
    Text(p.title)
      .fontSize(11)
      .fontWeight(FontWeight.Bold)
      .fontColor('#FFFFFF')
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .width('100%')
    if (p.status.length > 0) {
      Text(p.status)
        .fontSize(10)
        .fontColor('#D8E6FF')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 2 })
        .width('100%')
    }
    if (p.actions.length > 0) {
      Column({ space: 1 }) {
        ForEach(p.actions, (line: string, index: number) => {
          Text(line)
            .fontSize(9)
            .fontColor(line.startsWith('✗') ? '#FFB4B4' : '#C9D6EC')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }, (line: string, index: number) => `${index}-${line}`)
      }
      .width('100%')
      .margin({ top: 2 })
    }
    if (p.result.length > 0) {
      Text(p.result)
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor('#FFFFFF')
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 3 })
        .width('100%')
    }
    if (p.hint.length > 0) {
      Text(p.hint)
        .fontSize(9)
        .fontColor('#9FB4D6')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 2 })
        .width('100%')
    }
  }
  .width('100%')
  .height('100%')
  .padding({ left: 8, right: 8, top: 5, bottom: 5 })
  .backgroundColor('#E6000000')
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
  lastError: string = '';

  isActive(): boolean {
    return this.active;
  }

  async start(context: common.UIAbilityContext, xController: XComponentController,
    initial: PipProgress): Promise<boolean> {
    if (this.active) {
      this.update(initial);
      return true;
    }
    try {
      if (!PiPWindow.isPiPEnabled()) {
        this.lastError = '系统画中画未开启';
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
      return true;
    } catch (e) {
      this.lastError = (e as Error).message;
      this.controller = null;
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
