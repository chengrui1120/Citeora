import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { DetailTranslationPanel, FieldTranslation } from './DetailTranslation'

// Web selections retain their independent per-tab dialog controller.
@CustomDialog
export struct TranslateResultDialog {
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('translateEnabled') @Watch('dismiss') translateEnabled: boolean = false
  @StorageProp('translationRevision') @Watch('dismiss') revision: number = 0
  getRawText: () => string = (): string => ''
  getHeadingText: () => string = (): string => ''
  @State session: FieldTranslation = new FieldTranslation()
  private heading: string = ''

  controller: CustomDialogController = new CustomDialogController({
    builder: TranslateResultDialog()
  })

  aboutToAppear(): void {
    this.heading = this.getHeadingText()
    this.session.run(this.getRawText())
  }

  aboutToDisappear(): void {
    this.session.close()
  }

  private dismiss(): void {
    this.session.close()
    this.controller.close()
  }

  build() {
    Stack() {
      Row().width('100%').height('100%').onClick(() => { this.controller?.close() })
      this.dialogContent()
    }.width('100%').height('100%')
      .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
  }

  @Builder
  private dialogContent() {
    Column() {
      DetailTranslationPanel({
        session: this.session, sheet: true, browser: true, heading: this.heading,
        onDismiss: (): void => this.controller.close()
      })
    }
    .width(this.ui.compactWindow ? '94%' : '86%')
    .constraintSize({ maxWidth: 520, maxHeight: '95%' })
  }
}
