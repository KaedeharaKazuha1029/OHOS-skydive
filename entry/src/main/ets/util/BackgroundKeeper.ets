/**
 * Background keep-alive for the LAN service and long-running on-device tasks.
 *
 * HarmonyOS suspends a continuous task when its declared business is idle:
 * - DATA_TRANSFER is suspended at a low transfer rate and cancelled when the
 *   progress is not refreshed, so a real simulated download loop keeps bytes
 *   flowing and updateBackgroundRunning refreshes the task progress.
 * - LOCATION is suspended when location is not actually in use, so coarse
 *   location (ohos.permission.APPROXIMATELY_LOCATION) is requested at runtime
 *   and continuous coarse fixes are subscribed while the keeper is active.
 *
 * Both modes are requested together through the API 12+ multi-mode overload,
 * falling back to dataTransfer only when coarse location is denied/disabled
 * or the combined request is rejected.
 */
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { abilityAccessCtrl, common, PermissionRequestResult, Permissions, wantAgent } from '@kit.AbilityKit';
import { geoLocationManager } from '@kit.LocationKit';
import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { RunLog } from './RunLog';

const SIM_DOWNLOAD_URLS: string[] = [
  'https://speed.cloudflare.com/__down?bytes=65536',
  'https://www.w3.org/WAI/ER/tests/xhtml/testfiles/resources/pdf/dummy.pdf',
  'https://mirrors.huaweicloud.com/'
];
const DOWNLOAD_OK_DELAY_MS = 2000;
const DOWNLOAD_FAIL_DELAY_MS = 8000;
const DOWNLOAD_TIMEOUT_MS = 30000;
const PROGRESS_REFRESH_MS = 180000;
const LOCATION_PROBE_MS = 20000;
const PERMISSION_WAIT_MS = 8000;

export class BackgroundKeeper {
  private log: RunLog;
  private active: boolean = false;
  private context: common.UIAbilityContext | null = null;
  private modes: string[] = ['dataTransfer'];
  private baseModes: string[] = ['dataTransfer'];
  private recording: boolean = false;
  private locationAllowed: boolean = false;
  private locationCallback: ((location: geoLocationManager.Location) => void) | null = null;
  private locationProbeTimer: number = -1;
  private locationUpdates: number = 0;
  private refreshTimer: number = -1;
  private downloadActive: boolean = false;
  private downloadTimer: number = -1;
  private downloadRequest: http.HttpRequest | null = null;
  private downloadDone: (() => void) | null = null;
  private downloadIndex: number = 0;
  private downloadSuccessLogged: boolean = false;
  private downloadBytes: number = 0;

