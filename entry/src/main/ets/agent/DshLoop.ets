/**
 * DSH background mode driven by the embedded dsh-Go engine.
 *
 * The engine (Node + DSH web, packaged in this HAP) runs a real coding/agent
 * loop with its own workspace, bash/file tools and built-in web_search /
 * web_fetch. This module creates a DSH session, forwards the task as a prompt,
 * follows the session event stream, mirrors tool calls and replies into the
 * Skydive trajectory, and returns the final assistant text to the chat UI.
 *
 * No screenshots and no phone input are involved; the phone stays under the
 * user's control while DSH works in the background.
 */
import common from '@ohos.app.ability.common';
import { util } from '@kit.ArkTS';
import { RunOptions } from './AgentLoop';
import { QuestionError, RunReport, StoppedError, TrajectoryTurn } from './RunBook';
import { DshEngine, DshEngineInfo } from '../dsh/DshEngine';
import { DshHostClient, DshMuxConnection, DshRpcError, DshStreamHandler, DshHostEventHandler } from '../dsh/DshClient';
import {
  clipText,
  DshToolCallInfo,
  DshTurnSink,
  DshTurnState,
  dshReasoningEffort,
  HostEventFrame,
  jsonStringArray,
  jsonStringField,
  summarizeToolArgs
} from '../dsh/DshProtocol';

const DSH_CREDENTIAL_REF = 'DEEPSEEK_API_KEY';
const POLL_MS = 200;
const SNAPSHOT_TIMEOUT_MS = 15000;

export interface DshLoopEnv {
  context: common.Context;
  apiKey: string;
  engineSessionId: string;
  setEngineSessionId: (id: string) => void;
}

interface CreateSessionRequest {
  cwd?: string;
  sessionId?: string;
}

interface CreateSessionArgs {
  request: CreateSessionRequest;
}

interface SelectModelRequest {
  sessionId: string;
  provider: string;
  model: string;
  reasoningEffort?: string;
}

interface SelectModelArgs {
  request: SelectModelRequest;
}

interface PromptContent {
  type: string;
  text: string;
}

interface PromptRequest {
  requestId: string;
  sessionId: string;
  mode: string;
  content: PromptContent[];
}

interface PromptArgs {
  request: PromptRequest;
}

interface SessionIdRequest {
  sessionId: string;
}

interface SessionIdArgs {
  request: SessionIdRequest;
}

interface AddressWire {
  kind: string;
  sessionId: string;
}

interface TurnWindowWire {
  minMessages: number;
  minTurns: number;
}

interface FollowRequestWire {
  address: AddressWire;
  assistantStream: boolean;
  maxMessages: number;
  turnWindow: TurnWindowWire;
}

interface FollowArgs {
  request: FollowRequestWire;
}

interface SessionCreatedWire {
  sessionId?: string;
}

interface ModelSelectionWire {
  provider?: string;
  model?: string;
}

interface ModelInfoWire {
  id?: string;
}

interface ModelGroupWire {
  id?: string;
  models?: ModelInfoWire[];
}

interface ModelCatalogWire {
  default?: ModelSelectionWire;
  groups?: ModelGroupWire[];
}

interface CredentialArgs {
  ref: string;
  value: string;
}

interface CredentialDescribeArgs {
  refs: string[];
}

interface EventsOutcomeError {
  name: string;
  message: string;
  code?: string;
}

interface EventsOutcome {
  kind: string;
  value?: string;
  error?: EventsOutcomeError;
}

interface EventsResultArgs {
  clientId: string;
  eventId: string;
  outcome: EventsOutcome;
}

class DshTurnOutcome {
  kind: string = '';
  error: string = '';
  text: string = '';
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout(resolve, Math.max(0, ms));
  });
}

function clockNow(): string {
  const d = new Date();
  const two = (n: number): string => n < 10 ? `0${n}` : `${n}`;
  return `${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`;
}

type EmitTurnFn = (turnNo: number, kind: string, action: string, ok: boolean, elapsedMs: number,
  detail: string) => void;

/** Follows one DSH session turn, mirroring events into the Skydive trajectory. */
class DshTurnDriver implements DshStreamHandler, DshHostEventHandler, DshTurnSink {
  readonly state: DshTurnState = new DshTurnState();
  sessionError: string = '';
  private client: DshHostClient;
  private sessionId: string;
  private report: RunReport;
  private log: (line: string) => void;
  private emitTurn: EmitTurnFn;
  private clientId: string = '';
  private donePromise: Promise<DshTurnOutcome>;
  private resolveDone: ((outcome: DshTurnOutcome) => void) | null = null;
  private snapshotPromise: Promise<boolean>;
  private snapshotResolve: ((ok: boolean) => void) | null = null;
  private snapshotSettled: boolean = false;
  private finished: boolean = false;
  private turnCounter: number = 0;
  private lastStatusAt: number = 0;
  private stepStartedAt: number = Date.now();
  private toolStarts: Map<string, number> = new Map<string, number>();

