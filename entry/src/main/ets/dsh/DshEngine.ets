/**
 * Embedded dsh-Go engine host for Skydive OHOS.
 *
 * The dsh-Go HarmonyOS runtime (Node + DSH web engine) is packaged inside this
 * app's HAP: native libraries under libs/arm64-v8a and the single-file runtime
 * archive under rawfile/dsh-runtime/runtime.zip. On first use the archive is
 * extracted and verified into the app sandbox, then libdsh_host.so starts the
 * engine in-process and reports its loopback baseUrl + launch token.
 *
 * One process can start Node only once: the engine is kept running for the
 * lifetime of the app process and reused by every DSH task.
 */
import common from '@ohos.app.ability.common';
import hilog from '@ohos.hilog';
import type { HostEvent, HostOptions, HostState } from 'libdsh_host.so';
import { InstallProgress, RuntimeFile, RuntimeInstaller, RuntimeManifest, resolveNativeLibraryDir } from './RuntimeCore';
import { OhosRuntimeStorage } from './OhosRuntimeStorage';
import { RuntimePaths } from './RuntimePaths';

const DOMAIN = 0x5300;
const TAG = 'SkydiveDsh';
const PROGRESS_BYTES = 4 * 1024 * 1024;
const MAX_LOG_LINES = 200;
const START_TIMEOUT_MS = 90000;
const POLL_MS = 200;

export interface DshEngineInfo {
  baseUrl: string;
  token: string;
}

interface NativeHostModule {
  start(options: HostOptions): void;
  stop(): void;
  getState(): HostState;
  drainEvents(): HostEvent[];
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout(resolve, Math.max(0, ms));
  });
}

export class DshEngine {
  private static shared: DshEngine | null = null;
  private host: NativeHostModule | null = null;
  private starting: Promise<DshEngineInfo> | null = null;
  private ready: DshEngineInfo | null = null;
  private paths: RuntimePaths | null = null;
  private logs: string[] = [];

  static get(): DshEngine {
    if (DshEngine.shared === null) {
      DshEngine.shared = new DshEngine();
    }
    return DshEngine.shared;
  }

  /** True once the embedded engine reported running. */
  isRunning(): boolean {
    return this.ready !== null;
  }

  /** Workspace directory inside the app sandbox; only valid after a context was bound. */
  workspacePath(): string {
    return this.paths !== null ? this.paths.workspace : '';
  }

  outputsPath(): string {
    return this.paths !== null ? this.paths.outputs : '';
  }

  recentLogs(count: number): string[] {
    if (count <= 0) {
      return [];
    }
    return this.logs.slice(-count);
  }

  enginePhase(): string {
    if (this.host === null) {
      return this.ready !== null ? 'running' : 'idle';
    }
    try {
      return this.host.getState().phase;
    } catch (_e) {
      return 'unknown';
    }
  }

  /**
   * Starts the embedded engine if needed and resolves with its loopback URL and
   * launch token. Progress messages are meant for the task status / log.
   */
  ensureStarted(context: common.Context, onProgress?: (text: string) => void): Promise<DshEngineInfo> {
    if (this.ready !== null) {
      return Promise.resolve(this.ready);
    }
    if (this.starting !== null) {
      return this.starting;
    }
    const started = this.start(context, onProgress).catch((e: Error): DshEngineInfo => {
      this.starting = null;
      throw e;
    });
    this.starting = started;
    return started;
  }

  stop(): void {
    if (this.host !== null) {
      try {
        this.host.stop();
      } catch (_e) {
        // stopping a retired engine is harmless
      }
    }
  }

  private pushLog(line: string): void {
    const trimmed = line.trim();
    if (trimmed.length === 0) {
      return;
    }
    this.logs.push(trimmed.length > 600 ? `${trimmed.substring(0, 600)}…` : trimmed);
    if (this.logs.length > MAX_LOG_LINES) {
      this.logs.shift();
    }
    hilog.debug(DOMAIN, TAG, '%{public}s', trimmed.length > 300 ? trimmed.substring(0, 300) : trimmed);
  }

  private drainEvents(host: NativeHostModule): void {
    let events: HostEvent[] = [];
    try {
      events = host.drainEvents();
    } catch (_e) {
      return;
    }
    for (const event of events) {
      if (event.kind === 'log' && event.line !== undefined) {
        this.pushLog(event.line);
      } else if (event.kind === 'error') {
        this.pushLog(`engine error: ${event.errorCode ?? ''} ${event.message ?? ''}`);
      } else if (event.kind === 'exit') {
        this.pushLog(`engine exit: code=${event.exitCode ?? '?'}`);
      }
    }
  }

  private isCurrent(manifest: RuntimeManifest, installed: RuntimeManifest | null): boolean {
    if (installed === null) {
      return false;
    }
    if (manifest.runtimeVersion !== installed.runtimeVersion || manifest.dshVersion !== installed.dshVersion ||
      manifest.nodeVersion !== installed.nodeVersion || manifest.files.length !== installed.files.length) {
      return false;
    }
    const files = new Map<string, RuntimeFile>();
    installed.files.forEach((file: RuntimeFile): void => {
      files.set(file.path, file);
    });
    return manifest.files.every((file: RuntimeFile): boolean => {
      const other = files.get(file.path);
      return other !== undefined && other.sha256 === file.sha256 && other.size === file.size;
    });
  }