  private readonly onTaskCancel = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
    this.log.info(`后台长时任务被系统取消 · id=${info.id} 原因=${info.reason}`);
  };

  private readonly onTaskSuspend = (info: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
    this.log.info(`后台长时任务被系统挂起 · id=${info.continuousTaskId} 暂停=${info.suspendState} 原因=${info.suspendReason}`);
  };

  constructor(log: RunLog) {
    this.log = log;
  }

  isActive(): boolean {
    return this.active;
  }

  async start(ctx: common.UIAbilityContext): Promise<boolean> {
    if (this.active) {
      return true;
    }
    this.context = ctx;
    let locationOk = await this.ensureLocationPermission(ctx);
    if (locationOk) {
      try {
        locationOk = geoLocationManager.isLocationEnabled();
      } catch (e) {
        locationOk = false;
      }
    }
    if (!locationOk) {
      this.log.debug('粗定位未授权或系统定位开关关闭，后台保活使用 dataTransfer + 模拟下载');
    }
    let modes: string[] = locationOk ? ['dataTransfer', 'location'] : ['dataTransfer'];
    this.registerTaskListeners();
    let started = await this.requestContinuous(ctx, modes);
    if (!started && locationOk) {
      this.log.info('dataTransfer+location 长时任务申请失败，退回 dataTransfer + 模拟下载');
      locationOk = false;
      modes = ['dataTransfer'];
      started = await this.requestContinuous(ctx, modes);
    }
    if (!started) {
      this.unregisterTaskListeners();
      this.context = null;
      return false;
    }
    this.modes = modes;
    this.baseModes = modes.slice();
    this.recording = false;
    this.active = true;
    this.locationAllowed = locationOk;
    if (locationOk) {
      const locationStarted = this.startLocation();
      if (!locationStarted) {
        this.locationAllowed = false;
        this.modes = ['dataTransfer'];
        backgroundTaskManager.updateBackgroundRunning(ctx, this.modes).then((): void => {
        }).catch((err: BusinessError): void => {
          this.log.debug(`回退为 dataTransfer+location 任务失败 · ${err.code} ${err.message}`);
        });
      }
    }
    this.startDownloadLoop();
    this.scheduleProgressRefresh();
    this.log.info(`后台保活已启动 · 模式 ${this.modes.join('+')} · 模拟下载已开启${this.locationAllowed ? ' · 粗定位已开启' : ''}`);
    return true;
  }

  /**
   * Adds/removes the audioRecording continuous-task mode while voice input
   * is capturing microphone audio (required for background recording).
   */
  async setAudioRecording(active: boolean): Promise<void> {
    if (this.recording === active) {
      return;
    }
    this.recording = active;
    if (!this.active) {
      return;
    }
    const wanted: string[] = this.baseModes.slice();
    if (active) {
      wanted.push('audioRecording');
    }
    if (wanted.join('+') === this.modes.join('+')) {
      return;
    }
    const ctx = this.context;
    if (ctx === null) {
      return;
    }
    try {
      await backgroundTaskManager.updateBackgroundRunning(ctx, wanted);
      this.modes = wanted;
      this.log.info(`后台长时任务模式已更新 · ${wanted.join('+')}`);
    } catch (err) {
      const e = err as BusinessError;
      this.log.debug(`更新后台长时任务模式失败 [${wanted.join('+')}] · ${e.code} ${e.message}`);
    }
  }

  async stop(): Promise<void> {
    if (!this.active && this.context === null) {
      return;
    }
    this.recording = false;
    this.active = false;
    if (this.locationProbeTimer >= 0) {
      clearTimeout(this.locationProbeTimer);
      this.locationProbeTimer = -1;
    }
    if (this.refreshTimer >= 0) {
      clearTimeout(this.refreshTimer);
      this.refreshTimer = -1;
    }
    if (this.locationCallback !== null) {
      try {
        geoLocationManager.off('locationChange', this.locationCallback);
      } catch (e) {
        // already removed
      }
      this.locationCallback = null;
    }
    this.locationAllowed = false;
    this.modes = this.baseModes.slice();
    this.stopDownloadLoop();
    const ctx = this.context;
    this.context = null;
    if (ctx !== null) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(ctx);
      } catch (e) {
        this.log.debug(`停止后台长时任务失败 · ${(e as Error).message}`);
      }
    }
    this.unregisterTaskListeners();
    if (this.downloadBytes > 0) {
      this.log.debug(`后台模拟下载累计读取 ${this.downloadBytes} 字节`);
    }
    this.downloadBytes = 0;
  }

  private registerTaskListeners(): void {
    try {
      backgroundTaskManager.on('continuousTaskCancel', this.onTaskCancel);
    } catch (e) {
      // listener registration is optional on older SDK builds
    }
    try {
      backgroundTaskManager.on('continuousTaskSuspend', this.onTaskSuspend);
    } catch (e) {
      // listener registration is optional on older SDK builds
    }
  }

  private unregisterTaskListeners(): void {
    try {
      backgroundTaskManager.off('continuousTaskCancel', this.onTaskCancel);
    } catch (e) {
      // ignore
    }
    try {
      backgroundTaskManager.off('continuousTaskSuspend', this.onTaskSuspend);
    } catch (e) {
      // ignore
    }
  }

  private async requestContinuous(ctx: common.UIAbilityContext, modes: string[]): Promise<boolean> {
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: 'com.skydive.ohos', abilityName: 'EntryAbility' }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 1001,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent = await wantAgent.getWantAgent(info);
      await backgroundTaskManager.startBackgroundRunning(ctx, modes, agent);
      return true;
    } catch (e) {
      const err = e as BusinessError;
      this.log.debug(`申请长时任务失败 [${modes.join('+')}] · ${err.code} ${err.message}`);
      return false;
    }
  }

  private async ensureLocationPermission(ctx: common.UIAbilityContext): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const permissions: Array<Permissions> = ['ohos.permission.APPROXIMATELY_LOCATION'];
      const request: Promise<PermissionRequestResult> = atManager.requestPermissionsFromUser(ctx, permissions);
      const granted = await new Promise<boolean>((resolve: (value: boolean) => void) => {
        let settled = false;
        const finish = (value: boolean): void => {
          if (!settled) {
            settled = true;
            resolve(value);
          }
        };
        request.then((result: PermissionRequestResult): void => {
          const ok = result.authResults.length > 0 && result.authResults[0] === 0;
          if (!ok) {
            this.log.debug('未授予模糊定位权限（ohos.permission.APPROXIMATELY_LOCATION）');
          }
          finish(ok);
        }).catch((_e: Object): void => {
          finish(false);
        });
        setTimeout((): void => {
          finish(false);
        }, PERMISSION_WAIT_MS);
      });
      return granted;
    } catch (e) {
      this.log.debug(`申请模糊定位权限失败 · ${(e as Error).message}`);
      return false;
    }
  }

  private startLocation(): boolean {
    try {
      const request: geoLocationManager.ContinuousLocationRequest = {
        interval: 3,
        locationScenario: geoLocationManager.UserActivityScenario.DAILY_LIFE_SERVICE
      };
      this.locationCallback = (location: geoLocationManager.Location): void => {
        this.locationUpdates += 1;
        if (this.locationUpdates === 1) {
          this.log.debug(`后台粗定位已生效 · 精度约 ${Math.round(location.accuracy)} 米 · 间隔 ${request.interval} 秒`);
        }
      };
      geoLocationManager.on('locationChange', request, this.locationCallback);
      this.scheduleLocationProbe();
      return true;
    } catch (e) {
      this.log.debug(`订阅粗定位失败 · ${(e as Error).message}`);
      this.locationCallback = null;
      return false;
    }
  }

  private scheduleLocationProbe(): void {
    if (!this.active || !this.locationAllowed) {
      return;
    }
    this.locationProbeTimer = setTimeout((): void => {
      if (!this.active || !this.locationAllowed) {
        return;
      }
      try {
        geoLocationManager.getCurrentLocation().then((_location: geoLocationManager.Location): void => {
          this.locationUpdates += 1;
        }).catch((_e: Object): void => {
        });
      } catch (e) {
        // keep the continuous location subscription alive
      }
      this.scheduleLocationProbe();
    }, LOCATION_PROBE_MS);
  }

  private scheduleProgressRefresh(): void {
    if (!this.active) {
      return;
    }
    this.refreshTimer = setTimeout((): void => {
      if (!this.active) {
        return;
      }
      const ctx = this.context;
      if (ctx !== null) {
        backgroundTaskManager.updateBackgroundRunning(ctx, this.modes).then((): void => {
        }).catch((err: BusinessError): void => {
          this.log.debug(`刷新长时任务进度失败 · ${err.code} ${err.message}`);
        });
      }
      this.scheduleProgressRefresh();
    }, PROGRESS_REFRESH_MS);
  }

  private startDownloadLoop(): void {
    if (this.downloadActive) {
      return;
    }
    this.downloadActive = true;
    this.downloadSuccessLogged = false;
    this.scheduleDownload(300);
  }

  private stopDownloadLoop(): void {
    this.downloadActive = false;
    if (this.downloadTimer >= 0) {
      clearTimeout(this.downloadTimer);
      this.downloadTimer = -1;
    }
    if (this.downloadDone !== null) {
      const settle = this.downloadDone;
      this.downloadDone = null;
      try {
        settle();
      } catch (e) {
        // ignore
      }
    }
    const request = this.downloadRequest;
    this.downloadRequest = null;
    if (request !== null) {
      try {
        request.destroy();
      } catch (e) {
        // ignore
      }
    }
  }

  private scheduleDownload(delayMs: number): void {
    if (!this.downloadActive) {
      return;
    }
    this.downloadTimer = setTimeout((): void => {
      this.runDownloadOnce().catch((_e: Object): void => {
        this.scheduleDownload(DOWNLOAD_FAIL_DELAY_MS);
      });
    }, Math.max(0, delayMs));
  }

  private async runDownloadOnce(): Promise<void> {
    if (!this.downloadActive) {
      return;
    }
    const url = SIM_DOWNLOAD_URLS[this.downloadIndex % SIM_DOWNLOAD_URLS.length];
    const request = http.createHttp();
    this.downloadRequest = request;
    let finished = false;
    let received = 0;
    let ok = false;
    let timeoutId = -1;
    const done = new Promise<void>((resolve: () => void) => {
      const settle = (): void => {
        if (!finished) {
          finished = true;
          resolve();
        }
      };
      this.downloadDone = settle;
      request.on('dataReceive', (data: ArrayBuffer): void => {
        if (!this.downloadActive) {
          request.destroy();
          settle();
          return;
        }
        received += data.byteLength;
      });
      request.on('dataEnd', (): void => {
        settle();
      });
      request.on('headersReceive', (_header: Object): void => {
      });
      timeoutId = setTimeout((): void => {
        settle();
      }, DOWNLOAD_TIMEOUT_MS);
    });
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        connectTimeout: 8000,
        readTimeout: 20000,
        usingCache: false
      };
      const code = await request.requestInStream(url, options);
      if (code >= 200 && code < 400) {
        await done;
        ok = received > 0;
      } else {
        if (this.downloadDone !== null) {
          const settle = this.downloadDone;
          this.downloadDone = null;
          settle();
        }
      }
    } catch (e) {
      if (this.downloadDone !== null) {
        const settle = this.downloadDone;
        this.downloadDone = null;
        settle();
      }
    } finally {
      this.downloadDone = null;
      this.downloadRequest = null;
      if (timeoutId >= 0) {
        clearTimeout(timeoutId);
      }
      try {
        request.off('dataReceive');
        request.off('dataEnd');
        request.off('headersReceive');
      } catch (e) {
        // ignore
      }
      request.destroy();
    }
    if (!this.downloadActive) {
      return;
    }
    if (ok) {
      this.downloadBytes += received;
      if (!this.downloadSuccessLogged) {
        this.downloadSuccessLogged = true;
        this.log.debug(`后台模拟下载已连通 · ${url} · 每轮 ${received} 字节`);
      }
      this.scheduleDownload(DOWNLOAD_OK_DELAY_MS);
    } else {
      this.downloadIndex = (this.downloadIndex + 1) % SIM_DOWNLOAD_URLS.length;
      if (this.downloadIndex === 0) {
        this.log.debug('后台模拟下载暂时不可用，稍后重试');
      }
      this.scheduleDownload(DOWNLOAD_FAIL_DELAY_MS);
    }
  }
}