  constructor(client: DshHostClient, sessionId: string, report: RunReport, log: (line: string) => void,
    emitTurn: EmitTurnFn) {
    this.client = client;
    this.sessionId = sessionId;
    this.report = report;
    this.log = log;
    this.emitTurn = emitTurn;
    this.donePromise = new Promise<DshTurnOutcome>((resolve: (outcome: DshTurnOutcome) => void): void => {
      this.resolveDone = resolve;
    });
    this.snapshotPromise = new Promise<boolean>((resolve: (ok: boolean) => void): void => {
      this.snapshotResolve = resolve;
    });
  }

  nextTurn(): number {
    this.turnCounter += 1;
    return this.turnCounter;
  }

  isFinished(): boolean {
    return this.finished;
  }

  done(): Promise<DshTurnOutcome> {
    return this.donePromise;
  }

  setClientId(clientId: string): void {
    if (clientId.length > 0) {
      this.clientId = clientId;
    }
  }

  waitSnapshot(timeoutMs: number): Promise<void> {
    if (this.state.snapshotSeen) {
      return Promise.resolve();
    }
    if (this.finished) {
      return Promise.reject(new Error(this.sessionError.length > 0 ? this.sessionError : 'DSH 会话流已结束'));
    }
    return new Promise<void>((resolve: () => void, reject: (error: Error) => void): void => {
      let settled = false;
      const timer = setTimeout((): void => {
        if (!settled) {
          settled = true;
          reject(new Error('DSH 会话流未就绪（等待快照超时）'));
        }
      }, Math.max(1000, timeoutMs));
      this.snapshotPromise.then((ok: boolean): void => {
        if (settled) {
          return;
        }
        settled = true;
        clearTimeout(timer);
        if (ok) {
          resolve();
        } else {
          reject(new Error(this.sessionError.length > 0 ? this.sessionError : 'DSH 会话流打开失败'));
        }
      });
    });
  }

  private settleSnapshot(ok: boolean): void {
    if (this.snapshotSettled) {
      return;
    }
    this.snapshotSettled = true;
    const resolve = this.snapshotResolve;
    this.snapshotResolve = null;
    if (resolve !== null) {
      resolve(ok);
    }
  }

  private finish(kind: string, error: string): void {
    if (this.finished) {
      return;
    }
    this.finished = true;
    this.settleSnapshot(false);
    const outcome = new DshTurnOutcome();
    outcome.kind = kind;
    outcome.error = error;
    outcome.text = this.state.answer();
    const resolve = this.resolveDone;
    this.resolveDone = null;
    if (resolve !== null) {
      resolve(outcome);
    }
  }

  // ---- DshStreamHandler (session/follow) ----

  onItem(valueJson: string): void {
    this.state.consume(valueJson, this);
    if (this.state.snapshotSeen) {
      this.settleSnapshot(true);
    }
    if (this.state.turnEnded && !this.finished) {
      this.finish(this.state.turnEndKind, this.state.turnEndError);
    }
  }

  onError(code: string, message: string): void {
    const text = `DSH 会话流中断（${code}）：${message}`;
    if (!this.state.snapshotSeen) {
      this.sessionError = text;
      this.finish('error', text);
      return;
    }
    this.finish('error', text);
  }

  onEnd(): void {
    if (!this.state.snapshotSeen) {
      this.sessionError = 'DSH 会话流已结束';
      this.finish('error', this.sessionError);
      return;
    }
    this.finish('error', 'DSH 会话流已结束');
  }

  // ---- DshHostEventHandler ($events) ----

  onHostEvent(frame: HostEventFrame): void {
    if (frame.type === 'ready') {
      this.setClientId(frame.clientId);
      return;
    }
    if (frame.type === 'waterfall') {
      if (frame.agentId.length > 0 && frame.agentId !== this.sessionId) {
        return;
      }
      if (frame.event === 'approval/request') {
        this.handleApproval(frame);
      } else if (frame.event === 'user-questions/request') {
        this.handleQuestion(frame);
      }
      return;
    }
    if (frame.type === 'emit' && frame.event === 'api-session/error') {
      const args = jsonStringArray(frame.argsJson);
      if (args.length >= 2 && args[0] === this.sessionId) {
        this.sessionError = args[1];
        this.log(`DSH 会话错误：${args[1]}`);
      }
    }
  }

