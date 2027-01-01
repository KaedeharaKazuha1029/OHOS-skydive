/**
 * Local settings persisted with Preferences inside the app sandbox.
 * The DeepSeek API key never leaves the phone except as the HTTPS bearer
 * token to api.deepseek.com.
 */
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { AppSettings } from '../model/Types';

const STORE_NAME = 'skydive_settings';

export class SettingsStore {
  private store: preferences.Preferences | null = null;

  load(context: common.Context): AppSettings {
    const settings = new AppSettings();
    try {
      this.store = preferences.getPreferencesSync(context, { name: STORE_NAME });
      settings.apiKey = this.store.getSync('apiKey', '') as string;
      settings.endpoint = this.store.getSync('endpoint', '') as string;
      settings.channel = this.store.getSync('channel', 'auto') as string;
      settings.hdcPort = this.store.getSync('hdcPort', 18710) as number;
      settings.shortSide = this.store.getSync('shortSide', 720) as number;
      // New key: old builds forced 64 turns, so ignore the legacy 'maxTurns' value.
      settings.maxTurns = this.store.getSync('turnsCap', 512) as number;
      settings.actionDelayMs = this.store.getSync('actionDelayMs', 200) as number;
      settings.systemPrompt = this.store.getSync('systemPrompt', '') as string;
      settings.uiTreeEnabled = this.store.getSync('uiTreeEnabled', true) as boolean;
      settings.thinkingEffort = this.store.getSync('thinkingEffort', 'off') as string;
      settings.webToolsEnabled = this.store.getSync('webToolsEnabled', true) as boolean;
      settings.agentMode = this.store.getSync('agentMode', 'skydive') as string;
      settings.backendMode = this.store.getSync('backendMode', 'deepseek') as string;
      settings.relayKey = this.store.getSync('relayKey', '') as string;
      settings.relayEndpoint = this.store.getSync('relayEndpoint', 'https://api.7maoo.com') as string;
    } catch (e) {
      // fall back to defaults when preferences are unavailable
    }
    if (!(settings.hdcPort > 0 && settings.hdcPort <= 65535)) {
      settings.hdcPort = 18710;
    }
    if (!(settings.shortSide >= 320 && settings.shortSide <= 1280)) {
      settings.shortSide = 720;
    }
    if (!(settings.maxTurns >= 1 && settings.maxTurns <= 2048)) {
      settings.maxTurns = 512;
    }
    if (!(settings.actionDelayMs >= 0 && settings.actionDelayMs <= 10000)) {
      settings.actionDelayMs = 200;
    }
    if (typeof settings.systemPrompt !== 'string') {
      settings.systemPrompt = '';
    }
    if (typeof settings.uiTreeEnabled !== 'boolean') {
      settings.uiTreeEnabled = true;
    }
    if (!(settings.thinkingEffort === 'off' || settings.thinkingEffort === 'low' ||
      settings.thinkingEffort === 'high' || settings.thinkingEffort === 'max')) {
      settings.thinkingEffort = 'off';
    }
    if (typeof settings.webToolsEnabled !== 'boolean') {
      settings.webToolsEnabled = true;
    }
    if (!(settings.agentMode === 'skydive' || settings.agentMode === 'dsh')) {
      settings.agentMode = 'skydive';
    }
    if (settings.backendMode !== 'relay') {
      settings.backendMode = 'deepseek';
    }
    if (typeof settings.relayKey !== 'string') {
      settings.relayKey = '';
    }
    if (typeof settings.relayEndpoint !== 'string' || settings.relayEndpoint.length === 0) {
      settings.relayEndpoint = 'https://api.7maoo.com';
    }
    if (!(settings.channel === 'auto' || settings.channel === 'uitest' || settings.channel === 'uinput')) {
      settings.channel = 'auto';
    }
    return settings;
  }

  save(settings: AppSettings): void {
    if (this.store === null) {
      return;
    }
    try {
      this.store.putSync('apiKey', settings.apiKey);
      this.store.putSync('endpoint', settings.endpoint);
      this.store.putSync('channel', settings.channel);
      this.store.putSync('hdcPort', settings.hdcPort);
      this.store.putSync('shortSide', settings.shortSide);
      this.store.putSync('turnsCap', settings.maxTurns);
      this.store.putSync('actionDelayMs', settings.actionDelayMs);
      this.store.putSync('systemPrompt', settings.systemPrompt);
      this.store.putSync('uiTreeEnabled', settings.uiTreeEnabled);
      this.store.putSync('thinkingEffort', settings.thinkingEffort);
      this.store.putSync('webToolsEnabled', settings.webToolsEnabled);
      this.store.putSync('agentMode', settings.agentMode);
      this.store.putSync('backendMode', settings.backendMode);
      this.store.putSync('relayKey', settings.relayKey);
      this.store.putSync('relayEndpoint', settings.relayEndpoint);
      this.store.flushSync();
    } catch (e) {
      // best effort
    }
  }
}
