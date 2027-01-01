/**
 * Uninterrupted on-device phone agent loop.
 *
 * Each turn: capture a fresh screenshot -> ask DeepSeek for one phone action
 * -> validate -> execute immediately -> feed back the receipt -> next turn.
 * There is no decision discarding on focus/frame changes, no waiting for the
 * window to become stable, no fresh-frame fence rejection, no replay/click-
 * stall/launch deferral and no re-plan interruption. Only the user Stop, model
 * ask/finish, real fatal errors and the per-phase turn bound end a phase.
 */
import { Cmd, Decision, Metrics, Receipt } from '../model/Types';
import { ActionFormatError, describe, fingerprint } from './Actions';
import { FlashClient, FlashContext } from './FlashClient';
import { Picture } from './Fence';
import { Failure, QuestionError, RunBook, RunReport, StoppedError, TrajectoryTurn, transient } from './RunBook';
import { Zoom } from './Zoom';
import { encodeRgbJpeg } from '../control/ImageTools';
import { OhosDevice } from '../control/OhosDevice';
import { UiTreeResult } from '../control/UiTree';
import {
  UI_TREE_ATTACHED_PROMPT, UI_TREE_DISABLED_PROMPT, UI_TREE_ON_DEMAND_PROMPT, WEB_TOOLS_DISABLED_PROMPT, WEB_TOOLS_PROMPT
} from './Prompt';
import { WebToolOutcome, webError } from './WebTools';
import { RgbImage } from './Image';

export const FOCUS_ABORT_MESSAGE = '前景窗口已切换';

class EncodedFrame {
  image: RgbImage;
  jpeg: Uint8Array;

  constructor(image: RgbImage, jpeg: Uint8Array) {
    this.image = image;
    this.jpeg = jpeg;
  }
}

class InspectPoint {
  x: number;
  y: number;

  constructor(x: number, y: number) {
    this.x = x;
    this.y = y;
  }
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, Math.max(0, ms));
  });
}

function labelOf(cmd: Cmd): string {
  return describe(cmd).substring(0, 160);
}

let commandSeq = 0;

function nextCommandId(): string {
  commandSeq += 1;
  const rnd = Math.floor(Math.random() * 0xffffff).toString(36);
  return `c-${Date.now().toString(36)}-${commandSeq.toString(36)}-${rnd}`;
}

export class RunOptions {
  mode: string = 'auto'; // auto | preview
  maxTurns: number = 512;
  /** Wait after each executed action before the next screenshot (milliseconds). */
  actionDelayMs: number = 200;
  /** Editable system prompt; empty means use the built-in default. */
  systemPrompt: string = '';
  /** Manual switch: attach a compact UI control tree to each observation. */
  uiTreeEnabled: boolean = true;
  /** Skydive thinking depth: off | low | high | max. */
  thinkingEffort: string = 'off';
  /** Allow web_search / web_fetch actions in Skydive mode. */
  webToolsEnabled: boolean = true;
}

function clockNow(): string {
  const d = new Date();
  const two = (n: number): string => n < 10 ? `0${n}` : `${n}`;
  return `${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`;
}

