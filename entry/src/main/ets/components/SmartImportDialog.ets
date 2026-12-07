import { SmartImportService, SmartImportResult } from '../services/SmartImportService'
import { HttpClient } from '../services/HttpClient'
import { LiteratureItem } from '../model/LiteratureItem'
import { Collection } from '../model/Collection'
import { DBHelper } from '../model/DBHelper'
import { StorageService } from '../services/StorageService'
import { BibtexParser } from '../services/BibtexParser'
import common from '@ohos.app.ability.common'
import hilog from '@ohos.hilog'

const DOMAIN: number = 0xA000
const TAG: string = 'SmartImportDialog'

class BibtexConfirmationResult {
  primaryArticleId: number = 0
  createdItemIds: Array<number> = []
  linkedExistingIds: Array<number> = []
}

class ImportConfirmationChanges {
  createdItemIds: Array<number> = []
  linkedExistingIds: Array<number> = []
}

@CustomDialog
export struct SmartImportDialog {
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
  @State previewArticle: LiteratureItem = new LiteratureItem()
  @State importResult: SmartImportResult = new SmartImportResult()
  @State errorMessage: ResourceStr = ''
  @State collections: Array<Collection> = []
  @State selectedCollectionId: number = 0
  @State showNewCollectionInput: boolean = false
  @State newCollectionName: string = ''
  @State categoryError: ResourceStr = ''
  @State hasCategoryError: boolean = false
  @State isConfirming: boolean = false
  @State sourceArticleId: number = 0
  /** BibTeX records stay in memory until the user confirms the target category. */
  private pendingBibtexItems: Array<LiteratureItem> = []
  // Monitor WebView PDF download completion — when CF fallback downloads the
  // PDF after smartImportByDoi returned imported_no_pdf, this value updates
  // so the dialog can show "PDF acquired" instead of "No PDF".
  @StorageLink('smartImportPdfHexId') @Watch('onPdfHexIdUpdated') pdfHexId: string = ''
  // Track whether a CF fallback PDF download is in progress
  @StorageLink('isCfPdfFetching') @Watch('onCfPdfFetchingChanged') isFetchingCfPdf: boolean = false
  controller: CustomDialogController = new CustomDialogController({
    builder: SmartImportDialog()
  })
  onImported: (articleId: number, hexId: string) => void = (_articleId: number, _hexId: string): void => {}

  aboutToAppear(): void {
    this.loadCollections()
    const storedDoi: string = AppStorage.get<string>('smartImportDoi') ?? ''
    if (storedDoi.length > 0) {
      this.importDoi = storedDoi
      AppStorage.setOrCreate<string>('smartImportDoi', '')
    }
    // Check if opened from a library article context (auto-confirm PDF attach)
    const storedSourceId: number = AppStorage.get<number>('smartImportSourceArticleId') as number ?? 0
    if (storedSourceId > 0) {
      this.sourceArticleId = storedSourceId
      AppStorage.setOrCreate<number>('smartImportSourceArticleId', 0)
    }
    if (this.importDoi.length > 0) {
      this.startImport()
    }
  }

  /**
   * When WebView PDF download completes (CF fallback), update importResult.hexId
   * so the dialog shows "PDF acquired" instead of "No PDF".
   */
  private onPdfHexIdUpdated(): void {
    if (this.pdfHexId.length > 0 && this.importResult.status === 'imported_no_pdf') {
      hilog.info(DOMAIN, TAG, `onPdfHexIdUpdated: CF fallback PDF downloaded, hexId=${this.pdfHexId}`)
      // Replace entire object so @State detects the change (in-place mutation won't trigger re-render)
      const updated: SmartImportResult = new SmartImportResult()
      updated.articleId = this.importResult.articleId
      updated.createdNewItem = this.importResult.createdNewItem
      updated.status = 'imported_with_pdf'
      updated.article = this.importResult.article
      updated.errorMessage = this.importResult.errorMessage
      updated.stage = this.importResult.stage
      updated.hexId = this.pdfHexId
      this.importResult = updated
      this.isFetchingCfPdf = false
    }
  }

