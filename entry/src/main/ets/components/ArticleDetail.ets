import { LayoutMetrics } from '../utils/LayoutMetrics'
import { RssArticle } from '../model/RssArticle'
import { RssParser } from '../services/RssParser'
import { SmartImportResult, SmartImportService } from '../services/SmartImportService'
import { I18nUtil } from '../utils/I18nUtil'
import { LocalArticle } from '../model/LocalArticle'
import { ReadStatus } from '../model/ReadStatus'
import { DBHelper } from '../model/DBHelper'
import { AddToCollectionsDialog } from './AddToCollectionsDialog'
import { RssImportRequest, SmartImportDialog } from './SmartImportDialog'
import { ImportCollectionIndex } from '../model/ImportCollectionIndex'
import common from '@ohos.app.ability.common'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { DetailTranslationAction, DetailTranslationPanel, FieldTranslation } from './DetailTranslation'
import { PreferencesUtil } from '../utils/PreferencesUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'ArticleDetail'

@Component
export struct ArticleDetail {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  // US5 toggle (change 4, SC-010): mirrors AppStorage('translateEnabled').
  // When the user switches translation off in the config dialog, the title /
  // summary "译" buttons stop rendering instantly (SC-011).
  @StorageLink('translateEnabled') translateEnabled: boolean = false
  @Prop @Watch('refreshLibrary') article: RssArticle = new RssArticle()
  @StorageProp('localDataVersion') @Watch('refreshLibrary') libraryVersion: number = 0
  @State inLibrary: boolean = false
  @State libraryPaths: string = ''
  @State libraryId: number = 0
  private collectionDialog?: CustomDialogController
  private libraryCheck: number = 0
  @Prop aggregate: boolean = false
  onSource: () => void = () => {}
  onClose: () => void = () => {}
  onClassification: (open: boolean) => void = () => {}
  @StorageLink('themeBrandPrimary') brand: string = ''
  @StorageLink('themeButtonSecondaryBg') soft: string = ''
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  @State private importing: boolean = false
  onOpenLink: (url: string, title: string) => void = () => {}
  onImported: () => void = () => {}
  @State titleTranslation: FieldTranslation = new FieldTranslation()
  @State summaryTranslation: FieldTranslation = new FieldTranslation()

  aboutToAppear(): void {
    this.refreshLibrary()
  }

  aboutToDisappear(): void {
    this.libraryCheck++
    if (this.collectionDialog) {
      try {
        this.collectionDialog.close()
      } catch (_) {
        // The containing page may already have dismissed the dialog.
      }
      this.collectionDialogClosed()
    }
  }

  private async refreshLibrary(): Promise<void> {
    const check = ++this.libraryCheck
    const target = this.article
    this.inLibrary = target.inLibrary
    this.libraryPaths = ''
    this.libraryId = 0
    if (target.id <= 0) return
    try {
      const owner = target.doi.trim() ? (await DBHelper.queryLiteratureItemByDoi(target.doi))?.id ?? 0 :
        await DBHelper.rssLinkOwner(target)
      if (check !== this.libraryCheck || this.article.id !== target.id) return
      this.inLibrary = owner > 0
      if (!this.inLibrary) return
      this.libraryId = owner
      const ids = await DBHelper.queryCollectionIdsByArticleId(owner)
      const index = new ImportCollectionIndex(await DBHelper.queryAllCollections())
      if (check !== this.libraryCheck || this.article.id !== target.id) return
      this.libraryPaths = ids.map((id: number) => index.get(id)?.path ?? '').filter((path: string) => !!path).join('、') ||
        (this.zh ? '未分类' : 'Unfiled')
    } catch (_) {
      // The importer still performs its own duplicate check.
    }
  }

  private openClassification(): void {
    if (this.collectionDialog) return
    if (!this.inLibrary || this.libraryId <= 0) {
      this.refreshLibrary()
      return
    }
    this.showCollectionDialog(new CustomDialogController({
      builder: AddToCollectionsDialog({ articleId: this.libraryId, articleTitle: this.article.title }),
      alignment: this.ui.compactWindow ? DialogAlignment.Bottom : DialogAlignment.Center,
      customStyle: true, autoCancel: false,
      onDidDisappear: (): void => { this.collectionDialogClosed() }
    }))
  }

  private showCollectionDialog(dialog: CustomDialogController): void {
    this.collectionDialog = dialog
    this.onClassification(true)
    try {
      dialog.open()
    } catch (_) {
      this.collectionDialogClosed()
      this.showToast(this.zh ? '无法打开分类窗口，请重试。' : 'Cannot open the collection picker. Please retry.')
    }
  }