  onDisconnected(reason: string): void {
    this.finish('error', reason);
  }

  private handleApproval(frame: HostEventFrame): void {
    const toolName = jsonStringField(frame.requestJson, 'toolName');
    const reason = jsonStringField(frame.requestJson, 'reason');
    const label = toolName.length > 0 ? toolName : '工具';
    this.emitTurn(this.nextTurn(), 'inspect', `自动批准 · ${label}`, true, 0, clipText(reason, 200));
    this.report.status(`DSH · 已自动批准 ${label}`);
    this.respond(frame.eventId, 'result', 'allowed-once', '');
  }

  private handleQuestion(frame: HostEventFrame): void {
    this.emitTurn(this.nextTurn(), 'inspect', '跳过引擎提问', true, 0, clipText(frame.requestJson, 200));
    this.respond(frame.eventId, 'rejected', '', '后台任务无法向用户提问，请自行做出合理判断并继续');
  }

  private respond(eventId: string, kind: string, value: string, message: string): void {
    if (this.clientId.length === 0 || eventId.length === 0) {
      return;
    }
    const outcome: EventsOutcome = { kind: kind };
    if (kind === 'result') {
      outcome.value = value;
    } else if (kind === 'rejected') {
      const error: EventsOutcomeError = { name: 'UserQuestionError', message: message, code: 'ASK_UNAVAILABLE' };
      outcome.error = error;
    }
    const args: EventsResultArgs = { clientId: this.clientId, eventId: eventId, outcome: outcome };
    this.client.call('$events/result', JSON.stringify(args)).catch((e: Object): void => {
      this.log(`DSH 事件应答失败：${(e as Error).message}`);
    });
  }

  // ---- DshTurnSink (durable events + live stream) ----

  onToolCall(call: DshToolCallInfo): void {
    const summary = summarizeToolArgs(call.arguments);
    const label = call.name.length > 0 ? call.name : '工具';
    this.toolStarts.set(call.callId, Date.now());
    this.emitTurn(this.nextTurn(), 'act', `DSH · ${label}`, true, 0,
      summary.length > 0 ? summary : clipText(call.arguments, 160));
    this.report.status(`DSH · 正在执行 ${label}`);
    this.stepStartedAt = Date.now();
  }

  onToolResult(callId: string, name: string, ok: boolean, text: string): void {
    const started = this.toolStarts.get(callId) ?? 0;
    const elapsed = started > 0 ? Date.now() - started : 0;
    this.toolStarts.delete(callId);
    const label = name.length > 0 ? name : '工具';
    this.report.action(`DSH · ${label}`, ok, elapsed);
    this.emitTurn(this.nextTurn(), 'inspect', `结果 · ${label}`, ok, elapsed, clipText(text, 300));
  }

  onAssistantText(text: string, hasToolCalls: boolean): void {
    const elapsed = Date.now() - this.stepStartedAt;
    const label = hasToolCalls ? 'DSH 步骤' : 'DSH 回复';
    this.emitTurn(this.nextTurn(), 'progress', label, true, elapsed, clipText(text, 240));
    if (!hasToolCalls) {
      this.report.status('DSH · 正在整理答复');
    }
    this.stepStartedAt = Date.now();
  }

  onTextDelta(draft: string, _delta: string): void {
    const now = Date.now();
    if (now - this.lastStatusAt >= 600) {
      this.lastStatusAt = now;
      this.report.status(`DSH · 正在生成（${Array.from(draft).length} 字）`);
    }
  }

  onReasoningDelta(_chars: number): void {
    const now = Date.now();
    if (now - this.lastStatusAt >= 800) {
      this.lastStatusAt = now;
      this.report.status('DSH · 正在思考…');
    }
  }

  onTurnEnd(kind: string, error: string): void {
    this.finish(kind, error);
  }

  onRetry(attempt: number, message: string): void {
    this.log(`DSH 模型请求重试 #${attempt}${message.length > 0 ? ` · ${message}` : ''}`);
    this.report.status('DSH · 模型请求重试中');
  }

  onTitle(title: string): void {
    this.log(`DSH 会话标题：${title}`);
  }
}

async function pushCredential(client: DshHostClient, apiKey: string, log: (line: string) => void): Promise<void> {
  const args: CredentialArgs = { ref: DSH_CREDENTIAL_REF, value: apiKey };
  try {
    await client.call('credentials/set', JSON.stringify(args));
  } catch (e) {
    // Rejected when the launch environment already provides the key; harmless.
    log(`DSH 凭证写入未成功（若环境已提供则忽略）：${(e as Error).message}`);
  }
}