  private async start(context: common.Context, onProgress?: (text: string) => void): Promise<DshEngineInfo> {
    const progress = (text: string): void => {
      hilog.info(DOMAIN, TAG, '%{public}s', text);
      if (onProgress !== undefined) {
        try {
          onProgress(text);
        } catch (_e) {
          // progress observers must not break engine startup
        }
      }
    };
    const filesDir = context.filesDir;
    const paths = new RuntimePaths(filesDir);
    const storage = new OhosRuntimeStorage(context.resourceManager, filesDir);
    const installer = new RuntimeInstaller(storage, filesDir + '/dsh-runtime');
    this.paths = paths;

    progress('DSH · 检查运行时');
    const manifest = await storage.readBundledManifest();
    let installed = await installer.installed();
    if (!this.isCurrent(manifest, installed)) {
      progress('DSH · 首次使用，正在解压运行时（可能需要 1 分钟）');
      let reported = -1;
      await storage.withBundledRuntime(async (): Promise<void> => {
        await installer.install(manifest, (event: InstallProgress): void => {
          if (event.step === 'verify') {
            progress(`DSH · 校验运行时 ${event.done}/${event.total}`);
            return;
          }
          if (event.step !== 'extract') {
            return;
          }
          if (reported >= 0 && event.done < event.total && event.done - reported < PROGRESS_BYTES) {
            return;
          }
          reported = event.done;
          const pct = event.total > 0 ? Math.floor(event.done * 100 / event.total) : 0;
          progress(`DSH · 解压运行时 ${pct}%`);
        });
      });
      installed = await installer.installed();
    }
    if (!this.isCurrent(manifest, installed)) {
      throw new Error('DSH 运行时未完整安装，请重新打开应用后重试');
    }

    const dshHome = paths.dshHome;
    const workspace = paths.workspace;
    const cache = context.cacheDir + '/dsh-runtime';
    progress('DSH · 准备运行目录');
    await storage.ensureDirectory(dshHome, true);
    await storage.ensureDirectory(paths.agentsHome);
    await storage.ensureDirectory(paths.outputs);
    await storage.ensureDirectory(paths.linuxDirectory);
    await new OhosRuntimeStorage(context.resourceManager, context.cacheDir).ensureDirectory(cache);
    await this.writeInstructions(storage, dshHome, workspace, paths.outputs);

    const nativeLibraryDir = resolveNativeLibraryDir(context.bundleCodeDir, context.applicationInfo.nativeLibraryPath);
    const options: HostOptions = {
      runtimeRoot: installer.root,
      guestRoot: paths.guestRoot,
      dshHome: dshHome,
      workspaceRoots: [workspace],
      cacheDir: cache,
      nativeLibraryDir: nativeLibraryDir,
      linuxDirectory: paths.linuxDirectory,
      env: { 'DSH_PERMISSION_MODE': 'workspace-write' } as Record<string, string>,
      safeMode: false
    };

    progress('DSH · 加载原生引擎');
    const module: ESObject = await import('libdsh_host.so');
    const host: NativeHostModule | undefined = module.default;
    if (host === undefined) {
      throw new Error('随包原生库 libdsh_host.so 无法加载，请检查安装包');
    }
    this.host = host;
    host.start(options);

    progress('DSH · 正在启动引擎');
    const deadline = Date.now() + START_TIMEOUT_MS;
    while (Date.now() < deadline) {
      const state = host.getState();
      this.drainEvents(host);
      if (state.phase === 'running' && state.baseUrl !== null && state.token !== null) {
        const info: DshEngineInfo = { baseUrl: state.baseUrl, token: state.token };
        this.ready = info;
        progress('DSH · 引擎已就绪');
        return info;
      }
      if (state.phase === 'error') {
        const detail = `${state.errorCode ?? ''} ${state.errorMessage ?? ''}`.trim();
        throw new Error(`DSH 引擎启动失败${detail.length > 0 ? `：${detail}` : ''}`);
      }
      if (state.phase === 'exited') {
        throw new Error(`DSH 引擎提前退出（code=${state.exitCode ?? '?'}），请重新打开应用后重试`);
      }
      await sleep(POLL_MS);
    }
    throw new Error('DSH 引擎启动超时，请重新打开应用后重试');
  }

  private async writeInstructions(storage: OhosRuntimeStorage, dshHome: string, workspace: string,
    outputs: string): Promise<void> {
    const path = dshHome + '/AGENTS.md';
    const marker = '<!-- skydive-ohos:managed';
    if (await storage.exists(path) && !(await storage.readText(path)).startsWith(marker)) {
      return;
    }
    const text = `${marker} — 删除这一行后，Skydive 不再覆盖本文件 -->\n` +
      '# 运行环境（Skydive OHOS 内嵌 DSH 引擎）\n\n' +
      `- 你运行在 Skydive 鸿蒙应用进程内的 DSH 引擎中，默认工作区是 \`${workspace}\`。\n` +
      `- 要交给用户的文件放在 \`${outputs}\`。\n` +
      '- 当前对话没有可视化卡片或交互控件：最终答复直接写在回复正文里（纯文本或普通 Markdown），不要输出 ```dsh-ui 或 ```dsh-app 围栏。\n' +
      '- 任务执行中无法向用户提问或请求确认：请自行做出合理决定并继续；确实无法完成时，在最终答复里说明原因和需要用户提供的信息，不要调用 ask_user_question。\n' +
      '- 手机界面由 Skydive 模式控制，本引擎内没有可用的手机控制能力：不要调用 mcp__phone__* 工具。\n' +
      '- 需要联网查资料时使用 web_search / web_fetch；文件读写和命令执行限于工作区，不要声称执行了未实际执行的操作。\n';
    await storage.writeTextAtomic(path, text);
  }
}