  private collectionDialogClosed(): void {
    if (!this.collectionDialog) return
    this.collectionDialog = undefined
    this.onClassification(false)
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

  private openImport(): void {
    if (this.importing || this.collectionDialog || this.article.id <= 0) return
    // Keep the preview and the eventual import bound to the same feed entry,
    // even if a refresh changes which row is selected behind the dialog.
    const source = this.article.clone()
    const request: RssImportRequest = {
      preview: ArticleDetail.rssEntry(source),
      confirm: (): Promise<SmartImportResult> => this.addToLibrary(source)
    }
    this.showCollectionDialog(new CustomDialogController({
      builder: SmartImportDialog({
        rss: request,
        onImported: (): void => { this.onImported() }
      }),
      alignment: this.ui.compactWindow ? DialogAlignment.Bottom : DialogAlignment.Center,
      customStyle: true,
      autoCancel: false,
      onWillDismiss: (action: DismissDialogAction): void => {
        if (!request.busy) action.dismiss()
      },
      onDidDisappear: (): void => { this.collectionDialogClosed() }
    }))
  }

  /** Only called by the import dialog after the user confirms the destination. */
  private async addToLibrary(source: RssArticle = this.article): Promise<SmartImportResult> {
    let result: SmartImportResult = new SmartImportResult()
    if (this.importing) return result
    const context = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context) return result
    const hasDoi: boolean = source.doi.trim().length > 0
    const link: string = source.link.trim() || (source.pdfLink || '').trim()
    if (!hasDoi && link.length === 0) {
      result.errorMessage = I18nUtil.getString(context, $r('app.string.rss_no_import_link').id)
      return result
    }
    this.importing = true
    try {
      try {
        result = hasDoi
          ? await SmartImportService.smartImportByDoi(source.doi.trim(), context)
          : await SmartImportService.smartImport(link, context)
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'addToLibrary failed: ' + (e as Error).message)
      }
      // Keep the receipt even when the importer reported a publication warning.
      // Falling back to another insert would risk duplicating a committed item.
      if (!(result.articleId > 0)) {
        const entry = ArticleDetail.rssEntry(source)
        result.articleId = await ArticleDetail.insertPlainEntry(source, entry)
        if (result.articleId <= 0) {
          result.errorMessage = result.errorMessage || I18nUtil.getString(context, $r('app.string.rss_import_failed').id)
          this.showToast(result.errorMessage)
          return result
        }
        // A parallel import may have resolved the same link to a DOI. Keep
        // the winner's DOI for the category write's identity check.
        result.article = entry
        if (!hasDoi) {
          try {
            result.article = await DBHelper.queryActiveLiteratureItemById(result.articleId) ?? entry
          } catch (_) {
            // The row already committed. A mismatched DOI will fail safely when filing.
          }
        }
        result.status = 'imported_no_pdf'
        result.errorMessage = ''
      }
      if (!hasDoi) {
        try {
          await DBHelper.rememberRssImport(source, result.articleId)
        } catch (_) {
          this.showToast(this.zh ? '已入库，订阅关联保存失败' : 'Imported, but the subscription link could not be saved.')
        }
      }
      if (this.article.id === source.id && this.article.feedId === source.feedId &&
        this.article.dateAdded === source.dateAdded && this.article.doi === source.doi &&
        this.article.link === source.link && this.article.pdfLink === source.pdfLink) {
        this.inLibrary = true
        this.libraryId = result.articleId
      }
      this.showToast(result.errorMessage || I18nUtil.getString(context, result.status === 'duplicate' ?
        $r('app.string.rss_already_in_library').id : $r('app.string.msg_added_to_library').id))
      const version: number = AppStorage.get<number>('localDataVersion') ?? 0
      AppStorage.setOrCreate<number>('localDataVersion', version + 1)
      return result
    } finally {
      this.importing = false
    }
  }

  private static rssEntry(article: RssArticle): LocalArticle {
    const entry: LocalArticle = new LocalArticle()
    entry.title = article.title
    entry.author = article.author
    entry.year = 0
    entry.publication = article.publication
    entry.doi = article.doi
    entry.keywords = article.keywords
    entry.summary = article.summary
    entry.filePath = ''
    entry.fileType = ''
    entry.link = article.link.trim() || (article.pdfLink || '').trim()
    entry.readStatus = ReadStatus.Unread
    entry.isStarred = false
    return entry
  }

  private static async insertPlainEntry(article: RssArticle, entry: LocalArticle): Promise<number> {
    if (SmartImportService.isCompositeDoi(article.doi || entry.link)) return 0
    try {
      return await DBHelper.insertLocalArticle(entry, true, article)
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'insertPlainEntry failed: ' + (e as Error).message)
      return 0
    }
  }

  build() {
    Column() {
      Row({ space: 6 }) {
        Text(this.zh ? '‹ 返回' : '‹ Back').height(this.ui.control).fontSize(this.ui.secondary)
          .fontColor(this.fontAccent).padding({ left: 4, right: 4 }).onClick(this.onClose)
      }.padding({ left: 8, right: 8 }).width('100%').constraintSize({ minHeight: this.ui.toolbar })
      Row().width('100%')
        .height(1)
        .backgroundColor(this.dividerColor)

      // 内容区
      if (this.article.id === 0) {
        Column() {
          Text($r('app.string.empty_select_article'))
            .fontSize(this.ui.body)
            .fontColor(this.fontTertiary)
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        Scroll() {
          Column() {
            // 标题
            Column() {
              Row() {
                if (this.aggregate) {
                  Text(this.article.feedTitle ? this.article.feedTitle + ' ›' :
                    (this.zh ? '查看同一订阅源 ›' : 'See this feed ›')).fontColor(this.fontAccent)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    .fontSize(this.ui.caption).height(this.ui.control).layoutWeight(1).onClick(this.onSource)
                } else {
                  Text($r('app.string.label_title'))
                  .fontSize(this.ui.caption)
                  .fontColor(this.fontTertiary)
                    .layoutWeight(1)
                }
                if (this.translateEnabled && this.article.title.length > 0) {
                  DetailTranslationAction({
                    session: this.titleTranslation, sibling: this.summaryTranslation,
                    identity: this.article.feedId + ':' + this.article.id + ':' + this.article.dateAdded,
                    source: this.article.title
                  })
                }
              }
              .width('100%')
              .margin({ bottom: 4 })
              Text(this.article.title)
                .fontSize(this.ui.title).fontWeight(FontWeight.Bold)
                .fontColor(this.fontPrimary)
                .width('100%')
                .copyOption(CopyOptions.LocalDevice)
              if (this.translateEnabled && !this.ui.compactWindow && this.titleTranslation.phase) {
                DetailTranslationPanel({ session: this.titleTranslation }).margin({ top: 8 })
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .margin({ bottom: 14 })

            // 作者
            Column() {
              Text($r('app.string.label_author'))
                .fontSize(this.ui.caption)
                .fontColor(this.fontTertiary)
                .margin({ bottom: 4 })
              Text(this.article.author.length > 0 ? this.article.author : $r('app.string.unknown'))
                .fontSize(this.ui.secondary)
                .fontColor(this.fontPrimary)
                .width('100%')
                .copyOption(CopyOptions.LocalDevice)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .margin({ bottom: 14 })

            if (this.inLibrary) {
              Row({ space: 8 }) {
                Text(this.zh ? '✓ 已入库' : '✓ In library').fontSize(this.ui.caption)
                  .fontColor(this.fontAccent).fontWeight(FontWeight.Medium)
                Text(this.libraryPaths || '…').fontSize(this.ui.caption).fontColor(this.fontPrimary)
                  .layoutWeight(1).copyOption(CopyOptions.LocalDevice)
              }.width('100%').backgroundColor(this.soft).padding(11).borderRadius(10)
                .margin({ bottom: 14 }).onClick(() => { this.openClassification() })
            }

            // 发布日期
            Column() {
              Text($r('app.string.label_publish_date'))
                .fontSize(this.ui.caption)
                .fontColor(this.fontTertiary)
                .margin({ bottom: 4 })
                Text(this.article.publishDate.length > 0 ? RssParser.formatDate(this.article.publishDate) : $r('app.string.unknown'))
                .fontSize(this.ui.secondary)
                .fontColor(this.fontPrimary)
                .width('100%')
                .copyOption(CopyOptions.LocalDevice)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .margin({ bottom: 14 })

            // 摘要
            if (this.article.summary.length > 0) {
              Column() {
                Row() {
                  Text($r('app.string.label_abstract'))
                    .fontSize(this.ui.caption)
                    .fontColor(this.fontTertiary)
                    .layoutWeight(1)
                  if (this.translateEnabled) {
                    DetailTranslationAction({
                      session: this.summaryTranslation, sibling: this.titleTranslation, summary: true,
                      identity: this.article.feedId + ':' + this.article.id + ':' + this.article.dateAdded,
                      source: this.article.summary
                    })
                  }
                }
                .width('100%')
                .margin({ bottom: 4 })
                Text(this.article.summary)
                  .fontSize(this.ui.secondary)
                  .fontColor(this.fontPrimary)
                  .width('100%')
                  .copyOption(CopyOptions.LocalDevice)
                if (this.translateEnabled && !this.ui.compactWindow && this.summaryTranslation.phase) {
                  DetailTranslationPanel({ session: this.summaryTranslation }).margin({ top: 8 })
                }
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .margin({ bottom: 14 })
            }

            // 出版物
            if (this.article.publication.length > 0) {
              Column() {
                Text($r('app.string.label_publication'))
                  .fontSize(this.ui.caption)
                  .fontColor(this.fontTertiary)
                  .margin({ bottom: 4 })
                Text(this.article.publication)
                  .fontSize(this.ui.secondary)
                  .fontColor(this.fontPrimary)
                  .width('100%')
                  .copyOption(CopyOptions.LocalDevice)
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .margin({ bottom: 14 })
            }

            // DOI
            if (this.article.doi.length > 0) {
              Column() {
                Text('DOI')
                  .fontSize(this.ui.caption)
                  .fontColor(this.fontTertiary)
                  .margin({ bottom: 4 })
                Text(this.article.doi)
                  .fontSize(this.ui.secondary)
                  .fontColor(this.fontPrimary)
                  .width('100%')
                  .copyOption(CopyOptions.LocalDevice)
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .margin({ bottom: 14 })
            }

            // 关键词
            if (this.article.keywords.length > 0) {
              Column() {
                Text($r('app.string.label_keywords'))
                  .fontSize(this.ui.caption)
                  .fontColor(this.fontTertiary)
                  .margin({ bottom: 4 })
                Text(this.article.keywords)
                  .fontSize(this.ui.secondary)
                  .fontColor(this.fontPrimary)
                  .width('100%')
                  .copyOption(CopyOptions.LocalDevice)
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .margin({ bottom: 14 })
            }

            // 原始链接
            if (this.article.link.length > 0) {
              Column() {
                Text($r('app.string.label_original_link'))
                  .fontSize(this.ui.caption)
                  .fontColor(this.fontTertiary)
                  .margin({ bottom: 4 })
                Text(this.article.link)
                  .fontSize(this.ui.secondary)
                  .fontColor(this.fontAccent)
                  .width('100%')
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .decoration({ type: TextDecorationType.Underline })
                  .onClick(() => {
                    this.onOpenLink(this.article.link, 'Original Link')
                  })
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .margin({ bottom: 14 })
            }

            // PDF 链接
            if (this.article.pdfLink.length > 0) {
              Column() {
                Text($r('app.string.label_pdf_link'))
                  .fontSize(this.ui.caption)
                  .fontColor(this.fontTertiary)
                  .margin({ bottom: 4 })
                Text(this.article.pdfLink)
                  .fontSize(this.ui.secondary)
                  .fontColor(this.fontAccent)
                  .width('100%')
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .decoration({ type: TextDecorationType.Underline })
                  .onClick(() => {
                    this.onOpenLink(this.article.pdfLink, 'PDF Link')
                  })
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .margin({ bottom: 14 })
            }
          }
          .width('100%')
          .padding(16)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .layoutWeight(1)
        .align(Alignment.TopStart)
        .scrollBar(BarState.Auto)
        Row({ space: 8 }) {
          if (this.article.link || this.article.pdfLink) {
            Button(this.zh ? '查看原文' : 'Original').layoutWeight(1).height(this.ui.control)
              .backgroundColor(this.soft).fontColor(this.fontPrimary).fontSize(this.ui.secondary)
              .onClick(() => { this.onOpenLink(this.article.link || this.article.pdfLink, this.article.title) })
          }
          Button(this.importing ? $r('app.string.rss_adding_to_library') : this.inLibrary ?
            (this.zh ? '添加分类' : 'Add to collection') : $r('app.string.rss_add_to_library'))
            .layoutWeight(1.35).height(this.ui.control).backgroundColor(this.inLibrary ? this.soft : this.brand)
            .fontColor(this.inLibrary ? this.fontAccent : Color.White).fontSize(this.ui.secondary)
            .enabled(!this.importing).onClick(() => {
              if (this.inLibrary) this.openClassification()
              else this.openImport()
            })
        }.padding(10).width('100%')
        if (this.translateEnabled && this.ui.compactWindow) {
          if (this.titleTranslation.phase) {
            DetailTranslationPanel({
              session: this.titleTranslation, sheet: true,
              heading: PreferencesUtil.isAppLanguageZh() ? '标题翻译' : 'Title translation'
            })
          } else if (this.summaryTranslation.phase) {
            DetailTranslationPanel({
              session: this.summaryTranslation, sheet: true,
              heading: PreferencesUtil.isAppLanguageZh() ? '摘要翻译' : 'Abstract translation'
            })
          }
        }
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Start)
    .backgroundColor(this.componentBackground)
  }
}