  /**
   * When CF fallback PDF fetch starts/stops, log for debugging.
   */
  private onCfPdfFetchingChanged(): void {
    hilog.info(DOMAIN, TAG, `onCfPdfFetchingChanged: ${this.isFetchingCfPdf}`)
  }

  build() {
    Column() {
      Text($r('app.string.dialog_import_literature_title'))
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .margin({ bottom: 20 })

      if (this.importState === 'idle' || this.importState === 'loading') {
        if (this.importDoi.length > 0) {
          Text(this.importDoi)
            .fontSize(13)
            .fontColor(this.fontSecondary)
            .width('100%')
            .margin({ bottom: 16 })
        }

        if (this.importState === 'loading') {
          Column() {
            LoadingProgress()
              .width(40)
              .height(40)
              .color(this.brandPrimary)
              .margin({ bottom: 12 })
            Text(this.stageText)
              .fontSize(14)
              .fontColor(this.fontSecondary)
              .margin({ bottom: 12 })
            Button($r('app.string.btn_cancel'))
              .fontSize(14)
              .backgroundColor(this.buttonSecondaryBg)
              .fontColor(this.fontSecondary)
              .onClick(() => {
                HttpClient.cancelAll()
                this.importState = 'error'
                this.errorMessage = $r('app.string.smart_import_fetch_info_failed')
              })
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
            .fontSize(16)
            .fontColor(this.getDoneStatusColor())
            .margin({ bottom: 8 })
          Text(this.previewArticle.title)
            .fontSize(14)
            .fontColor(this.fontPrimary)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ bottom: 16 })
          Button($r('app.string.btn_confirm'))
            .fontSize(14)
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
            .fontSize(16)
            .fontColor(this.fontWarning)
            .margin({ bottom: 8 })
          Text(this.previewArticle.title)
            .fontSize(14)
            .fontColor(this.fontPrimary)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .margin({ bottom: 16 })
          Button($r('app.string.btn_close'))
            .fontSize(14)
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
            .fontSize(16)
            .fontColor(this.fontError)
            .margin({ bottom: 8 })
          Text(this.errorMessage)
            .fontSize(13)
            .fontColor(this.fontSecondary)
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ bottom: 16 })
          Row() {
            Button($r('app.string.btn_close'))
              .fontSize(14)
              .backgroundColor(this.buttonSecondaryBg)
              .fontColor(this.fontPrimary)
              .layoutWeight(1)
              .onClick(() => {
                this.controller.close()
              })
            Blank().width(12)
            Button($r('app.string.btn_retry'))
              .fontSize(14)
              .layoutWeight(1)
              .onClick(() => {
                this.startImport()
              })
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
      }
    }
    .width('90%')
    .constraintSize({ minWidth: 300, maxWidth: 400 })
    .padding(24)
    .backgroundColor(this.dialogBackground)
    .borderRadius(16)
  }

  @Builder
  PreviewContent() {
    Column() {
      Text(this.previewArticle.title)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .margin({ bottom: 8 })

      if (this.previewArticle.author.length > 0) {
        Text(this.previewArticle.author)
          .fontSize(13)
          .fontColor(this.fontSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ bottom: 4 })
      }

      Row() {
        if (this.previewArticle.year > 0) {
          Text(this.previewArticle.year.toString())
            .fontSize(12)
            .fontColor(this.fontTertiary)
            .margin({ right: 12 })
        }
        if (this.previewArticle.publication.length > 0) {
          Text(this.previewArticle.publication)
            .fontSize(12)
            .fontColor(this.fontTertiary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
      }
      .width('100%')
      .margin({ bottom: 12 })

      Row() {
        if (this.importResult.hexId.length > 0) {
          Text($r('app.string.smart_import_pdf_acquired'))
            .fontSize(12)
            .fontColor(this.fontSuccess)
        } else if (this.isFetchingCfPdf) {
          Text($r('app.string.smart_import_pdf_downloading'))
            .fontSize(12)
            .fontColor(this.brandPrimary)
        } else {
          Text($r('app.string.smart_import_no_pdf'))
            .fontSize(12)
            .fontColor(this.fontWarning)
        }
      }
      .width('100%')
      .margin({ bottom: 12 })

      Text($r('app.string.label_save_to_category'))
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .width('100%')
        .margin({ bottom: 6 })

      if (this.collections.length > 0) {
        List() {
          ForEach(this.collections, (collection: Collection) => {
            ListItem() {
              Row() {
                Text(this.selectedCollectionId === collection.id ? '●' : '○')
                  .fontSize(14)
                  .fontColor(this.selectedCollectionId === collection.id ? this.brandPrimary : this.fontTertiary)
                  .margin({ right: 8 })
                Text(this.getCollectionLabel(collection))
                  .fontSize(13)
                  .fontColor(this.fontPrimary)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 8, bottom: 8 })
              .backgroundColor(this.selectedCollectionId === collection.id ? this.rowSelected : this.componentBackground)
              .borderRadius(6)
              .onClick(() => {
                this.selectedCollectionId = collection.id
                this.categoryError = ''
                this.hasCategoryError = false
              })
            }
          }, (collection: Collection) => collection.id.toString())
        }
        .width('100%')
        .height(Math.min(112, this.collections.length * 38))
        .divider({ strokeWidth: 1, color: this.dividerColor })
        .border({ width: 1, color: this.dividerColor })
        .borderRadius(8)
        .margin({ bottom: 8 })
      } else if (!this.showNewCollectionInput) {
        Text($r('app.string.empty_no_category'))
          .fontSize(12)
          .fontColor(this.fontWarning)
          .width('100%')
          .margin({ bottom: 8 })
      }

      if (this.showNewCollectionInput) {
        Row() {
          TextInput({ placeholder: $r('app.string.ph_enter_category_name'), text: this.newCollectionName })
            .fontSize(13)
            .height(36)
            .layoutWeight(1)
            .onChange((value: string) => {
              this.newCollectionName = value
            })
           Button($r('app.string.btn_create_and_select'))
            .fontSize(12)
            .height(36)
            .margin({ left: 8 })
            .onClick(() => {
              this.createAndSelectCollection()
            })
        }
        .width('100%')
        .margin({ bottom: 8 })
      } else {
         Button($r('app.string.add_new_category'))
          .fontSize(12)
           .fontColor(this.fontAccent)
           .backgroundColor(this.accentBackgroundLight)
          .height(32)
          .width('100%')
          .margin({ bottom: 8 })
          .onClick(() => {
            this.showNewCollectionInput = true
          })
      }

      if (this.hasCategoryError) {
        Text(this.categoryError)
          .fontSize(12)
          .fontColor(this.fontError)
          .width('100%')
          .margin({ bottom: 8 })
      }

      Row() {
        Button($r('app.string.btn_close'))
          .fontSize(14)
           .backgroundColor(this.buttonSecondaryBg)
           .fontColor(this.fontPrimary)
          .layoutWeight(1)
          .onClick(() => {
            this.controller.close()
          })
        Blank().width(12)
        Button(this.isConfirming ? $r('app.string.msg_saving') :
          (this.importResult.status === 'duplicate' ? $r('app.string.label_save_to_category') : $r('app.string.label_import_to_category')))
          .fontSize(14)
          .layoutWeight(1)
          .enabled(!this.isConfirming)
          .onClick(() => {
            this.confirmImport()
          })
      }
      .width('100%')
    }
    .width('100%')
  }

  private startImport(): void {
    const input: string = this.importDoi.trim()
    if (input.length === 0) {
      this.importState = 'error'
      this.errorMessage = $r('app.string.smart_import_cannot_identify')
      return
    }

    // Detect BibTeX input — starts with @type{ (e.g. @article{, @book{, etc.)
    if (BibtexParser.looksLikeBibtex(input)) {
      this.startBibtexImport(input)
      return
    }

    this.importState = 'loading'
    this.stageText = $r('app.string.msg_identifying')

    const doi: string = SmartImportService.extractDoiFromUrl(input)
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext

    const importPromise: Promise<SmartImportResult> = doi.length > 0
      ? SmartImportService.smartImportByDoi(doi, context, this.sourceArticleId)
      : SmartImportService.smartImport(input, context, this.sourceArticleId)

    importPromise.then((result: SmartImportResult) => {
      this.importResult = result
      if (result.status === 'duplicate') {
        this.previewArticle = result.article
        if (this.sourceArticleId > 0) {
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
        if (this.sourceArticleId > 0) {
          // Library context: auto-confirm, no collection picker needed
          this.importState = 'done'
          this.onImported(result.articleId, result.hexId)
        } else {
          // Website context: when CF blocked PDF download (fetchPdfUrl was set),
          // we must call onImported immediately so that checkWebViewFallback
          // can trigger the WebView PDF fetch — the user does not need to
          // manually confirm just to kick off the async PDF retrieval.
          if (result.status === 'imported_no_pdf') {
            // Kick the PDF fallback chain immediately for EVERY no-pdf import:
            // NCPSSD triggers its own download button, CF sites trigger the
            // WebView fetch. Waiting for the user's category confirmation
            // meant these chains never ran (the user just closed the dialog).
            hilog.info(DOMAIN, TAG, 'startImport: no-pdf import, auto-triggering onImported for PDF fallback')
            const fetchPdfUrl: string = AppStorage.get<string>('fetchPdfUrl') ?? ''
            if (fetchPdfUrl.length > 0) {
              this.isFetchingCfPdf = true
              AppStorage.setOrCreate<boolean>('isCfPdfFetching', true)
            }
            this.onImported(result.articleId, result.hexId)
          }
          this.importState = 'preview'
        }
        AppStorage.setOrCreate<string>('smartImportFromWebsite', '')
      } else {
        this.importState = 'error'
        if (result.errorMessage.length > 0) {
          this.errorMessage = result.errorMessage
        } else {
          this.errorMessage = $r('app.string.smart_import_fetch_info_failed')
        }
      }
    }).catch((e: Error) => {
      this.importState = 'error'
      if (e.message.length > 0) {
        this.errorMessage = e.message
      } else {
        this.errorMessage = $r('app.string.smart_import_network_failed')
      }
    })

  }

  /**
   * Import from pasted BibTeX text (no network needed).
   * Parses all entries and imports them directly.
   */
  private async startBibtexImport(input: string): Promise<void> {
    this.importState = 'loading'
    this.stageText = $r('app.string.smart_import_parsing_bibtex')

    try {
      const items: Array<LiteratureItem> = BibtexParser.parseMultiple(input)
      if (items.length === 0) {
        this.importState = 'error'
        this.errorMessage = $r('app.string.smart_import_no_valid_bibtex')
        return
      }
      this.pendingBibtexItems = items
      // Build complete object before assigning so @State detects the reference change
      const result: SmartImportResult = new SmartImportResult()
      result.status = 'pending_bibtex'
      result.article = items[0]
      this.importResult = result
      this.previewArticle = items[0]
      this.importState = 'preview'
      hilog.info(DOMAIN, TAG, `startBibtexImport: parsed ${items.length} entries; awaiting confirmation`)
    } catch (e) {
      this.importState = 'error'
      this.errorMessage = $r('app.string.smart_import_bibtex_parse_failed')
      hilog.error(DOMAIN, TAG, `BibTeX parse failed: ${(e as Error).message}`)
    }
  }

  private async findExistingBibtexItem(item: LiteratureItem): Promise<LiteratureItem | null> {
    const id: number = await DBHelper.findLiteratureItemIdByIdentity(item)
    return id > 0 ? DBHelper.queryLiteratureItemById(id) : null
  }

  private async confirmPendingBibtex(): Promise<BibtexConfirmationResult> {
    const confirmation: BibtexConfirmationResult = new BibtexConfirmationResult()
    const targetIds: Array<number> = []
    try {
      for (let i: number = 0; i < this.pendingBibtexItems.length; i++) {
        const item: LiteratureItem = this.pendingBibtexItems[i]
        const existing: LiteratureItem | null = await this.findExistingBibtexItem(item)
        let itemId: number = existing !== null ? existing.id : 0
        if (itemId <= 0) {
          itemId = await DBHelper.insertLiteratureItem(item)
          if (itemId <= 0) throw new Error('Failed to save BibTeX entry')
          confirmation.createdItemIds.push(itemId)
        }
        const alreadyLinked: boolean = await DBHelper.isArticleInCollection(itemId, this.selectedCollectionId)
        if (!alreadyLinked) {
          await DBHelper.addArticleToCollection(itemId, this.selectedCollectionId)
          if (existing !== null) {
            confirmation.linkedExistingIds.push(itemId)
          }
        }
        targetIds.push(itemId)
      }
      confirmation.primaryArticleId = targetIds.length > 0 ? targetIds[0] : 0
      return confirmation
    } catch (e) {
      const changes: ImportConfirmationChanges = new ImportConfirmationChanges()
      changes.createdItemIds = confirmation.createdItemIds
      changes.linkedExistingIds = confirmation.linkedExistingIds
      const context: common.UIAbilityContext =
        AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
      await this.rollbackConfirmationChanges(changes, context)
      throw new Error((e as Error).message)
    }
  }

  private async rollbackConfirmationChanges(
    changes: ImportConfirmationChanges,
    context: common.UIAbilityContext
  ): Promise<boolean> {
    let success: boolean = true
    for (let i: number = changes.linkedExistingIds.length - 1; i >= 0; i--) {
      try {
        await DBHelper.removeArticleFromCollection(changes.linkedExistingIds[i], this.selectedCollectionId)
      } catch (e) {
        success = false
        hilog.error(DOMAIN, TAG,
          `Category rollback failed for ${changes.linkedExistingIds[i]}: ${(e as Error).message}`)
      }
    }
    for (let i: number = changes.createdItemIds.length - 1; i >= 0; i--) {
      try {
        const filesDeleted: boolean = await StorageService.deleteItemFiles(changes.createdItemIds[i], context)
        if (!filesDeleted) {
          success = false
          hilog.error(DOMAIN, TAG, `File rollback failed for ${changes.createdItemIds[i]}`)
          continue
        }
        await DBHelper.permanentlyDeleteLiteratureItem(changes.createdItemIds[i])
      } catch (e) {
        success = false
        hilog.error(DOMAIN, TAG,
          `Article rollback failed for ${changes.createdItemIds[i]}: ${(e as Error).message}`)
      }
    }
    return success
  }

  private async loadCollections(): Promise<void> {
    this.collections = await DBHelper.queryAllCollections()
    const preferredId: number = AppStorage.get<number>('smartImportCollectionId') as number ?? 0
    this.selectedCollectionId = 0
    for (let i: number = 0; i < this.collections.length; i++) {
      if (this.collections[i].id === preferredId) {
        this.selectedCollectionId = preferredId
        break
      }
    }
    this.showNewCollectionInput = this.collections.length === 0
  }

  private getCollectionLabel(collection: Collection): string {
    const names: Array<string> = [collection.name]
    let parentId: number = collection.parentId
    const visited: Set<number> = new Set<number>()
    while (parentId > 0 && !visited.has(parentId)) {
      visited.add(parentId)
      let parent: Collection | null = null
      for (let i: number = 0; i < this.collections.length; i++) {
        if (this.collections[i].id === parentId) {
          parent = this.collections[i]
          break
        }
      }
      if (parent === null) {
        break
      }
      names.unshift(parent.name)
      parentId = parent.parentId
    }
    return names.join(' / ')
  }

  private async createAndSelectCollection(): Promise<void> {
    const name: string = this.newCollectionName.trim()
    if (name.length === 0) {
      this.categoryError = $r('app.string.err_category_name_required')
      this.hasCategoryError = true
      return
    }
    // Append the new collection at the end of the root-level sibling group
    // (FR-005): take the current max sortOrder + 1 instead of the default 0,
    // so a name that sorts alphabetically first never lands mid-order.
    const siblings: Array<Collection> = await DBHelper.queryCollectionsByParentId(0)
    let newSortOrder: number = 0
    if (siblings.length > 0) {
      for (let i: number = 0; i < siblings.length; i++) {
        if (siblings[i].sortOrder > newSortOrder) {
          newSortOrder = siblings[i].sortOrder
        }
      }
      newSortOrder += 1
    }
    const newId: number = await DBHelper.insertCollection(name, 0, newSortOrder)
    if (newId <= 0) {
      this.categoryError = $r('app.string.err_create_category_failed')
      this.hasCategoryError = true
      return
    }
    await this.loadCollections()
    this.selectedCollectionId = newId
    this.newCollectionName = ''
    this.showNewCollectionInput = false
    this.categoryError = ''
    this.hasCategoryError = false
    const context: common.UIAbilityContext = AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    await StorageService.syncLibraryStructure(context)
  }

  private async confirmImport(): Promise<void> {
    if (this.selectedCollectionId <= 0) {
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
    const context: common.UIAbilityContext =
      AppStorage.get<common.UIAbilityContext>('abilityContext') as common.UIAbilityContext
    try {
      let primaryArticleId: number = this.importResult.articleId
      if (this.pendingBibtexItems.length > 0) {
        const bibtexConfirmation: BibtexConfirmationResult = await this.confirmPendingBibtex()
        primaryArticleId = bibtexConfirmation.primaryArticleId
        changes.createdItemIds = bibtexConfirmation.createdItemIds
        changes.linkedExistingIds = bibtexConfirmation.linkedExistingIds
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
        const alreadyLinked: boolean = await DBHelper.isArticleInCollection(
          primaryArticleId, this.selectedCollectionId)
        if (!alreadyLinked) {
          await DBHelper.addArticleToCollection(primaryArticleId, this.selectedCollectionId)
          if (!this.importResult.createdNewItem) {
            changes.linkedExistingIds.push(primaryArticleId)
          }
        }
        if (this.importResult.createdNewItem) {
          changes.createdItemIds.push(primaryArticleId)
        }
      }
      if (primaryArticleId <= 0) {
        throw new Error('导入结果缺少有效的文献编号')
      }
      const synced: boolean = await StorageService.syncLibraryStructure(context)
      if (!synced) {
        const rolledBack: boolean = await this.rollbackConfirmationChanges(changes, context)
        this.categoryError = $r('app.string.err_category_save_sync_failed')
        this.hasCategoryError = true
        if (rolledBack && changes.createdItemIds.length > 0) {
          // Replace entire object so @State detects the change
          const reset: SmartImportResult = new SmartImportResult()
          reset.articleId = 0
          reset.createdNewItem = this.importResult.createdNewItem
          reset.status = this.importResult.status
          reset.article = this.importResult.article
          reset.errorMessage = this.importResult.errorMessage
          reset.stage = this.importResult.stage
          reset.hexId = this.importResult.hexId
          this.importResult = reset
          if (this.pendingBibtexItems.length === 0) {
            this.importState = 'error'
            this.errorMessage = $r('app.string.err_category_save_sync_failed')
          }
        }
        this.isConfirming = false
        return
      }
      this.pendingBibtexItems = []
      this.onImported(primaryArticleId, this.importResult.hexId)
      this.controller.close()
    } catch (e) {
      await this.rollbackConfirmationChanges(changes, context)
      if ((e as Error).message.length > 0) {
        this.categoryError = (e as Error).message
      } else {
        this.categoryError = $r('app.string.err_category_save_failed')
      }
      this.hasCategoryError = true
      this.isConfirming = false
    }
  }

  private getDoneStatusText(): ResourceStr {
    if (this.importResult.status === 'duplicate') {
      return $r('app.string.smart_import_existing_has_pdf')
    }
    if (this.importResult.hexId.length > 0) {
      return $r('app.string.smart_import_pdf_acquired_desc')
    }
    return $r('app.string.smart_import_no_pdf_desc')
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
