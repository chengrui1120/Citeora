import { LayoutMetrics } from '../utils/LayoutMetrics'
import { fileIo as fs } from '@kit.CoreFileKit'
import { webview } from '@kit.ArkWeb'
import { util } from '@kit.ArkTS'
import common from '@ohos.app.ability.common'
import { LiteratureItem } from '../model/LiteratureItem'
import { PdfReadingState } from '../model/PdfReadingState'
import { DBHelper } from '../model/DBHelper'
import { StorageService } from '../services/StorageService'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { PdfTextCache } from '../utils/PdfTextCache'

const DOMAIN: number = 0xA000
const TAG: string = 'PdfReaderPage'
const PDF_TRANSFER_CHUNK_SIZE: number = 384 * 1024

@Component
struct PdfReaderPage {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @State currentPage: number = 1
  @State totalPages: number = 0
  @State isLoading: boolean = true
  @State articleId: number = 0
  @State articleTitle: string = ''
  @State viewerReady: boolean = false
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''

  private controller: webview.WebviewController = new webview.WebviewController()
  private pdfPath: string = ''
  private pdfFileSize: number = 0
  private isPdfTransferring: boolean = false
  private isDisappeared: boolean = false
  private textPollToken: number = 0

  aboutToAppear(): void {
    this.isDisappeared = false
    this.articleId = this.loadArticleIdFromParams()
    this.initializeReader()
  }

  private async initializeReader(): Promise<void> {
    await this.loadPdfReadingState()
    await this.loadArticleInfo()
  }

  /** Restore the recorded page before the PDF loads (lastReadTime source). */
  private async loadPdfReadingState(): Promise<void> {
    if (this.articleId <= 0) return
    try {
      const state: PdfReadingState | null = await DBHelper.queryPdfReadingState(this.articleId)
      if (state !== null && state.currentPage > 1) {
        this.currentPage = state.currentPage
      }
    } catch (_e) {
    }
  }

