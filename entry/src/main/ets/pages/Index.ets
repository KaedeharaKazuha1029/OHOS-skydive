import { common } from '@kit.AbilityKit';
import { display } from '@kit.ArkUI';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { AppSettings, InputChannel } from '../model/Types';
import { FlashClient } from '../agent/FlashClient';
import { QuestionError, RunBook, RunReport, StoppedError, TrajectoryTurn } from '../agent/RunBook';
import { RunOptions, runTask } from '../agent/AgentLoop';
import { DshLoopEnv, runDshTask } from '../agent/DshLoop';
import { RelaySession, RelayConfig } from '../host/RelaySession';
import { SYSTEM_PROMPT } from '../agent/Prompt';
import { HdcSession } from '../control/HdcSession';
import { Capabilities, OhosDevice } from '../control/OhosDevice';
import {
  ActionView, HistoryView, HubSnapshot, LanHub, MAX_ACTIONS, MessageView, PHASE_COMPLETED, PHASE_FAILED,
  PHASE_IDLE, PHASE_PAUSED, PHASE_RUNNING, PHASE_STOPPING, PHASE_WAITING, SessionBridge
} from '../net/LanHub';
import { LanInfo, LanServer } from '../net/LanServer';
import { isPrivateOrLoopback, LAN_PORT } from '../net/HttpWire';
import { kindLabel, LogLine, RunLog } from '../util/RunLog';
import { SettingsStore } from '../util/SettingsStore';
import { runSelfTest } from '../util/SelfTest';
import { PipOverlay, PipProgress } from '../util/PipOverlay';
import { BackgroundKeeper } from '../util/BackgroundKeeper';
import { FlashBall } from '../voice/FlashBall';
import { SpeechInput } from '../voice/SpeechInput';

interface ChannelOption {
  value: string;
  label: string;
}

const CHANNEL_OPTIONS: ChannelOption[] = [
  { value: InputChannel.AUTO, label: '自动' },
  { value: InputChannel.UITEST, label: 'uitest' },
  { value: InputChannel.UINPUT, label: 'uinput' }
];

interface EffortOption {
  value: string;
  label: string;
}

const THINKING_OPTIONS: EffortOption[] = [
  { value: 'off', label: '关' },
  { value: 'low', label: '低' },
  { value: 'high', label: '高' },
  { value: 'max', label: '最大' }
];

// skydive-flash conventions: model image keeps the shorter side at 720 px.
const MODEL_SHORT_SIDE = 720;
const DEFAULT_MAX_TURNS = 512;
const MIN_MAX_TURNS = 1;
const MAX_MAX_TURNS = 2048;
const SENT_FLASH_MS = 3000;
const RESULT_HOLD_MS = 12000;
const MAX_SESSIONS = 30;
const MAX_SESSION_MESSAGES = 200;

/** Appends recognized speech to the existing draft without adding stray spaces for Chinese. */
function appendSpeechText(base: string, addition: string): string {
  const text = addition.trim();
  if (text.length === 0) {
    return base;
  }
  if (base.length === 0) {
    return text;
  }
  if (/\s$/.test(base)) {
    return base + text;
  }
  const last = base.charAt(base.length - 1);
  const first = text.charAt(0);
  const needSpace = /[A-Za-z0-9]/.test(last) && /[A-Za-z0-9]/.test(first);
  return base + (needSpace ? ' ' : '') + text;
}

class ChatItem {
  id: number = 0;
  role: string = 'user'; // user | agent
  kind: string = 'text'; // text | trace | result | info | error
  title: string = '';
  text: string = '';
  lines: string[] = [];
  turns: TrajectoryTurn[] = [];
  time: string = '';
  rev: number = 0;
  open: boolean = false;
}

class SessionRecord {
  id: string = '';
  hubId: string = '';
  title: string = '新会话';
  createdAt: string = '';
  updatedAt: string = '';
  instruction: string = '';
  state: string = '空闲'; // 空闲 | 执行中 | 已完成 | 等待回复 | 出错 | 已停止
  result: string = '';
  messages: ChatItem[] = [];
  notes: string[] = [];
  runSeq: number = 0;
  rev: number = 0;
  mode: string = 'skydive'; // skydive | dsh
  dshSessionId: string = ''; // embedded DSH engine session for this chat session
}

/** Local run report: logs everything and feeds structured trajectory turns to the chat. */
class LocalRunReporter implements RunReport {
  private log: RunLog;
  private onTurn: (step: TrajectoryTurn) => void;

  constructor(log: RunLog, onTurn: (step: TrajectoryTurn) => void) {
    this.log = log;
    this.onTurn = onTurn;
  }

  status(text: string): void {
    this.log.status(text);
  }

  debug(text: string): void {
    this.log.debug(text);
  }

  timing(text: string): void {
    this.log.timing(text);
  }

  action(label: string, ok: boolean, elapsedMs: number): void {
    this.log.action(label, ok, elapsedMs);
  }

  turn(step: TrajectoryTurn): void {
    this.log.turn(step);
    this.onTurn(step);
  }
}

/** Adapter connecting the LAN protocol hub to the page's shared session controller. */
class IndexSessionBridge implements SessionBridge {
  private snapshotFn: () => HubSnapshot;
  private startFn: (text: string) => string;
  private followFn: (text: string, correct: boolean) => string;
  private openFn: (id: string) => string;
  private pauseFn: () => string;
  private resumeFn: () => string;
  private stopFn: () => string;
  private noteFn: (text: string) => string;

  constructor(snapshotFn: () => HubSnapshot, startFn: (text: string) => string,
    followFn: (text: string, correct: boolean) => string, openFn: (id: string) => string,
    pauseFn: () => string, resumeFn: () => string, stopFn: () => string,
    noteFn: (text: string) => string) {
    this.snapshotFn = snapshotFn;
    this.startFn = startFn;
    this.followFn = followFn;
    this.openFn = openFn;
    this.pauseFn = pauseFn;
    this.resumeFn = resumeFn;
    this.stopFn = stopFn;
    this.noteFn = noteFn;
  }

  snapshotState(): HubSnapshot {
    return this.snapshotFn();
  }

  startTask(text: string): string {
    return this.startFn(text);
  }

  followUp(text: string, correct: boolean): string {
    return this.followFn(text, correct);
  }

  openSession(id: string): string {
    return this.openFn(id);
  }

  pauseRun(): string {
    return this.pauseFn();
  }

  resumeRun(): string {
    return this.resumeFn();
  }

  stopRun(): string {
    return this.stopFn();
  }

  addNote(text: string): string {
    return this.noteFn(text);
  }
}

@Entry
@Component
struct Index {
  @State taskText: string = '';
  @State endpoint: string = '';
  @State apiKey: string = '';
  @State maxTurnsInput: string = '512';
  @State actionDelayInput: string = '200';
  @State promptText: string = '';
  @State uiTreeEnabled: boolean = true;
  @State thinkingEffort: string = 'off';
  @State webToolsEnabled: boolean = true;
  @State agentMode: string = 'skydive';
  @State backendMode: string = 'deepseek';
  @State relayKey: string = '';
  @State relayEndpoint: string = 'https://api.7maoo.com';
  @State channel: string = InputChannel.AUTO;
  @State statusText: string = '空闲';
  @State statusKind: string = 'idle';
  @State hdcText: string = '内嵌 HDC 未启动';
  @State capsText: string = '';
  @State screenText: string = '';
  @State running: boolean = false;
  @State connecting: boolean = false;
  @State showSettings: boolean = false;
  @State sidebarOpen: boolean = false;
  @State sessions: SessionRecord[] = [];
  @State activeSessionId: string = '';
  @State chatItems: ChatItem[] = [];
  @State logItems: LogLine[] = [];
  @State showAllLogs: boolean = false;
  @State lanEnabled: boolean = false;
  @State lanBusy: boolean = false;
  @State lanUrl: string = '';
  @State lanFingerprint: string = '';
  @State lanError: string = '';
  @State lanPhase: string = '';
  @State lanStatus: string = '';
  @State ballEnabled: boolean = false;
  @State ballBusy: boolean = false;
  @State ballError: string = '';
  @State pipManualEnabled: boolean = false;
  @State voiceStatusText: string = '';
  @State voiceListening: boolean = false;
  @State voiceStage: string = 'idle';
  @StorageProp('wantLan') @Watch('onWantLanChanged') wantLan: boolean = false;

