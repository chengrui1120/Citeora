import { MarkdownLite } from '../utils/MarkdownLite'
import { pasteboard } from '@kit.BasicServicesKit'
import { I18nUtil } from '../utils/I18nUtil'
import { TranslateManager } from '../services/translate/TranslateManager'

const COLOR_DANGER: string = '#f44336'

/**
 * Translation result dialog: runs TranslateManager.translate() on open and
 * renders loading -> done (MarkdownLite + copy) / error (message + retry).
 * The raw text is provided through getters so one controller can serve
 * several entry points (title / summary) in the host page.
 */
@CustomDialog
export struct TranslateResultDialog {
  getRawText: () => string = (): string => ''
  getHeadingText: () => string = (): string => ''

  @State phase: string = 'loading' // 'loading' | 'done' | 'error'
  @State resultText: string = ''
  private errorText: string = ''
  private rawText: string = ''
  private headingText: string = ''
  resContext: Context | null = null

  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themePageBackground') pageBackground: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''

  controller: CustomDialogController = new CustomDialogController({
    builder: TranslateResultDialog()
  })

  aboutToAppear(): void {
    this.rawText = this.getRawText()
    this.headingText = this.getHeadingText()
    this.resultText = ''
    this.errorText = ''
    this.runTranslate()
  }

  /** Lazy context + resourceManager lookup; mirrors TranslateConfigDialog. */
  private resByName(name: string): string {
    if (name.length === 0) {
      return ''
    }
    if (this.resContext === null) {
      const ctx: Context | undefined = this.getUIContext().getHostContext()
      if (ctx === undefined || ctx === null) {
        return ''
      }
      this.resContext = ctx
    }
    return I18nUtil.getStringByName(this.resContext, name)
  }

  private showToast(message: string): void {
    if (message.length === 0) {
      return
    }
    try {
      this.getUIContext().getPromptAction().showToast({ message: message })
    } catch (_e) {
    }
  }

  private runTranslate(): void {
    this.phase = 'loading'
    this.resultText = ''
    this.errorText = ''
    TranslateManager.translate(this.rawText, {
      onPartial: (text: string): void => {
        this.resultText = text
      }
    }).then((result: string): void => {
      this.resultText = result
      this.phase = 'done'
    }).catch((e: Error): void => {
      this.errorText = e.message
      this.phase = 'error'
    })
  }

  private copyResult(): void {
    if (this.resultText.length === 0) {
      return
    }
    const data: pasteboard.PasteData =
      pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.resultText)
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      this.showToast(this.resByName('translate_result_copied'))
    }).catch(() => {
      this.showToast('复制失败')
    })
  }

  @Builder
  private LoadingBody() {
    Column({ space: 12 }) {
      if (this.resultText.length === 0) {
        LoadingProgress()
          .width(28)
          .height(28)
          .color(this.brandPrimary)
        Text(this.resByName('translate_result_translating'))
          .fontSize(12)
          .fontColor(this.fontSecondary)
      } else {
        Row({ space: 6 }) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color(this.brandPrimary)
          Text(this.resByName('translate_result_translating'))
            .fontSize(10)
            .fontColor(this.fontTertiary)
        }
        .alignItems(VerticalAlign.Center)
        Scroll() {
          Column() {
            MarkdownLite({
              content: this.resultText,
              fontPrimary: this.fontPrimary,
              fontSecondary: this.fontSecondary,
              fontTertiary: this.fontTertiary,
              brandPrimary: this.brandPrimary
            })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .constraintSize({ maxHeight: 380 })
        .width('100%')
        .align(Alignment.Top)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 160 })
    .justifyContent(FlexAlign.Center)
    .padding({ left: 18, right: 18, top: 16, bottom: 16 })
  }

  @Builder
  private ErrorBody() {
    Column({ space: 10 }) {
      Text(this.resByName('translate_result_failed'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(COLOR_DANGER)
      if (this.errorText.length > 0) {
        Text(this.errorText)
          .fontSize(11)
          .fontColor(this.fontTertiary)
          .textAlign(TextAlign.Center)
          .padding({ left: 12, right: 12 })
      }
      Text(this.resByName('translate_result_retry'))
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.brandPrimary)
        .padding({ left: 16, right: 16, top: 7, bottom: 7 })
        .borderRadius(6)
        .backgroundColor(this.cardBackground)
        .border({ width: 1.5, color: this.brandPrimary })
        .margin({ top: 4 })
        .onClick(() => {
          this.runTranslate()
        })
    }
    .width('100%')
    .constraintSize({ minHeight: 160 })
    .justifyContent(FlexAlign.Center)
    .padding({ left: 18, right: 18, top: 16, bottom: 16 })
  }

  build() {
    Column() {
      Row() {
        Column() {
          Text(this.resByName('translate_result_title'))
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fontPrimary)
          if (this.headingText.length > 0) {
            Text(this.headingText)
              .fontSize(10)
              .fontColor(this.fontTertiary)
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 2 })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Row() {
          Text('✕')
            .fontSize(13)
            .fontColor(this.fontSecondary)
        }
        .width(28)
        .height(28)
        .borderRadius(14)
        .backgroundColor(this.componentBackground)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.controller.close()
        })
      }
      .width('100%')
      .padding({ left: 16, right: 12, top: 12, bottom: 12 })
      .backgroundColor(this.cardBackground)
      .alignItems(VerticalAlign.Center)

      Divider().color(this.dividerColor)

      if (this.phase === 'error') {
        this.ErrorBody()
      } else if (this.phase === 'done') {
        Scroll() {
          Column() {
            MarkdownLite({
              content: this.resultText,
              fontPrimary: this.fontPrimary,
              fontSecondary: this.fontSecondary,
              fontTertiary: this.fontTertiary,
              brandPrimary: this.brandPrimary
            })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .constraintSize({ maxHeight: 420, minHeight: 80 })
        .width('100%')
        .backgroundColor(this.pageBackground)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .align(Alignment.Top)
        .padding({ left: 18, right: 18, top: 14, bottom: 14 })
      } else {
        this.LoadingBody()
      }

      Row() {
        if (this.phase === 'done' && this.resultText.length > 0) {
          Text('⧉ ' + this.resByName('translate_result_copy'))
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.brandPrimary)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .borderRadius(6)
            .backgroundColor(this.cardBackground)
            .border({ width: 1.5, color: this.brandPrimary })
            .onClick(() => {
              this.copyResult()
            })
        }
        Text('关闭')
          .fontSize(11)
          .fontColor(this.fontSecondary)
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .borderRadius(6)
          .backgroundColor(this.cardBackground)
          .border({ width: 1.5, color: this.dividerColor })
          .margin({ left: 8 })
          .onClick(() => {
            this.controller.close()
          })
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 10, bottom: 12 })
      .backgroundColor(this.cardBackground)
      .border({ width: { top: 1 }, color: this.dividerColor })
      .alignItems(VerticalAlign.Center)
      .justifyContent(FlexAlign.End)
    }
    .width('86%')
    .constraintSize({ maxWidth: 520, minWidth: 280 })
    .backgroundColor(this.pageBackground)
    .borderRadius(14)
    .clip(true)
  }
}