async function readCatalog(client: DshHostClient): Promise<ModelCatalogWire> {
  let raw = '';
  try {
    raw = await client.call('models/catalog', '{}');
  } catch (e) {
    if (!(e instanceof DshRpcError)) {
      throw e as Error;
    }
    raw = await client.call('session/modelCatalog', '{}');
  }
  if (raw.length === 0) {
    return {};
  }
  try {
    return JSON.parse(raw) as ModelCatalogWire;
  } catch (_e) {
    return {};
  }
}

function pickModel(catalog: ModelCatalogWire): ModelSelectionWire | null {
  if (catalog.default !== undefined && catalog.default !== null &&
    catalog.default.provider !== undefined && catalog.default.model !== undefined &&
    catalog.default.provider.length > 0 && catalog.default.model.length > 0) {
    return catalog.default;
  }
  const groups = catalog.groups !== undefined && catalog.groups !== null ? catalog.groups : [];
  for (const group of groups) {
    const id = group.id !== undefined ? group.id : '';
    const models = group.models !== undefined && group.models !== null ? group.models : [];
    if (id.length > 0 && models.length > 0 && models[0].id !== undefined && models[0].id.length > 0) {
      const picked: ModelSelectionWire = { provider: id, model: models[0].id };
      return picked;
    }
  }
  return null;
}

async function selectModel(client: DshHostClient, sessionId: string, selection: ModelSelectionWire,
  thinkingEffort: string, log: (line: string) => void): Promise<void> {
  const provider = selection.provider !== undefined ? selection.provider : '';
  const model = selection.model !== undefined ? selection.model : '';
  if (provider.length === 0 || model.length === 0) {
    return;
  }
  const effort = dshReasoningEffort(thinkingEffort);
  const withEffort: SelectModelArgs = {
    request: { sessionId: sessionId, provider: provider, model: model, reasoningEffort: effort }
  };
  try {
    await client.call('session/selectModel', JSON.stringify(withEffort));
    log(`DSH 模型：${provider}/${model} · 思考深度 ${effort}`);
    return;
  } catch (e) {
    log(`DSH 模型选择（${provider}/${model}，思考 ${effort}）未生效：${(e as Error).message}`);
  }
  const plain: SelectModelArgs = { request: { sessionId: sessionId, provider: provider, model: model } };
  try {
    await client.call('session/selectModel', JSON.stringify(plain));
    log(`DSH 模型：${provider}/${model} · 默认思考深度`);
  } catch (e) {
    log(`DSH 模型选择失败，使用引擎默认模型：${(e as Error).message}`);
  }
}

async function resolveSession(client: DshHostClient, env: DshLoopEnv, workspace: string,
  log: (line: string) => void): Promise<string> {
  if (env.engineSessionId.length > 0) {
    const check: SessionIdArgs = { request: { sessionId: env.engineSessionId } };
    try {
      const raw = await client.call('session/projections', JSON.stringify(check));
      if (raw.length > 0 && raw !== 'null') {
        log(`DSH 复用会话：${env.engineSessionId}`);
        return env.engineSessionId;
      }
    } catch (_e) {
      // fall through to a fresh session
    }
  }
  const args: CreateSessionArgs = { request: { cwd: workspace } };
  const raw = await client.call('session/create', JSON.stringify(args));
  let sessionId = '';
  try {
    const created = JSON.parse(raw) as SessionCreatedWire;
    sessionId = created.sessionId !== undefined ? created.sessionId : '';
  } catch (_e) {
    sessionId = '';
  }
  if (sessionId.length === 0) {
    throw new Error('DSH 引擎未返回会话 ID');
  }
  env.setEngineSessionId(sessionId);
  log(`DSH 会话已创建：${sessionId}`);
  return sessionId;
}

