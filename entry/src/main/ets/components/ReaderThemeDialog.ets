import { I18nUtil } from '../utils/I18nUtil'

@CustomDialog
export struct ReaderThemeDialog {
  controller: CustomDialogController = new CustomDialogController({
    builder: ReaderThemeDialog()
  })

  getThemeName: () => string = () => 'Custom Theme'
  getBackgroundColor: () => string = () => '#ECEFF4'
  getForegroundColor: () => string = () => '#3B4252'
  onSave: (name: string, background: string, foreground: string) => void =
    (_name: string, _background: string, _foreground: string): void => {}

  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeDialogBackground') dialogBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @State themeName: string = 'Custom Theme'
  @State themeBg: string = '#ECEFF4'
  @State themeFg: string = '#3B4252'
  @State errorText: string = ''

  aboutToAppear(): void {
    this.themeName = this.getThemeName()
    this.themeBg = this.getBackgroundColor()
    this.themeFg = this.getForegroundColor()
    this.errorText = ''
  }

  private isHexColor(value: string): boolean {
    return /^#[0-9a-fA-F]{6}$/.test(value.trim())
  }

  private saveTheme(): void {
    if (!this.isHexColor(this.themeBg) || !this.isHexColor(this.themeFg)) {
      this.errorText = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.ph_enter_color').id)
      return
    }
    const name: string = this.themeName.trim().length > 0 ? this.themeName.trim() : 'Custom Theme'
    this.onSave(name, this.themeBg.trim().toUpperCase(), this.themeFg.trim().toUpperCase())
    this.controller.close()
  }

  @Builder
  colorInputRow(label: ResourceStr, value: string, onChange: (value: string) => void) {
    Row({ space: 10 }) {
      Text(label)
        .fontSize(14)
        .fontColor(this.fontPrimary)
        .width(62)
        .textAlign(TextAlign.End)
      Text('')
        .width(32)
        .height(24)
        .backgroundColor(this.isHexColor(value) ? value : this.componentBackground)
        .border({ width: 1, color: this.dividerColor })
      TextInput({ text: value })
        .fontSize(13)
        .height(34)
        .layoutWeight(1)
        .backgroundColor(this.componentBackground)
        .border({ width: 1, color: this.dividerColor })
        .borderRadius(6)
        .onChange(onChange)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  build() {
    Column({ space: 14 }) {
      Text($r('app.string.dialog_custom_reader_theme_title'))
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .width('100%')

      Row({ space: 10 }) {
        Text($r('app.string.label_theme_name'))
          .fontSize(14)
          .fontColor(this.fontPrimary)
          .width(62)
          .textAlign(TextAlign.End)
        TextInput({ text: this.themeName })
          .fontSize(13)
          .height(34)
          .layoutWeight(1)
          .backgroundColor(this.componentBackground)
          .border({ width: 1, color: this.dividerColor })
          .borderRadius(6)
          .onChange((value: string) => {
            this.themeName = value
          })
      }
      .width('100%')

      this.colorInputRow($r('app.string.label_bg_color'), this.themeBg, (value: string): void => {
        this.themeBg = value
      })
      this.colorInputRow($r('app.string.label_fg_color'), this.themeFg, (value: string): void => {
        this.themeFg = value
      })

      Column() {
        Text($r('app.string.pdf_preview_text'))
          .fontSize(16)
          .fontColor(this.isHexColor(this.themeFg) ? this.themeFg : '#3B4252')
      }
      .width('100%')
      .height(58)
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
      .backgroundColor(this.isHexColor(this.themeBg) ? this.themeBg : '#ECEFF4')
      .borderRadius(8)
      .border({ width: 1, color: this.dividerColor })

      if (this.errorText.length > 0) {
        Text(this.errorText)
          .fontSize(12)
          .fontColor(this.fontError)
          .width('100%')
      }

      Row({ space: 10 }) {
        Blank()
        Button($r('app.string.btn_cancel'))
          .fontSize(13)
          .height(32)
          .fontColor(this.fontPrimary)
          .backgroundColor(this.buttonSecondaryBg)
          .onClick(() => {
            this.controller.close()
          })
        Button($r('app.string.btn_save'))
          .fontSize(13)
          .height(32)
          .fontColor(this.fontOnBrand)
          .backgroundColor(this.brandPrimary)
          .onClick(() => {
            this.saveTheme()
          })
      }
      .width('100%')
    }
    .width('90%')
    .constraintSize({ minWidth: 300, maxWidth: 390 })
    .padding(22)
    .backgroundColor(this.dialogBackground)
    .borderRadius(12)
  }
}
