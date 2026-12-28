import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { BrowserImportRequest, ImportScope, SmartImportService, SmartImportResult } from '../services/SmartImportService'
import { LiteratureItem } from '../model/LiteratureItem'
import { Collection } from '../model/Collection'
import { ImportCollectionIndex, ImportCollectionRow } from '../model/ImportCollectionIndex'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { ServiceMsg } from '../utils/ServiceMsg'
import { FrameCallback } from '@kit.ArkUI'
import { BibtexSaveResult, DBHelper } from '../model/DBHelper'
import { StorageService } from '../services/StorageService'
import { BibtexParser, BibtexReview } from '../services/BibtexParser'
import { BibtexBatchReview } from './BibtexBatchReview'
import { picker, fileIo as fs } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import common from '@ohos.app.ability.common'
import hilog from '@ohos.hilog'

const DOMAIN: number = 0xA000
const TAG: string = 'SmartImportDialog'

export interface RssImportRequest {
  preview: LiteratureItem
  confirm: () => Promise<SmartImportResult>
  busy?: boolean
  closed?: boolean
}

class CollectionScrollFrame extends FrameCallback {
  private scroll: () => void

  constructor(scroll: () => void) {
    super()
    this.scroll = scroll
  }

  onIdle(_timeLeft: number): void {
    this.scroll()
  }
}

class ImportConfirmationChanges {
  // Serialize publication + rollback across dialogs. Otherwise two imports
  // can both confirm the same membership before the first rolls it back.
  static tail: Promise<void> = Promise.resolve()
  collectionId: number = 0
  links: Array<BibtexSaveResult> = []
  created: number = 0
  linkedExisting: number = 0
}

