import { LayoutMetrics } from '../utils/LayoutMetrics'
import { DisplayPolicy } from '../utils/DisplayPolicy'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { SettingsChoiceRow } from './SettingsChoiceRow'

@Component
export struct DisplaySettings {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('deviceLayout') layout: number = 0
  @StorageProp('screenDirection') rotationChoice: number = 0
  @StorageProp('screenDirectionFailed') directionFailed: boolean = false
  @StorageProp('themeComponentBackground') panel: string = ''
  @StorageProp('themeFontSecondary') secondary: string = ''
  @StorageProp('themeFontError') error: string = ''
  @StorageProp('themeDividerColor') divider: string = ''
  @State saving: boolean = false
  @State layoutFailed: boolean = false
  private retryDirection: number = -1
  private readonly hardware: number = DisplayPolicy.hardware()

  private t(zh: string, en: string): string {
    return PreferencesUtil.isAppLanguageZh() ? zh : en
  }

  private devices(): string[] {
    const names = [this.t('手机', 'Phone'), this.t('平板', 'Tablet'), this.t('折叠屏', 'Foldable'),
      this.t('电脑', 'Desktop')]
    const detected = names[this.hardware - 1]
    return [this.t('系统识别（' + detected + '）', 'Automatic (' + detected + ')'), ...names]
  }

  private directions(): string[] {
    return [this.t('跟随系统', 'Follow system'), this.t('自动旋转', 'Auto-rotate'),
      this.t('锁定当前方向', 'Lock current orientation'), this.t('竖屏', 'Portrait'),
      this.t('横屏', 'Landscape'), this.t('反向竖屏', 'Reverse portrait'),
      this.t('反向横屏', 'Reverse landscape')]
  }

  private directionHint(): string {
    if (this.directionFailed) return this.t('方向设置未能生效，请在全屏窗口中重试。',
      'Could not apply this orientation. Try again in full screen.')
    if (this.hardware === LayoutMetrics.computer) {
      return this.t('电脑窗口的方向由系统管理。', 'The system controls desktop window orientation.')
    }
    if (DisplayPolicy.choice(this.rotationChoice) === 2) {
      const name = this.directions()[DisplayPolicy.fixedIndex(this.rotationChoice) + 3]
      return this.t('已锁定为' + name + '，下次打开时保持此方向。', 'Locked to ' + name + ' across launches.')
    }
    if (this.rotationChoice === 1) return this.t('按传感器旋转，不受系统旋转锁定开关控制。',
      'Rotates with the sensors, even when system rotation is locked.')
    if (this.rotationChoice === 0) return this.t('遵循系统的自动旋转开关。', 'Uses the system auto-rotate setting.')
    return this.t('固定使用所选方向。分屏、悬浮窗或部分设备可能受系统限制。',
      'Uses the selected orientation where supported by the device and window.')
  }

  private async choose(index: number, device: boolean): Promise<void> {
    if (this.saving) return
    this.saving = true
    try {
      if (device) this.layoutFailed = !(await DisplayPolicy.chooseLayout(index))
      else {
        const applied = await DisplayPolicy.apply(this.getUIContext(), index)
        this.retryDirection = applied ? -1 : index
      }
    } finally {
      this.saving = false
    }
  }

  build() {
    Column() {
      SettingsChoiceRow({ label: this.t('设备类型', 'Device type'), current: this.layout, choices: this.devices(),
        onChoose: (index: number): void => { this.choose(index, true) } })
      Text(this.layoutFailed ? this.t('设备类型未保存，请重试。', 'Could not save the device type. Try again.') :
        this.t('仅调整本机布局。窗口较窄时会自动收起侧栏。', 'Applies to this device. Sidebars collapse in narrow windows.'))
        .fontSize(this.ui.caption).fontColor(this.layoutFailed ? this.error : this.secondary)
        .width('100%').margin({ bottom: 12 })
      Divider().color(this.divider)
      if (this.hardware !== LayoutMetrics.computer) {
        SettingsChoiceRow({ label: this.t('屏幕旋转方向', 'Screen orientation'), choices: this.directions(),
          current: DisplayPolicy.choice(this.rotationChoice),
          onChoose: (index: number): void => { this.choose(index, false) } })
      }
      Text(this.directionHint()).width('100%').fontSize(this.ui.caption)
        .fontColor(this.directionFailed ? this.error : this.secondary)
        .margin({ top: this.hardware === LayoutMetrics.computer ? 12 : 0 })
      if (this.directionFailed && this.hardware !== LayoutMetrics.computer) {
        Button(this.t('重新应用方向设置', 'Retry orientation'))
          .fontSize(this.ui.secondary).height(Math.max(44, this.ui.control)).margin({ top: 8 })
          .onClick(() => { this.choose(this.retryDirection, false) })
      }
    }
    .enabled(!this.saving).padding({ left: 14, right: 14, top: 4, bottom: 14 })
    .width('100%').backgroundColor(this.panel).borderRadius(16).margin({ bottom: 16 })
  }
}