export async function runTask(task: string, device: OhosDevice, model: FlashClient, book: RunBook,
  report: RunReport, options: RunOptions, isCancelled: () => boolean,
  isPaused?: () => boolean, takeSupplement?: () => string): Promise<string> {
  if (task.trim().length === 0) {
    throw new Error('请输入任务');
  }
  let currentTask = task;
  const history: string[] = book.recent();
  const attempts = new FailureCounter();
  let inspect: InspectPoint | null = null;
  let encoded: EncodedFrame | null = null;
  let treeRequested = false;
  let webResultText = '';
  const ensureRunning = (): void => {
    if (isCancelled()) {
      throw new StoppedError();
    }
  };
  // Cooperative pause (only used by LAN pause): holds between turns/actions
  // until resumed or stopped. Never discards a decision or waits for frames.
  const hold = async (): Promise<void> => {
    while (isPaused !== undefined && isPaused()) {
      await sleep(120);
      ensureRunning();
    }
    ensureRunning();
  };
  const feedback = (failure: Failure, cmd: Cmd | null): void => {
    attempts.increment();
    book.setActionError(failure.toErrorInfo(cmd, attempts.count));
    report.debug(`反馈给 DeepSeek · ${failure.code} · ${failure.detail}`);
  };
  // Wait after an action so the next screenshot is not taken mid-transition.
  const settleAfterAction = async (): Promise<void> => {
    const delay = options.actionDelayMs;
    if (delay > 0) {
      await sleep(delay);
    }
    ensureRunning();
  };
  // Semantic trajectory entry for each round (no screenshots/images).
  const emitTurn = (turnNo: number, kind: string, action: string, ok: boolean, elapsedMs: number,
    detail: string): void => {
    const step = new TrajectoryTurn();
    step.turn = turnNo;
    step.kind = kind;
    step.action = action.length > 160 ? `${action.substring(0, 160)}…` : action;
    step.ok = ok;
    step.elapsed_ms = elapsedMs;
    step.detail = detail.length > 300 ? `${detail.substring(0, 300)}…` : detail;
    step.time = clockNow();
    try {
      report.turn(step);
    } catch (e) {
      // trajectory reporting must never break the loop
    }
  };

  for (let turn = 0; turn < options.maxTurns; turn++) {
    await hold();
    const stepStart = Date.now();
    report.status(`第 ${turn + 1} 步 · 正在截屏`);
    const picture: Picture = await device.capture();
    ensureRunning();
    const captureMs = Date.now() - stepStart;
    const w: number = picture.image.width;
    const h: number = picture.image.height;
    const encodingStarted = Date.now();
    let jpeg: Uint8Array;
    let reused = false;
    if (encoded !== null && encoded.image.samePixels(picture.image) && encoded.image.width === w &&
      encoded.image.height === h) {
      jpeg = encoded.jpeg;
      reused = true;
    } else {
      const fresh: Uint8Array = picture.jpeg !== null && picture.jpeg.length > 0 ? picture.jpeg :
        await encodeRgbJpeg(picture.image, 80);
      encoded = new EncodedFrame(picture.image.clone(), fresh);
      jpeg = fresh;
    }
    report.debug(`第 ${turn + 1} 步 · ${w}×${h} · JPEG ${jpeg.length} 字节 · 截屏 ${captureMs} ms · 编码 ${Date.now() - encodingStarted} ms · 复用 ${reused}`);
    const log = (line: string): void => {
      report.debug(line);
    };
    const requested = Date.now();
    let zoom: Zoom | null = null;
    if (inspect !== null) {
      try {
        zoom = new Zoom(picture.image, inspect.x, inspect.y);
        zoom.jpeg = await encodeRgbJpeg(zoom.image, 93);
      } catch (e) {
        zoom = null;
      }
      inspect = null;
    }
    // Compact UI control tree (same pixel space as the screenshot), fetched
    // only on demand: after the model asks for it with {"action":"ui_tree"}
    // (and only while the manual switch is enabled).
    let treeText = '';
    if (options.uiTreeEnabled && zoom === null && treeRequested) {
      treeRequested = false;
      const treeStart = Date.now();
      let tree: UiTreeResult | null = null;
      try {
        tree = await device.captureUiTree(picture);
      } catch (e) {
        tree = null;
        report.debug(`[控件树] 获取异常：${(e as Error).message}`);
      }
      const treeMs = Date.now() - treeStart;
      if (tree !== null) {
        if (tree.ok && tree.text.length > 0 && tree.kept > 0) {
          treeText = tree.text;
          report.debug(`[控件树] 第 ${turn + 1} 步（按需）${tree.kept}/${tree.total} 节点 · ${tree.bytes} 字节 · 耗时 ${treeMs} ms（shell ${tree.shellMs} ms · 拉取 ${tree.pullMs} ms · 解析 ${tree.parseMs} ms）`);
        } else {
          report.debug(`[控件树] 第 ${turn + 1} 步（按需）未附带（${tree.note.length > 0 ? tree.note : '无可用节点'}）· 耗时 ${treeMs} ms`);
        }
      }
    }
    // Voice interjection ("插队"): fold new user text into the running task
    // without restarting the loop or opening a new session.
    if (takeSupplement !== undefined) {
      const extra = takeSupplement().trim();
      if (extra.length > 0) {
        const corrected = extra.startsWith('用户纠偏');
        currentTask = `${currentTask}\n${extra}`;
        book.progress(corrected ? '目标已修正，旧动作失效，请按新要求检查当前界面。' :
          '已收到用户补充，请检查当前界面。', '');
        report.status(`${corrected ? '已收到用户纠偏' : '已收到用户补充'} · ${extra.replace(/\s+/g, ' ').substring(0, 60)}`);
        report.debug(`${corrected ? '用户纠偏' : '用户补充'}已并入当前任务 · ${extra}`);
        emitTurn(turn + 1, 'supplement', corrected ? '用户修正目标' : '用户追加要求', true, 0, extra);
      }
    }
    const notes = book.context();
    const context = new FlashContext();
    context.preview = options.mode === 'preview';
    context.zoom = zoom;
    context.notes = notes;
    context.actionError = book.actionError();
    context.systemPrompt = options.systemPrompt;
    context.thinkingEffort = options.thinkingEffort;
    context.webResult = webResultText;
    context.webHint = options.webToolsEnabled ? WEB_TOOLS_PROMPT : WEB_TOOLS_DISABLED_PROMPT;
    if (treeText.length > 0) {
      context.uiTree = treeText;
      context.uiTreeHint = UI_TREE_ATTACHED_PROMPT;
    } else if (!options.uiTreeEnabled) {
      context.uiTreeHint = UI_TREE_DISABLED_PROMPT;
    } else {
      context.uiTreeHint = UI_TREE_ON_DEMAND_PROMPT;
    }
    let resultDecision: Decision | null = null;
    let metrics: Metrics | null = null;
    let inferError: Error | null = null;
    try {
      const pair = await model.decide(currentTask, jpeg, w, h, history, log, context, () => isCancelled());
      resultDecision = pair[0];
      metrics = pair[1];
    } catch (e) {
      inferError = e as Error;
    }
    ensureRunning();
    if (inferError !== null) {
      if (inferError instanceof ActionFormatError) {
        const invalid = inferError;
        let kindCmd: Cmd | null = null;
        if (invalid.kind.length > 0) {
          kindCmd = new Cmd();
          kindCmd.type = invalid.kind;
        }
        feedback(Failure.rejected('invalid_action', invalid.detail), kindCmd);
        emitTurn(turn + 1, 'error', '动作格式无效', false, 0, invalid.detail);
        continue;
      }
      if (attempts.transientRetries < 2 && transient(inferError)) {
        attempts.transientRetries += 1;
        log(`请求失败，未执行动作。重新截屏后重试 ${attempts.transientRetries}/2`);
        emitTurn(turn + 1, 'error', `模型请求失败（重试 ${attempts.transientRetries}/2）`, false, 0,
          inferError.message);
        await sleep(300);
        ensureRunning();
        continue;
      }
      throw inferError;
    }
    attempts.transientRetries = 0;
    const timing = metrics as Metrics;
    const decision = resultDecision as Decision;
    report.debug(`首段正文 ${timing.first_content_ms} ms · 决策 ${timing.total_ms} ms`);
    report.timing(`首字 ${timing.first_content_ms} ms  ·  决策 ${timing.total_ms} ms`);
    if (decision.kind !== 'web_search' && decision.kind !== 'web_fetch') {
      webResultText = '';
    }

    if (decision.kind === 'finish') {
      emitTurn(turn + 1, 'finish', '完成任务', true, 0, decision.text);
      return decision.text;
    }
    if (decision.kind === 'ask') {
      emitTurn(turn + 1, 'ask', '向用户提问', false, 0, decision.text);
      throw new QuestionError(decision.text);
    }
    if (decision.kind === 'inspect') {
      inspect = new InspectPoint(decision.x, decision.y);
      log(`局部高清检查 · (${decision.x}, ${decision.y})`);
      emitTurn(turn + 1, 'inspect', `局部查看 (${decision.x}, ${decision.y})`, true, 0, '');
      history.push(`Inspect requested at (${decision.x},${decision.y})`);
      continue;
    }
    if (decision.kind === 'ui_tree') {
      if (!options.uiTreeEnabled) {
        log('模型请求控件树，但控件树已关闭');
        emitTurn(turn + 1, 'inspect', '请求控件树（已关闭）', false, 0, '');
        history.push('Control tree is disabled by the user; rely on the screenshot.');
        continue;
      }
      treeRequested = true;
      log('模型请求控件树，下一轮附带');
      emitTurn(turn + 1, 'inspect', '请求控件树', true, 0, '');
      history.push('Control tree requested; it will be attached to the next observation.');
      continue;
    }
    if (decision.kind === 'web_search' || decision.kind === 'web_fetch') {
      const isSearch = decision.kind === 'web_search';
      const target = decision.text;
      const clippedTarget = target.length > (isSearch ? 50 : 70) ?
        `${target.substring(0, isSearch ? 50 : 70)}…` : target;
      const label = isSearch ? `联网搜索 · ${clippedTarget}` : `打开网页 · ${clippedTarget}`;
      if (!options.webToolsEnabled) {
        log('模型请求联网工具，但联网工具已关闭');
        emitTurn(turn + 1, 'web', `${label}（已关闭）`, false, 0, '联网工具已关闭');
        history.push('Web tools are disabled by the user; rely on the screenshot and other actions.');
        continue;
      }
      report.status(isSearch ? '联网搜索中…' : '正在读取网页…');
      const webStarted = Date.now();
      let outcome: WebToolOutcome;
      try {
        outcome = isSearch ? await model.webSearch(target) : await model.webFetch(target);
      } catch (e) {
        outcome = webError(decision.kind, target, `联网工具异常：${(e as Error).message}`);
      }
      ensureRunning();
      const webElapsed = Date.now() - webStarted;
      webResultText = outcome.text;
      report.action(label, outcome.ok, webElapsed);
      emitTurn(turn + 1, 'web', label, outcome.ok, webElapsed, outcome.text);
      log(`联网工具 · ${decision.kind} · ${outcome.ok ? '成功' : '失败'} · ${webElapsed} ms · ${outcome.text.length} 字符`);
      history.push(`Web tool ${decision.kind} ${outcome.ok ? 'completed' : 'failed'}; its result is attached as web_result for the next decision.`);
      continue;
    }
    if (decision.kind === 'progress') {
      book.progress(decision.step, decision.note);
      report.status(decision.step);
      emitTurn(turn + 1, 'progress', decision.step, true, 0, decision.note);
      history.push(`Milestone: ${decision.step}`);
      continue;
    }
    if (decision.kind === 'wait') {
      log('模型请求等待，稍后重新截屏');
      emitTurn(turn + 1, 'wait', '等待界面刷新', true, 0, '');
      const waitMs = options.actionDelayMs > 150 ? options.actionDelayMs : 150;
      await sleep(waitMs);
      ensureRunning();
      continue;
    }
    const cmd = decision.cmd as Cmd;
    const description = describe(cmd);
    if (options.mode === 'preview') {
      emitTurn(turn + 1, 'ask', '请求下一步指导', false, 0, description);
      throw new QuestionError(`建议下一步 · ${description}。你可以操作后告诉我继续，或切换到自动执行。`);
    }
    await hold();
    const id = nextCommandId();
    report.status(`执行中 · ${description}`);
    const dispatch = Date.now();
    log(`执行 · ${description}`);
    book.pending(cmd);
    let receipt: Receipt;
    try {
      receipt = await device.execute(cmd, picture, id);
    } catch (e) {
      ensureRunning();
      const failure = Failure.rejected('execution_failed', `执行异常：${(e as Error).message}`, true);
      book.receipt(cmd, false);
      const elapsedErr = Date.now() - dispatch;
      report.action(labelOf(cmd), false, elapsedErr);
      emitTurn(turn + 1, 'act', description, false, elapsedErr, failure.detail);
      feedback(failure, cmd);
      await settleAfterAction();
      continue;
    }
    const actionElapsed = Date.now() - dispatch;
    ensureRunning();
    await settleAfterAction();
    const ok = receipt.command_id === id && receipt.status === 'succeeded';
    book.receipt(cmd, ok);
    report.action(labelOf(cmd), ok, actionElapsed);
    log(`回执 · ${receipt.status} · 输入 ${actionElapsed} ms · 本步 ${Date.now() - stepStart} ms`);
    if (!ok) {
      const failure = Failure.fromReceipt(receipt, id);
      emitTurn(turn + 1, 'act', description, false, actionElapsed, failure.detail);
      feedback(failure, cmd);
      continue;
    }
    emitTurn(turn + 1, 'act', description, true, actionElapsed, receipt.status);
    attempts.reset();
    book.progressed();
    if (cmd.type === 'input_text') {
      history.push(`Input delivered: ${description}. Verify the result before continuing, do not retype it.`);
    } else {
      history.push(`Input delivered: ${JSON.stringify(cmd.toJson())}`);
    }
  }
  throw new QuestionError(`已完成本阶段 ${options.maxTurns} 轮，请补充要求或继续下一阶段`);
}

class FailureCounter {
  count: number = 0;
  transientRetries: number = 0;

  increment(): void {
    this.count += 1;
  }

  reset(): void {
    this.count = 0;
  }
}

/** Preview-mode single decision used by the "only suggest" option. */
export function describeDecision(decision: Decision): string {
  if (decision.kind === 'act' && decision.cmd !== null) {
    return describe(decision.cmd);
  }
  if (decision.kind === 'finish' || decision.kind === 'ask') {
    return decision.text;
  }
  return decision.kind;
}

/** Mark unused history formatting helper referenced by diagnostics. */
export function actionFingerprint(cmd: Cmd): string {
  return fingerprint(cmd);
}