  private log: RunLog = new RunLog();
  private keeper: BackgroundKeeper | null = null;
  private store: SettingsStore = new SettingsStore();
  private settings: AppSettings = new AppSettings();
  private session: HdcSession = new HdcSession();
  private device: OhosDevice | null = null;
  private abilityContext: common.UIAbilityContext | null = null;
  private keepAlive: boolean = false;
  private filesDir: string = '';
  private cancelFlag: boolean = false;
  private pipXController: XComponentController = new XComponentController();
  private pipOverlay: PipOverlay = new PipOverlay();
  private pipStatus: string = '';
  private pipActions: string[] = [];
  private pipStopTimer: number = -1;
  private chatScroller: Scroller = new Scroller();
  private chatSeq: number = 0;
  private saveTimer: number = -1;
  private currentBook: RunBook | null = null;
  private liveTrace: ChatItem | null = null;
  private liveSessionId: string = '';
  private ball: FlashBall | null = null;
  private pipSpeechText: string = '';
  private micPausedForSpeech: boolean = false;
  private speech: SpeechInput | null = null;
  private voiceBase: string = '';
  private voiceLiveText: string = '';
  private voiceToggleBusy: boolean = false;
  private voiceRunDetail: string = '';
  private voiceFinalText: string = '';
  private sentFlashTimer: number = -1;
  private lastLaunchError: string = '';
  private localRunActive: boolean = false;
  private pendingSupplements: string[] = [];
  private webRevision: number = 1;
  private runPaused: boolean = false;
  private runStopping: boolean = false;
  private liveRunSeq: number = 0;
  private lastTiming: string = '';
  private lanHub: LanHub | null = null;
  private lanServer: LanServer | null = null;
  private relaySession: RelaySession = new RelaySession();

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.abilityContext = context;
    this.filesDir = context.filesDir;
    this.settings = this.store.load(context);
    // Screen size and image scale are derived automatically, never typed in.
    this.settings.shortSide = MODEL_SHORT_SIDE;
    this.endpoint = this.settings.endpoint;
    this.apiKey = this.settings.apiKey;
    this.channel = this.settings.channel;
    this.maxTurnsInput = `${this.settings.maxTurns}`;
    this.actionDelayInput = `${this.settings.actionDelayMs}`;
    this.uiTreeEnabled = this.settings.uiTreeEnabled;
    this.thinkingEffort = this.settings.thinkingEffort;
    this.webToolsEnabled = this.settings.webToolsEnabled;
    this.agentMode = this.settings.agentMode;
    this.backendMode = this.settings.backendMode;
    this.relayKey = this.settings.relayKey;
    this.relayEndpoint = this.settings.relayEndpoint;
    if (this.settings.systemPrompt.trim().length === 0) {
      this.settings.systemPrompt = SYSTEM_PROMPT;
    }
    this.promptText = this.settings.systemPrompt;
    this.detectScreenSize();
    this.log.configure(this.filesDir);
    this.log.setListener(() => {
      this.logItems = this.log.items().slice();
    });
    this.log.setHook((tag: string, text: string) => {
      this.updatePipFromLog(tag, text);
    });
    this.initSessions();
    this.keeper = new BackgroundKeeper(this.log);
    this.ball = new FlashBall(this.log);
    this.speech = new SpeechInput(
      (state: string, detail: string): void => {
        this.handleSpeechState(state, detail);
      },
      (text: string): void => {
        this.handleSpeechPartial(text);
      },
      (text: string): void => {
        this.handleSpeechFinal(text);
      },
      (message: string): void => {
        this.handleSpeechError(message);
      },
      (line: string): void => {
        this.log.debug(line);
      },
      (chunk: string): void => {
        this.handleStreamingSpeechChunk(chunk);
      });
    this.log.info('Skydive OHOS 启动（端侧代理，无电脑依赖）');
    try {
      this.session.init(this.filesDir, this.settings.hdcPort);
      this.hdcText = '内嵌 HDC 已就绪，等待连接本机无线调试';
    } catch (e) {
      this.hdcText = `内嵌 HDC 启动失败：${(e as Error).message}`;
      this.log.error(this.hdcText);
    }
    this.prefillEndpoint();
    this.maybeRunDiag();
    this.maybeRunLanDiag();
    this.maybeRunWantLan();
  }

  private updatePipFromLog(tag: string, text: string): void {
    if (tag === '状态') {
      this.pipStatus = text;
      if (this.running && this.localRunActive) {
        this.voiceRunDetail = `状态 · ${text}`;
        if (this.voiceStage === 'running') {
          this.updateVoiceEntryUi();
        }
      }
      this.updatePipRunning();
      this.bumpWeb();
      return;
    }
    if (tag === '动作') {
      const parts = text.split(' · ');
      let line = text;
      if (parts.length >= 3) {
        const ok = parts[0] === '成功';
        line = `${ok ? '✓' : '✗'} ${parts[1]} · ${parts[2]}`;
      }
      this.pipActions.push(line);
      if (this.pipActions.length > 4) {
        this.pipActions.shift();
      }
      if (this.running && this.localRunActive) {
        this.voiceRunDetail = `动作 · ${line}`;
        if (this.voiceStage === 'running') {
          this.updateVoiceEntryUi();
        }
      }
      this.updatePipRunning();
      this.bumpWeb();
      return;
    }
    if (tag === '计时') {
      this.lastTiming = text;
      this.bumpWeb();
      return;
    }
    if (tag === '错误' && this.running) {
      this.pipStatus = `出错 · ${text}`;
      if (this.localRunActive) {
        this.voiceRunDetail = `错误 · ${text}`;
        if (this.voiceStage === 'running') {
          this.updateVoiceEntryUi();
        }
      }
      this.updatePipRunning();
      this.bumpWeb();
    }
  }

  /** Increments the revision exposed to the LAN page and refreshes the settings preview. */
  private bumpWeb(): void {
    this.webRevision += 1;
    if (this.lanHub !== null) {
      this.syncLanState();
    }
  }

  private updatePipRunning(): void {
    if (!this.pipOverlay.isActive()) {
      return;
    }
    const status = this.pipStatus.length > 0 ? this.pipStatus : '执行中';
    this.pipOverlay.update(new PipProgress('Skydive', status, [], '', '', this.pipSpeechText));
  }

  private onModelSpeech(text: string): void {
    const clean = text.trim();
    if (clean.length === 0) {
      return;
    }
    this.pipSpeechText = this.pipSpeechText.length > 0 ? `${this.pipSpeechText}\n${clean}` : clean;
    // Keep last 1200 chars so long conversations remain readable.
    if (this.pipSpeechText.length > 1200) {
      this.pipSpeechText = this.pipSpeechText.substring(this.pipSpeechText.length - 1200);
    }
    this.voiceFinalText = clean;
    if (this.pipSpeechText !== '') {
      this.updatePipRunning();
    }
    // Also surface the latest reply into the active chat session.
    const session = this.sessionById(this.liveSessionId);
    if (session !== null) {
      const item = new ChatItem();
      item.id = ++this.chatSeq;
      item.role = 'agent';
      item.kind = 'text';
      item.title = 'Skydive';
      item.text = clean;
      item.time = this.clockNow();
      item.rev = 1;
      session.messages.push(item);
      this.touchSession(session);
      if (session.id === this.activeSessionId) {
        this.chatItems = session.messages.slice();
      }
      this.bumpWeb();
      this.scrollChatSoon();
    }
    this.log.info(`Skydive 回复 · ${clean}`);
  }

  private showPipFinal(stateLabel: string, text: string): void {
    if (!this.pipOverlay.isActive()) {
      return;
    }
    const shown = text.length > 500 ? text.substring(text.length - 500) : text;
    this.pipOverlay.update(new PipProgress('Skydive', stateLabel, [], shown, '', shown));
    this.schedulePipStop(30000);
  }

  private schedulePipStop(delayMs: number): void {
    if (this.pipStopTimer >= 0) {
      clearTimeout(this.pipStopTimer);
    }
    this.pipStopTimer = setTimeout((): void => {
      this.pipStopTimer = -1;
      if (!this.running) {
        this.pipOverlay.stop().catch((_e: Object): void => {
        });
      }
    }, delayMs);
  }

  private detectScreenSize(): void {
    try {
      const d = display.getDefaultDisplaySync();
      if (d.width > 0 && d.height > 0) {
        this.screenText = `${d.width}×${d.height}`;
      }
    } catch (e) {
      this.screenText = '';
    }
  }

  /** Auto-detects the local IPv4 and (best effort) the wireless-debugging port. */
  private async prefillEndpoint(): Promise<void> {
    const detected = await this.refreshEndpointFromSystem(true);
    if (detected && this.device === null && !this.session.isConnected()) {
      setTimeout((): void => {
        if (!this.session.isConnected() && !this.connecting && this.device === null) {
          this.connectDevice();
        }
      }, 500);
    }
  }

  /**
   * Fills endpoint from the device itself: local Wi-Fi IPv4 + wildcard LISTEN
   * port read from /proc/net/tcp(6) through the native helper. Returns true
   * when a full ip:port was detected.
   */
  private async refreshEndpointFromSystem(logResult: boolean): Promise<boolean> {
    let ip = '';
    try {
      ip = await this.session.getLocalIpv4();
    } catch (e) {
      ip = '';
    }
    let port = '';
    try {
      const raw = this.session.detectWirelessPort();
      if (raw.length > 0) {
        const parts = raw.split(',');
        for (const part of parts) {
          const candidate = part.trim();
          if (candidate.length > 0) {
            port = candidate;
            break;
          }
        }
      }
    } catch (e) {
      port = '';
    }
    if (ip.length > 0 && port.length > 0) {
      const detected = `${ip}:${port}`;
      if (this.endpoint.trim() !== detected) {
        this.endpoint = detected;
        this.log.info(`已自动获取无线调试地址：${detected}`);
      } else if (logResult) {
        this.log.info(`无线调试地址已自动获取：${detected}`);
      }
      return true;
    }
    if (this.endpoint.trim().length === 0 && ip.length > 0) {
      this.endpoint = `${ip}:`;
      this.log.info(`已自动识别本机 IPv4：${ip}（未自动获取到端口，请在设置中补全）`);
    } else if (logResult) {
      this.log.info('已自动识别本机 IPv4，但未自动获取到无线调试端口（可在设置中手动补全）');
    }
    return false;
  }

  /** Settings button: re-detect the wireless-debugging address on demand. */
  private async autoFillEndpoint(): Promise<void> {
    this.log.info('正在自动获取无线调试地址…');
    const ok = await this.refreshEndpointFromSystem(false);
    if (ok) {
      this.log.info(`已自动获取无线调试地址：${this.endpoint}`);
    } else if (this.endpoint.trim().length > 0) {
      this.log.info(`未自动获取到无线调试端口，请手动补全：${this.endpoint}`);
    }
  }

  // ---- Sessions / chat history ----

  private clockNow(): string {
    const d = new Date();
    const two = (n: number): string => n < 10 ? `0${n}` : `${n}`;
    return `${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`;
  }

  private stampNow(): string {
    const d = new Date();
    const two = (n: number): string => n < 10 ? `0${n}` : `${n}`;
    return `${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())} ` +
      `${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`;
  }

  private newHubId(): string {
    return `local-${Date.now().toString(16)}-${Math.floor(Math.random() * 0xffffff).toString(16)}`;
  }

  private createSession(): SessionRecord {
    const s = new SessionRecord();
    s.id = `s-${Date.now()}-${Math.floor(Math.random() * 10000)}`;
    s.hubId = this.newHubId();
    s.title = '新会话';
    s.createdAt = this.stampNow();
    s.updatedAt = s.createdAt;
    s.state = '空闲';
    s.rev = 1;
    return s;
  }

  private titleFrom(text: string): string {
    const flat = text.replace(/\s+/g, ' ').trim();
    const chars = Array.from(flat);
    if (chars.length === 0) {
      return '新会话';
    }
    return chars.length > 16 ? `${chars.slice(0, 16).join('')}…` : flat;
  }

  private initSessions(): void {
    this.loadSessionsFromDisk();
    if (this.sessions.length === 0) {
      const fresh = this.createSession();
      this.sessions = [fresh];
      this.activeSessionId = fresh.id;
    } else if (this.activeSessionId.length === 0) {
      this.activeSessionId = this.sessions[0].id;
    }
    this.chatItems = this.activeSession().messages.slice();
  }

  private loadSessionsFromDisk(): void {
    try {
      const raw = fileIo.readTextSync(`${this.filesDir}/sessions.json`);
      const parsed = JSON.parse(raw) as SessionRecord[];
      if (!Array.isArray(parsed)) {
        return;
      }
      const list: SessionRecord[] = [];
      for (const item of parsed) {
        if (item === null || item === undefined || item.id === undefined || item.id.length === 0) {
          continue;
        }
        const s = new SessionRecord();
        s.id = item.id;
        s.hubId = item.hubId !== undefined && item.hubId.length > 0 ? item.hubId : this.newHubId();
        s.title = item.title !== undefined ? item.title : '会话';
        s.createdAt = item.createdAt !== undefined ? item.createdAt : this.stampNow();
        s.updatedAt = item.updatedAt !== undefined ? item.updatedAt : s.createdAt;
        s.instruction = item.instruction !== undefined ? item.instruction : '';
        s.state = item.state !== undefined ? item.state : '空闲';
        s.result = item.result !== undefined ? item.result : '';
        s.mode = item.mode === 'dsh' ? 'dsh' : 'skydive';
        s.dshSessionId = item.dshSessionId !== undefined ? item.dshSessionId : '';
        s.notes = item.notes !== undefined && Array.isArray(item.notes) ? item.notes.slice() : [];
        s.runSeq = item.runSeq !== undefined && item.runSeq > 0 ? item.runSeq : 0;
        s.rev = 1;
        s.messages = [];
        if (item.messages !== undefined && Array.isArray(item.messages)) {
          for (const rawMsg of item.messages) {
            if (rawMsg === null || rawMsg === undefined) {
              continue;
            }
            const m = new ChatItem();
            m.id = rawMsg.id !== undefined ? rawMsg.id : ++this.chatSeq;
            m.role = rawMsg.role !== undefined ? rawMsg.role : 'agent';
            m.kind = rawMsg.kind !== undefined ? rawMsg.kind : 'text';
            m.title = rawMsg.title !== undefined ? rawMsg.title : '';
            m.text = rawMsg.text !== undefined ? rawMsg.text : '';
            m.time = rawMsg.time !== undefined ? rawMsg.time : '';
            m.lines = rawMsg.lines !== undefined && Array.isArray(rawMsg.lines) ? rawMsg.lines.slice() : [];
            m.turns = [];
            if (rawMsg.turns !== undefined && Array.isArray(rawMsg.turns)) {
              for (const rawTurn of rawMsg.turns) {
                if (rawTurn === null || rawTurn === undefined) {
                  continue;
                }
                const t = new TrajectoryTurn();
                t.run = rawTurn.run !== undefined ? rawTurn.run : 0;
                t.turn = rawTurn.turn !== undefined ? rawTurn.turn : 0;
                t.kind = rawTurn.kind !== undefined ? rawTurn.kind : 'act';
                t.action = rawTurn.action !== undefined ? rawTurn.action : '';
                t.ok = rawTurn.ok !== undefined ? rawTurn.ok : true;
                t.elapsed_ms = rawTurn.elapsed_ms !== undefined ? rawTurn.elapsed_ms : 0;
                t.detail = rawTurn.detail !== undefined ? rawTurn.detail : '';
                t.time = rawTurn.time !== undefined ? rawTurn.time : '';
                if (t.run > s.runSeq) {
                  s.runSeq = t.run;
                }
                m.turns.push(t);
              }
            }
            m.rev = 1;
            m.open = false;
            if (m.id > this.chatSeq) {
              this.chatSeq = m.id;
            }
            s.messages.push(m);
          }
        }
        list.push(s);
      }
      if (list.length > MAX_SESSIONS) {
        list.splice(MAX_SESSIONS);
      }
      this.sessions = list;
    } catch (e) {
      // first launch or unreadable file: start with an empty list
    }
  }

  private saveSessionsSoon(): void {
    if (this.saveTimer >= 0) {
      clearTimeout(this.saveTimer);
    }
    this.saveTimer = setTimeout((): void => {
      this.saveTimer = -1;
      this.saveSessionsNow();
    }, 350);
  }

  private saveSessionsNow(): void {
    if (this.filesDir.length === 0) {
      return;
    }
    try {
      const raw = JSON.stringify(this.sessions);
      const file = fileIo.openSync(`${this.filesDir}/sessions.json`,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(file.fd, raw);
      } finally {
        fileIo.closeSync(file);
      }
    } catch (e) {
      this.log.debug(`保存会话失败 · ${(e as Error).message}`);
    }
  }

  private activeSession(): SessionRecord {
    for (const s of this.sessions) {
      if (s.id === this.activeSessionId) {
        return s;
      }
    }
    if (this.sessions.length === 0) {
      const fresh = this.createSession();
      this.sessions = [fresh];
      this.activeSessionId = fresh.id;
      return fresh;
    }
    this.activeSessionId = this.sessions[0].id;
    return this.sessions[0];
  }

  private sessionById(id: string): SessionRecord | null {
    for (const s of this.sessions) {
      if (s.id === id) {
        return s;
      }
    }
    return null;
  }

  private syncChat(): void {
    const s = this.activeSession();
    this.chatItems = s.messages.slice();
    this.scrollChatSoon();
  }

  private scrollChatSoon(): void {
    setTimeout((): void => {
      try {
        this.chatScroller.scrollEdge(Edge.Bottom);
      } catch (e) {
        // scroller not ready yet
      }
    }, 40);
  }

  private touchSession(session: SessionRecord): void {
    session.updatedAt = this.stampNow();
    session.rev += 1;
    if (session.messages.length > MAX_SESSION_MESSAGES) {
      session.messages.splice(0, session.messages.length - MAX_SESSION_MESSAGES);
    }
    this.sessions = this.sessions.slice();
    if (session.id === this.activeSessionId) {
      this.chatItems = session.messages.slice();
      this.scrollChatSoon();
    }
    this.saveSessionsSoon();
    this.bumpWeb();
  }

  private startNewSession(): void {
    if (this.running) {
      this.log.info('任务执行中，请先停止后再开始新会话');
      return;
    }
    const fresh = this.createSession();
    const next: SessionRecord[] = [fresh];
    for (const s of this.sessions) {
      next.push(s);
    }
    if (next.length > MAX_SESSIONS) {
      next.splice(MAX_SESSIONS);
    }
    this.sessions = next;
    this.activeSessionId = fresh.id;
    this.taskText = '';
    this.voiceBase = '';
    this.voiceLiveText = '';
    this.voiceFinalText = '';
    this.statusKind = 'idle';
    this.statusText = '空闲';
    this.chatItems = [];
    this.sidebarOpen = false;
    this.saveSessionsSoon();
    this.log.info('已开始新会话');
    this.bumpWeb();
    this.setVoiceStage(this.voiceListening ? 'listening' : 'idle');
  }

  private selectSession(id: string): void {
    if (this.running) {
      this.log.info('任务执行中，完成后可切换会话');
      return;
    }
    if (id !== this.activeSessionId) {
      this.activeSessionId = id;
      this.taskText = '';
      this.voiceBase = '';
      this.voiceLiveText = '';
      this.voiceFinalText = '';
      const s = this.activeSession();
      this.chatItems = s.messages.slice();
      this.statusText = s.state;
      this.statusKind = this.kindForSessionState(s.state);
      this.scrollChatSoon();
      this.bumpWeb();
      this.saveSessionsSoon();
    }
    this.sidebarOpen = false;
  }

  private kindForSessionState(state: string): string {
    if (state === '执行中') {
      return 'running';
    }
    if (state === '已完成') {
      return 'done';
    }
    if (state === '等待回复') {
      return 'waiting';
    }
    if (state === '出错') {
      return 'error';
    }
    return 'idle';
  }

  // ---- Shared session bridge for the LAN page (web + app use one conversation) ----

  private buildMessageView(item: ChatItem): MessageView {
    const view = new MessageView();
    view.id = item.id;
    view.role = item.role;
    view.kind = item.kind;
    view.title = item.title;
    view.text = item.text;
    view.time = item.time;
    view.lines = item.lines.slice();
    view.turns = [];
    for (const turn of item.turns) {
      view.turns.push(turn.clone());
    }
    return view;
  }

  private buildMessages(session: SessionRecord): MessageView[] {
    const out: MessageView[] = [];
    for (const item of session.messages) {
      out.push(this.buildMessageView(item));
    }
    return out;
  }

  private hubStateLabel(session: SessionRecord): string {
    if (this.running && session.id === this.liveSessionId) {
      if (this.runPaused) {
        return '已暂停';
      }
      if (this.cancelFlag || this.runStopping) {
        return '正在停止';
      }
      return '执行中';
    }
    if (session.state === '出错') {
      return '失败';
    }
    return session.state;
  }

  private bridgePhase(): string {
    if (this.running) {
      if (this.runPaused) {
        return PHASE_PAUSED;
      }
      if (this.cancelFlag || this.runStopping) {
        return PHASE_STOPPING;
      }
      return PHASE_RUNNING;
    }
    const s = this.activeSession();
    if (s.state === '等待回复') {
      return PHASE_WAITING;
    }
    if (s.state === '出错') {
      return PHASE_FAILED;
    }
    if (s.state === '已完成') {
      return PHASE_COMPLETED;
    }
    return PHASE_IDLE;
  }

  private bridgeStatus(session: SessionRecord): string {
    if (this.running && session.id === this.liveSessionId) {
      if (this.runPaused) {
        return '已暂停，等待继续或补充指令';
      }
      if (this.cancelFlag || this.runStopping) {
        return '正在释放输入';
      }
      return this.pipStatus.length > 0 ? this.pipStatus : '运行中';
    }
    if (session.state === '等待回复' || session.state === '出错') {
      return session.result;
    }
    if (session.state === '已完成') {
      return session.result;
    }
    if (session.state === '已停止') {
      return '任务已停止';
    }
    return session.instruction.length > 0 ? session.state : '';
  }

  private bridgeActions(session: SessionRecord): ActionView[] {
    const out: ActionView[] = [];
    let liveTrace: ChatItem | null = null;
    for (const item of session.messages) {
      if (item.kind === 'trace' && item.turns.length > 0) {
        liveTrace = item;
      }
    }
    if (liveTrace === null) {
      return out;
    }
    for (const turn of liveTrace.turns) {
      if (turn.kind !== 'act') {
        continue;
      }
      const view = new ActionView();
      view.label = turn.action;
      view.ok = turn.ok;
      view.elapsed_ms = turn.elapsed_ms;
      out.push(view);
    }
    if (out.length > MAX_ACTIONS) {
      out.splice(0, out.length - MAX_ACTIONS);
    }
    return out;
  }

  private bridgeHistory(): HistoryView[] {
    const views: HistoryView[] = [];
    for (const session of this.sessions) {
      if (session.instruction.trim().length === 0 || session.messages.length === 0) {
        continue;
      }
      const entry = new HistoryView();
      entry.id = session.hubId.length > 0 ? session.hubId : session.id;
      entry.text = session.instruction;
      entry.state = this.hubStateLabel(session);
      entry.result = session.result;
      entry.time = session.updatedAt;
      entry.engine = 'flash';
      entry.notes = session.notes.slice();
      entry.messages = this.buildMessages(session);
      views.push(entry);
      if (views.length >= 12) {
        break;
      }
    }
    return views;
  }

  private bridgeSnapshot(): HubSnapshot {
    const session = this.activeSession();
    if (session.hubId.length === 0) {
      session.hubId = this.newHubId();
    }
    const view = new HubSnapshot();
    view.revision = this.webRevision;
    view.phase = this.bridgePhase();
    view.mode = 'Desktop';
    view.task = session.instruction;
    view.status = this.bridgeStatus(session);
    view.engine = 'flash';
    view.skydive_available = false;
    view.skydive_confirm = null;
    view.task_id = session.hubId;
    view.delegated_job = null;
    view.actions = this.bridgeActions(session);
    view.desktop_preview = null;
    view.timing = this.lastTiming;
    view.history = this.bridgeHistory();
    view.notes = session.notes.slice();
    view.codex = [];
    view.messages = this.buildMessages(session);
    return view;
  }

  private validateLaunch(rawText: string, requireDevice: boolean = true): string {
    const text = rawText.trim();
    if (text.length === 0) {
      return '任务为空';
    }
    if (this.running) {
      return '任务已在执行中';
    }
    if (requireDevice && (this.device === null || !this.session.isConnected())) {
      return '请先连接本机无线调试（HDC 尚未连接）';
    }
    if (this.apiKey.trim().length === 0) {
      return '请在左下角“设置”里填写 DeepSeek API Key';
    }
    try {
      FlashClient.fromKey(this.apiKey.trim());
    } catch (e) {
      return (e as Error).message;
    }
    return '';
  }

  private bridgeStart(text: string): string {
    const err = this.validateLaunch(text);
    if (err.length > 0) {
      return err;
    }
    this.startNewSession();
    const ok = this.submitTask(text, '网页');
    if (!ok) {
      return this.lastLaunchError.length > 0 ? this.lastLaunchError : '无法开始任务';
    }
    return '';
  }

  private bridgeFollow(text: string, correct: boolean): string {
    const message = text.trim();
    if (message.length === 0) {
      return '内容为空';
    }
    if (this.running && this.localRunActive) {
      this.queueSupplement(message, correct, '网页');
      return '';
    }
    if (this.running) {
      return '当前任务执行中，请稍候';
    }
    const err = this.validateLaunch(message);
    if (err.length > 0) {
      return err;
    }
    const ok = this.submitTask(message, '网页', correct);
    if (!ok) {
      return this.lastLaunchError.length > 0 ? this.lastLaunchError : '无法继续对话';
    }
    return '';
  }

  private bridgeOpen(id: string): string {
    let target: SessionRecord | null = null;
    for (const s of this.sessions) {
      if (s.hubId === id || s.id === id) {
        target = s;
        break;
      }
    }
    if (target === null) {
      return '未找到该历史对话';
    }
    if (this.running && target.id !== this.activeSessionId) {
      return '任务执行中，待当前任务结束后可切换对话';
    }
    if (target.id !== this.activeSessionId) {
      this.activeSessionId = target.id;
      this.taskText = '';
      this.voiceBase = '';
      this.voiceLiveText = '';
      this.voiceFinalText = '';
      const s = this.activeSession();
      this.chatItems = s.messages.slice();
      this.statusText = s.state;
      this.statusKind = this.kindForSessionState(s.state);
      this.scrollChatSoon();
      this.saveSessionsSoon();
      this.log.info(`网页已切换到对话：${s.title}`);
      this.bumpWeb();
      this.updateVoiceEntryUi();
    }
    return '';
  }

  private bridgePause(): string {
    if (!this.running || !this.localRunActive) {
      return '当前没有可暂停的任务';
    }
    if (this.runPaused) {
      return '任务已经暂停';
    }
    if (this.cancelFlag) {
      return '当前无法暂停';
    }
    this.runPaused = true;
    this.statusText = '已暂停';
    this.statusKind = 'waiting';
    this.appendTraceLine('已暂停，等待继续或补充指令');
    this.log.status('已暂停，等待继续或补充指令');
    this.bumpWeb();
    return '';
  }

  private bridgeResume(): string {
    if (this.running && this.localRunActive && this.runPaused) {
      this.runPaused = false;
      this.statusText = '运行中';
      this.statusKind = 'running';
      this.appendTraceLine('继续执行');
      this.log.status('继续执行');
      this.bumpWeb();
      return '';
    }
    if (this.running) {
      return '任务正在执行中';
    }
    const s = this.activeSession();
    if (s.state === '等待回复' || s.state === '出错') {
      const err = this.validateLaunch('继续');
      if (err.length > 0) {
        return err;
      }
      const ok = this.submitTask('继续', '网页', false);
      return ok ? '' : (this.lastLaunchError.length > 0 ? this.lastLaunchError : '无法继续对话');
    }
    return '没有暂停的任务';
  }

  private bridgeStop(): string {
    if (this.running) {
      if (!this.cancelFlag) {
        this.cancelFlag = true;
        this.runPaused = false;
        this.runStopping = true;
        this.statusText = '正在停止';
        this.statusKind = 'waiting';
        this.appendTraceLine('已请求停止');
        this.log.info('已请求停止，当前步骤结束后停止任务');
        this.log.status('正在释放输入');
        this.bumpWeb();
      }
      return '';
    }
    const s = this.activeSession();
    if (s.state === '等待回复' || s.state === '执行中') {
      s.state = '已停止';
      s.result = '已停止';
      this.statusKind = 'idle';
      this.statusText = '已停止';
      this.touchSession(s);
      this.bumpWeb();
    }
    return '';
  }

  private bridgeNote(text: string): string {
    const s = this.activeSession();
    if (s.notes.length >= 64) {
      return '笔记已满';
    }
    s.notes.push(text);
    this.touchSession(s);
    return '';
  }

  private parseMaxTurns(): number {
    const raw = this.maxTurnsInput.trim();
    if (raw.length === 0) {
      return DEFAULT_MAX_TURNS;
    }
    const parsed = parseInt(raw, 10);
    if (isNaN(parsed)) {
      return DEFAULT_MAX_TURNS;
    }
    if (parsed < MIN_MAX_TURNS) {
      return MIN_MAX_TURNS;
    }
    if (parsed > MAX_MAX_TURNS) {
      return MAX_MAX_TURNS;
    }
    return parsed;
  }

  private stepMaxTurns(delta: number): void {
    const current = this.parseMaxTurns();
    let next = current + delta;
    if (next < MIN_MAX_TURNS) {
      next = MIN_MAX_TURNS;
    }
    if (next > MAX_MAX_TURNS) {
      next = MAX_MAX_TURNS;
    }
    this.maxTurnsInput = `${next}`;
    this.applySettingsFromFields(true);
  }

  private parseActionDelayMs(): number {
    const raw = this.actionDelayInput.trim();
    if (raw.length === 0) {
      return 200;
    }
    const parsed = parseInt(raw, 10);
    if (isNaN(parsed)) {
      return 200;
    }
    if (parsed < 0) {
      return 0;
    }
    if (parsed > 10000) {
      return 10000;
    }
    return parsed;
  }

  private stepActionDelay(delta: number): void {
    let next = this.parseActionDelayMs() + delta;
    if (next < 0) {
      next = 0;
    }
    if (next > 10000) {
      next = 10000;
    }
    this.actionDelayInput = `${next}`;
    this.applySettingsFromFields(true);
  }

  private savePrompt(): void {
    this.applySettingsFromFields(true);
    this.log.info('系统提示词已保存');
  }

  private resetPromptToDefault(): void {
    this.promptText = SYSTEM_PROMPT;
    this.applySettingsFromFields(true);
    this.log.info('系统提示词已恢复默认');
  }

  private toggleUiTree(): void {
    this.uiTreeEnabled = !this.uiTreeEnabled;
    this.applySettingsFromFields(true);
    this.log.info(`控件树：${this.uiTreeEnabled ? '已开启（按需获取）' : '已关闭'}`);
  }

  private treeModeText(): string {
    return this.settings.uiTreeEnabled ? '开启（按需获取）' : '关闭';
  }

  private thinkingLabel(effort: string): string {
    if (effort === 'low') {
      return '低';
    }
    if (effort === 'high') {
      return '高';
    }
    if (effort === 'max') {
      return '最大';
    }
    return '关闭';
  }

  private setAgentMode(mode: string): void {
    if (this.running) {
      return;
    }
    this.agentMode = mode === 'dsh' ? 'dsh' : 'skydive';
    this.applySettingsFromFields(true);
    this.log.info(`执行模式：${this.agentMode === 'dsh' ? 'DSH 后台' : 'Skydive'}`);
  }

  private setBackendMode(mode: string): void {
    if (this.running) {
      return;
    }
    this.backendMode = mode === 'relay' ? 'relay' : 'deepseek';
    this.applySettingsFromFields(true);
    this.log.info(`后端模式：${this.backendMode === 'relay' ? '中转站 Skydive（7maoo 托管）' : '本机 DeepSeek（Skydive / DSH）'}`);
  }

  private setThinkingEffort(effort: string): void {
    if (this.running) {
      return;
    }
    this.thinkingEffort = effort;
    this.applySettingsFromFields(true);
    this.log.info(`Skydive 思考深度：${this.thinkingLabel(effort)}`);
  }

  private toggleWebTools(): void {
    if (this.running) {
      return;
    }
    this.webToolsEnabled = !this.webToolsEnabled;
    this.applySettingsFromFields(true);
    this.log.info(`联网工具（web_search / web_fetch）：${this.webToolsEnabled ? '已开启' : '已关闭'}`);
  }

  private async sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, Math.max(0, ms));
    });
  }

  /** Applies edited fields to settings and to the active device. */
  private applySettingsFromFields(save: boolean): void {
    const s = this.settings;
    s.apiKey = this.apiKey.trim();
    s.endpoint = this.endpoint.trim();
    s.channel = this.channel;
    s.shortSide = MODEL_SHORT_SIDE;
    s.maxTurns = this.parseMaxTurns();
    this.maxTurnsInput = `${s.maxTurns}`;
    s.actionDelayMs = this.parseActionDelayMs();
    this.actionDelayInput = `${s.actionDelayMs}`;
    s.systemPrompt = this.promptText.trim().length > 0 ? this.promptText : SYSTEM_PROMPT;
    this.promptText = s.systemPrompt;
    s.uiTreeEnabled = this.uiTreeEnabled;
    s.thinkingEffort = this.thinkingEffort;
    s.webToolsEnabled = this.webToolsEnabled;
    s.agentMode = this.agentMode;
    s.backendMode = this.backendMode;
    s.relayKey = this.relayKey.trim();
    s.relayEndpoint = this.relayEndpoint.trim();
    if (this.device !== null) {
      this.device.setChannel(s.channel);
      this.device.setShortSide(s.shortSide);
    }
    if (save) {
      this.store.save(s);
    }
  }

  private async startKeepAlive(): Promise<boolean> {
    if (this.keepAlive) {
      return true;
    }
    const ctx = this.abilityContext;
    const keeper = this.keeper;
    if (ctx === null || keeper === null) {
      return false;
    }
    const ok = await keeper.start(ctx);
    this.keepAlive = ok;
    if (!ok) {
      this.log.debug('后台保活申请失败（离开本应用后系统可能冻结执行）');
    }
    return ok;
  }

  private async stopKeepAlive(): Promise<void> {
    if (!this.keepAlive) {
      return;
    }
    this.keepAlive = false;
    const keeper = this.keeper;
    if (keeper !== null) {
      await keeper.stop();
    }
  }

  /** Keeps the process alive while the LAN service or voice entries are on. */
  private async releaseKeepAlive(): Promise<void> {
    if (this.lanEnabled || this.ballEnabled || this.pipManualEnabled) {
      return;
    }
    await this.stopKeepAlive();
  }

  /** Optional file-triggered device diagnostics (files/run_diag). */
  private async maybeRunDiag(): Promise<void> {
    const trigger = `${this.filesDir}/run_diag`;
    let content = '';
    try {
      content = fileIo.readTextSync(trigger);
    } catch (e) {
      return;
    }
    try {
      fileIo.unlinkSync(trigger);
    } catch (e) {
      // ignore
    }
    const rawLines: string[] = content.split('\n');
    const endpoint = rawLines.length > 0 ? rawLines[0].trim() : '';
    const mode = rawLines.length > 1 ? rawLines[1].trim() : '';
    this.log.info(`设备诊断开始 · 端点 ${endpoint} · 模式 ${mode.length > 0 ? mode : 'auto'}`);
    try {
      if (!this.session.isReady()) {
        throw new Error('内嵌 HDC 未就绪');
      }
      await this.session.connect(endpoint);
      const debugFn = (line: string): void => {
        this.log.debug(line);
      };
      const dev = new OhosDevice(this.session, this.filesDir, InputChannel.AUTO, this.settings.shortSide, debugFn);
      dev.forceBase64Only = mode === 'base64';
      const caps = await dev.prepare();
      this.log.info(`设备诊断能力 · ${caps.detail}`);
      dev.forceBase64Only = false;
      const pic1 = await dev.capture();
      this.log.info(`设备诊断截屏（auto）· ${pic1.deviceW}×${pic1.deviceH} → ${pic1.image.width}×${pic1.image.height} · 方式 ${dev.lastCaptureMethod} · JPEG ${pic1.jpeg !== null ? pic1.jpeg.length : 0} 字节 · 焦点 ${pic1.focus}/${pic1.focusLabel}`);
      dev.forceBase64Only = true;
      const pic2 = await dev.capture();
      this.log.info(`设备诊断截屏（base64）· ${pic2.deviceW}×${pic2.deviceH} → ${pic2.image.width}×${pic2.image.height} · 方式 ${dev.lastCaptureMethod} · JPEG ${pic2.jpeg !== null ? pic2.jpeg.length : 0} 字节`);
      dev.forceBase64Only = false;
      const fg = await dev.foreground();
      this.log.info(`设备诊断焦点 · key=${fg[0]} lock=${fg[1]}`);
      const kept = await this.startKeepAlive();
      this.log.info(`设备诊断后台保活 · ${kept ? '成功' : '失败'}`);
      let pipOk = false;
      const ctx = this.abilityContext;
      if (ctx !== null) {
        pipOk = await this.pipOverlay.start(ctx, this.pipXController,
          new PipProgress('Skydive 诊断', `屏幕 ${pic1.deviceW}×${pic1.deviceH} · 模型 ${pic1.image.width}×${pic1.image.height}`, [], '正在显示操作预览…', ''));
      }
      this.log.info(`设备诊断画中画 · ${pipOk ? '成功' : '失败（' + this.pipOverlay.lastError + '）'}`);
      if (pipOk) {
        await this.sleep(1800);
        await this.pipOverlay.stop();
      }
      if (kept) {
        await this.stopKeepAlive();
      }
      await dev.cleanup();
      // LAN service diagnostic: per-start certificate generation + TLS listen.
      try {
        const ip = await this.session.getLocalIpv4();
        if (ip.length === 0) {
          this.log.error('设备诊断局域网 · 失败 · 未找到可用的局域网 IPv4 地址');
        } else {
          const pageHtml = this.loadLanPage();
          const hub = this.makeHub();
          const srv = new LanServer(hub, ip, LAN_PORT, pageHtml, (line: string): void => {
            this.log.info(line);
          });
          try {
            const info: LanInfo = await srv.start();
            this.log.info(`设备诊断局域网 · 监听成功 · ${info.url} · 指纹 ${info.fingerprint}`);
            await this.sleep(300);
          } finally {
            await srv.stop();
          }
          this.log.info('设备诊断局域网 · 关闭成功');
        }
      } catch (e) {
        this.log.error(`设备诊断局域网 · 失败 · ${(e as Error).message}`);
      }
      this.log.info('设备诊断完成 · 成功');
    } catch (e) {
      this.log.error(`设备诊断失败 · ${(e as Error).message}`);
    }
  }

  /**
   * Optional file-triggered LAN service diagnostics (files/run_lan):
   * line 1 = wireless-debugging endpoint (optional), line 2 = hold seconds.
   * Connects HDC + probes capabilities, then enables the LAN service and
   * closes it automatically after the hold window.
   */
  private async maybeRunLanDiag(): Promise<void> {
    const trigger = `${this.filesDir}/run_lan`;
    let content = '';
    try {
      content = fileIo.readTextSync(trigger);
    } catch (e) {
      return;
    }
    try {
      fileIo.unlinkSync(trigger);
    } catch (e) {
      // ignore
    }
    const lines: string[] = content.split('\n');
    const endpoint = lines.length > 0 ? lines[0].trim() : '';
    let seconds = 180;
    if (lines.length > 1 && lines[1].trim().length > 0) {
      const parsed = parseInt(lines[1].trim(), 10);
      if (parsed > 0) {
        seconds = parsed;
      }
    }
    await this.enableLanForDiag(endpoint, seconds);
  }

  onWantLanChanged(): void {
    if (this.wantLan) {
      this.maybeRunWantLan();
    }
  }

  /** Want-parameter trigger (also the basis for voice / XiaoYi invocation). */
  private async maybeRunWantLan(): Promise<void> {
    const wantLan = AppStorage.get<boolean>('wantLan');
    if (wantLan !== true) {
      return;
    }
    AppStorage.setOrCreate('wantLan', false);
    if (this.lanEnabled || this.lanBusy) {
      return;
    }
    const seconds = AppStorage.get<number>('wantLanSeconds');
    const endpoint = AppStorage.get<string>('wantLanEndpoint');
    AppStorage.setOrCreate('wantLanSeconds', 0);
    AppStorage.setOrCreate('wantLanEndpoint', '');
    await this.enableLanForDiag(endpoint !== undefined ? endpoint : '',
      seconds !== undefined && seconds > 0 ? seconds : 180);
  }

  /**
   * Connects HDC + probes capabilities, then enables the LAN service and
   * closes it automatically after the hold window.
   */
  private async enableLanForDiag(endpoint: string, seconds: number): Promise<void> {
    this.log.info(`局域网诊断开始 · 端点 ${endpoint.length > 0 ? endpoint : '未指定'} · 持续 ${seconds} 秒`);
    try {
      if (endpoint.length > 0 && !this.session.isConnected()) {
        if (!this.session.isReady()) {
          throw new Error('内嵌 HDC 未就绪');
        }
        await this.session.connect(endpoint);
        this.settings.endpoint = endpoint;
        this.applySettingsFromFields(true);
        this.log.info(`局域网诊断已连接本机无线调试 ${endpoint}`);
      }
      if (this.device === null && this.session.isConnected()) {
        const debugFn = (line: string): void => {
          this.log.debug(line);
        };
        const device = new OhosDevice(this.session, this.filesDir, this.channel, this.settings.shortSide, debugFn);
        const caps = await device.prepare();
        this.device = device;
        this.capsText = caps.detail;
        if (caps.deviceW > 0 && caps.deviceH > 0) {
          this.screenText = `${caps.deviceW}×${caps.deviceH}`;
        }
        this.log.info(`局域网诊断设备能力 · ${caps.detail}`);
      }
      await this.toggleLan();
      if (this.lanEnabled) {
        this.log.info(`局域网诊断服务已开启 · ${this.lanUrl} · ${seconds} 秒后自动关闭 · 指纹 ${this.lanFingerprint}`);
        setTimeout((): void => {
          if (this.lanEnabled) {
            this.stopLan();
            this.log.info('局域网诊断服务已按时关闭');
          }
        }, Math.max(10, seconds) * 1000);
      } else {
        this.log.error(`局域网诊断开启失败 · ${this.lanError}`);
      }
    } catch (e) {
      this.log.error(`局域网诊断失败 · ${(e as Error).message}`);
    }
  }

  private statusColor(): string {
    if (this.statusKind === 'running') {
      return '#2F6BFF';
    }
    if (this.statusKind === 'done') {
      return '#1F9D55';
    }
    if (this.statusKind === 'waiting') {
      return '#C77700';
    }
    if (this.statusKind === 'error') {
      return '#D93025';
    }
    return '#666B75';
  }

  private saveSettings(): void {
    this.applySettingsFromFields(true);
    this.log.info('设置已保存在本机');
  }

  private async connectDevice(): Promise<void> {
    if (this.connecting || this.running) {
      return;
    }
    const endpoint = this.endpoint.trim();
    if (endpoint.length === 0) {
      this.log.error('请先填写本机“开发者选项 → 无线调试”中显示的 IP:端口');
      return;
    }
    this.connecting = true;
    this.hdcText = '正在连接本机无线调试端点…首次连接请在手机上点击“信任/始终信任”';
    this.log.info('正在通过内嵌 HDC 连接本机无线调试端点（不经过电脑）');
    try {
      await this.session.connect(endpoint);
      this.settings.endpoint = endpoint;
      this.applySettingsFromFields(true);
      this.hdcText = `已连接 ${endpoint}，正在探测 uitest / uinput / 截屏能力…`;
      const debugFn = (line: string): void => {
        this.log.debug(line);
      };
      const device = new OhosDevice(this.session, this.filesDir, this.channel, this.settings.shortSide, debugFn);
      const caps: Capabilities = await device.prepare();
      this.device = device;
      this.capsText = caps.detail;
      if (caps.deviceW > 0 && caps.deviceH > 0) {
        this.screenText = `${caps.deviceW}×${caps.deviceH}`;
      }
      if ((!caps.uitestOk && !caps.uinputOk) || !caps.snapshotOk) {
        this.hdcText = `已连接 ${endpoint}，但能力探测不完整`;
        this.log.error(`能力探测：${caps.detail}`);
      } else {
        this.hdcText = `已连接 ${endpoint}`;
        this.log.info(`能力探测：${caps.detail}`);
      }
    } catch (e) {
      this.hdcText = `连接失败：${(e as Error).message}`;
      this.log.error(this.hdcText);
    } finally {
      this.connecting = false;
    }
  }

  private saveSettingsQuiet(): void {
    this.applySettingsFromFields(true);
  }

  private startTask(): void {
    if (this.running) {
      return;
    }
    const task = this.taskText.trim();
    if (task.length === 0) {
      this.log.error('请输入任务');
      return;
    }
    this.submitTask(task, '手动输入');
  }

  /**
   * Validates settings, appends the user message to the active session and
   * starts one local task run (the same session keeps and updates context).
   * Returns false with lastLaunchError set when the run could not start.
   */
  private userLabel(source: string, correct: boolean): string {
    if (correct) {
      return source === '网页' ? '网页 · 修正目标' : '修正目标';
    }
    if (source === '语音输入') {
      return '语音输入';
    }
    if (source === '网页') {
      return '网页';
    }
    return '你';
  }

  private submitTask(rawText: string, source: string, correct: boolean = false): boolean {
    this.lastLaunchError = '';
    this.applySettingsFromFields(true);
    const text = rawText.trim();
    const relay = this.backendMode === 'relay';
    const mode = relay ? 'relay' : (this.agentMode === 'dsh' ? 'dsh' : 'skydive');
    const err = this.validateLaunch(text, relay || mode !== 'dsh');
    if (err.length > 0 && !relay) {
      this.lastLaunchError = err;
      this.log.error(err);
      if (err.includes('API Key')) {
        this.showSettings = true;
      }
      return false;
    }
    if (text.length === 0 || this.running) {
      this.lastLaunchError = err.length > 0 ? err : '任务为空或已在执行中';
      this.log.error(this.lastLaunchError);
      return false;
    }
    if (relay && this.relayKey.trim().length === 0) {
      this.lastLaunchError = '请在设置里填写中转站 Skydive API Key（7maoo）';
      this.log.error(this.lastLaunchError);
      this.showSettings = true;
      return false;
    }
    if (mode === 'dsh' && this.abilityContext === null) {
      this.lastLaunchError = '应用上下文尚未就绪，无法启动内嵌 DSH 引擎';
      this.log.error(this.lastLaunchError);
      return false;
    }
    let model: FlashClient;
    try {
      const key = relay && this.apiKey.trim().length === 0 ? 'sk-relay-placeholder' : this.apiKey.trim();
      model = FlashClient.fromKey(key);
    } catch (e) {
      this.lastLaunchError = (e as Error).message;
      this.log.error(this.lastLaunchError);
      return false;
    }
    const session = this.activeSession();
    const prevResult = session.result;
    const prevNotes = session.notes.slice();
    let instruction = text;
    if (session.instruction.trim().length > 0) {
      const prefix = correct ? '用户纠偏：以下要求取代与之冲突的旧目标' : '用户补充或回答';
      instruction = `${session.instruction}\n${prefix}\n${text}`;
    }
    const userItem = new ChatItem();
    userItem.id = ++this.chatSeq;
    userItem.role = 'user';
    userItem.kind = 'text';
    userItem.title = this.userLabel(source, correct);
    userItem.text = text;
    userItem.time = this.clockNow();
    userItem.rev = 1;
    session.messages.push(userItem);
    if (session.title === '新会话' || session.title.length === 0) {
      session.title = this.titleFrom(text);
    }
    session.instruction = instruction;
    session.state = '执行中';
    session.result = '';
    session.mode = mode;
    session.runSeq += 1;
    if (session.hubId.length === 0) {
      session.hubId = this.newHubId();
    }
    const trace = new ChatItem();
    trace.id = ++this.chatSeq;
    trace.role = 'agent';
    trace.kind = 'trace';
    trace.title = '执行中';
    trace.text = '';
    trace.time = this.clockNow();
    trace.rev = 1;
    trace.turns = [];
    trace.lines = [];
    trace.open = false;
    session.messages.push(trace);
    this.liveTrace = trace;
    this.liveSessionId = session.id;
    this.liveRunSeq = session.runSeq;
    this.touchSession(session);
    this.taskText = '';
    this.voiceBase = '';

    let device: OhosDevice | null = null;
    if (mode !== 'dsh') {
      device = this.device as OhosDevice;
      device.setChannel(this.channel);
      device.setShortSide(this.settings.shortSide);
    }
    this.cancelFlag = false;
    this.runPaused = false;
    this.runStopping = false;
    this.lastTiming = '';
    this.pendingSupplements = [];
    this.voiceRunDetail = '';
    this.voiceFinalText = '';
    this.localRunActive = true;
    this.running = true;
    this.statusKind = 'running';
    this.statusText = '运行中';
    this.bumpWeb();
    const book = new RunBook();
    for (const note of prevNotes) {
      book.addNote(note);
    }
    if (prevResult.length > 0) {
      const kept = prevResult.length > 300 ? `${prevResult.substring(0, 300)}…` : prevResult;
      book.progress(`上次结果，仅供核对：${kept}`, '');
    }
    this.currentBook = book;
    const opts = new RunOptions();
    opts.mode = 'auto';
    opts.maxTurns = this.settings.maxTurns;
    opts.actionDelayMs = this.settings.actionDelayMs;
    opts.systemPrompt = this.settings.systemPrompt.length > 0 ? this.settings.systemPrompt : SYSTEM_PROMPT;
    opts.uiTreeEnabled = this.settings.uiTreeEnabled;
    opts.thinkingEffort = this.settings.thinkingEffort;
    opts.webToolsEnabled = this.settings.webToolsEnabled;
    const modeText = mode === 'dsh' ? '内嵌 DSH' : 'Skydive';
    const thinkingText = this.thinkingLabel(this.settings.thinkingEffort);
    if (mode === 'dsh') {
      this.log.info(`任务开始 · 会话 ${session.title} · 模式 ${modeText} · 引擎 dsh-Go 内嵌运行时 · 思考深度 ${thinkingText} · 工作区 DSH 引擎沙箱`);
    } else {
      this.log.info(`任务开始 · 会话 ${session.title} · 模式 ${modeText} · 模型 deepseek-flash · 通道 ${this.channel} · 最多 ${opts.maxTurns} 轮 · 执行延时 ${opts.actionDelayMs} ms · 思考深度 ${thinkingText} · 联网工具 ${opts.webToolsEnabled ? '开' : '关'} · 控件树 ${this.treeModeText()} · 屏幕 ${this.screenText} · 模型画面短边 ${this.settings.shortSide}px（自动）`);
    }
    if (mode !== 'dsh') {
      model.warmup().then(() => {
        this.log.debug('连接预热 · 成功');
      }).catch((_e: Object) => {
        this.log.debug('连接预热 · 未完成，使用正常请求');
      });
    }
    let dshEnv: DshLoopEnv | undefined = undefined;
    if (mode === 'dsh' && this.abilityContext !== null) {
      const ctx: common.Context = this.abilityContext;
      dshEnv = {
        context: ctx,
        apiKey: this.apiKey.trim(),
        engineSessionId: session.dshSessionId,
        setEngineSessionId: (id: string): void => {
          session.dshSessionId = id;
          this.touchSession(session);
        }
      };
    }
    const reporter = new LocalRunReporter(this.log, (step: TrajectoryTurn): void => {
      this.onLocalRunTurn(step);
    });
    this.executeRun(instruction, device, model, book, reporter, opts, () => this.cancelFlag,
      (): boolean => this.runPaused, (): string => this.takeVoiceSupplement(), mode === 'dsh', dshEnv,
      relay)
      .then((result: string): void => {
        this.statusKind = 'done';
        this.statusText = '已完成';
        this.log.info(`任务完成：${result}`);
        this.finishLocalRun('done', result);
      }, (e: Error): void => {
        if (e instanceof StoppedError) {
          this.statusKind = 'idle';
          this.statusText = '已停止';
          this.log.info('已停止当前任务');
          this.finishLocalRun('stopped', '');
        } else if (e instanceof QuestionError) {
          this.statusKind = 'waiting';
          this.statusText = '等待回复';
          this.log.info(`等待回复：${e.message}`);
          this.finishLocalRun('waiting', e.message);
        } else {
          this.statusKind = 'error';
          this.statusText = '出错';
          this.log.error(e.message);
          this.finishLocalRun('error', e.message);
        }
      });
    return true;
  }

  private onLocalRunTurn(step: TrajectoryTurn): void {
    if (step.kind === 'finish' || step.kind === 'ask') {
      const spoken = step.detail.length > 0 ? step.detail : step.action;
      if (spoken.length > 0) {
        this.onModelSpeech(spoken);
      }
    }
    const trace = this.liveTrace;
    if (trace === null) {
      return;
    }
    const copy = step.clone();
    if (copy.run === 0) {
      copy.run = this.liveRunSeq;
    }
    trace.turns.push(copy);
    trace.rev += 1;
    const session = this.sessionById(this.liveSessionId);
    if (session !== null) {
      if (session.id === this.activeSessionId) {
        this.chatItems = session.messages.slice();
        this.scrollChatSoon();
      }
      session.rev += 1;
      this.sessions = this.sessions.slice();
      this.saveSessionsSoon();
    }
    this.bumpWeb();
  }

  private appendTraceLine(line: string): void {
    const trace = this.liveTrace;
    if (trace === null) {
      return;
    }
    const text = line.trim();
    if (text.length === 0) {
      return;
    }
    if (trace.lines.length > 0 && trace.lines[trace.lines.length - 1] === text) {
      return;
    }
    trace.lines.push(text);
    if (trace.lines.length > 20) {
      trace.lines.shift();
    }
    trace.rev += 1;
    const session = this.sessionById(this.liveSessionId);
    if (session !== null) {
      if (session.id === this.activeSessionId) {
        this.chatItems = session.messages.slice();
        this.scrollChatSoon();
      }
      session.rev += 1;
      this.sessions = this.sessions.slice();
      this.saveSessionsSoon();
    }
    this.bumpWeb();
  }

  /** Adds a voice/web interjection or correction to the running loop and session context. */
  private queueSupplement(text: string, correct: boolean, source: string): void {
    const prefix = correct ? '用户纠偏：以下要求取代与之冲突的旧目标' : '用户补充或回答';
    const block = `${prefix}\n${text}`;
    this.pendingSupplements.push(block);
    const session = this.sessionById(this.liveSessionId);
    if (session !== null) {
      const item = new ChatItem();
      item.id = ++this.chatSeq;
      item.role = 'user';
      item.kind = 'text';
      if (source === '语音') {
        item.title = correct ? '语音修正目标' : '语音插队';
      } else {
        item.title = correct ? '网页 · 修正目标' : '网页 · 补充要求';
      }
      item.text = text;
      item.time = this.clockNow();
      item.rev = 1;
      session.messages.push(item);
      session.instruction = `${session.instruction}\n${block}`;
      this.touchSession(session);
    }
    this.appendTraceLine(`${correct ? '收到纠偏' : '收到补充'}：${text}`);
    this.bumpWeb();
    this.scrollChatSoon();
  }

  private finishLocalRun(kind: string, value: string): void {
    const leftovers = this.takeVoiceSupplement();
    if (leftovers.length > 0) {
      this.log.info(`有语音插队未在任务结束前处理，已保留在会话：${leftovers}`);
    }
    const trace = this.liveTrace;
    const session = this.sessionById(this.liveSessionId);
    if (trace !== null) {
      trace.kind = 'trace';
      if (kind === 'done') {
        trace.title = '已完成';
      } else if (kind === 'waiting') {
        trace.title = '等待回复';
      } else if (kind === 'stopped') {
        trace.title = '已停止';
      } else {
        trace.title = '出错';
      }
      trace.rev += 1;
    }
    if (session !== null) {
      const item = new ChatItem();
      item.id = ++this.chatSeq;
      item.role = 'agent';
      item.time = this.clockNow();
      item.rev = 1;
      if (kind === 'done') {
        item.kind = 'result';
        item.title = 'Skydive';
        item.text = value.length > 0 ? value : '已完成';
        session.state = '已完成';
        session.result = value;
      } else if (kind === 'waiting') {
        item.kind = 'info';
        item.title = 'Skydive · 需要你回复';
        item.text = value;
        session.state = '等待回复';
        session.result = value;
      } else if (kind === 'stopped') {
        item.kind = 'info';
        item.title = 'Skydive';
        item.text = '已停止';
        session.state = '已停止';
        session.result = '已停止';
      } else {
        item.kind = 'error';
        item.title = 'Skydive · 出错';
        item.text = value.length > 0 ? value : '执行失败';
        session.state = '出错';
        session.result = item.text;
      }
      session.messages.push(item);
      if (this.currentBook !== null) {
        session.notes = this.currentBook.notesList();
      }
      this.touchSession(session);
    }
    this.localRunActive = false;
    this.liveTrace = null;
    this.liveSessionId = '';
    this.currentBook = null;
    this.running = false;
    this.runPaused = false;
    this.runStopping = false;
    this.voiceRunDetail = '';
    this.micPausedForSpeech = false;
    if (this.speech !== null) {
      this.speech.setStreamingSupplement(false);
    }
    if (kind === 'done') {
      this.voiceStatusText = '任务已完成';
      this.voiceFinalText = value;
    } else if (kind === 'waiting') {
      this.voiceStatusText = '等待你的回复';
      this.voiceFinalText = value;
    } else if (kind === 'stopped') {
      this.voiceStatusText = '任务已停止';
      this.voiceFinalText = '已停止';
    } else {
      this.voiceStatusText = '任务出错，请查看会话记录';
      this.voiceFinalText = value;
    }
    if (this.voiceStage === 'running' || this.voiceStage === 'sent' || this.voiceStage === 'queued') {
      this.setVoiceStage(this.voiceListening ? 'listening' : 'idle');
    } else {
      this.updateVoiceEntryUi();
    }
    this.bumpWeb();
    this.scrollChatSoon();
    this.releaseVoiceKeepAliveIfIdle();
  }

  /** Consumes pending interjections/corrections for the running loop (next turn applies them). */
  private takeVoiceSupplement(): string {
    if (this.pendingSupplements.length === 0) {
      return '';
    }
    const text = this.pendingSupplements.join('\n');
    this.pendingSupplements = [];
    return text;
  }

  /** Shared visible execution wrapper: PiP preview, keep-alive, background, cleanup. */
  private async executeRun(task: string, device: OhosDevice | null, model: FlashClient, book: RunBook,
    report: RunReport, opts: RunOptions, isCancelled: () => boolean,
    isPaused?: () => boolean, takeSupplement?: () => string, dshMode: boolean = false,
    dshEnv?: DshLoopEnv, relayMode: boolean = false): Promise<string> {
    let finalState = '';
    let finalText = '';
    try {
      const ctx = this.abilityContext;
      if (ctx !== null) {
        if (this.pipStopTimer >= 0) {
          clearTimeout(this.pipStopTimer);
          this.pipStopTimer = -1;
        }
        this.pipStatus = '准备中';
        this.pipSpeechText = '';
        this.pipActions = [];
        const initial = new PipProgress('Skydive', '连接中', [], '', '', '');
        const pipOk = await this.pipOverlay.start(ctx, this.pipXController, initial);
        this.log.info(pipOk ? 'Skydive 文字画中画已启动' :
          `画中画不可用：${this.pipOverlay.lastError}`);
      }
      // Enable streaming voice supplements while task is active.
      if (this.speech !== null) {
        this.speech.setStreamingSupplement(true);
      }
      this.updateVoiceEntryUi();
      const kept = await this.startKeepAlive();
      // Relay mode needs the app in the foreground for the system screen-capture
      // consent dialog; it moves to background after consent resolves.
      if (kept && this.abilityContext !== null && !relayMode) {
        try {
          this.log.info('已申请后台保活，切换到后台执行任务（可点通知或画中画返回）');
          await this.abilityContext.moveAbilityToBackground();
          await this.sleep(350);
        } catch (e) {
          this.log.debug(`最小化应用失败：${(e as Error).message}`);
        }
      } else if (!kept) {
        this.log.debug('未获得后台保活；建议保持本应用在前台或缩短任务');
      }
      const result = relayMode ?
        await this.runRelayTask(task, device as OhosDevice, report, isCancelled, isPaused, takeSupplement) :
        (dshMode ?
          await runDshTask(task, report, opts, isCancelled, isPaused, takeSupplement, dshEnv) :
          await runTask(task, device as OhosDevice, model, book, report, opts, isCancelled, isPaused,
            takeSupplement));
      finalState = '已完成';
      finalText = result;
      return result;
    } catch (e) {
      if (e instanceof StoppedError) {
        finalState = '已停止';
        finalText = '任务已停止';
      } else if (e instanceof QuestionError) {
        finalState = '等待回复';
        finalText = e.message;
      } else {
        finalState = '出错';
        finalText = (e as Error).message;
      }
      throw e as Error;
    } finally {
      if (this.speech !== null) {
        this.speech.setStreamingSupplement(false);
      }
      if (finalState.length > 0) {
        if (this.pipSpeechText.length === 0 && finalText.length > 0 && this.relaySession.isRunning() === false) {
          this.pipSpeechText = finalText;
        }
        this.showPipFinal(finalState, this.pipSpeechText.length > 0 ? this.pipSpeechText : finalText);
      }
      await this.releaseKeepAlive();
      if (device !== null) {
        await device.cleanup();
      }
    }
  }

  private async runRelayTask(task: string, device: OhosDevice, report: RunReport,
    isCancelled: () => boolean, isPaused?: () => boolean, takeSupplement?: () => string): Promise<string> {
    const cfg: RelayConfig = {
      key: this.relayKey.trim(),
      endpoint: this.relayEndpoint.trim(),
      reasoningEffort: this.thinkingEffort === 'off' ? 'low' : this.thinkingEffort,
      width: 720,
      height: 1634
    };
    this.relaySession.onSpeech = (text: string): void => {
      this.onModelSpeech(text);
    };
    this.relaySession.start(task, device, report, cfg);
    report.debug('中转站 Skydive · 已发起托管 WebRTC 会话（¥0.07/分钟，断连即停）');
    // Keep foreground until system display-capture consent settles or channel opens.
    let movedToBack = false;
    while (this.relaySession.isRunning()) {
      if (isCancelled()) {
        this.relaySession.stop();
        break;
      }
      if (this.speech !== null && this.speech.isListening() && !this.micPausedForSpeech) {
        this.relaySession.setMicPaused(true);
        this.micPausedForSpeech = true;
      }
      if (!movedToBack && this.relaySession.isCaptureStarted() && this.abilityContext !== null) {
        movedToBack = true;
        try {
          await this.abilityContext.moveAbilityToBackground();
        } catch (_e) {
          // keep running in foreground if background transition fails
        }
      }
      if (takeSupplement !== undefined) {
        const extra = takeSupplement().trim();
        if (extra.length > 0) {
          // Strip internal UI prefix before forwarding user words to the hosted model.
          const parts = extra.split('\n');
          const cleaned = parts.filter((line: string): boolean =>
            line !== '用户补充或回答' && !line.startsWith('用户纠偏：')).join('\n').trim();
          const forwardText = cleaned.length > 0 ? cleaned : extra;
          report.status('已收到用户补充');
          this.relaySession.supplement(forwardText);
        }
      }
      await this.sleep(200);
    }
    if (this.relaySession.lastError.length > 0) {
      throw new Error(`中转站 Skydive 失败：${this.relaySession.lastError}`);
    }
    if (isCancelled()) {
      throw new StoppedError();
    }
    return '中转站 Skydive 会话已结束';
  }

  private stopTask(): void {
    if (!this.running) {
      return;
    }
    if (this.backendMode === 'relay') {
      this.cancelFlag = true;
      this.relaySession.stop();
      this.log.info('已请求停止中转站 Skydive 会话（关闭 WebRTC 连接即停止计费）');
      return;
    }
    if (!this.cancelFlag) {
      this.cancelFlag = true;
      this.runPaused = false;
      this.runStopping = true;
      this.statusText = '正在停止';
      this.statusKind = 'waiting';
      this.appendTraceLine('已请求停止');
      this.log.info('已请求停止，当前步骤结束后停止任务');
      this.log.status('正在释放输入');
      this.bumpWeb();
    }
  }

  // ---- LAN service (computer input -> phone execution, skydive-flash scheme) ----

  private loadLanPage(): string {
    const ctx = this.abilityContext;
    if (ctx === null) {
      throw new Error('应用上下文不可用');
    }
    const bytes: Uint8Array = ctx.resourceManager.getRawFileContentSync('mobile.html');
    const decoder = util.TextDecoder.create('utf-8');
    return decoder.decodeToString(bytes);
  }

  private makeHub(): LanHub {
    const bridge = new IndexSessionBridge(
      (): HubSnapshot => this.bridgeSnapshot(),
      (text: string): string => this.bridgeStart(text),
      (text: string, correct: boolean): string => this.bridgeFollow(text, correct),
      (id: string): string => this.bridgeOpen(id),
      (): string => this.bridgePause(),
      (): string => this.bridgeResume(),
      (): string => this.bridgeStop(),
      (text: string): string => this.bridgeNote(text)
    );
    return new LanHub(bridge, this.log, (): void => {
      if (this.lanHub !== null) {
        this.syncLanState();
      }
    });
  }

  private syncLanState(): void {
    const hub = this.lanHub;
    if (hub === null) {
      this.lanPhase = '';
      this.lanStatus = '';
      return;
    }
    const snap: HubSnapshot = hub.snapshot();
    this.lanPhase = snap.phase;
    this.lanStatus = snap.status;
  }

  private async toggleLan(): Promise<void> {
    if (this.lanBusy) {
      return;
    }
    if (this.lanEnabled) {
      await this.stopLan();
      return;
    }
    this.lanBusy = true;
    this.lanError = '';
    try {
      const ip = await this.session.getLocalIpv4();
      if (ip.length === 0) {
        throw new Error('未找到可用的局域网 IPv4 地址，请连接 Wi-Fi 后重试');
      }
      if (!isPrivateOrLoopback(ip) || ip.startsWith('127.')) {
        throw new Error('当前 Wi-Fi 地址不是私网 IPv4，无法开放局域网服务');
      }
      const pageHtml = this.loadLanPage();
      const hub = this.makeHub();
      const server = new LanServer(hub, ip, LAN_PORT, pageHtml, (line: string): void => {
        this.log.info(line);
      });
      const info: LanInfo = await server.start();
      this.lanHub = hub;
      this.lanServer = server;
      this.lanEnabled = true;
      this.lanUrl = info.url;
      this.lanFingerprint = info.fingerprint;
      this.webRevision += 1;
      this.syncLanState();
      this.log.info(`局域网服务已开启 · 在电脑浏览器打开 ${info.url}（证书指纹 SHA-256 ${info.fingerprint}）`);
      const kept = await this.startKeepAlive();
      this.log.info(kept ? '局域网服务已申请后台保活，切到后台后仍可接收电脑指令' :
        '局域网服务后台保活未生效，建议保持本应用在前台');
    } catch (e) {
      this.lanError = (e as Error).message;
      this.log.error(`局域网服务开启失败：${this.lanError}`);
      const failedServer = this.lanServer;
      this.lanServer = null;
      this.lanHub = null;
      this.lanEnabled = false;
      this.lanUrl = '';
      this.lanFingerprint = '';
      this.lanPhase = '';
      this.lanStatus = '';
      if (failedServer !== null) {
        try {
          await failedServer.stop();
        } catch (stopError) {
          // already stopped
        }
      }
    } finally {
      this.lanBusy = false;
    }
  }

  private async stopLan(): Promise<void> {
    this.lanBusy = true;
    try {
      const server = this.lanServer;
      this.lanServer = null;
      if (server !== null) {
        await server.stop();
      }
      this.lanHub = null;
      this.lanEnabled = false;
      this.lanUrl = '';
      this.lanFingerprint = '';
      this.lanError = '';
      this.lanPhase = '';
      this.lanStatus = '';
      this.log.info('局域网服务已关闭（已在执行的任务不受影响）');
      if (!this.running && !this.ballEnabled) {
        await this.stopKeepAlive();
      }
    } catch (e) {
      this.log.error(`局域网服务关闭失败：${(e as Error).message}`);
    } finally {
      this.lanBusy = false;
    }
  }

  // ---- Voice input (flash ball + PiP entry, fills the task box only) ----

  aboutToDisappear(): void {
    if (this.saveTimer >= 0) {
      clearTimeout(this.saveTimer);
      this.saveTimer = -1;
    }
    this.saveSessionsNow();
    const speech = this.speech;
    if (speech !== null) {
      speech.shutdown();
    }
    const ball = this.ball;
    if (ball !== null) {
      ball.hide();
    }
  }

  private handleSpeechState(state: string, detail: string): void {
    this.voiceStatusText = detail;
    if (state === 'starting' || state === 'listening' || state === 'stopping' || state === 'idle' ||
      state === 'error') {
      this.log.info(`语音输入 · ${detail}`);
    }
    if (state === 'starting' || state === 'listening') {
      this.voiceListening = state === 'listening';
      if (this.voiceStage !== 'listening') {
        this.setVoiceStage('listening');
      } else {
        this.updateVoiceEntryUi();
      }
      this.syncMicPriorityForSpeech();
      return;
    }
    if (state === 'stopping' || state === 'idle' || state === 'error') {
      const was = this.voiceListening;
      this.voiceListening = false;
      if (was || state === 'stopping' || state === 'error') {
        const keeper = this.keeper;
        if (keeper !== null) {
          keeper.setAudioRecording(false).catch((_e: Object): void => {
          });
        }
      }
      if (state === 'stopping') {
        // Keep the red listening look during the short finish handshake.
        if (this.voiceStage !== 'listening') {
          this.setVoiceStage('listening');
        } else {
          this.updateVoiceEntryUi();
        }
        return;
      }
      this.setVoiceStage(this.isTaskExecuting() ? 'running' : 'idle');
    }
    this.syncMicPriorityForSpeech();
  }

  private handleSpeechPartial(text: string): void {
    this.voiceLiveText = text;
    if (!this.isTaskExecuting()) {
      this.taskText = appendSpeechText(this.voiceBase, text);
    }
    this.updateVoiceEntryUi();
  }

  private isTaskExecuting(): boolean {
    return (this.running && this.localRunActive) || this.relaySession.isRunning();
  }

  /** Called by SpeechInput in streaming-supplement mode (no second tap needed). */
  private handleStreamingSpeechChunk(chunk: string): void {
    const text = chunk.trim();
    if (text.length === 0) {
      return;
    }
    if (this.isTaskExecuting()) {
      this.queueSupplement(text, false, '语音');
      this.voiceStatusText = `执行中 · 已追加语音：${text}`;
      this.log.info(`流式语音追加 · 执行中已接收 · ${text}`);
      this.setVoiceStage('running');
      this.updatePipRunning();
    }
  }

  private handleSpeechFinal(text: string): void {
    const finalText = text.trim();
    this.voiceLiveText = '';
    if (finalText.length === 0) {
      if (!this.isTaskExecuting()) {
        this.taskText = this.voiceBase;
      }
      this.voiceStatusText = this.isTaskExecuting() ? '执行中（本轮无新语音）' : '未识别到内容，未发送';
      this.setVoiceStage(this.isTaskExecuting() ? 'running' : 'idle');
      return;
    }
    if (this.isTaskExecuting()) {
      this.queueSupplement(finalText, false, '语音');
      this.taskText = this.voiceBase;
      this.voiceStatusText = `执行中 · 已追加：${finalText}`;
      this.log.info(`语音追加 · 已送入执行中的会话 · ${finalText}`);
      this.setVoiceStage('running');
      return;
    }
    if (this.running) {
      this.taskText = appendSpeechText(this.voiceBase, finalText);
      this.voiceStatusText = '当前为局域网任务，暂不支持语音追加（内容已回填任务框）';
      this.log.info('语音输入 · 局域网任务执行中，仅回填任务框');
      this.updateVoiceEntryUi();
      return;
    }
    this.taskText = appendSpeechText(this.voiceBase, finalText);
    const launched = this.submitTask(this.taskText.trim(), '语音输入');
    if (launched) {
      this.voiceStatusText = '已提交首轮任务，执行中';
      this.log.info(`语音发送 · 已提交首轮任务 · ${finalText}`);
      this.setVoiceStage('running');
    } else {
      this.voiceStatusText = `发送失败：${this.lastLaunchError}（识别内容已保留在任务框）`;
      this.log.error(`语音发送失败 · ${this.lastLaunchError}`);
      this.setVoiceStage('idle');
    }
  }

  private handleSpeechError(message: string): void {
    this.voiceStatusText = message;
    this.log.error(`语音输入 · ${message}`);
    this.voiceListening = false;
    const keeper = this.keeper;
    if (keeper !== null) {
      keeper.setAudioRecording(false).catch((_e: Object): void => {});
    }
    this.setVoiceStage(this.isTaskExecuting() ? 'running' : 'idle');
  }

  /** Keeps the stage aligned with whether the agent is currently executing. */
  private setVoiceStage(stage: string): void {
    if (this.sentFlashTimer >= 0) {
      clearTimeout(this.sentFlashTimer);
      this.sentFlashTimer = -1;
    }
    this.voiceStage = stage;
    this.updateVoiceEntryUi();
  }

  private voiceStageLabel(): string {
    if (this.voiceStage === 'listening') {
      return '正在聆听 · 说完自动追加 / 点按结束';
    }
    if (this.voiceStage === 'running') {
      return '执行中 · 语音自动追加';
    }
    if (this.isTaskExecuting()) {
      return '执行中 · 点闪控球语音追加';
    }
    return '待命 · 点闪控球开始';
  }

  private voiceStageColor(): string {
    if (this.voiceStage === 'listening') {
      return '#D93025';
    }
    if (this.voiceStage === 'running' || this.isTaskExecuting()) {
      return '#3B9CFF';
    }
    return '#2F6BFF';
  }

  private voiceStageFill(): string {
    if (this.voiceStage === 'running') {
      return '#EAF4FF';
    }
    if (this.isTaskExecuting()) {
      return '#EAF4FF';
    }
    if (this.voiceStage === 'listening') {
      return '#FDECEA';
    }
    return '#F3F5F8';
  }

  private updateVoiceEntryUi(): void {
    const stage = (this.voiceStage !== 'listening' && this.isTaskExecuting()) ? 'running' : this.voiceStage;
    const ball = this.ball;
    if (ball !== null && this.ballEnabled) {
      let detail = '点击开始';
      if (stage === 'listening') {
        detail = this.voiceLiveText.length > 0 ? this.voiceLiveText : '正在聆听…';
      } else if (stage === 'running') {
        detail = this.voiceLiveText.length > 0 ? this.voiceLiveText :
          (this.voiceRunDetail.length > 0 ? this.voiceRunDetail : '执行中 · 语音自动追加');
      }
      // Always pass 'running' color mode to FlashBall so label stays 执行中.
      ball.update(stage, detail).catch((_e: Object): void => {});
    }
  }

  private syncMicPriorityForSpeech(): void {
    const shouldPause = this.voiceListening && this.relaySession.isRunning();
    if (shouldPause && !this.micPausedForSpeech) {
      this.relaySession.setMicPaused(true);
      this.micPausedForSpeech = true;
    } else if (!shouldPause && this.micPausedForSpeech) {
      this.relaySession.setMicPaused(false);
      this.micPausedForSpeech = false;
    }
  }

  private onVoiceEntryToggle(source: string): void {
    const speech = this.speech;
    if (speech === null || this.voiceToggleBusy) {
      return;
    }
    if (speech.isListening()) {
      this.log.info(`语音输入结束请求 · 入口 ${source}`);
      speech.stop();
      return;
    }
    this.startVoiceInput(source);
  }

  private async startVoiceInput(source: string): Promise<void> {
    if (this.voiceToggleBusy) {
      return;
    }
    const speech = this.speech;
    const ctx = this.abilityContext;
    if (speech === null || ctx === null) {
      return;
    }
    this.voiceToggleBusy = true;
    try {
      this.voiceBase = this.isTaskExecuting() ? '' : this.taskText;
      this.voiceLiveText = '';
      this.voiceStatusText = '正在准备语音识别';
      this.updateVoiceEntryUi();
      const keeper = this.keeper;
      const kept = await this.startKeepAlive();
      if (keeper !== null) {
        await keeper.setAudioRecording(true);
      }
      this.log.info(`语音输入开始 · 入口 ${source} · 后台保活 ${kept ? '已开启' : '未开启'}`);
      const ok = await speech.start(ctx);
      if (!ok && keeper !== null) {
        await keeper.setAudioRecording(false);
      }
    } catch (e) {
      if (this.keeper !== null) {
        await this.keeper.setAudioRecording(false);
      }
      this.handleSpeechError(`语音输入启动失败：${(e as Error).message}`);
    } finally {
      this.voiceToggleBusy = false;
    }
  }

  private releaseVoiceKeepAliveIfIdle(): void {
    if (!this.ballEnabled && !this.pipManualEnabled && !this.pipOverlay.isActive() && !this.running && !this.lanEnabled) {
      this.stopKeepAlive().catch((_e: Object): void => {
      });
    }
  }

  private async togglePipTextOverlay(): Promise<void> {
    if (this.pipOverlay.isActive()) {
      this.pipManualEnabled = false;
      await this.pipOverlay.stop();
      this.releaseVoiceKeepAliveIfIdle();
      return;
    }
    const ctx = this.abilityContext;
    if (ctx === null) {
      return;
    }
    this.pipSpeechText = '';
    const ok = await this.pipOverlay.start(ctx, this.pipXController, new PipProgress('Skydive', '待命', [], '', '', ''));
    if (!ok) {
      this.log.error(`文字画中画开启失败：${this.pipOverlay.lastError}`);
    } else {
      this.pipManualEnabled = true;
      this.log.info('文字画中画已开启（显示 Skydive 说的话）');
      await this.startKeepAlive();
    }
  }

  private onBallStopped(): void {
    this.ballEnabled = false;
    if (this.speech !== null && this.speech.isListening()) {
      this.speech.cancel();
    }
    this.log.info('闪控球已被系统关闭');
    this.releaseVoiceKeepAliveIfIdle();
  }

  private async toggleBall(): Promise<void> {
    if (this.ballBusy) {
      return;
    }
    this.ballBusy = true;
    this.ballError = '';
    try {
      const ball = this.ball;
      const ctx = this.abilityContext;
      const speech = this.speech;
      if (ball === null || ctx === null || speech === null) {
        throw new Error('应用上下文或语音模块不可用');
      }
      if (this.ballEnabled) {
        if (speech.isListening()) {
          speech.cancel();
        }
        await ball.hide();
        this.ballEnabled = false;
        this.log.info('闪控球已关闭');
        this.releaseVoiceKeepAliveIfIdle();
        return;
      }
      const granted = await speech.ensurePermission(ctx);
      if (!granted) {
        throw new Error('未授予麦克风权限，请在系统权限中允许后重试');
      }
      const ok = await ball.show(ctx, (): void => {
        this.onVoiceEntryToggle('ball');
      }, (): void => {
        this.onBallStopped();
      });
      if (!ok) {
        throw new Error(ball.lastError.length > 0 ? ball.lastError : '闪控球启动失败');
      }
      this.ballEnabled = true;
      this.log.info('闪控球已开启（点一次开始，再点一次结束并发送；执行中再点为插队）');
      const kept = await this.startKeepAlive();
      this.log.debug(`语音模式后台保活 · ${kept ? '已开启' : '未开启'}`);
      this.updateVoiceEntryUi();
    } catch (e) {
      this.ballError = (e as Error).message;
      this.log.error(`闪控球：${this.ballError}`);
    } finally {
      this.ballBusy = false;
    }
  }

  private traceOkCount(item: ChatItem): number {
    let count = 0;
    for (const t of item.turns) {
      if (t.ok) {
        count += 1;
      }
    }
    return count;
  }

  private traceFailCount(item: ChatItem): number {
    let count = 0;
    for (const t of item.turns) {
      if (!t.ok) {
        count += 1;
      }
    }
    return count;
  }

  private toggleTrace(itemId: number): void {
    const session = this.activeSession();
    for (const item of session.messages) {
      if (item.id === itemId) {
        item.open = !item.open;
        item.rev += 1;
        break;
      }
    }
    this.chatItems = session.messages.slice();
    this.sessions = this.sessions.slice();
    this.saveSessionsSoon();
  }

  private runChecks(): void {
    const failures = runSelfTest();
    if (failures.length === 0) {
      this.log.info('端侧自检通过（按键/手机动作/输入校验/Base64/坐标映射/焦点解析）');
    } else {
      this.log.error(`端侧自检失败 ${failures.length} 项：${failures.join('；')}`);
    }
  }

  @Builder
  sectionTitle(title: string) {
    Text(title)
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor('#717B91')
      .margin({ top: 4, bottom: 6 })
      .width('100%')
  }

  private currentTitle(): string {
    for (const s of this.sessions) {
      if (s.id === this.activeSessionId) {
        return s.title.length > 0 ? s.title : '新会话';
      }
    }
    return '新会话';
  }

  private headerSubtitle(): string {
    const parts: string[] = [];
    parts.push(this.session.isConnected() ? 'HDC 已连接' : 'HDC 未连接');
    if (this.lanEnabled) {
      parts.push('局域网已开启');
    }
    if (this.ballEnabled) {
      parts.push('闪控球');
    }
    return parts.join(' · ');
  }

  @Builder
  railView() {
    Column() {
      Text('≡')
        .fontSize(24)
        .fontColor('#57647A')
        .width(40)
        .height(42)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          this.sidebarOpen = true;
        })
      Text('＋')
        .fontSize(24)
        .fontColor('#3566F6')
        .width(40)
        .height(42)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          this.startNewSession();
        })
      Blank()
      Text('设置')
        .fontSize(10)
        .fontWeight(FontWeight.Medium)
        .fontColor('#57647A')
        .width(40)
        .height(40)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          this.showSettings = true;
        })
    }
    .width(46)
    .height('100%')
    .backgroundColor('#F6F8FC')
    .borderWidth({ right: 1 })
    .borderColor('#EDF0F6')
    .padding({ top: 10, bottom: 12 })
  }

  @Builder
  sidebarView() {
    Column() {
      Row() {
        Text('Skydive')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor('#1C2335')
        Blank()
        Text('收起')
          .fontSize(13)
          .fontColor('#3566F6')
          .padding({ left: 8, right: 4, top: 6, bottom: 6 })
          .onClick(() => {
            this.sidebarOpen = false;
          })
      }
      .width('100%')
      .height(48)
      .padding({ left: 16, right: 12 })

      Button('＋ 开始新会话')
        .width('100%')
        .height(42)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .backgroundColor('#3566F6')
        .borderRadius(12)
        .onClick(() => {
          this.startNewSession();
        })

      Text(`会话（${this.sessions.length}）`)
        .fontSize(12)
        .fontColor('#717B91')
        .margin({ top: 14, bottom: 4 })
        .width('100%')

      Scroll() {
        Column({ space: 2 }) {
          ForEach(this.sessions, (s: SessionRecord) => {
            Column() {
              Row() {
                Text(s.title)
                  .fontSize(14)
                  .fontColor(s.id === this.activeSessionId ? '#2856DD' : '#384154')
                  .fontWeight(s.id === this.activeSessionId ? FontWeight.Medium : FontWeight.Normal)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                Text(s.state)
                  .fontSize(10)
                  .fontColor(s.state === '执行中' ? '#3566F6' : (s.state === '出错' ? '#C3444D' : '#717B91'))
                  .margin({ left: 6 })
              }
              .width('100%')
              Text(s.messages.length > 0 ? s.updatedAt : '暂无消息')
                .fontSize(10)
                .fontColor('#929BAC')
                .margin({ top: 2 })
                .width('100%')
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding({ left: 10, right: 10, top: 8, bottom: 8 })
            .backgroundColor(s.id === this.activeSessionId ? '#E7EEFF' : '#FFFFFF')
            .borderRadius(10)
            .onClick(() => {
              this.selectSession(s.id);
            })
          }, (s: SessionRecord) => `${s.id}-${s.rev}`)
        }
        .width('100%')
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .margin({ top: 2 })

      Row() {
        Text('设置')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor('#384154')
        Blank()
        Text('调试地址 · API Key · 局域网')
          .fontSize(10)
          .fontColor('#929BAC')
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 12, bottom: 8 })
      .borderWidth({ top: 1 })
      .borderColor('#E6EAF1')
      .margin({ top: 6 })
      .onClick(() => {
        this.sidebarOpen = false;
        this.showSettings = true;
      })
    }
    .width(276)
    .height('100%')
    .backgroundColor('#F6F8FC')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .shadow({ radius: 16, color: '#33000000', offsetX: 2, offsetY: 0 })
  }

  @Builder
  settingsSectionTitle(title: string) {
    Text(title)
      .fontSize(14)
      .fontWeight(FontWeight.Medium)
      .fontColor('#22262E')
      .margin({ top: 2, bottom: 4 })
      .width('100%')
  }

  @Builder
  settingsView() {
    Column() {
      Row() {
        Text('设置')
          .fontSize(19)
          .fontWeight(FontWeight.Bold)
          .fontColor('#111318')
        Blank()
        Button('返回')
          .height(34)
          .fontSize(13)
          .backgroundColor('#EEF1F6')
          .fontColor('#2856DD')
          .onClick(() => {
            this.showSettings = false;
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 10 })

      Scroll() {
        Column({ space: 12 }) {
          Column() {
            this.settingsSectionTitle('本机无线调试地址（无需电脑）')
            Text('开启 设置 → 系统 → 开发者选项 → 无线调试。应用会尝试自动获取本机 IPv4 与端口；获取不到时可手动补全端口。首次连接在系统弹窗中点击“信任”。')
              .fontSize(11)
              .fontColor('#717B91')
              .width('100%')
              .margin({ bottom: 8 })
            Row({ space: 8 }) {
              TextInput({ text: this.endpoint, placeholder: '192.168.1.20:41049' })
                .layoutWeight(1)
                .height(42)
                .enabled(!this.running)
                .onChange((value: string) => {
                  this.endpoint = value;
                })
              Button('自动获取')
                .height(42)
                .fontSize(12)
                .backgroundColor('#EEF4FF')
                .fontColor('#2856DD')
                .enabled(!this.running)
                .onClick(() => {
                  this.autoFillEndpoint();
                })
              Button(this.connecting ? '连接中' : '连接')
                .height(42)
                .fontSize(12)
                .enabled(!this.running && !this.connecting)
                .onClick(() => {
                  this.connectDevice();
                })
            }
            .width('100%')
            Text(this.hdcText)
              .fontSize(12)
              .fontColor('#3B4A63')
              .margin({ top: 8 })
              .width('100%')
            if (this.screenText.length > 0) {
              Text(`屏幕分辨率（自动获取）：${this.screenText} · 模型画面短边 ${this.settings.shortSide}px`)
                .fontSize(11)
                .fontColor('#717B91')
                .margin({ top: 4 })
                .width('100%')
            }
            if (this.capsText.length > 0) {
              Text(`能力：${this.capsText}`)
                .fontSize(11)
                .fontColor('#717B91')
                .margin({ top: 4 })
                .width('100%')
            }
            Row({ space: 8 }) {
              Text('输入通道')
                .fontSize(12)
                .fontColor('#717B91')
              ForEach(CHANNEL_OPTIONS, (opt: ChannelOption) => {
                Text(opt.label)
                  .fontSize(12)
                  .fontColor(this.channel === opt.value ? '#FFFFFF' : '#3B4A63')
                  .backgroundColor(this.channel === opt.value ? '#2F6BFF' : '#EEF1F6')
                  .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                  .borderRadius(12)
                  .onClick(() => {
                    if (!this.running) {
                      this.channel = opt.value;
                      if (this.device !== null) {
                        this.device.setChannel(opt.value);
                      }
                      this.saveSettingsQuiet();
                    }
                  })
              }, (opt: ChannelOption) => opt.value)
            }
            .margin({ top: 10 })
            .width('100%')
          }
          .cardStyle()

          Column() {
            this.settingsSectionTitle('后端模式')
            Row({ space: 8 }) {
              Button('本机 DeepSeek')
                .layoutWeight(1)
                .height(34)
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .enabled(!this.running)
                .backgroundColor(this.backendMode === 'deepseek' ? '#3566F6' : '#EEF4FF')
                .fontColor(this.backendMode === 'deepseek' ? '#FFFFFF' : '#2856DD')
                .borderRadius(17)
                .onClick(() => {
                  this.setBackendMode('deepseek');
                })
              Button('中转站 Skydive')
                .layoutWeight(1)
                .height(34)
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .enabled(!this.running)
                .backgroundColor(this.backendMode === 'relay' ? '#3566F6' : '#EEF4FF')
                .fontColor(this.backendMode === 'relay' ? '#FFFFFF' : '#2856DD')
                .borderRadius(17)
                .onClick(() => {
                  this.setBackendMode('relay');
                })
            }
            .width('100%')
            if (this.backendMode === 'relay') {
              Text('中转站 Skydive（7maoo 托管）：WebRTC 实时画面 + 音频，电脑端命令映射到手机触屏，¥0.07/分钟，停止或断连即停计费。')
                .fontSize(10)
                .fontColor('#717B91')
                .margin({ top: 6 })
                .width('100%')
              Text('中转站 API Key')
                .fontSize(12)
                .fontColor('#3B4A63')
                .margin({ top: 6 })
              TextInput({ text: this.relayKey, placeholder: '7maoo skydive 密钥' })
                .type(InputType.Normal)
                .height(40)
                .enabled(!this.running)
                .onChange((value: string) => {
                  this.relayKey = value;
                })
              Text('中转站地址')
                .fontSize(12)
                .fontColor('#3B4A63')
                .margin({ top: 6 })
              TextInput({ text: this.relayEndpoint, placeholder: 'https://api.7maoo.com' })
                .type(InputType.Normal)
                .height(40)
                .enabled(!this.running)
                .onChange((value: string) => {
                  this.relayEndpoint = value;
                })
            }
          }
          .cardStyle()

          Column() {
            this.settingsSectionTitle('DeepSeek API Key')
            TextInput({ text: this.apiKey, placeholder: 'sk-...' })
              .type(InputType.Normal)
              .height(42)
              .enabled(!this.running)
              .onChange((value: string) => {
                this.apiKey = value;
              })
            Text(`模型：deepseek-flash（默认）· 非思考模式 · 密钥仅保存在本机应用沙箱，只用于向 api.deepseek.com 发起 HTTPS 请求。`)
              .fontSize(11)
              .fontColor('#8A8F99')
              .margin({ top: 6 })
              .width('100%')
            Row({ space: 8 }) {
              Text('行动轮次上限')
                .fontSize(12)
                .fontColor('#3B4A63')
              Blank()
              Button('-16')
                .height(32)
                .fontSize(12)
                .backgroundColor('#EEF1F6')
                .fontColor('#2856DD')
                .enabled(!this.running)
                .onClick(() => {
                  this.stepMaxTurns(-16);
                })
              TextInput({ text: this.maxTurnsInput, placeholder: '512' })
                .type(InputType.Number)
                .width(72)
                .height(34)
                .fontSize(13)
                .textAlign(TextAlign.Center)
                .enabled(!this.running)
                .onChange((value: string) => {
                  this.maxTurnsInput = value;
                })
              Button('+16')
                .height(32)
                .fontSize(12)
                .backgroundColor('#EEF1F6')
                .fontColor('#2856DD')
                .enabled(!this.running)
                .onClick(() => {
                  this.stepMaxTurns(16);
                })
            }
            .margin({ top: 10 })
            .width('100%')
            Text(`当前 ${this.settings.maxTurns} 轮（默认 ${DEFAULT_MAX_TURNS}，可调 ${MIN_MAX_TURNS}–${MAX_MAX_TURNS}，修改后点“保存设置”或直接发送任务生效）。`)
              .fontSize(11)
              .fontColor('#8A8F99')
              .margin({ top: 4 })
              .width('100%')
            Row({ space: 8 }) {
              Text('动作执行后延时')
                .fontSize(12)
                .fontColor('#3B4A63')
              Blank()
              Button('-100')
                .height(32)
                .fontSize(12)
                .backgroundColor('#EEF1F6')
                .fontColor('#2856DD')
                .enabled(!this.running)
                .onClick(() => {
                  this.stepActionDelay(-100);
                })
              TextInput({ text: this.actionDelayInput, placeholder: '200' })
                .type(InputType.Number)
                .width(72)
                .height(34)
                .fontSize(13)
                .textAlign(TextAlign.Center)
                .enabled(!this.running)
                .onChange((value: string) => {
                  this.actionDelayInput = value;
                })
              Button('+100')
                .height(32)
                .fontSize(12)
                .backgroundColor('#EEF1F6')
                .fontColor('#2856DD')
                .enabled(!this.running)
                .onClick(() => {
                  this.stepActionDelay(100);
                })
            }
            .margin({ top: 10 })
            .width('100%')
            Text(`当前 ${this.settings.actionDelayMs} ms（默认 200 ms，单位 1 ms，可调 0–10000；每次点击/滑动/按键执行完成后等待该时长再截屏，wait 至少等待 max(150, 该值)）。`)
              .fontSize(11)
              .fontColor('#8A8F99')
              .margin({ top: 4 })
              .width('100%')
            Row({ space: 8 }) {
              Text('控件树（精简）')
                .fontSize(12)
                .fontColor('#3B4A63')
              Text(this.uiTreeEnabled ? '按需获取' : '已关闭')
                .fontSize(11)
                .fontColor('#8A8F99')
              Blank()
              Button(this.uiTreeEnabled ? '关闭' : '开启')
                .height(32)
                .fontSize(12)
                .backgroundColor(this.uiTreeEnabled ? '#EEF1F6' : '#2F6BFF')
                .fontColor(this.uiTreeEnabled ? '#2856DD' : '#FFFFFF')
                .enabled(!this.running)
                .onClick(() => {
                  this.toggleUiTree();
                })
            }
            .margin({ top: 10 })
            .width('100%')
            Text('开启后不每轮拉取；仅当模型返回 {"action":"ui_tree"} 时，下一轮截屏后附带精简控件树（类型、可见文字、中心坐标，与模型截图同一像素空间；密码类文本脱敏、数字内部 id 已过滤），用于看图难以定位的小控件；树内容按不可信 UI 数据处理。日志记录每次获取耗时。')
              .fontSize(11)
              .fontColor('#8A8F99')
              .margin({ top: 4 })
              .width('100%')
            Row({ space: 6 }) {
              Text('Skydive 思考深度')
                .fontSize(12)
                .fontColor('#3B4A63')
              Blank()
              ForEach(THINKING_OPTIONS, (opt: EffortOption) => {
                Button(opt.label)
                  .height(30)
                  .fontSize(12)
                  .padding({ left: 10, right: 10 })
                  .backgroundColor(this.thinkingEffort === opt.value ? '#3566F6' : '#EEF1F6')
                  .fontColor(this.thinkingEffort === opt.value ? '#FFFFFF' : '#2856DD')
                  .enabled(!this.running)
                  .onClick(() => {
                    this.setThinkingEffort(opt.value);
                  })
              }, (opt: EffortOption) => opt.value)
            }
            .margin({ top: 10 })
            .width('100%')
            Text(`当前 ${this.thinkingLabel(this.settings.thinkingEffort)}：关闭为快速非思考模式；低/高/最大对应 DeepSeek reasoning_effort low/high/max，思考会增加延迟与输出 token。`)
              .fontSize(11)
              .fontColor('#8A8F99')
              .margin({ top: 4 })
              .width('100%')
            Row({ space: 8 }) {
              Text('联网工具（web_search / web_fetch）')
                .fontSize(12)
                .fontColor('#3B4A63')
              Blank()
              Button(this.webToolsEnabled ? '关闭' : '开启')
                .height(32)
                .fontSize(12)
                .backgroundColor(this.webToolsEnabled ? '#EEF1F6' : '#2F6BFF')
                .fontColor(this.webToolsEnabled ? '#2856DD' : '#FFFFFF')
                .enabled(!this.running)
                .onClick(() => {
                  this.toggleWebTools();
                })
            }
            .margin({ top: 10 })
            .width('100%')
            Text('开启后 Skydive 可返回 {"action":"web_search","query":"…"} 或 {"action":"web_fetch","url":"…"}，应用调用 DeepSeek 官方 Search/Fetch API 并把结果作为下一轮 web_result；仅按需使用，不操作手机。')
              .fontSize(11)
              .fontColor('#8A8F99')
              .margin({ top: 4 })
              .width('100%')
            Row({ space: 10 }) {
              Button('保存设置')
                .layoutWeight(1)
                .height(38)
                .enabled(!this.running)
                .onClick(() => {
                  this.saveSettings();
                })
              Button('端侧自检')
                .layoutWeight(1)
                .height(38)
                .backgroundColor('#3B4A63')
                .enabled(!this.running)
                .onClick(() => {
                  this.runChecks();
                })
            }
            .margin({ top: 10 })
            .width('100%')
          }
          .cardStyle()

          Column() {
            Row() {
              this.settingsSectionTitle('系统提示词（可编辑）')
              Blank()
              Text('恢复默认')
                .fontSize(12)
                .fontColor('#2F6BFF')
                .padding({ left: 8, top: 4, bottom: 4 })
                .onClick(() => {
                  if (!this.running) {
                    this.resetPromptToDefault();
                  }
                })
            }
            .width('100%')
            TextArea({ text: this.promptText, placeholder: '系统提示词' })
              .height(220)
              .fontSize(11)
              .backgroundColor('#F7F9FC')
              .borderRadius(12)
              .enabled(!this.running)
              .onChange((value: string) => {
                this.promptText = value;
              })
            Text('自动模式发送给模型的 system 提示词（GUIDE_PROMPT 与局部放大提示仍由程序按需追加）。修改后点「保存提示词」或直接发送任务生效，保存在本机设置中。')
              .fontSize(11)
              .fontColor('#8A8F99')
              .margin({ top: 6 })
              .width('100%')
            Button('保存提示词')
              .width('100%')
              .height(36)
              .margin({ top: 10 })
              .enabled(!this.running)
              .onClick(() => {
                this.savePrompt();
              })
          }
          .cardStyle()

          Column() {
            this.settingsSectionTitle('局域网服务（电脑输入 · 手机执行）')
            Text('HTTPS 48231 · 自签名证书（界面显示 SHA-256 指纹）· 同源网页 mobile.html · /api/state、/api/command · request_id 去重 · 私网/Host/Origin 校验。网页与手机共用同一条当前对话：电脑和闪控球/聊天发送的消息互相同步、不暂停不切换控制方；历史对话可回看完整行动轨迹并「打开对话」无缝继续。')
              .fontSize(11)
              .fontColor('#717B91')
              .width('100%')
              .margin({ bottom: 8 })
            Button(this.lanBusy ? '处理中…' : (this.lanEnabled ? '关闭局域网服务' : '开启局域网服务'))
              .width('100%')
              .height(40)
              .enabled(!this.lanBusy)
              .backgroundColor(this.lanEnabled ? '#D93025' : '#2F6BFF')
              .onClick(() => {
                this.toggleLan();
              })
            if (this.lanUrl.length > 0) {
              Text(`访问地址：${this.lanUrl}`)
                .fontSize(13)
                .fontColor('#111318')
                .margin({ top: 8 })
                .width('100%')
              Text(`证书指纹 SHA-256：${this.lanFingerprint}`)
                .fontSize(10)
                .fontColor('#3B4A63')
                .margin({ top: 4 })
                .width('100%')
              Text(this.lanPhase.length > 0 ?
                `手机任务状态：${this.lanPhase}${this.lanStatus.length > 0 ? ' · ' + this.lanStatus : ''}` :
                '手机任务状态：空闲')
                .fontSize(11)
                .fontColor('#3B4A63')
                .margin({ top: 4 })
                .width('100%')
            }
            if (this.lanError.length > 0) {
              Text(`局域网服务错误：${this.lanError}`)
                .fontSize(11)
                .fontColor('#D93025')
                .margin({ top: 6 })
                .width('100%')
            }
          }
          .cardStyle()

          Column() {
            Row() {
              this.settingsSectionTitle('运行日志')
              Blank()
              Text(this.showAllLogs ? '收起' : `展开 ${this.logItems.length} 条`)
                .fontSize(12)
                .fontColor('#2F6BFF')
                .onClick(() => {
                  this.showAllLogs = !this.showAllLogs;
                })
            }
            .width('100%')
            if (this.showAllLogs) {
              Column({ space: 4 }) {
                ForEach(this.logItems, (item: LogLine, index: number) => {
                  Text(`${item.time} [${item.tag}] ${item.text}`)
                    .fontSize(10)
                    .fontColor(item.tag === '错误' ? '#D93025' : (item.tag === '动作' ? '#1F9D55' : '#3B4A63'))
                    .width('100%')
                }, (item: LogLine, index: number) => `${index}-${item.time}-${item.text.length}`)
              }
              .width('100%')
              .margin({ top: 4 })
            } else if (this.logItems.length > 0) {
              Text(`${this.logItems[this.logItems.length - 1].time} [${this.logItems[this.logItems.length - 1].tag}] ${this.logItems[this.logItems.length - 1].text}`)
                .fontSize(11)
                .fontColor('#3B4A63')
                .width('100%')
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            } else {
              Text('暂无日志')
                .fontSize(11)
                .fontColor('#717B91')
                .width('100%')
            }
          }
          .cardStyle()
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 4, bottom: 24 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F3F5F8')
  }

  @Builder
  chatItemView(item: ChatItem) {
    if (item.role === 'user') {
      Row() {
        Blank()
        Column() {
          if (item.title.length > 0) {
            Text(item.title)
              .fontSize(10)
              .fontColor('#4D6CBE')
              .fontWeight(FontWeight.Medium)
              .margin({ bottom: 2 })
          }
          Text(item.text)
            .fontSize(15)
            .fontColor('#1C2335')
            .lineHeight(22)
        }
        .alignItems(HorizontalAlign.End)
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .backgroundColor('#ECF2FF')
        .borderRadius(16)
        .constraintSize({ maxWidth: '86%' })
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
      .margin({ top: 4 })
    } else {
      Column() {
        Row() {
          Text('S')
            .fontSize(10)
            .fontWeight(FontWeight.Bold)
            .fontColor('#FFFFFF')
            .width(20)
            .height(20)
            .textAlign(TextAlign.Center)
            .backgroundColor(item.kind === 'error' ? '#C3444D' : '#3566F6')
            .borderRadius(10)
          Text('Skydive')
            .fontSize(12)
            .fontWeight(FontWeight.Bold)
            .fontColor('#1C2335')
            .margin({ left: 6 })
          if (item.kind === 'trace' && item.title.length > 0) {
            Text(`· ${item.title}`)
              .fontSize(11)
              .fontColor('#3566F6')
              .margin({ left: 4 })
          } else if (item.title.length > 0 && item.title !== 'Skydive') {
            Text(`· ${item.title}`)
              .fontSize(11)
              .fontColor('#717B91')
              .margin({ left: 4 })
          }
          Blank()
          Text(item.time)
            .fontSize(10)
            .fontColor('#929BAC')
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (item.kind === 'trace') {
          Row() {
            Text(`执行轨迹 · ${item.turns.length} 轮`)
              .fontSize(11)
              .fontColor('#3B4A63')
              .fontWeight(FontWeight.Medium)
            Text(`✓ ${this.traceOkCount(item)}  ✗ ${this.traceFailCount(item)}`)
              .fontSize(10)
              .fontColor('#717B91')
              .margin({ left: 8 })
            Blank()
            Text(item.open ? '收起' : '展开')
              .fontSize(11)
              .fontColor('#3566F6')
          }
          .width('100%')
          .padding({ left: 10, right: 10, top: 6, bottom: 6 })
          .backgroundColor('#F8FAFF')
          .borderRadius(10)
          .margin({ top: 6 })
          .onClick(() => {
            this.toggleTrace(item.id);
          })

          if (!item.open && item.turns.length > 0) {
            Text(`最新：第 ${item.turns[item.turns.length - 1].turn} 轮 · ${kindLabel(item.turns[item.turns.length - 1].kind)} · ${item.turns[item.turns.length - 1].action}`)
              .fontSize(11)
              .fontColor('#596880')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 4 })
              .width('100%')
          }
          if (item.open) {
            Column({ space: 2 }) {
              ForEach(item.turns, (t: TrajectoryTurn, idx: number) => {
                Column() {
                  Row() {
                    Text(`第 ${t.turn} 轮`)
                      .fontSize(10)
                      .fontColor('#717B91')
                      .width(46)
                    Text(kindLabel(t.kind))
                      .fontSize(10)
                      .fontColor('#3566F6')
                      .width(30)
                    Text(t.action.length > 0 ? t.action : '—')
                      .fontSize(11)
                      .fontColor(t.ok ? '#384154' : '#C3444D')
                      .maxLines(2)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                    if (t.kind === 'act' || t.kind === 'error') {
                      Text(t.ok ? '成功' : '失败')
                        .fontSize(10)
                        .fontColor(t.ok ? '#168566' : '#C3444D')
                        .margin({ left: 4 })
                    }
                    if (t.elapsed_ms > 0) {
                      Text(`${t.elapsed_ms}ms`)
                        .fontSize(10)
                        .fontColor('#717B91')
                        .margin({ left: 4 })
                    }
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Top)
                  if (t.detail.length > 0) {
                    Text(t.detail)
                      .fontSize(10)
                      .fontColor('#8A8F99')
                      .maxLines(3)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .margin({ top: 2, left: 76 })
                      .width('100%')
                  }
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
                .padding({ top: 4, bottom: 4 })
                .borderWidth({ bottom: idx < item.turns.length - 1 ? 1 : 0 })
                .borderColor('#EDF0F6')
              }, (t: TrajectoryTurn, idx: number) => `${item.id}-${item.rev}-${idx}`)
            }
            .width('100%')
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .backgroundColor('#FBFCFE')
            .borderRadius(10)
            .margin({ top: 4 })
          }
          if (item.lines.length > 0) {
            Column({ space: 2 }) {
              ForEach(item.lines, (line: string, idx: number) => {
                Text(line)
                  .fontSize(10)
                  .fontColor('#717B91')
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
              }, (line: string, idx: number) => `${item.id}-${item.rev}-l${idx}`)
            }
            .width('100%')
            .margin({ top: 4 })
          }
        } else {
          if (item.lines.length > 0) {
            Column({ space: 2 }) {
              ForEach(item.lines, (line: string, idx: number) => {
                Text(line)
                  .fontSize(11)
                  .fontColor(line.startsWith('✗') ? '#C3444D' : (line.startsWith('✓') ? '#168566' : '#596880'))
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
              }, (line: string, idx: number) => `${item.id}-${item.rev}-${idx}`)
            }
            .width('100%')
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor('#F8FAFF')
            .borderRadius(10)
            .margin({ top: 6 })
          }
          if (item.text.length > 0) {
            Text(item.text)
              .fontSize(item.kind === 'result' ? 15 : 13)
              .fontColor(item.kind === 'error' ? '#C3444D' : (item.kind === 'info' ? '#717B91' : '#1C2335'))
              .fontWeight(item.kind === 'result' ? FontWeight.Medium : FontWeight.Normal)
              .lineHeight(23)
              .margin({ top: 6 })
              .width('100%')
          }
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ top: 4, bottom: 4 })
    }
  }

  @Builder
  workspaceView() {
    Column() {
      Row() {
        Column() {
          Text(this.currentTitle())
            .fontSize(17)
            .fontWeight(FontWeight.Bold)
            .fontColor('#111318')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.headerSubtitle())
            .fontSize(11)
            .fontColor('#717B91')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 1 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Text(this.statusText)
          .fontSize(12)
          .fontColor(this.statusColor())
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .borderRadius(13)
          .backgroundColor('#EEF1F6')
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 10, bottom: 8 })

      Scroll(this.chatScroller) {
        Column() {
          if (this.chatItems.length === 0) {
            Column() {
              Text('想让我在手机上做什么？')
                .fontSize(22)
                .fontWeight(FontWeight.Bold)
                .fontColor('#1C2335')
                .textAlign(TextAlign.Center)
              Text('输入任务后点「发送」，或用闪控球语音输入；首轮点第二次结束发送，任务执行中语音说完停顿会自动追加（闪控球标注执行中），Skydive 的文字回复显示在画中画')
                .fontSize(12)
                .fontColor('#717B91')
                .textAlign(TextAlign.Center)
                .margin({ top: 8 })
                .padding({ left: 16, right: 16 })
              Text(this.hdcText)
                .fontSize(11)
                .fontColor(this.session.isConnected() ? '#168566' : '#C77700')
                .textAlign(TextAlign.Center)
                .margin({ top: 14 })
                .padding({ left: 16, right: 16 })
            }
            .width('100%')
            .padding({ top: 88, bottom: 24 })
          } else {
            Column({ space: 10 }) {
              ForEach(this.chatItems, (item: ChatItem) => {
                this.chatItemView(item)
              }, (item: ChatItem) => `${item.id}-${item.rev}`)
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 6, bottom: 12 })
            .alignItems(HorizontalAlign.Start)
          }
        }
        .width('100%')
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)

      Column() {
        Row() {
          Text(this.voiceStageLabel())
            .fontSize(11)
            .fontColor(this.voiceStageColor())
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .border({ width: 1.5, color: this.voiceStageColor() })
            .borderRadius(12)
            .backgroundColor(this.voiceStageFill())
          if (this.voiceStatusText.length > 0) {
            Text(this.voiceStatusText)
              .fontSize(11)
              .fontColor('#717B91')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ left: 8 })
              .layoutWeight(1)
          }
        }
        .width('100%')
        .margin({ bottom: 8 })

        Row({ space: 8 }) {
          Text('后端')
            .fontSize(12)
            .fontColor('#3B4A63')
          Button('DeepSeek')
            .layoutWeight(1)
            .height(30)
            .fontSize(12)
            .enabled(!this.running)
            .backgroundColor(this.backendMode === 'deepseek' ? '#3566F6' : '#EEF4FF')
            .fontColor(this.backendMode === 'deepseek' ? '#FFFFFF' : '#2856DD')
            .borderRadius(15)
            .onClick(() => {
              this.setBackendMode('deepseek');
            })
          Button('中转站')
            .layoutWeight(1)
            .height(30)
            .fontSize(12)
            .enabled(!this.running)
            .backgroundColor(this.backendMode === 'relay' ? '#3566F6' : '#EEF4FF')
            .fontColor(this.backendMode === 'relay' ? '#FFFFFF' : '#2856DD')
            .borderRadius(15)
            .onClick(() => {
              this.setBackendMode('relay');
            })
        }
        .width('100%')
        .margin({ bottom: 8 })

        Row({ space: 8 }) {
          Text('模式')
            .fontSize(12)
            .fontColor('#3B4A63')
          Button('Skydive')
            .layoutWeight(1)
            .height(34)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .enabled(!this.running)
            .backgroundColor(this.agentMode === 'skydive' ? '#3566F6' : '#EEF4FF')
            .fontColor(this.agentMode === 'skydive' ? '#FFFFFF' : '#2856DD')
            .borderRadius(17)
            .onClick(() => {
              this.setAgentMode('skydive');
            })
          Button('DSH')
            .layoutWeight(1)
            .height(34)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .enabled(!this.running)
            .backgroundColor(this.agentMode === 'dsh' ? '#3566F6' : '#EEF4FF')
            .fontColor(this.agentMode === 'dsh' ? '#FFFFFF' : '#2856DD')
            .borderRadius(17)
            .onClick(() => {
              this.setAgentMode('dsh');
            })
        }
        .width('100%')
        .margin({ bottom: 8 })
        if (this.agentMode === 'dsh') {
          Text('DSH 模式：不截图、不操作手机；由随包内嵌的 dsh-Go 引擎（Node + DSH web）在工作区中执行任务，使用思考深度、内置 web_search / web_fetch 与 bash / 文件工具，首次运行会解压运行时（约 1 分钟）。')
            .fontSize(10)
            .fontColor('#717B91')
            .margin({ bottom: 6 })
            .width('100%')
        }

        TextArea({ text: this.taskText, placeholder: this.isTaskExecuting() ? '执行中 · 直接用闪控球语音追加' : '输入任务，或点闪控球说话' })
          .height(62)
          .fontSize(15)
          .backgroundColor('#F7F9FC')
          .borderRadius(16)
          .border({ width: 1, color: '#DCE2EE' })
          .onChange((value: string) => {
            this.taskText = value;
          })

        Row({ space: 8 }) {
          Button(this.ballBusy ? '处理中…' : (this.ballEnabled ? '关闭闪控球' : '开启闪控球'))
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .enabled(!this.ballBusy)
            .backgroundColor(this.ballEnabled ? '#FFF2F2' : '#EEF4FF')
            .fontColor(this.ballEnabled ? '#C3444D' : '#2856DD')
            .borderRadius(18)
            .onClick(() => {
              this.toggleBall();
            })
          Button(this.pipOverlay.isActive() ? '关闭文字画中画' : '开启文字画中画')
            .layoutWeight(1)
            .height(36)
            .fontSize(12)
            .backgroundColor(this.pipOverlay.isActive() ? '#FFF2F2' : '#EEF4FF')
            .fontColor(this.pipOverlay.isActive() ? '#C3444D' : '#2856DD')
            .borderRadius(18)
            .onClick(() => {
              this.togglePipTextOverlay().catch((_e: Object): void => {});
            })
        }
        .width('100%')
        .margin({ top: 8 })

        Row({ space: 8 }) {
          Button(this.running ? '执行中…' : '发送')
            .layoutWeight(1)
            .height(40)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .enabled(!this.running)
            .backgroundColor(this.running ? '#91AEFB' : '#3566F6')
            .borderRadius(20)
            .onClick(() => {
              this.startTask();
            })
          Button('停止')
            .layoutWeight(1)
            .height(40)
            .fontSize(14)
            .enabled(this.running)
            .backgroundColor(this.running ? '#D93025' : '#E6EAF1')
            .fontColor(this.running ? '#FFFFFF' : '#A0A7B5')
            .borderRadius(20)
            .onClick(() => {
              this.stopTask();
            })
        }
        .width('100%')
        .margin({ top: 8 })

        if (this.ballError.length > 0) {
          Text(`闪控球：${this.ballError}`)
            .fontSize(10)
            .fontColor('#D93025')
            .margin({ top: 6 })
            .width('100%')
        }
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 8, bottom: 10 })
      .backgroundColor('#FFFFFF')
      .borderWidth({ top: 1 })
      .borderColor('#E6EAF1')
    }
    .layoutWeight(1)
    .height('100%')
    .backgroundColor('#FFFFFF')
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Row() {
        if (!this.sidebarOpen) {
          this.railView()
        }
        this.workspaceView()
      }
      .width('100%')
      .height('100%')

      if (this.sidebarOpen) {
        Row() {
          this.sidebarView()
          Column()
            .layoutWeight(1)
            .height('100%')
            .backgroundColor('#55000000')
            .onClick(() => {
              this.sidebarOpen = false;
            })
        }
        .width('100%')
        .height('100%')
      }

      if (this.showSettings) {
        this.settingsView()
      }

      // Hidden tiny surfaces required by the PiP controllers; visible PiP
      // content is drawn by custom UI nodes on system floating windows.
      XComponent({ id: 'pipSurface', type: XComponentType.SURFACE, controller: this.pipXController })
        .width(2)
        .height(2)
        .opacity(0.01)
        .position({ x: 0, y: 0 })
        .width(2)
        .height(2)
        .opacity(0.01)
        .position({ x: 0, y: 0 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F3F5F8')
  }
}

@Extend(Column)
function cardStyle() {
  .width('100%')
  .padding(14)
  .backgroundColor('#FFFFFF')
  .borderRadius(14)
  .alignItems(HorizontalAlign.Start)
}
