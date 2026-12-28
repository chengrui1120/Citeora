import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { webview } from '@kit.ArkWeb'

const DOMAIN: number = 0xA000
const TAG: string = 'MindmapDialog'

/** Full-screen mindmap viewer reusing the reference plugin's markmap page. */
@CustomDialog
struct MindmapDialog {
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  controller?: CustomDialogController
  @State markdown: string = ''
  @State pageReady: boolean = false
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  private webController: webview.WebviewController = new webview.WebviewController()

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
      Row() {
        Text($r('app.string.mindmap_title'))
          .fontSize(this.ui.title)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(16)
          .fontColor([this.fontSecondary])
          .onClick(() => {
            this.controller?.close()
          })
      }
      .width('100%')
      .padding({ left: 14, right: 14, top: 10, bottom: 6 })

      Web({ src: $rawfile('mindmap.html'), controller: this.webController })
        .javaScriptAccess(true)
        .domStorageAccess(false)
        .fileAccess(false)
        .width('100%')
        .layoutWeight(1)
        .onPageEnd(() => {
          this.pageReady = true
          this.inject()
        })
    }
    .width('80%')
    .height('86%')
    .backgroundColor(this.componentBackground)
    .borderRadius(14)
    .clip(true)
  }

  private inject(): void {
    if (!this.pageReady || this.markdown.length === 0) return
    try {
      const payload: string = JSON.stringify(this.markdown)
      const script: string =
        'window.dispatchEvent(new MessageEvent("message", {data: {type: "render-mindmap", markdown: ' +
        payload + '}}))'
      this.webController.runJavaScript(script).catch((e: Error): void => {
        hilog.error(DOMAIN, TAG, `inject failed: ${e.message}`)
      })
    } catch (e) {
      hilog.error(DOMAIN, TAG, `inject exception: ${(e as Error).message}`)
    }
  }
}

export { MindmapDialog }