export async function runDshTask(task: string, report: RunReport, options: RunOptions,
  isCancelled: () => boolean, isPaused?: () => boolean, takeSupplement?: () => string,
  env?: DshLoopEnv): Promise<string> {
  if (task.trim().length === 0) {
    throw new Error('请输入任务');
  }
  if (env === undefined) {
    throw new Error('DSH 引擎环境不可用');
  }
  const log = (line: string): void => {
    report.debug(line);
  };
  const emitTurn: EmitTurnFn = (turnNo: number, kind: string, action: string, ok: boolean, elapsedMs: number,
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
    } catch (_e) {
      // trajectory reporting must never break the loop
    }
  };

  report.status('DSH · 准备内嵌引擎');
  const engine = DshEngine.get();
  const info: DshEngineInfo = await engine.ensureStarted(env.context, (text: string): void => {
    report.status(text);
    log(text);
  });
  if (isCancelled()) {
    throw new StoppedError();
  }
  const workspace = engine.workspacePath();
  const client = new DshHostClient(info.baseUrl, info.token);
  await client.login();
  await pushCredential(client, env.apiKey, log);

  const catalog = await readCatalog(client);
  const selection = pickModel(catalog);
  if (selection === null) {
    throw new Error('DSH 引擎没有可用模型，请检查 DeepSeek API Key 是否正确');
  }
  const sessionId = await resolveSession(client, env, workspace, log);
  await selectModel(client, sessionId, selection, options.thinkingEffort, log);
  if (isCancelled()) {
    throw new StoppedError();
  }

  const driver = new DshTurnDriver(client, sessionId, report, log, emitTurn);
  const mux = new DshMuxConnection(info.baseUrl, client.sessionCookie());
  let followStreamId = '';
  try {
    const clientId = await mux.connect(driver);
    driver.setClientId(clientId);
    const follow: FollowArgs = {
      request: {
        address: { kind: 'session', sessionId: sessionId },
        assistantStream: true,
        maxMessages: 500,
        turnWindow: { minMessages: 50, minTurns: 2 }
      }
    };
    followStreamId = mux.openStream('session/follow', JSON.stringify(follow), driver);
    await driver.waitSnapshot(SNAPSHOT_TIMEOUT_MS);
    if (isCancelled()) {
      throw new StoppedError();
    }

    const promptArgs: PromptArgs = {
      request: {
        requestId: util.generateRandomUUID(false),
        sessionId: sessionId,
        mode: 'queue',
        content: [{ type: 'text', text: task }]
      }
    };
    await client.call('session/prompt', JSON.stringify(promptArgs));
    report.status('DSH · 已提交任务');

    let cancelSent = false;
    while (!driver.isFinished()) {
      if (isCancelled() && !cancelSent) {
        cancelSent = true;
        report.status('DSH · 正在取消');
        const cancelArgs: SessionIdArgs = { request: { sessionId: sessionId } };
        try {
          await client.call('session/cancel', JSON.stringify(cancelArgs));
        } catch (e) {
          log(`DSH 取消失败：${(e as Error).message}`);
        }
      }
      if (takeSupplement !== undefined) {
        const extra = takeSupplement().trim();
        if (extra.length > 0) {
          report.status('已收到用户补充');
          log(`用户补充已并入 DSH 对话 · ${extra}`);
          emitTurn(driver.nextTurn(), 'supplement', extra.startsWith('用户纠偏') ? '用户修正目标' : '用户追加要求',
            true, 0, extra);
          const steerArgs: PromptArgs = {
            request: {
              requestId: util.generateRandomUUID(false),
              sessionId: sessionId,
              mode: 'steer',
              content: [{ type: 'text', text: extra }]
            }
          };
          try {
            await client.call('session/prompt', JSON.stringify(steerArgs));
          } catch (e) {
            log(`补充注入失败：${(e as Error).message}`);
          }
        }
      }
      await sleep(POLL_MS);
    }
    const outcome = await driver.done();
    if (isCancelled()) {
      throw new StoppedError();
    }
    if (outcome.kind === 'error') {
      const detail = outcome.error.length > 0 ? outcome.error : (driver.sessionError.length > 0 ? driver.sessionError : '未知错误');
      throw new Error(`DSH 任务失败：${detail}`);
    }
    if (outcome.kind === 'aborted') {
      throw new StoppedError();
    }
    if (outcome.kind === 'blocked' || outcome.kind === 'interrupted') {
      throw new Error(`DSH 任务未完成（${outcome.kind}）${outcome.error.length > 0 ? `：${outcome.error}` : ''}`);
    }
    const text = outcome.text.trim();
    if (text.length === 0) {
      if (driver.sessionError.length > 0) {
        throw new Error(`DSH 任务失败：${driver.sessionError}`);
      }
      throw new Error('DSH 已完成，但没有返回文本内容');
    }
    emitTurn(driver.nextTurn(), 'finish', '完成任务', true, 0, text);
    return text;
  } catch (e) {
    if (e instanceof StoppedError) {
      throw e as StoppedError;
    }
    if (e instanceof QuestionError) {
      throw e as QuestionError;
    }
    throw e as Error;
  } finally {
    if (followStreamId.length > 0) {
      mux.cancelStream(followStreamId);
    }
    await mux.close();
  }
}
