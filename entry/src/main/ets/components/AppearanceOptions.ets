import { SettingsChoiceRow } from './SettingsChoiceRow'
import { PreferencesUtil } from '../utils/PreferencesUtil'

@Component
export struct AppearanceOptions {
  @StorageLink('uiDensity') density: number = 0
  @StorageLink('uiText') textSize: number = 0
  @StorageProp('themeComponentBackground') panelBackground: string = ''
  @State availableWidth: number = 0

  @Builder
  choice(label: Resource, choices: Resource[], density: boolean) {
    SettingsChoiceRow({
      label: label, choices: choices, current: density ? this.density : this.textSize,
      onChoose: (index: number) => {
        if (density) this.density = index
        else this.textSize = index
        PreferencesUtil.setLayoutNumber(density ? 'density' : 'text', index)
      }
    })
  }

  build() {
    Flex({ direction: this.availableWidth >= 500 ? FlexDirection.Row : FlexDirection.Column,
      justifyContent: FlexAlign.SpaceBetween }) {
      Column() {
        this.choice($r('app.string.ui_density'), [$r('app.string.ui_auto'), $r('app.string.ui_comfort'),
          $r('app.string.ui_standard'), $r('app.string.ui_compact')], true)
      }.width(this.availableWidth >= 500 ? '48%' : '100%')
      Column() {
        this.choice($r('app.string.ui_font'), [$r('app.string.theme_follow_system'),
          $r('app.string.ui_smaller'), $r('app.string.ui_larger')], false)
      }.width(this.availableWidth >= 500 ? '48%' : '100%')
    }
    .width('100%').padding({ left: 14, right: 14, bottom: 10 })
    .backgroundColor(this.panelBackground).borderRadius({ bottomLeft: 16, bottomRight: 16 }).margin({ bottom: 16 })
    .onAreaChange((_old: Area, area: Area) => { this.availableWidth = Number(area.width) })
  }
}