  private async saveProgress(): Promise<void> {
    if (this.articleId <= 0 || this.currentPage <= 0) return
    try {
      const state: PdfReadingState = new PdfReadingState()
      state.articleId = this.articleId
      state.currentPage = this.currentPage
      state.totalPages = this.totalPages
      state.lastReadTime = Date.now()
      await DBHelper.savePdfReadingState(state)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `saveProgress failed: ${(e as Error).message}`)
    }
  }

  aboutToDisappear(): void {
    this.isDisappeared = true
    this.saveProgress()
    this.viewerReady = false
    this.controller.runJavaScript('window.releasePdfDocument()').catch((error: Error) => {
      hilog.warn(DOMAIN, TAG, `releasePdfDocument failed: ${error.message}`)
    })
  }

  private loadArticleIdFromParams(): number {
    const params: Record<string, number> = this.getUIContext().getRouter().getParams() as Record<string, number>
    if (params !== null && params['articleId'] !== undefined) {
      return params['articleId'] as number
    }
    return 0
  }

  private async loadArticleInfo(): Promise<void> {
    if (this.articleId <= 0) {
      return
    }
    try {
      const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(this.articleId)
      if (item !== null) {
        this.articleTitle = item.title
        // V2: Resolve PDF path via Attachment
        const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext
        const pdfPath: string = await StorageService.resolvePathByItemId(this.articleId, context)
        if (pdfPath.length > 0) {
          await this.openPdf(pdfPath)
        } else {
          // Fallback: try legacy filePath
          const legacyPath: string = StorageService.resolveLegacyFilePath(item.filePath, context, '', false, item.id)
          if (legacyPath.length > 0) {
            await this.openPdf(legacyPath)
          } else {
            hilog.error(DOMAIN, TAG, `No PDF attachment found for article ${this.articleId}`)
            this.isLoading = false
          }
        }
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadArticleInfo failed: ${(e as Error).message}`)
    }
  }

  private async openPdf(fullPath: string): Promise<void> {
    try {
      if (!fs.accessSync(fullPath)) {
        hilog.error(DOMAIN, TAG, `PDF file not found: ${fullPath}`)
        this.isLoading = false
        return
      }
      // PDF.js returns the authoritative page count after parsing.
      this.totalPages = 1
      this.currentPage = 1
      const fileSize: number = fs.statSync(fullPath).size
      if (fileSize <= 0) {
        throw new Error('PDF file is empty')
      }
      this.pdfPath = fullPath
      this.pdfFileSize = fileSize
      this.goToPage(this.currentPage)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `openPdf failed: ${(e as Error).message}`)
    } finally {
      this.isLoading = false
    }
  }

  private goToPage(page: number): void {
    const upperBound: number = this.totalPages > 0 ? this.totalPages : page
    this.currentPage = Math.max(1, Math.min(page, upperBound))
    this.saveProgress()
    if (this.viewerReady) {
      this.controller.runJavaScript(`window.renderPage(${this.currentPage})`).catch((error: Error) => {
        hilog.error(DOMAIN, TAG, `renderPage failed: ${error.message}`)
      })
    }
  }

  private async sendPdfToViewer(): Promise<void> {
    if (this.pdfPath.length === 0 || this.pdfFileSize <= 0 || this.isPdfTransferring) {
      return
    }
    this.isPdfTransferring = true
    let file: fs.File | null = null
    try {
      const expectedChunks: number = Math.ceil(this.pdfFileSize / PDF_TRANSFER_CHUNK_SIZE)
      await this.controller.runJavaScript(
        `window.beginPdfTransfer(${expectedChunks}, ${this.currentPage}, ${this.pdfFileSize})`)
      file = fs.openSync(this.pdfPath, fs.OpenMode.READ_ONLY)
      const helper: util.Base64Helper = new util.Base64Helper()
      let transferredBytes: number = 0
      let chunkIndex: number = 0
      while (transferredBytes < this.pdfFileSize) {
        if (this.isDisappeared) return
        const readSize: number = Math.min(PDF_TRANSFER_CHUNK_SIZE, this.pdfFileSize - transferredBytes)
        const chunk: Uint8Array = new Uint8Array(readSize)
        const bytesRead: number = await fs.read(file.fd, chunk.buffer)
        if (bytesRead <= 0) break
        const payload: Uint8Array = bytesRead === chunk.length ? chunk : chunk.slice(0, bytesRead)
        const base64Chunk: string = await helper.encodeToString(payload)
        await this.controller.runJavaScript(
          'window.appendPdfChunk(' + chunkIndex.toString() + ', ' + JSON.stringify(base64Chunk) + ')')
        transferredBytes += bytesRead
        chunkIndex++
        if (chunkIndex % 8 === 0) {
          await new Promise<void>((resolve: () => void): void => {
            setTimeout((): void => { resolve() }, 0)
          })
        }
      }
      if (transferredBytes !== this.pdfFileSize) {
        throw new Error('PDF file changed or ended during transfer')
      }
      if (this.isDisappeared) return
      const viewerPageCount: string = await this.controller.runJavaScript('window.finishPdfTransfer()')
      this.viewerReady = true
      hilog.info(DOMAIN, TAG, `PDF.js viewer ready, pageCount=${viewerPageCount}`)
      // Feed the AI text cache from the standalone reader too (mirrors
      // PdfReaderView): extraction runs once per load, best-effort. Not
      // awaited — polling must not hold isPdfTransferring busy for 30s.
      this.textPollToken++
      await this.controller.runJavaScript('window.beginTextExtraction()')
      this.pollTextCache(this.textPollToken)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `sendPdfToViewer failed: ${(e as Error).message}`)
    } finally {
      if (file !== null) {
        try { fs.closeSync(file) } catch (_e) {}
      }
      this.isPdfTransferring = false
    }
  }

  /** Poll the viewer's text extraction result and persist it for AI features. */
  private async pollTextCache(token: number): Promise<void> {
    for (let i: number = 0; i < 60; i++) {
      if (token !== this.textPollToken || this.isDisappeared) return
      await new Promise<void>((resolve: () => void): void => {
        setTimeout((): void => { resolve() }, 500)
      })
      if (token !== this.textPollToken || this.isDisappeared) return
      try {
        const flagJson: string = await this.controller.runJavaScript(
          'JSON.stringify({ready: window.__textReady === true, err: window.__textError || null})')
        const flags: Record<string, Object> =
          JSON.parse(this.normalizeJavaScriptResult(flagJson)) as Record<string, Object>
        if (flags['err'] !== null && flags['err'] !== undefined) return
        if (flags['ready'] === true) {
          const rawText: string = await this.controller.runJavaScript('String(window.__pdfText || "")')
          const text: string = this.normalizeJavaScriptResult(rawText)
          if (text.length > 200 && this.articleId > 0) {
            const ctx: common.UIAbilityContext | undefined =
              AppStorage.get<common.UIAbilityContext>('abilityContext')
            if (ctx !== undefined) {
              await PdfTextCache.write(ctx, this.articleId, text)
              hilog.info(DOMAIN, TAG, `text cached: article=${this.articleId} chars=${text.length}`)
            }
          }
          return
        }
      } catch (_e) {
        return
      }
    }
  }

  private normalizeJavaScriptResult(value: string): string {
    if (value.length >= 2 && value.charAt(0) === '"' && value.charAt(value.length - 1) === '"') {
      try {
        return JSON.parse(value) as string
      } catch (e) {
        return value
      }
    }
    return value
  }

   build() {
      Column() {
        Row() {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .width(16)
            .fontSize(20)
             .fontColor([this.fontPrimary])
            .padding(8)
            .borderRadius(16)
            .onClick(() => {
              this.getUIContext().getRouter().back()
            })

           Text(this.articleTitle)
             .fontSize(this.ui.caption)
.fontColor(this.fontPrimary)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ left: 8 })
        }
        .width('100%')
        .height(40)
        .padding({ left: 8, right: 8 })
        .alignItems(VerticalAlign.Center)
         .backgroundColor(this.componentBackground)

       if (this.isLoading) {
         Column() {
           LoadingProgress()
             .width(48)
             .height(48)
              .color(this.brandPrimary)
            Text($r('app.string.pdf_loading'))
              .fontSize(this.ui.body)
              .fontColor(this.fontTertiary)
             .margin({ top: 12 })
         }
         .width('100%')
         .layoutWeight(1)
         .justifyContent(FlexAlign.Center)
         .alignItems(HorizontalAlign.Center)
       } else {
         Web({ src: $rawfile('pdfjs/pdf_viewer.html'), controller: this.controller })
         .javaScriptAccess(true)
         .zoomAccess(true)
         .domStorageAccess(false)
         .databaseAccess(false)
         .fileAccess(false)
         .onlineImageAccess(false)
         .geolocationAccess(false)
         .mixedMode(MixedMode.None)
         .onPageEnd(() => {
           hilog.info(DOMAIN, TAG, `PDF.js WebView loaded at page ${this.currentPage}`)
           this.sendPdfToViewer()
         })
         .width('100%')
         .layoutWeight(1)
       }

       // Large navigation buttons at the bottom for easy page navigation
       Row() {
          Button($r('app.string.pdf_prev_page'))
           .fontSize(this.ui.title)
            .fontColor(this.fontOnBrand)
            .backgroundColor(this.currentPage > 1 ? this.brandPrimary : this.fontDisabled)
           .height(44)
           .layoutWeight(1)
           .margin({ left: 16, right: 8 })
           .enabled(this.currentPage > 1)
           .onClick(() => {
             if (this.currentPage > 1) {
               this.goToPage(this.currentPage - 1)
             }
           })

           Text(`${this.currentPage} / ${this.totalPages}`)
             .fontSize(this.ui.title)
             .fontColor(this.fontPrimary)
           .fontWeight(FontWeight.Medium)
           .margin({ left: 8, right: 8 })

          Button($r('app.string.pdf_next_page'))
           .fontSize(this.ui.title)
            .fontColor(this.fontOnBrand)
            .backgroundColor(this.currentPage < this.totalPages ? this.brandPrimary : this.fontDisabled)
           .height(44)
           .layoutWeight(1)
           .margin({ left: 8, right: 16 })
           .enabled(this.currentPage < this.totalPages)
           .onClick(() => {
             if (this.currentPage < this.totalPages) {
               this.goToPage(this.currentPage + 1)
             }
           })
       }
       .width('100%')
       .height(56)
       .padding({ top: 6, bottom: 6 })
       .alignItems(VerticalAlign.Center)
         .backgroundColor(this.componentBackground)
         .shadow({ radius: 2, color: this.hoverOverlay, offsetY: -1 })
     }
     .width('100%')
     .height('100%')
      .backgroundColor(this.componentBackground)
   }
}
