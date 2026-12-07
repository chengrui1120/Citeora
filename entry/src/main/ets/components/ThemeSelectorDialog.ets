import { ConfigurationConstant } from '@kit.AbilityKit'

@CustomDialog
export struct ThemeSelectorDialog {
  controller: CustomDialogController = new CustomDialogController({
    builder: ThemeSelectorDialog()
  })

  currentMode: number = 0
  onModeChange: (mode: number) => void = (_mode: number) => {}

  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeDialogBackground') dialogBackground: string = ''
  @StorageLink('themeShadowColor') shadowColor: string = ''
  @State selectedMode: number = 0

  aboutToAppear(): void {
    this.selectedMode = this.currentMode
  }

  private handleModeChange(mode: number): void {
    this.selectedMode = mode
    setTimeout(() => {
      this.onModeChange(mode)
      this.controller.close()
    }, 200)
  }

  @Builder
  modeItem(label: ResourceStr, icon: Resource, mode: number, description: ResourceStr) {
    Column() {
      Row() {
        Row() {
          SymbolGlyph(icon)
            .fontSize(24)
            .margin({ right: 12 })
        }
        .width(40)
        .height(40)
        .backgroundColor(this.accentBackground)
        .borderRadius(20)
        .justifyContent(FlexAlign.Center)

        Column() {
          Text(label)
            .fontSize(16)
            .fontColor(this.fontPrimary)
            .fontWeight(FontWeight.Medium)
            .margin({ bottom: 4 })
          Text(description)
            .fontSize(14)
            .fontColor(this.fontSecondary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .height(64)
      .padding({ left: 16, right: 16 })

      if (this.selectedMode === mode) {
        Row() {
          SymbolGlyph($r('sys.symbol.checkmark'))
            .fontSize(20)
            .fontColor([this.fontOnBrand])
        }
        .width(32)
        .height(32)
        .backgroundColor(this.brandPrimary)
        .borderRadius(16)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .height(80)
    .backgroundColor(this.selectedMode === mode ? this.accentBackground : this.componentBackground)
    .borderRadius(12)
    .margin({ bottom: 12 })
    .onClick(() => {
      this.handleModeChange(mode)
    })
  }

  build() {
    Column() {
      Column() {
        Text($r('app.string.title_theme_selector'))
          .fontSize(20)
          .fontColor(this.fontPrimary)
          .fontWeight(FontWeight.Medium)
          .margin({ bottom: 24 })

        Column() {
          this.modeItem(
            $r('app.string.theme_follow_system'),
            $r('sys.symbol.gearshape'),
            2,
            $r('app.string.theme_follow_system_desc')
          )

          this.modeItem(
            $r('app.string.theme_light'),
            $r('sys.symbol.sun_max'),
            1,
            $r('app.string.theme_light_desc')
          )

          this.modeItem(
            $r('app.string.theme_dark'),
            $r('sys.symbol.moon'),
            0,
            $r('app.string.theme_dark_desc')
          )
        }
      }
      .width('90%')
      .constraintSize({ minWidth: 300, maxWidth: 440 })
      .backgroundColor(this.componentBackground)
      .borderRadius(16)
      .padding({ top: 24, bottom: 24, left: 20, right: 20 })
    }
    .backgroundColor(this.dialogBackground)
    .borderRadius(16)
    .padding(16)
    .shadow({ radius: 20, color: this.shadowColor, offsetY: 4 })
  }
}
