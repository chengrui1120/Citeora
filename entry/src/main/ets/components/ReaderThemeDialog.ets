import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { I18nUtil } from '../utils/I18nUtil'

@CustomDialog
export struct ReaderThemeDialog {
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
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
        .fontSize(this.ui.body)
        .fontColor(this.fontPrimary)
        .width(62)
        .textAlign(TextAlign.End)
      Text('')
        .width(32)
        .height(24)
        .backgroundColor(this.isHexColor(value) ? value : this.componentBackground)
        .border({ width: 1, color: this.dividerColor })
      TextInput({ text: value })
        .fontSize(this.ui.secondary)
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

  @Builder
  private panel() {
    Column({ space: 14 }) {
      Text($r('app.string.dialog_custom_reader_theme_title'))
        .fontSize(this.ui.heading)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .width('100%')

      Row({ space: 10 }) {
        Text($r('app.string.label_theme_name'))
          .fontSize(this.ui.body)
          .fontColor(this.fontPrimary)
          .width(62)
          .textAlign(TextAlign.End)
        TextInput({ text: this.themeName })
          .fontSize(this.ui.secondary)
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
          .fontSize(this.ui.title)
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
          .fontSize(this.ui.caption)
          .fontColor(this.fontError)
          .width('100%')
      }

      Row({ space: 10 }) {
        Blank()
        Button($r('app.string.btn_cancel'))
          .fontSize(this.ui.secondary)
          .height(32)
          .fontColor(this.fontPrimary)
          .backgroundColor(this.buttonSecondaryBg)
          .onClick(() => {
            this.controller.close()
          })
        Button($r('app.string.btn_save'))
          .fontSize(this.ui.secondary)
          .height(32)
          .fontColor(this.fontOnBrand)
          .backgroundColor(this.brandPrimary)
          .onClick(() => {
            this.saveTheme()
          })
      }
      .width('100%')
    }
    .width(this.ui.compactWindow ? '94%' : '90%')
    .constraintSize({ maxWidth: 390 })
    .padding(22)
    .backgroundColor(this.dialogBackground)
    .borderRadius(12)
  }

  build() {
    Stack() {
      Column().width('100%').height('100%').onClick(() => { this.controller.close() })
      Scroll() {
        this.panel()
      }.constraintSize({ maxHeight: '96%' }).scrollBar(BarState.Auto)
    }.width('100%').height('100%')
    .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
  }
}