@CustomDialog
export struct SmartImportDialog {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontWarning') fontWarning: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeDialogBackground') dialogBackground: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontSuccess') fontSuccess: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeAccentBackgroundLight') accentBackgroundLight: string = ''
  @State importDoi: string = ''
  @State importState: string = 'idle'
  @State stageText: ResourceStr = ''
  @State websiteExpired: boolean = false
  @State slowWebsite: boolean = false
  @State previewArticle: LiteratureItem = new LiteratureItem()
  @State importResult: SmartImportResult = new SmartImportResult()
  @State errorMessage: ResourceStr = ''
  @StorageLink('localDataVersion') localDataVersion: number = 0
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @State panelHeight: number = 652
  @State collections: Collection[] = []
  @State visibleRows: ImportCollectionRow[] = []
  @State recentRows: ImportCollectionRow[] = []
  @State expandedIds: number[] = []
  @State searchText: string = ''
  @State loadingCollections: boolean = true
  @State loadFailed: boolean = false
  @State parentId: number = 0
  @State creating: boolean = false
  private collectionIndex: ImportCollectionIndex = new ImportCollectionIndex([])
  private listScroller: Scroller = new Scroller()
  private scrollGeneration: number = 0
  private searchOffset: number = 0
  private searchSelection: number = 0
  private previousSearch: string = ''
  private previousSearchOffset: number = 0
  private previousSearchSelection: number = 0
  private previousOffset: number = 0
  private previousExpanded: number[] = []
  @State selectedCollectionId: number = 0
  @State showNewCollectionInput: boolean = false
  @State newCollectionName: string = ''
  @State categoryError: ResourceStr = ''
  @State hasCategoryError: boolean = false
  @State isConfirming: boolean = false
  @State sourceArticleId: number = 0
  /** BibTeX records stay in memory until the user confirms the target category. */
  private pendingBibtexItems: Array<LiteratureItem> = []
  @State batchRecords: BibtexReview[] = []
  private pendingMatches: number[] = []
  private pendingRows: BibtexReview[] = []
  private editingRow: BibtexReview | null = null
  @State correctionFailed: boolean = false
  private batchSource: string = ''
  @State retryingBatch: boolean = false
  @State retryText: string = ''
  @State batchPicking: boolean = false
  @State includeExisting: boolean = false
  @State batchCheckFailed: boolean = false
  @State batchComplete: boolean = false
  @State batchAdded: number = 0
  @State batchLinked: number = 0
  @State batchName: string = ''
  @State batchSize: number = 0
  @State batchProgress: number = 0
  @State fromFile: boolean = false
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  // -1 uses the ordinary text/browser entry; 0 opens the file picker from the library.
  bibtexCollectionId: number = -1
  private fileRequest: number = 0
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @State detachedOnly: boolean = false
  private importScope: ImportScope | null = null
  website: BrowserImportRequest | null = null
  rss?: RssImportRequest
  @StorageProp('browserPdfStatus') @Watch('onPdfStatusChanged') browserPdfStatus: string = ''
  @State isFetchingCfPdf: boolean = false
  controller: CustomDialogController = new CustomDialogController({
    builder: SmartImportDialog()
  })
  onImported: (articleId: number, hexId: string, fallback?: boolean) => void = (_articleId: number, _hexId: string): void => {}

  aboutToAppear(): void {
    this.loadCollections()
    if (this.rss) {
      // RSS already has metadata for a preview. Never consume a pending
      // browser request or write the article before destination confirmation.
      this.previewArticle = this.rss.preview
      this.importState = 'preview'
      return
    }
    if (this.bibtexCollectionId >= 0) {
      this.chooseBibtexFile()
      return
    }
    if (this.website !== null) {
      this.importDoi = this.website.url
      this.sourceArticleId = this.website.sourceId
      this.startImport()
      return
    }
    const storedDoi: string = AppStorage.get<string>('smartImportDoi') ?? ''
    if (storedDoi.length > 0) {
      this.importDoi = storedDoi
      AppStorage.setOrCreate<string>('smartImportDoi', '')
    }
    if (this.importDoi.length > 0) {
      this.startImport()
    }
  }

  aboutToDisappear(): void {
    if (this.website?.prepare) this.website.closed = true
    if (this.rss) this.rss.closed = true
    this.scrollGeneration++
    this.fileRequest++
    if (this.importScope) this.cancelPending()
  }

  private onPdfStatusChanged(): void {
    if (this.rss) return
    const fields: string[] = this.browserPdfStatus.split(':')
    if (fields.length !== 2 || fields[0] !== this.importResult.articleId.toString()) return
    const recovered: boolean = this.importResult.status === 'error' && this.importResult.publicationFailed &&
      this.website?.pageDownload === true && this.website.savedHexId === fields[1]
    if (this.importResult.status !== 'imported_no_pdf' && !recovered) return
    if (this.website?.pageDownload && this.website.savedHexId !== fields[1]) return
    this.isFetchingCfPdf = fields[1] === 'pending'
    if (/^[0-9a-fA-F]{8}$/.test(fields[1])) {
      this.importResult = this.withPublishedPdf(this.importResult, fields[1])
      this.isFetchingCfPdf = false
      if (recovered && this.importState === 'error') {
        this.previewArticle = this.importResult.article
        this.errorMessage = ''
        this.importState = 'preview'
      }
    }
  }

  private withPublishedPdf(result: SmartImportResult, hexId: string): SmartImportResult {
    const updated: SmartImportResult = new SmartImportResult()
    updated.articleId = result.articleId
    updated.createdNewItem = result.createdNewItem
    updated.status = 'imported_with_pdf'
    updated.article = result.article
    updated.stage = result.stage
    updated.hexId = hexId
    return updated
  }

  private reviewing(): boolean {
    return this.importState === 'preview' && this.batchRecords.length > 0 && !this.batchPicking
  }

  private categoryReady(): boolean {
    return this.selectedCollectionId > 0 && !this.showNewCollectionInput && !this.loadFailed
  }

  private onBatchAction(): void {
    if (this.isConfirming || this.loadingCollections || this.batchComplete) return
    if (this.categoryReady() && this.pendingBibtexItems.length > 0) {
      this.confirmImport()
    } else {
      this.batchPicking = true
    }
  }

  private batchDestination(): string {
    if (this.loadingCollections) return this.zh ? '正在加载分类…' : 'Loading collections…'
    return this.collectionIndex.get(this.selectedCollectionId)?.path ??
      (this.zh ? '选择导入分类' : 'Choose a collection')
  }

  private backFromPicker(): void {
    if (this.batchRecords.length > 0) {
      if (this.showNewCollectionInput && this.collections.length > 0) this.cancelCreation()
      this.batchPicking = false
    } else {
      this.closeImport()
    }
  }

  build() {
    Stack({ alignContent: this.ui.compactWindow ? Alignment.Bottom : Alignment.Center }) {
      Column().width('100%').height('100%')
        .onClick(() => {
          if (!this.isConfirming && !this.creating) this.closeImport()
        })
      if (this.retryingBatch) {
        Column({ space: 12 }) {
          Text(this.editingRow ? (this.zh ? '修正条目 #' : 'Edit record #') + this.editingRow.ordinal :
            this.zh ? '修正异常条目' : 'Edit failed records')
            .fontSize(this.ui.title).fontColor(this.fontPrimary).width('100%')
          if (this.correctionFailed) {
            Text(this.zh ? '请保留一条完整的 BibTeX 记录，并检查标题、年份和括号。' :
              'Keep one complete entry. Check the title, year and delimiters.')
              .fontSize(this.ui.secondary).fontColor(this.fontPrimary).width('100%')
          }
          TextArea({ text: this.retryText }).fontFamily('monospace').fontSize(this.ui.body)
            .layoutWeight(1).width('100%').onChange((s: string) => { this.retryText = s })
          Row({ space: 10 }) {
            Button($r('app.string.btn_cancel')).height(this.ui.control).layoutWeight(1)
              .onClick(() => { this.retryingBatch = false })
            Button(this.zh ? '重新检查' : 'Recheck').height(this.ui.control).layoutWeight(1)
              .enabled(this.retryText.trim().length > 0)
              .onClick(() => {
                let next = this.retryText
                if (this.editingRow) {
                  try {
                    next = BibtexParser.correctRecord(this.batchSource, this.editingRow, this.retryText)
                  } catch (_) {
                    next = ''
                  }
                  if (!next) {
                    this.correctionFailed = true
                    return
                  }
                }
                this.retryingBatch = false
                this.batchComplete = false
                this.hasCategoryError = false
                this.batchProgress = 0
                this.startBibtexImport(next, this.editingRow?.ordinal ?? 0)
              })
          }.width('100%')
        }.width('94%').height('88%').padding(16).constraintSize({ maxWidth: 650, maxHeight: 580 })
        .backgroundColor(this.dialogBackground).borderRadius(18)
      } else if (this.reviewing()) {
        BibtexBatchReview({
          records: this.batchRecords,
          fileName: this.batchName,
          bytes: this.batchSize,
          location: this.batchDestination(),
          canPublish: this.categoryReady(),
          busy: this.isConfirming || this.loadingCollections,
          publishing: this.isConfirming,
          progressCount: this.batchProgress,
          completed: this.batchComplete,
          created: this.batchAdded,
          linked: this.batchLinked,
          error: this.hasCategoryError ? this.categoryError : '',
          lookupFailed: this.batchCheckFailed,
          linkExisting: this.includeExisting,
          onSelect: () => { this.batchPicking = true },
          onClose: () => { this.closeImport() },
          onPublish: () => { this.onBatchAction() },
          onUntitled: (row: BibtexReview) => {
            if (this.isConfirming || row.issue !== 'title' || !row.article.author.trim()) return
            this.startBibtexImport(this.batchSource, row.ordinal, true)
          },
          onEdit: (row: BibtexReview) => {
            this.editingRow = row
            this.correctionFailed = false
            this.retryText = BibtexParser.recordSource(this.batchSource, row)
            this.retryingBatch = true
          },
          onDecision: (row: BibtexReview, choice: string) => {
            this.batchRecords[row.ordinal - 1].decision = choice
            this.pendingBibtexItems = this.queuedBibtex(this.batchRecords, this.includeExisting)
          },
          onRetry: () => {
            this.editingRow = null
            this.correctionFailed = false
            this.retryText = BibtexParser.retrySource(this.batchSource, this.batchRecords)
            this.retryingBatch = true
          },
          onLink: (value: boolean) => {
            this.pendingBibtexItems = this.queuedBibtex(this.batchRecords, value)
            this.includeExisting = value
          }
        })
          .width(this.ui.compactWindow || this.fold.expanded ? '100%' : '92%')
          .height(this.ui.compactWindow ? '94%' : '90%')
          .constraintSize({ maxWidth: 850, maxHeight: this.ui.compactWindow || this.fold.expanded ? 690 : 574 })
          .backgroundColor(this.dialogBackground).borderRadius(20).clip(true)
      } else {
        Scroll() {
          this.ImportPanel()
        }
        .width(this.ui.compactWindow ? '100%' : '92%')
        .height(this.importState === 'preview' ? '92%' : 'auto')
        .constraintSize({ maxWidth: this.importState === 'preview' ? 520 : 400,
          maxHeight: this.importState === 'preview' && (this.loadFailed ||
            (this.showNewCollectionInput && this.collections.length === 0)) ? 280 : 652 })
        .onAreaChange((_old: Area, area: Area) => {
          if (this.importState === 'preview' && typeof area.height === 'number') this.panelHeight = area.height
        })
        .align(Alignment.Top)
        .backgroundColor(this.dialogBackground)
        .borderRadius(20)
        .clip(true)
      }
    }.width('100%').height('100%')
    .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
  }

  @Builder
  private ImportPanel() {
    Column() {
      if (this.importState !== 'preview' || this.panelHeight >= 360 ||
        (this.collections.length === 0 && this.panelHeight >= 260)) {
        Row() {
          Text(this.importState === 'preview' && this.showNewCollectionInput ?
            $r('app.string.new_collection') : $r('app.string.dialog_import_literature_title'))
            .fontSize(this.ui.heading)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fontPrimary)
            .layoutWeight(1)
          if (this.importState === 'preview' && this.pendingBibtexItems.length > 0) {
            Row() {
              Text('BibTeX · ' + this.pendingBibtexItems.length.toString()).fontSize(this.ui.caption).fontColor(this.fontSecondary)
              Text($r('app.string.unit_articles')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
            }
            .margin({ right: 8 })
          }
          if (this.importState === 'preview') {
            Button({ type: ButtonType.Circle }) {
              SymbolGlyph($r('sys.symbol.xmark')).fontSize(14).fontColor([this.fontSecondary])
            }
            .width(this.ui.control).height(this.ui.control)
            .backgroundColor(this.inputBackground)
            .accessibilityText($r('app.string.btn_close'))
            .enabled(!this.isConfirming && !this.creating)
            .onClick(() => this.backFromPicker())
          }
        }
        .width('100%')
        .margin({ bottom: this.importState === 'preview' ? 8 : 20 })
      }

      if (this.importState === 'idle' || this.importState === 'loading') {
        if (this.importState === 'idle') {
          TextArea({ text: this.importDoi, placeholder: this.zh ? '输入 DOI、网址或粘贴 BibTeX' :
            'Enter a DOI, URL or paste BibTeX' })
            .height(110).width('100%').fontSize(this.ui.body).fontColor(this.fontPrimary)
            .backgroundColor(this.inputBackground).onChange((value: string) => { this.importDoi = value })
          Button(this.zh ? '选择 BibTeX 文件' : 'Choose a BibTeX file')
            .width('100%').height(this.ui.control).backgroundColor(Color.Transparent).fontColor(this.fontAccent)
            .onClick(() => { this.chooseBibtexFile() })
          Text(this.zh ? 'DOI 和网页识别成功后即加入文献库，随后可选择分类。' :
            'A recognized DOI or page is added to the library before you choose a collection.')
            .width('100%').fontSize(this.ui.caption).fontColor(this.fontSecondary).margin({ bottom: 12 })
          Row({ space: 10 }) {
            Button($r('app.string.btn_cancel')).layoutWeight(1).height(this.ui.control)
              .backgroundColor(this.buttonSecondaryBg).fontColor(this.fontPrimary)
              .onClick(() => { this.closeImport() })
            Button(this.zh ? '继续' : 'Continue').layoutWeight(1).height(this.ui.control)
              .enabled(this.importDoi.trim().length > 0).backgroundColor(this.brandPrimary).fontColor(this.fontOnBrand)
              .onClick(() => { this.startImport() })
          }.width('100%')
        } else if (this.importDoi.length > 0) {
          Text(this.importDoi)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontSize(this.ui.secondary)
            .fontColor(this.fontSecondary)
            .width('100%')
            .margin({ bottom: 16 })
        }

        if (this.importState === 'loading') {
          Column() {
            if (!this.slowWebsite) {
              LoadingProgress()
                .width(40)
                .height(40)
                .color(this.brandPrimary)
                .margin({ bottom: 12 })
            }
            Text(this.stageText)
              .fontSize(this.ui.body)
              .fontColor(this.fontSecondary)
              .textAlign(TextAlign.Center)
              .margin({ bottom: 12 })
            if (this.slowWebsite) {
              Text(this.zh ? '这一步耗时较长，可关闭窗口让当前任务继续。请勿重复导入。' :
                'This step is taking longer than usual. You can close the window and let this import finish.')
                .fontSize(this.ui.secondary).fontColor(this.fontSecondary)
                .textAlign(TextAlign.Center).margin({ bottom: 12 })
            }
            Button(this.detachedOnly ? (this.zh ? '后台继续' : 'Continue in background') : $r('app.string.btn_cancel'))
              .fontSize(this.ui.body)
              .backgroundColor(this.buttonSecondaryBg)
              .fontColor(this.fontSecondary)
              .onClick(() => this.closeImport())
          }
          .width('100%')
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .padding({ top: 20, bottom: 20 })
        }
      } else if (this.importState === 'preview') {
        this.PreviewContent()
      } else if (this.importState === 'done') {
        Column() {
          Text(this.getDoneStatusText())
            .fontSize(this.ui.title)
            .fontColor(this.getDoneStatusColor())
            .margin({ bottom: 8 })
          Text(this.previewArticle.title)
            .fontSize(this.ui.body)
            .fontColor(this.fontPrimary)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ bottom: 16 })
          Button($r('app.string.btn_confirm'))
            .fontSize(this.ui.body)
            .width('100%')
            .onClick(() => {
              this.controller.close()
            })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
      } else if (this.importState === 'duplicate') {
        Column() {
          Text($r('app.string.smart_import_existing'))
            .fontSize(this.ui.title)
            .fontColor(this.fontWarning)
            .margin({ bottom: 8 })
          Text(this.previewArticle.title)
            .fontSize(this.ui.body)
            .fontColor(this.fontPrimary)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ bottom: 16 })
          Button($r('app.string.btn_close'))
            .fontSize(this.ui.body)
            .width('100%')
            .backgroundColor(this.buttonSecondaryBg)
            .fontColor(this.fontPrimary)
            .onClick(() => {
              this.controller.close()
            })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
      } else if (this.importState === 'error') {
        Column() {
          Text($r('app.string.smart_import_failed'))
            .fontSize(this.ui.title)
            .fontColor(this.fontError)
            .margin({ bottom: 8 })
          Text(this.errorMessage)
            .fontSize(this.ui.secondary)
            .fontColor(this.fontSecondary)
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ bottom: 16 })
          Row() {
            Button($r('app.string.btn_close'))
              .fontSize(this.ui.body)
              .backgroundColor(this.buttonSecondaryBg)
              .fontColor(this.fontPrimary)
              .layoutWeight(1)
              .onClick(() => {
                this.controller.close()
              })
            if (!this.websiteExpired) {
              Blank().width(12)
              Button($r('app.string.btn_retry'))
                .fontSize(this.ui.body)
                .layoutWeight(1)
                .onClick(() => {
                  if (this.bibtexCollectionId >= 0 || this.fromFile) this.chooseBibtexFile()
                  else this.startImport()
                })
            }
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
      }
    }
    .width('100%')
    // Keep a real list viewport and reachable actions when the keyboard compresses the dialog.
    .height(this.importState === 'preview' ? Math.max(280, this.panelHeight) : 'auto')
    .padding(this.importState === 'preview' && this.panelHeight < 360 ? 10 : this.ui.compactWindow ? 16 : 24)
  }

  @Builder
  ArticleSummary() {
    Column() {
      Text(this.previewArticle.title)
        .fontSize(this.ui.title)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .margin({ bottom: 8 })

      if (this.previewArticle.author.length > 0) {
        Text(this.previewArticle.author)
          .fontSize(this.ui.secondary)
          .fontColor(this.fontSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ bottom: 4 })
      }

      Row() {
        if (this.previewArticle.year > 0) {
          Text(this.previewArticle.year.toString())
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
            .margin({ right: 12 })
        }
        if (this.previewArticle.publication.length > 0) {
          Text(this.previewArticle.publication)
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
      }
      .width('100%')
      .margin({ bottom: 12 })

      Row() {
        if (this.rss && this.importResult.articleId <= 0) {
          Text(this.isConfirming ? (this.zh ? '正在获取文献信息和 PDF…' : 'Fetching details and PDF…') :
            (this.zh ? '确认入库后获取文献信息和可用的 PDF' : 'Details and available PDFs are fetched after confirmation.'))
            .fontSize(this.ui.caption)
            .fontColor(this.fontSecondary)
        } else if (this.importResult.hexId.length > 0) {
          Text(this.pdfStatus(false))
            .fontSize(this.ui.caption)
            .fontColor(this.fontSuccess)
        } else if (this.isFetchingCfPdf) {
          Text($r('app.string.smart_import_pdf_downloading'))
            .fontSize(this.ui.caption)
            .fontColor(this.brandPrimary)
        } else {
          Text(this.pdfStatus(false))
            .fontSize(this.ui.caption)
            .fontColor(this.fontWarning)
        }
      }
      .width('100%')
      .margin({ bottom: 12 })

    }
    .width('100%')
  }

  @Builder
  PreviewContent() {
    Column() {
      if (this.panelHeight >= 520 && !this.showNewCollectionInput && !this.batchPicking) {
        this.ArticleSummary()
        Divider().color(this.dividerColor)
      }
      if (this.loadingCollections) {
        LoadingProgress().width(32).height(32).color(this.brandPrimary)
      } else if (this.loadFailed) {
        Text($r('app.string.import_load_categories_failed')).fontColor(this.fontError)
        Button($r('app.string.btn_retry')).margin({ top: 12 }).onClick(() => { this.loadCollections() })
      } else {
        if (this.showNewCollectionInput) {
          TextInput({ placeholder: $r('app.string.ph_enter_category_name'), text: this.newCollectionName })
            .fontSize(this.ui.body).fontColor(this.fontPrimary)
            .backgroundColor(this.inputBackground).borderRadius(10)
            .height(40).width('100%')
            .enabled(!this.creating)
            .onChange((value: string) => { this.newCollectionName = value })
        }
        if (this.collections.length === 0 && (!this.rss || this.showNewCollectionInput)) {
          Text($r('app.string.empty_no_category')).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
            .width('100%').margin({ top: 8, bottom: 8 })
        } else if (this.panelHeight >= 360 || !this.showNewCollectionInput) {
          Row() {
            Text(this.showNewCollectionInput ? $r('app.string.import_parent_category') :
              $r('app.string.label_save_to_category'))
              .fontSize(this.ui.title).fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
              .layoutWeight(1)
            if (!this.showNewCollectionInput) {
              Button({ type: ButtonType.Capsule }) {
                Row({ space: 4 }) {
                  SymbolGlyph($r('sys.symbol.plus')).fontSize(13).fontColor([this.fontAccent])
                  Text($r('app.string.import_new_category')).fontSize(this.ui.secondary).fontColor(this.fontAccent)
                }
              }
              .backgroundColor(this.accentBackgroundLight).height(32)
              .padding({ left: 12, right: 12 })
              .enabled(!this.isConfirming)
              .onClick(() => this.beginCreation())
            }
          }
          .height(42).width('100%')
        }
        if (this.collections.length > 0 || (this.rss && !this.showNewCollectionInput)) {
          if (this.collections.length > 0) {
            this.SearchField()
          }
          this.CollectionList()
        }
        this.SelectionPath()
      }
      if (this.hasCategoryError) {
        Text(this.categoryError)
          .fontSize(this.ui.caption).fontColor(this.fontError)
          .width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          .margin({ bottom: 6 })
      }
      this.Actions()
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  SearchField() {
    Row({ space: 6 }) {
      SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(16).fontColor([this.fontSecondary])
      TextInput({ placeholder: $r('app.string.import_search_category'), text: this.searchText })
        .fontSize(this.ui.body).fontColor(this.fontPrimary)
        .padding(0).height(40).layoutWeight(1).backgroundColor(Color.Transparent)
        .onChange((value: string) => this.searchCollections(value))
      if (this.searchText.length > 0) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.xmark_circle_fill')).fontSize(17).fontColor([this.fontSecondary])
        }
        .width(32).height(32).backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.import_clear_search'))
        .onClick(() => this.searchCollections(''))
      }
    }
    .height(40).width('100%').padding({ left: 12, right: 4 })
    .borderRadius(10).backgroundColor(this.inputBackground)
    .enabled(!this.creating && !this.isConfirming)
    .margin({ bottom: 6 })
  }

  @Builder
  CollectionList() {
    List({ scroller: this.listScroller, initialIndex: this.initialIndex() }) {
      if (this.searchText.trim().length === 0) {
        if (this.showNewCollectionInput || this.rss) {
          ListItem() {
            Row({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.folder')).fontSize(17).fontColor([this.fontAccent])
              Text(this.showNewCollectionInput ? $r('app.string.import_root_category') : $r('app.string.nav_unfiled'))
                .fontSize(this.ui.body).fontColor(this.fontPrimary).layoutWeight(1)
              if (this.activeId() === 0) {
                SymbolGlyph($r('sys.symbol.checkmark')).fontSize(15).fontColor([this.fontAccent])
              }
            }
            .padding({ left: 12, right: 12 }).width('100%').height(44).borderRadius(8)
            .backgroundColor(this.activeId() === 0 ? this.rowSelected : Color.Transparent)
            .accessibilitySelected(this.activeId() === 0)
            .onClick(() => this.chooseCollection(0))
          }
        }
        if (!this.showNewCollectionInput && this.recentRows.length > 0) {
          ListItem() {
            Column({ space: 6 }) {
              Text($r('app.string.import_recent_categories')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
              Scroll() {
                Row({ space: 6 }) {
                  ForEach(this.recentRows, (row: ImportCollectionRow) => {
                    Button({ type: ButtonType.Capsule }) {
                      Row({ space: 5 }) {
                        SymbolGlyph($r('sys.symbol.clock')).fontSize(13).fontColor([this.fontAccent])
                        Text(this.recentLabel(row)).maxLines(1).fontSize(this.ui.secondary).fontColor(this.fontPrimary)
                          .constraintSize({ maxWidth: 144 }).textOverflow({ overflow: TextOverflow.Ellipsis })
                      }
                    }
                    .height(32).padding({ left: 10, right: 10 })
                    .backgroundColor(this.selectedCollectionId === row.id ? this.rowSelected : this.inputBackground)
                    .bindTips(row.path).accessibilityText(row.path)
                    .onClick(() => {
                      this.chooseCollection(row.id)
                      this.locateSelection()
                    })
                  }, (row: ImportCollectionRow) => row.id + ':' + row.path)
                }
              }
              .width('100%').align(Alignment.Start).scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
              Text($r('app.string.import_all_categories')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
            }
            .width('100%').alignItems(HorizontalAlign.Start).padding({ top: 6, left: 8, bottom: 4 })
          }
        }
      }
      if (this.visibleRows.length === 0 && this.searchText.trim().length > 0) {
        ListItem() {
          Text($r('app.string.empty_no_search_results')).fontSize(this.ui.body).fontColor(this.fontSecondary)
            .textAlign(TextAlign.Center).width('100%').padding(16)
        }
      }
      ForEach(this.visibleRows, (row: ImportCollectionRow) => {
        ListItem() {
          this.CollectionItem(row)
        }
      }, (row: ImportCollectionRow) => this.rowKey(row))
    }
    .layoutWeight(1).width('100%').constraintSize({ maxHeight: 320 })
    .backgroundColor(this.componentBackground).borderRadius(12)
    .border({ width: 1, color: this.dividerColor }).padding(4)
    .scrollBar(BarState.Auto)
    .enabled(!this.isConfirming && !this.creating)
  }

  @Builder
  CollectionItem(row: ImportCollectionRow) {
    Row() {
      if (this.searchText.trim().length === 0 && row.hasChildren) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph(this.expandedIds.includes(row.id) ? $r('sys.symbol.chevron_down') :
            $r('sys.symbol.chevron_right')).fontSize(13).fontColor([this.fontSecondary])
        }
        .width(36).height(36).backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.tip_expand_collapse'))
        .onClick(() => this.toggleCollection(row.id))
      }
      Row({ space: 8 }) {
        SymbolGlyph($r('sys.symbol.folder')).fontSize(17)
          .fontColor([this.activeId() === row.id ? this.fontAccent : this.fontSecondary])
        Column({ space: 2 }) {
          Text(row.name).fontSize(this.ui.body).maxLines(1).fontColor(this.fontPrimary)
            .fontWeight(this.activeId() === row.id ? FontWeight.Medium : FontWeight.Regular)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.searchText.trim().length > 0 && row.depth > 0) {
            Text(row.path).fontSize(this.ui.caption).fontColor(this.fontSecondary)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start).layoutWeight(1)
        if (this.activeId() === row.id) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(15).fontColor([this.fontAccent])
        }
      }
      .layoutWeight(1)
      .padding({ left: this.searchText.trim().length > 0 ? 10 : row.hasChildren ? 0 : 36,
        top: 6, bottom: 6, right: 12 })
      .constraintSize({ minHeight: 44 })
      .bindTips(row.path).accessibilityText(row.path).accessibilitySelected(this.activeId() === row.id)
      .onClick(() => this.chooseCollection(row.id))
    }
    .width('100%').borderRadius(8)
    .padding({ left: this.searchText.trim().length > 0 ? 0 : Math.min(row.depth, 5) * 20 })
    .backgroundColor(this.activeId() === row.id ? this.rowSelected : Color.Transparent)
  }

  @Builder
  SelectionPath() {
    Row({ space: 8 }) {
      Text(this.showNewCollectionInput ? $r('app.string.import_parent_category') :
        $r('app.string.import_selected_category')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
      Scroll() {
        Text(this.activeId() > 0 ? this.collectionIndex.get(this.activeId())?.path ?? '' :
          this.showNewCollectionInput ? $r('app.string.import_root_category') :
          this.rss ? $r('app.string.nav_unfiled') : $r('app.string.import_no_category_selected'))
          .fontSize(this.ui.secondary).fontColor(this.activeId() > 0 ? this.fontAccent : this.fontSecondary)
          .maxLines(1)
      }
      .layoutWeight(1).align(Alignment.Start).scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      if (this.activeId() > 0) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.folder')).fontSize(16).fontColor([this.fontAccent])
        }
        .height(32).width(32).backgroundColor(Color.Transparent)
        .bindTips($r('app.string.import_locate_category'))
        .accessibilityText($r('app.string.import_locate_category'))
        .onClick(() => this.locateSelection())
      }
    }
    .height(42).width('100%').enabled(!this.creating && !this.isConfirming)
  }

  @Builder
  Actions() {
    Row({ space: 12 }) {
      Button(this.rss && this.importResult.articleId > 0 && !this.showNewCollectionInput ? $r('app.string.btn_close') :
        this.rss || (this.showNewCollectionInput && this.collections.length > 0) ? $r('app.string.btn_cancel') :
        this.batchPicking ? (this.zh ? '返回检查' : 'Back') : this.importResult.status === 'duplicate' ?
          $r('app.string.btn_close') : (this.zh ? '暂不分类' : 'Skip filing'))
        .fontSize(this.ui.body).backgroundColor(this.buttonSecondaryBg).fontColor(this.fontPrimary)
        .layoutWeight(1).height(42)
        .onClick(() => {
          if (this.showNewCollectionInput && (this.rss || this.collections.length > 0)) this.cancelCreation()
          else this.backFromPicker()
        })
      Button(this.creating || this.isConfirming ? $r('app.string.msg_saving') :
        this.showNewCollectionInput ? $r('app.string.btn_create_and_select') :
        this.rss ? (this.importResult.articleId <= 0 ? (this.zh ? '确认入库' : 'Add to library') :
          (this.zh ? '重试保存' : 'Retry saving')) :
        this.batchPicking ? (this.zh ? '使用此分类' : 'Select') : $r('app.string.label_save_to_category'))
        .fontSize(this.ui.body).backgroundColor(this.brandPrimary).fontColor(this.fontOnBrand)
        .layoutWeight(1.4).height(42)
        .enabled(!this.loadFailed && !this.loadingCollections &&
          (this.showNewCollectionInput ? this.newCollectionName.trim().length > 0 :
            this.selectedCollectionId > 0 || (!!this.rss && this.selectedCollectionId === 0)))
        .onClick(() => {
          if (this.showNewCollectionInput) this.createAndSelectCollection()
          else if (this.batchPicking) this.batchPicking = false
          else this.confirmImport()
        })
    }
    .enabled(!this.creating && !this.isConfirming)
    .width('100%')
  }

  private async readBibtexFile(uri: string, request: number): Promise<string> {
    const limit: number = 4 * 1024 * 1024
    let file: fs.File | undefined = undefined
    try {
      file = await fs.open(uri, fs.OpenMode.READ_ONLY)
      const size: number = (await fs.stat(file.fd)).size
      if (size > limit) throw new Error('bibtex-size')
      const buffer: ArrayBuffer = new ArrayBuffer(64 * 1024)
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { fatal: true })
      const chunks: string[] = []
      let total: number = 0
      while (request === this.fileRequest) {
        const count: number = await fs.read(file.fd, buffer)
        if (count === 0) break
        if (count < 0 || count > buffer.byteLength) throw new Error('bibtex-read')
        total += count
        if (total > limit) throw new Error('bibtex-size')
        chunks.push(decoder.decodeToString(new Uint8Array(buffer, 0, count), { stream: true }))
      }
      if (request !== this.fileRequest) return ''
      if (size > 0 && total !== size) throw new Error('bibtex-read')
      chunks.push(decoder.decodeToString(new Uint8Array(0), { stream: false }))
      this.batchSize = total
      return chunks.join('')
    } catch (error) {
      // Picker/provider errors may contain a private file path.
      throw new Error((error as Error).message === 'bibtex-size' ? 'bibtex-size' : 'bibtex-read')
    } finally {
      if (file) {
        try {
          await fs.close(file)
        } catch (_closeError) {
          hilog.warn(DOMAIN, TAG, 'Failed to close the selected BibTeX file')
        }
      }
    }
  }

  private async chooseBibtexFile(): Promise<void> {
    const request: number = ++this.fileRequest
    this.fromFile = true
    this.batchName = ''
    this.importState = 'loading'
    this.stageText = $r('app.string.smart_import_parsing_bibtex')
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions()
      options.maxSelectNumber = 1
      options.fileSuffixFilters = ['BibTeX (*.bib)|.bib']
      const uris: string[] = await new picker.DocumentViewPicker(context).select(options)
      if (request !== this.fileRequest) return
      if (!uris.length) {
        if (this.bibtexCollectionId === -1) {
          this.fromFile = false
          this.importState = 'idle'
        } else this.controller.close()
        return
      }
      try {
        this.batchName = decodeURIComponent(uris[0].split('/').pop() ?? '')
      } catch (_) {
        this.batchName = 'BibTeX'
      }
      const input: string = await this.readBibtexFile(uris[0], request)
      if (request === this.fileRequest) await this.startBibtexImport(input)
    } catch (e) {
      if (request !== this.fileRequest) return
      this.importState = 'error'
      this.errorMessage = (e as Error).message === 'bibtex-size' ?
        $r('app.string.import_bibtex_too_large') : $r('app.string.import_bibtex_file_failed')
    }
  }

  private startImport(): void {
    const site = this.website
    if (site?.retryPage && this.importState === 'error') {
      // Reusing the settled download promise would replay the same error.
      if (site.publishing || site.attaching) {
        this.errorMessage = $r('app.string.msg_pdf_upload_busy')
      } else if (site.retryPage(this.importResult.articleId)) this.closeImport()
      else this.websiteFailure(true)
      return
    }
    if (site?.prepare && this.importScope && this.importState === 'loading') return
    this.cancelPending()
    this.detachedOnly = false
    this.slowWebsite = false
    this.websiteExpired = false
    if (site?.prepare) {
      if (!site.live()) {
        this.websiteFailure(true)
        return
      }
      if (!site.ready) {
        this.awaitWebsite(site)
        return
      }
      this.importDoi = site.url
      this.sourceArticleId = site.sourceId
    }
    const input: string = this.importDoi.trim()
    if (input.length === 0) {
      this.importState = 'error'
      this.errorMessage = $r('app.string.smart_import_cannot_identify')
      return
    }

    // Detect BibTeX input — starts with @type{ (e.g. @article{, @book{, etc.)
    if (BibtexParser.looksLikeBibtex(input)) {
      this.startBibtexImport(this.importDoi)
      return
    }

    this.importState = 'loading'
    this.stageText = $r('app.string.msg_identifying')

    const doi: string = SmartImportService.extractDoiFromUrl(input)
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext

    const origin: BrowserImportRequest | null = this.website
    const samePage: boolean = origin !== null && origin.url === input
    let metadata: string = ''
    if (origin === null) {
      // Legacy standalone WebViewPage. No unrelated pasted DOI or URL may
      // consume metadata left behind by a different document.
      const raw: string = AppStorage.get<string>('smartImportBrowserMetadata') ?? ''
      AppStorage.setOrCreate<string>('smartImportBrowserMetadata', '')
      if (raw && SmartImportService.parseSimpleJson(raw)['sourceUrl'] === input) metadata = raw
    } else if (samePage) {
      metadata = origin.metadata
    }
    const sourceId: number = origin === null || samePage ? this.sourceArticleId : 0
    const expectedDoi: string | undefined = samePage ? origin?.expectedDoi : undefined
    const shared = samePage && origin !== null && origin.pending !== null
    this.detachedOnly = shared
    const scope: ImportScope = {
      cancelled: false, committed: shared,
      onCommit: (): void => { this.detachedOnly = true }
    }
    this.importScope = scope
    if (origin && samePage && (origin.prepare || shared)) this.watchWebsite(origin, scope)
    const importPromise: Promise<SmartImportResult> = samePage && origin !== null && origin.pending !== null ?
      origin.pending : (doi.length > 0 && !metadata && !SmartImportService.isPublisherPage(input) ?
        SmartImportService.smartImportByDoi(doi, context, sourceId, expectedDoi, scope) :
        SmartImportService.smartImport(input, context, sourceId, metadata, false, null, expectedDoi, scope))

    importPromise.then((result: SmartImportResult) => {
      scope.clearDeadline?.()
      if (!shared && scope.committed && origin?.prepare) origin.publishing = false
      if (scope !== this.importScope) {
        if (scope.committed && !shared && result.articleId > 0) this.onImported(result.articleId, result.hexId, false)
        return
      }
      if (scope.current && !scope.current() && !scope.committed) {
        this.websiteFailure(true)
        return
      }
      // If publication finished before this dialog was mounted, replay the
      // receipt for this request only. A global last event could be stale.
      if (samePage && origin !== null && origin.pageDownload && /^[0-9a-fA-F]{8}$/.test(origin.savedHexId) &&
        (result.status === 'imported_no_pdf' || result.publicationFailed) && origin.pending === importPromise) {
        result = this.withPublishedPdf(result, origin.savedHexId)
        this.errorMessage = ''
      }
      this.importResult = result
      if (samePage && origin !== null && !origin.pageDownload &&
        (result.status !== 'error' || origin.sourceId <= 0 || origin.expectedDoi === undefined)) {
        origin.expectedDoi = result.article?.doi
      }
      if (samePage && origin !== null && !origin.pdfUrl) {
        if (metadata) origin.pdfUrl = SmartImportService.parseSimpleJson(metadata)['pdfUrl'] ?? ''
        if (!origin.pdfUrl) origin.pdfUrl = result.fallbackPdfUrl
      }
      // Metadata or a PDF may already be committed even if the user skips category assignment.
      if (sourceId <= 0 && result.articleId > 0 && (result.status === 'duplicate' ||
        result.status === 'imported_with_pdf')) this.localDataVersion++
      if (result.status === 'duplicate') {
        this.previewArticle = result.article
        if (sourceId > 0) {
          // Library context: duplicate means PDF was attached to existing article
          // Show simple confirmation and close
          this.importState = 'done'
          this.onImported(result.articleId, result.hexId)
        } else {
          this.importState = 'preview'
          this.categoryError = $r('app.string.smart_import_already_exists_desc')
          this.hasCategoryError = true
        }
      } else if (result.status === 'imported_with_pdf' || result.status === 'imported_no_pdf') {
        this.previewArticle = result.article
        const canFetch = samePage && result.pdfError !== 'size' && result.pdfError !== 'write'
        if (sourceId > 0) {
          this.importState = 'done'
          this.onImported(result.articleId, result.hexId, canFetch && result.status === 'imported_no_pdf')
        } else {
          if (result.status === 'imported_no_pdf') {
            // Start fallback only once, never again on category confirmation.
            this.onImported(result.articleId, result.hexId, canFetch)
          }
          this.importState = 'preview'
        }
        AppStorage.setOrCreate<string>('smartImportFromWebsite', '')
      } else {
        this.importState = 'error'
        // Recovery can commit a row while still requiring a warning. Refresh
        // the list without launching another WebView fallback.
        if (result.articleId > 0) this.onImported(result.articleId, '', false)
        if (result.pdfError && result.articleId <= 0) {
          this.errorMessage = this.pdfStatus(true)
        } else if (result.errorMessage.length > 0) {
          this.errorMessage = result.errorMessage
        } else {
          this.errorMessage = $r('app.string.smart_import_fetch_info_failed')
        }
      }
    }).catch((e: Error) => {
      scope.clearDeadline?.()
      if (!shared && scope.committed && origin?.prepare) origin.publishing = false
      if (scope !== this.importScope) return
      if (e.message === 'Website import timeout') {
        this.websiteFailure(false)
        return
      }
      if (e.message === 'Website import expired' || (scope.current && !scope.current() && !scope.committed)) {
        this.websiteFailure(true)
        return
      }
      this.importState = 'error'
      if (e.message.length > 0) {
        this.errorMessage = e.message
      } else {
        this.errorMessage = $r('app.string.smart_import_network_failed')
      }
    })

  }

  private websiteFailure(stale: boolean, pdfTimeout: boolean = false): void {
    const site = this.website
    if (site?.pageUnavailable && !site.pageChanged) {
      site.ready = false
      this.websiteExpired = false
      this.importState = 'error'
      this.errorMessage = this.zh ? '暂时无法确认当前网页，请等文献页面加载完成后重试。' :
        'The current page could not be verified. Wait for the article to load and retry.'
      return
    }
    this.websiteExpired = stale
    this.importState = 'error'
    if (!stale && (pdfTimeout || this.importScope?.pdfTimedOut)) {
      this.errorMessage = this.zh ? 'PDF 下载超时，已连续 90 秒未收到新数据。请检查网络后重试。' :
        'PDF download timed out. No data arrived for 90 seconds. Check your connection and retry.'
      return
    }
    this.errorMessage = stale ? (this.zh ? '网页已切换，请从当前页面重新导入。' :
      'The page changed. Import again from the current page.') :
      (this.zh ? '等待网页或文献服务响应超时，请重试。' : 'The page or metadata service timed out. Please retry.')
  }

  private pdfSizeText(value: number): string {
    return value >= 1048576 ? (value / 1048576).toFixed(1) + ' MB' : Math.ceil(value / 1024) + ' KB'
  }

  private pdfStatus(detail: boolean): ResourceStr {
    const result = this.importResult
    if (result.hexId) {
      if (result.pdfSize > 0) return (this.zh ? '已保存 PDF · ' : 'PDF saved · ') + this.pdfSizeText(result.pdfSize)
      return detail ? $r('app.string.smart_import_pdf_acquired_desc') : $r('app.string.smart_import_pdf_acquired')
    }
    if (result.pdfError === 'size') return this.zh ? 'PDF 超过 256 MB 下载上限，请下载后从本地添加。' :
      'PDF exceeds the 256 MB limit. Download it separately and attach the local file.'
    if (result.pdfError === 'write') return this.zh ? 'PDF 写入失败，请检查存储空间和目录权限。' :
      'Could not write the PDF. Check free space and folder permissions.'
    if (result.pdfError === 'timeout') return this.zh ? 'PDF 下载超时，请检查网络后重试。' :
      'The PDF download timed out. Check your connection and retry.'
    if (result.pdfError === 'format') return this.zh ? '网站没有返回有效的 PDF，请检查原文访问权限。' :
      'The site did not return a valid PDF. Check access to the full text.'
    if (result.pdfError === 'incomplete') return this.zh ? 'PDF 文件不完整，请重新下载。' :
      'The PDF is incomplete. Please download it again.'
    return detail ? $r('app.string.smart_import_no_pdf_desc') : $r('app.string.smart_import_no_pdf')
  }

  private showWebsiteStage(stage: string): void {
    if (stage === 'page') this.stageText = this.zh ? '正在读取当前网页…' : 'Reading this page…'
    else if (stage === 'links') this.stageText = this.zh ? '正在查找 PDF 链接…' : 'Looking for PDF links…'
    else if (stage === 'citation') this.stageText = this.zh ? '正在读取知网引文…' : 'Reading the CNKI citation…'
    else if (stage === 'ieee') this.stageText = this.zh ? '正在查询 IEEE 文献信息…' : 'Looking up IEEE publication details…'
    else if (stage === 'waiting') {
      const percent = this.website?.downloadPercent ?? -1
      const bytes = this.website?.downloadBytes ?? 0
      this.stageText = (this.zh ? '正在等待浏览器完成 PDF 下载' : 'Waiting for the browser download') +
        (percent >= 0 ? ' · ' + percent.toString() + '%' : bytes > 0 ?
          (this.zh ? '\n已接收 ' : '\nReceived ') + this.pdfSizeText(bytes) : '…')
    }
    else if (stage === 'syncing') this.stageText = this.zh ? '正在同步本篇文献的本地目录…' : 'Updating local files for this paper…'
    else if (stage === 'matching') this.stageText = this.zh ? '正在检查文库中的已有文献…' : 'Checking the library…'
    else if (stage === 'pdf') {
      const bytes = this.importScope?.pdfBytes ?? 0
      const total = this.importScope?.pdfTotal ?? 0
      const known = total >= bytes && total > 0
      const received = this.pdfSizeText(bytes) + (known ? ' / ' + this.pdfSizeText(total) :
        (this.zh ? ' · 总大小未知' : ' · Total size unknown'))
      const label = this.importScope?.pdfHeader === true ? (this.zh ? '正在下载 PDF' : 'Downloading PDF') :
        (this.zh ? '正在识别文件格式' : 'Checking the file format')
      this.stageText = bytes > 0 ? label + (this.zh ? '\n已接收 ' : '\nReceived ') + received :
        (this.zh ? '正在请求 PDF…' : 'Requesting the PDF…')
    }
    else if (stage === 'validating') this.stageText = this.zh ? '正在校验文件大小和 PDF 完整性…' :
      'Checking the file size and PDF integrity…'
    else if (stage === 'alternate') this.stageText = this.zh ? 'PDF 链接响应慢，正在尝试其他来源…' :
      'The PDF link is slow. Trying other sources…'
    else if (stage === 'saving') this.stageText = this.zh ? '正在保存到文库…' : 'Saving to the library…'
    else this.stageText = this.zh ? '正在查询文献信息…' : 'Looking up publication details…'
  }

  private awaitWebsite(site: BrowserImportRequest): void {
    this.importState = 'loading'
    const scope: ImportScope = {
      cancelled: false, committed: false, onCommit: (): void => {},
      stop: (): void => {
        site.attempt++
        site.preparation = null
        site.showStage = undefined
      }
    }
    this.importScope = scope
    const ready = site.beginPreparation()
    this.showWebsiteStage(site.stage)
    site.showStage = (stage: string): void => {
      if (this.importScope === scope) this.showWebsiteStage(stage)
    }
    ready.then((ok: boolean): void => {
      if (scope !== this.importScope) return
      site.showStage = undefined
      this.importScope = null
      const current = site.live()
      if (!ok || !current) this.websiteFailure(!current)
      else this.startImport()
    })
  }

  private watchWebsite(site: BrowserImportRequest, scope: ImportScope): void {
    let timer: number = -1
    const shared: boolean = scope.committed
    const clear = (): void => {
      if (timer !== -1) clearTimeout(timer)
      timer = -1
    }
    scope.clearDeadline = (): void => {
      clear()
      if (shared && site.showStage === scope.stage) site.showStage = undefined
    }
    if (!shared) scope.current = (): boolean => this.importScope === scope && site.live()
    scope.onCommit = (): void => {
      scope.clearDeadline?.()
      site.publishing = true
      site.committed = true
      this.detachedOnly = true
      scope.stage?.('saving')
    }
    scope.stage = (stage: string): void => {
      if (scope !== this.importScope) return
      clear()
      this.slowWebsite = false
      this.showWebsiteStage(stage)
      if (scope.committed) {
        // Once writing starts we can detach, but only the real writer may
        // finish the operation. Never expose a competing retry on timeout.
        timer = setTimeout((): void => {
          if (scope === this.importScope) this.slowWebsite = true
        }, 30000)
        return
      }
      timer = setTimeout((): void => {
        if (scope !== this.importScope || scope.committed) return
        this.cancelPending()
        this.websiteFailure(!site.live(), stage === 'pdf')
      }, stage === 'pdf' || stage === 'alternate' ? 90000 : 25000)
    }
    if (shared) site.showStage = scope.stage
    scope.stage(shared ? site.stage : 'metadata')
  }

  private cancelPending(): void {
    const scope = this.importScope
    this.importScope = null
    scope?.clearDeadline?.()
    if (!scope || scope.committed) return
    scope.cancelled = true
    try {
      scope.stop?.()
    } catch (_) {
      // The active transport may already have completed. The generation
      // check still prevents a cancelled import from mutating the library.
    }
  }

  private closeImport(): void {
    if (this.website?.prepare) this.website.closed = true
    if (this.rss) this.rss.closed = true
    this.fileRequest++
    this.cancelPending()
    this.controller.close()
  }

  /**
   * Stage file or pasted BibTeX text for category confirmation.
   */
  private async startBibtexImport(input: string, corrected: number = 0, keepUntitled: boolean = false): Promise<void> {
    const request = ++this.fileRequest
    this.batchSource = input
    this.importState = 'loading'
    this.stageText = $r('app.string.smart_import_parsing_bibtex')

    try {
      const rows = BibtexParser.inspect(input)
      if (rows.length === 0) {
        this.importState = 'error'
        this.errorMessage = $r('app.string.smart_import_no_valid_bibtex')
        return
      }
      const seen = new Map<string, number>()
      let checkFailed = false
      for (let j = 0; j < rows.length; j++) {
        if (request !== this.fileRequest) return
        if (j > 0 && j % 50 === 0) {
          this.stageText = (this.zh ? '检查重复文献 ' : 'Checking duplicates ') + j + ' / ' + rows.length
          await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 0) })
          if (request !== this.fileRequest) return
        }
        const row = rows[j]
        if (row.issue) continue
        const item = row.article
        if (!item.title.trim()) {
          // Author-only records remain importable on explicit request. Never
          // carry approval across batches, edited rows or changed macro values.
          const prior = corrected > 0 ? this.batchRecords?.[j] : undefined
          row.allowUntitled = !!prior && !!item.author.trim() &&
            (row.ordinal === corrected ? keepUntitled && prior.issue === 'title' : prior.allowUntitled) &&
            JSON.stringify(prior.article) === JSON.stringify(item)
          if (!row.allowUntitled) {
            row.issue = 'title'
            continue
          }
        }
        const doi = item.doi ? DBHelper.importDoi(item.doi) : ''
        const weak = row.weakKey()
        const url = item.link.trim()
        const key = doi ? 'doi:' + doi : weak + ':' + url
        row.duplicateOf = seen.get(key) ?? 0
        if (!row.duplicateOf && !doi) row.duplicateOf = seen.get(url ? weak + ':' : weak) ?? 0
        if (row.duplicateOf > 0) {
          row.matched = rows[row.duplicateOf - 1].article
          continue
        }
        try {
          // Match the transactional save's rules. A weak title match may not
          // collapse two distinct DOI records. Recheck inside saveBibtexItem.
          if (doi) {
            row.matched = await DBHelper.queryLiteratureItemByDoi(item.doi) ?? null
            row.existing = row.matched?.id ?? 0
          } else {
            row.existing = await DBHelper.findLiteratureItemIdByIdentity(item, true, true)
            if (row.existing > 0) {
              row.matched = await DBHelper.queryActiveLiteratureItemById(row.existing)
              if (!row.matched) row.issue = 'changed'
            }
          }
        } catch (error) {
          // A known ambiguous identity would abort publication of the entire
          // batch. Other lookup failures may be temporary, so recheck at save.
          const identity = item.title || item.link
          const message = (error as Error).message ?? ''
          if (identity && message.includes(identity) && message === ServiceMsg.format('lt_ambiguous_item', [identity])) {
            row.issue = 'ambiguous'
          } else {
            checkFailed = true
          }
        }
        if (!row.issue) {
          seen.set(key, row.ordinal)
          if (!seen.has(weak)) seen.set(weak, row.ordinal)
          if (!seen.has(weak + ':' + url)) seen.set(weak + ':' + url, row.ordinal)
        }
      }
      if (request !== this.fileRequest) return
      this.batchCheckFailed = checkFailed
      for (const row of rows) {
        if (!corrected || row.ordinal === corrected || row.duplicateOf === corrected) continue
        const prior = this.batchRecords[row.ordinal - 1]
        if (prior && row.sameReview(prior)) {
          row.decision = prior.decision || (this.includeExisting && prior.existing ? 'link' : '')
        }
      }
      this.includeExisting = false
      this.batchRecords = rows
      this.pendingBibtexItems = this.queuedBibtex(rows, false)
      // Build complete object before assigning so @State detects the reference change
      const result: SmartImportResult = new SmartImportResult()
      result.status = 'pending_bibtex'
      result.article = this.pendingBibtexItems[0] ?? rows[0].article
      this.importResult = result
      this.previewArticle = result.article
      this.importState = 'preview'
    } catch (e) {
      if (request !== this.fileRequest) return
      this.importState = 'error'
      this.errorMessage = $r('app.string.smart_import_bibtex_parse_failed')
      hilog.error(DOMAIN, TAG, `BibTeX parse failed: ${(e as Error).message}`)
    }
  }

  private queuedBibtex(rows: BibtexReview[], include: boolean): LiteratureItem[] {
    const queue = rows.filter((row: BibtexReview) => row.choice(include) !== 'skip')
    this.pendingRows = queue
    this.pendingMatches = queue.map((row: BibtexReview) => Math.max(0, row.existing))
    return queue.map((row: BibtexReview) => row.article)
  }

  private async confirmPendingBibtex(changes: ImportConfirmationChanges): Promise<number> {
    let first: number = 0
    this.batchProgress = 0
    changes.created = 0
    changes.linkedExisting = 0
    const inserted = new Map<number, LiteratureItem>()
    const retained = new Set<number>()
    for (const row of this.pendingRows ?? []) {
      if (row.duplicateOf && row.decision === 'keep') retained.add(row.duplicateOf)
    }
    for (let i: number = 0; i < this.pendingBibtexItems.length; i++) {
      const item: LiteratureItem = this.pendingBibtexItems[i].clone()
      if (item.dateAdded <= 0) item.dateAdded = Date.now()
      if (item.dateModified <= 0) item.dateModified = Date.now()
      const row = this.pendingRows?.[i]
      const peer = row?.duplicateOf ? inserted.get(row.duplicateOf) ??
        this.batchRecords[row.duplicateOf - 1].matched : row?.matched
      const saved: BibtexSaveResult = await DBHelper.saveBibtexItem(item, changes.collectionId,
        peer?.id ?? this.pendingMatches?.[i], row?.decision === 'keep', peer)
      if (saved.created) {
        item.id = saved.id
        saved.createdItem = item
        if (row) {
          inserted.set(row.ordinal, item)
          if (row.duplicateOf && !inserted.has(row.duplicateOf)) inserted.set(row.duplicateOf, item)
        }
        changes.created++
      } else if (saved.linked) {
        changes.linkedExisting++
      }
      if (saved.linked) changes.links.push(saved)
      // Linking can advance the membership clock. Use the committed row
      // for a later, explicitly retained file sibling in this same batch.
      if (row && saved.linked && !saved.created && retained.has(row.ordinal)) {
        const current = await DBHelper.queryActiveLiteratureItemById(saved.id)
        if (!current) throw new Error('bibtex-match-changed')
        inserted.set(row.ordinal, current)
      }
      this.batchProgress = i + 1
      if (first === 0) first = saved.id
    }
    return first
  }

  private async rollbackConfirmationChanges(changes: ImportConfirmationChanges): Promise<void> {
    for (let i: number = changes.links.length - 1; i >= 0; i--) {
      const link: BibtexSaveResult = changes.links[i]
      try {
        if (!link.linked) continue
        if (link.createdItem &&
          await DBHelper.rollbackBibtexInsert(link.createdItem, changes.collectionId, link)) continue
        await DBHelper.removeArticleFromCollection(link.id, changes.collectionId, true, link)
      } catch (e) {
        hilog.error(DOMAIN, TAG,
          `Import rollback failed for ${link.id}: ${(e as Error).message}`)
      }
    }
  }

  private async loadCollections(): Promise<void> {
    const preferredId: number = this.rss ? 0 : this.bibtexCollectionId >= 0 ? this.bibtexCollectionId :
      AppStorage.get<number>('smartImportCollectionId') ?? 0
    this.loadingCollections = true
    this.loadFailed = false
    try {
      this.collections = await DBHelper.queryAllCollections()
      this.collectionIndex = new ImportCollectionIndex(this.collections)
      const recent: number[] = PreferencesUtil.getRecentImportCollections()
      this.recentRows = this.collectionIndex.recent(recent)
      this.selectedCollectionId = this.collectionIndex.preferred(preferredId, recent)
      this.showNewCollectionInput = this.collections.length === 0 && !this.rss
      this.expandedIds = this.collectionIndex.reveal([], this.selectedCollectionId)
      this.refreshRows()
    } catch (_error) {
      this.loadFailed = true
    } finally {
      this.loadingCollections = false
    }
  }

  private activeId(): number {
    return this.showNewCollectionInput ? this.parentId : this.selectedCollectionId
  }

  private refreshRows(): void {
    this.visibleRows = this.collectionIndex.visible(this.expandedIds, this.searchText)
  }

  private recentLabel(row: ImportCollectionRow): string {
    const ambiguous: boolean = this.recentRows.some((other: ImportCollectionRow) =>
      row.id !== other.id && row.name === other.name)
    return ambiguous ? row.path : row.name
  }

  private rowKey(row: ImportCollectionRow): string {
    return JSON.stringify([row.id, row.path, row.hasChildren, this.activeId() === row.id,
      this.expandedIds.includes(row.id), this.searchText.trim().length > 0])
  }

  private selectionIndex(): number {
    const active: number = this.activeId()
    if (active === 0) return 0
    const index: number = this.visibleRows.findIndex((row: ImportCollectionRow) => row.id === active)
    if (index < 0 || this.searchText.trim().length > 0) return Math.max(0, index)
    const headers: number = this.showNewCollectionInput ? 1 :
      (this.rss ? 1 : 0) + (this.recentRows.length > 0 ? 1 : 0)
    return index + headers
  }

  private initialIndex(): number {
    return Math.max(0, this.selectionIndex() - 2)
  }

  // Wait for ArkUI to lay out the new rows. Discard stale callbacks on rapid typing or dismissal.
  private scrollAfterLayout(offset?: number): void {
    const generation: number = ++this.scrollGeneration
    // Creating the first collection hides the Unfiled list and its scroller.
    if (this.showNewCollectionInput && this.collections.length === 0) return
    this.getUIContext().postFrameCallback(new CollectionScrollFrame(() => {
      if (generation !== this.scrollGeneration || this.importState !== 'preview') return
      if (offset !== undefined) {
        this.listScroller.scrollTo({ xOffset: 0, yOffset: Math.max(0, offset) })
      } else {
        this.listScroller.scrollToIndex(this.selectionIndex(), false, ScrollAlign.CENTER)
      }
    }))
  }

  private searchCollections(value: string): void {
    const searching: boolean = this.searchText.trim().length > 0
    if (!searching && value.trim().length > 0) {
      this.searchOffset = this.listScroller.currentOffset().yOffset
      this.searchSelection = this.activeId()
    }
    this.searchText = value
    if (searching && value.trim().length === 0 && this.searchSelection !== this.activeId()) {
      this.locateSelection()
      return
    }
    this.refreshRows()
    if (value.trim().length > 0) this.scrollAfterLayout(0)
    else if (searching) this.scrollAfterLayout(this.searchOffset)
  }

  private locateSelection(): void {
    this.searchText = ''
    this.expandedIds = this.collectionIndex.reveal(this.expandedIds, this.activeId())
    this.refreshRows()
    this.scrollAfterLayout()
  }

  private toggleCollection(id: number): void {
    if (this.expandedIds.includes(id)) {
      this.expandedIds = this.expandedIds.filter((item: number) => item !== id)
    } else {
      this.expandedIds = this.expandedIds.concat(id)
    }
    this.refreshRows()
  }

  private chooseCollection(id: number): void {
    if (this.creating || this.isConfirming) return
    if (this.showNewCollectionInput) {
      this.parentId = id
      this.hasCategoryError = false
      return
    }
    this.selectTarget(id)
  }

  private selectTarget(id: number): void {
    this.selectedCollectionId = id
    this.hasCategoryError = this.importResult.status === 'duplicate'
    this.categoryError = this.hasCategoryError ? $r('app.string.smart_import_already_exists_desc') : ''
  }

  private beginCreation(): void {
    this.previousSearch = this.searchText
    this.previousOffset = this.listScroller.currentOffset().yOffset
    this.previousExpanded = this.expandedIds.slice()
    this.previousSearchOffset = this.searchOffset
    this.previousSearchSelection = this.searchSelection
    this.parentId = this.selectedCollectionId
    this.showNewCollectionInput = true
    this.hasCategoryError = false
    this.locateSelection()
  }

  private cancelCreation(): void {
    this.showNewCollectionInput = false
    this.newCollectionName = ''
    this.searchText = this.previousSearch
    this.searchOffset = this.previousSearchOffset
    this.searchSelection = this.previousSearchSelection
    this.expandedIds = this.previousExpanded
    this.chooseCollection(this.selectedCollectionId)
    this.refreshRows()
    this.scrollAfterLayout(this.previousOffset)
  }

  private async createAndSelectCollection(): Promise<void> {
    if (this.creating || this.isConfirming || !this.showNewCollectionInput) return
    const name: string = this.newCollectionName.trim()
    if (name.length === 0) {
      this.categoryError = $r('app.string.err_category_name_required')
      this.hasCategoryError = true
      return
    }
    this.creating = true
    const category: Collection = new Collection()
    category.name = name
    category.parentId = this.parentId
    try {
      const siblings: Collection[] = await DBHelper.queryCollectionsByParentId(category.parentId)
      for (const sibling of siblings) {
        category.sortOrder = Math.max(category.sortOrder, sibling.sortOrder + 1)
      }
      category.id = await DBHelper.insertCollection(name, category.parentId, category.sortOrder)
      if (category.id <= 0) throw new Error('Invalid category id')
    } catch (_error) {
      this.categoryError = $r('app.string.err_create_category_failed')
      this.hasCategoryError = true
      this.creating = false
      return
    }

    // The insert committed locally. Keep it selected even if structure sync fails.
    this.collections = this.collections.concat(category)
    this.collectionIndex = new ImportCollectionIndex(this.collections)
    this.showNewCollectionInput = false
    this.newCollectionName = ''
    this.selectTarget(category.id)
    this.locateSelection()
    this.localDataVersion++
    let synced: boolean = false
    try {
      const context: common.UIAbilityContext =
        AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
      synced = await StorageService.syncLibraryStructure(context)
    } catch (_error) {
      hilog.warn(DOMAIN, TAG, 'Category sync failed after creation')
    }
    this.creating = false
    if (!synced) {
      this.categoryError = $r('app.string.msg_category_saved_sync_failed')
      this.hasCategoryError = true
    }
  }

  private async confirmImport(): Promise<void> {
    if (this.isConfirming || this.creating || this.showNewCollectionInput || this.loadFailed || this.loadingCollections) return
    if (this.rss?.closed || this.rss?.busy) return
    if (this.selectedCollectionId <= 0 && !(this.rss && this.selectedCollectionId === 0)) {
      if (this.collections.length === 0) {
        this.categoryError = $r('app.string.err_create_category_first')
      } else {
        this.categoryError = $r('app.string.err_select_import_category')
      }
      this.hasCategoryError = true
      return
    }
    this.isConfirming = true
    const changes: ImportConfirmationChanges = new ImportConfirmationChanges()
    changes.collectionId = this.selectedCollectionId
    try {
      if (this.rss) {
        this.rss.busy = true
        this.hasCategoryError = false
        // Network work must not hold the shared category publication queue.
        // Keep a committed receipt so a filing retry never repeats the import.
        if (this.importResult.articleId <= 0) {
          const result = await this.rss.confirm()
          if (result.articleId <= 0) {
            this.categoryError = result.errorMessage || $r('app.string.rss_import_failed')
            this.hasCategoryError = true
            return
          }
          this.importResult = result
          this.previewArticle = result.article
        }
      }
      const task: Promise<void> = ImportConfirmationChanges.tail.then((): Promise<void> =>
        this.publishConfirmation(changes))
      ImportConfirmationChanges.tail = task.catch((): void => {})
      await task
    } catch (e) {
      this.categoryError = (e as Error).message || $r('app.string.err_category_save_failed')
      this.hasCategoryError = true
    } finally {
      if (this.rss) this.rss.busy = false
      this.isConfirming = false
    }
  }

  private async publishConfirmation(changes: ImportConfirmationChanges): Promise<void> {
    const context: common.UIAbilityContext =
      AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    let published: boolean = false
    try {
      let primaryArticleId: number = this.importResult.articleId
      if (this.pendingBibtexItems.length > 0) {
        primaryArticleId = await this.confirmPendingBibtex(changes)
        // Replace entire object so @State detects the change
        const updated: SmartImportResult = new SmartImportResult()
        updated.articleId = primaryArticleId
        updated.createdNewItem = this.importResult.createdNewItem
        updated.status = this.importResult.status
        updated.article = this.importResult.article
        updated.errorMessage = this.importResult.errorMessage
        updated.stage = this.importResult.stage
        updated.hexId = this.importResult.hexId
        this.importResult = updated
      } else {
        // The metadata and PDF already committed before this preview. Other
        // dialogs may now share them. Only the new category link belongs to us.
        if (primaryArticleId > 0 && changes.collectionId > 0) {
          const link: BibtexSaveResult = { id: primaryArticleId, created: false, linked: false }
          changes.links.push(link)
          await DBHelper.addArticleToCollection(primaryArticleId, changes.collectionId, true,
            this.importResult.article.doi, link)
        }
      }
      if (primaryArticleId <= 0) {
        throw new Error('导入结果缺少有效的文献编号')
      }
      const synced: boolean = this.pendingBibtexItems.length === 0 && StorageService.syncImportedItem ?
        await StorageService.syncImportedItem(context, primaryArticleId) : await StorageService.syncLibraryStructure(context)
      if (!synced) {
        await this.rollbackConfirmationChanges(changes)
        this.batchProgress = 0
        this.categoryError = this.rss ?
          (this.zh ? '文献已入库，目录同步失败。请重试保存。' : 'Article saved. Retry syncing the library folder.') :
          $r('app.string.err_category_save_sync_failed')
        this.hasCategoryError = true
        return
      }
      published = true
      try {
        if (changes.collectionId > 0) PreferencesUtil.rememberImportCollection(changes.collectionId)
      } catch (_error) {
        hilog.warn(DOMAIN, TAG, 'Cannot update recent import categories')
      }
      const batch = this.pendingBibtexItems.length > 0
      this.pendingBibtexItems = []
      this.batchAdded = changes.created
      this.batchLinked = changes.linkedExisting
      this.batchComplete = batch
      this.hasCategoryError = false
      this.onImported(primaryArticleId, this.importResult.hexId)
      if (!batch) this.controller.close()
    } catch (e) {
      if (!published) {
        await this.rollbackConfirmationChanges(changes)
        this.batchProgress = 0
      }
      if (!published && (e as Error).message === 'bibtex-match-changed' && this.batchSource) {
        this.batchProgress = 0
        await this.startBibtexImport(this.batchSource)
        this.categoryError = this.zh ? '文献库已变化，已重新检查。请核对重复项后再导入。' :
          'The library changed. Review the updated matches before importing.'
      } else if ((e as Error).message.length > 0) {
        this.categoryError = (e as Error).message
      } else {
        this.categoryError = $r('app.string.err_category_save_failed')
      }
      this.hasCategoryError = true
    } finally {
      for (let i: number = 0; i < changes.links.length; i++) {
        const link: BibtexSaveResult = changes.links[i]
        DBHelper.finishImportLink(link, changes.collectionId)
        if (link.created) DBHelper.finishBibtexInsert(link.id)
      }
    }
  }

  private getDoneStatusText(): ResourceStr {
    if (this.importResult.status === 'duplicate') {
      return $r('app.string.smart_import_existing_has_pdf')
    }
    return this.pdfStatus(true)
  }

  private getDoneStatusColor(): ResourceStr {
    if (this.importResult.status === 'duplicate') {
      return this.fontSecondary
    }
    if (this.importResult.hexId.length > 0) {
      return this.fontSuccess
    }
    return this.fontWarning
  }
}
