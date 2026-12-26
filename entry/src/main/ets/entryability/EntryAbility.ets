import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';

const DOMAIN = 0x5300;

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext()
        .setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (_e) {
      hilog.warn(DOMAIN, 'Skydive', 'setColorMode failed');
    }
    AppStorage.setOrCreate('abilityContext', this.context);
    this.applyLanWant(want);
    hilog.info(DOMAIN, 'Skydive', 'EntryAbility onCreate');
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.applyLanWant(want);
  }

  /**
   * Optional launch parameters for LAN service automation / future voice or
   * XiaoYi integration:
   *   --pb skydive_lan true
   *   --pi skydive_seconds 300
   *   --ps skydive_endpoint 192.168.1.20:41049
   */
  private applyLanWant(want: Want): void {
    const params = want.parameters;
    if (params === undefined) {
      return;
    }
    const lan = params['skydive_lan'];
    if (lan === true || lan === 'true' || lan === 1 || lan === '1') {
      AppStorage.setOrCreate('wantLan', true);
    }
    const seconds = params['skydive_seconds'];
    if (typeof seconds === 'number') {
      AppStorage.setOrCreate('wantLanSeconds', seconds as number);
    } else if (typeof seconds === 'string') {
      const parsed = parseInt(seconds as string, 10);
      if (parsed > 0) {
        AppStorage.setOrCreate('wantLanSeconds', parsed);
      }
    }
    const endpoint = params['skydive_endpoint'];
    if (typeof endpoint === 'string') {
      AppStorage.setOrCreate('wantLanEndpoint', endpoint as string);
    }
  }

  onDestroy(): void {
    hilog.info(DOMAIN, 'Skydive', 'EntryAbility onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'Skydive', 'loadContent failed: %{public}s', JSON.stringify(err));
      }
    });
  }
}
