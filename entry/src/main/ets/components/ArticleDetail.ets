import { RssArticle } from '../model/RssArticle'
import { RssParser } from '../services/RssParser'
import { SmartImportService } from '../services/SmartImportService'
import { I18nUtil } from '../utils/I18nUtil'
import { LocalArticle } from '../model/LocalArticle'
import { ReadStatus } from '../model/ReadStatus'
import { DBHelper } from '../model/DBHelper'
import common from '@ohos.app.ability.common'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { TranslateResultDialog } from './TranslateResultDialog'

const DOMAIN: number = 0xA000
const TAG: string = 'ArticleDetail'

@Component
export struct ArticleDetail {
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  // US5 toggle (change 4, SC-010): mirrors AppStorage('translateEnabled').
  // When the user switches translation off in the config dialog, the title /
  // summary "译" buttons stop rendering instantly (SC-011).
  @StorageLink('translateEnabled') translateEnabled: boolean = false
  @Prop article: RssArticle = new RssArticle()
  @State private importing: boolean = false
  onOpenLink: (url: string, title: string) => void = () => {}
  onImported: () => void = () => {}
  // Source text captured for the translation result dialog (set before open()).
  private translateRawText: string = ''
  private translateHeadingText: string = ''
  private translateResultController: CustomDialogController = new CustomDialogController({
    builder: TranslateResultDialog({
      getRawText: (): string => this.translateRawText,
      getHeadingText: (): string => this.translateHeadingText
    }),
    alignment: DialogAlignment.Center,
    customStyle: true,
    autoCancel: true
  })

  /** Open the translation result dialog for the title or the summary. */
  private openTranslate(field: string): void {
    const raw: string = field === 'title' ? this.article.title : this.article.summary
    if (raw.length === 0) {
      return
    }
    this.translateRawText = raw
    this.translateHeadingText = raw
    this.translateResultController.open()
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

  /**
   * One-click import of this RSS article into the literature library.
   * DOI is preferred when present; otherwise the article link is run
   * through the smart importer. The item lands uncategorized, matching
   * the smart import flow without a collection picker.
   */
  private async addToLibrary(): Promise<void> {
    if (this.importing) {
      return
    }
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
    if (!context) {
      return
    }
    const hasDoi: boolean = this.article.doi.trim().length > 0
    const link: string = this.article.link.trim()
    if (!hasDoi && link.length === 0) {
      this.showToast(I18nUtil.getString(context, $r('app.string.rss_no_import_link').id))
      return
    }
    this.importing = true
    try {
      const result = hasDoi
        ? await SmartImportService.smartImportByDoi(this.article.doi.trim(), context)
        : await SmartImportService.smartImport(link, context)
      if (result.status === 'duplicate') {
        this.showToast(I18nUtil.getString(context, $r('app.string.rss_already_in_library').id))
      } else if (result.status === 'imported_with_pdf' || result.status === 'imported_no_pdf') {
        this.showToast(I18nUtil.getString(context, $r('app.string.rss_added_to_library').id))
        // Bump localDataVersion so the library list refreshes and the new
        // item becomes visible without switching tabs manually.
        const version: number = AppStorage.get<number>('localDataVersion') ?? 0
        AppStorage.setOrCreate<number>('localDataVersion', version + 1)
        this.onImported()
      } else {
        // The smart importer could not resolve this source (publisher
        // blocking, offline, unknown site): fall back to a plain metadata
        // entry built from the feed item, so 入库 always produces a library
        // record instead of failing silently.
        const saved: number = await ArticleDetail.insertPlainEntry(this.article)
        if (saved > 0) {
          this.showToast(I18nUtil.getString(context, $r('app.string.rss_added_to_library').id))
          const version: number = AppStorage.get<number>('localDataVersion') ?? 0
          AppStorage.setOrCreate<number>('localDataVersion', version + 1)
          this.onImported()
        } else {
          this.showToast(result.errorMessage.length > 0 ? result.errorMessage :
            I18nUtil.getString(context, $r('app.string.rss_import_failed').id))
        }
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'addToLibrary failed: ' + (e as Error).message)
      const saved: number = await ArticleDetail.insertPlainEntry(this.article)
      if (saved > 0) {
        this.showToast(I18nUtil.getString(context, $r('app.string.rss_added_to_library').id))
        const version: number = AppStorage.get<number>('localDataVersion') ?? 0
        AppStorage.setOrCreate<number>('localDataVersion', version + 1)
        this.onImported()
      } else {
        this.showToast(I18nUtil.getString(context, $r('app.string.rss_import_failed').id))
      }
    } finally {
      this.importing = false
    }
  }

  /** Insert the feed item itself as a metadata-only library entry. */
  private static async insertPlainEntry(article: RssArticle): Promise<number> {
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
    entry.link = article.link.length > 0 ? article.link : article.pdfLink
    entry.readStatus = ReadStatus.Unread
    entry.isStarred = false
    try {
      return await DBHelper.insertLocalArticle(entry)
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'insertPlainEntry failed: ' + (e as Error).message)
      return 0
    }
  }

  build() {
    Column() {
      // 顶栏
      Row() {
        Text($r('app.string.label_article_detail'))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        if (this.article.id > 0) {
          if (this.importing) {
            Row({ space: 6 }) {
              LoadingProgress()
                .width(14)
                .height(14)
                .color(this.fontAccent)
              Text($r('app.string.rss_adding_to_library'))
                .fontSize(12)
                .fontColor(this.fontTertiary)
            }
            .alignItems(VerticalAlign.Center)
          } else {
            Text($r('app.string.rss_add_to_library'))
              .fontSize(12)
              .fontColor(this.fontAccent)
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(6)
              .border({ width: 1, color: this.fontAccent })
              .onClick(() => {
                this.addToLibrary()
              })
          }
        }
      }
      .width('100%')
      .height(40)
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)

      Row()
        .width('100%')
        .height(1)
        .backgroundColor(this.dividerColor)

      // 内容区
      if (this.article.id === 0) {
        Column() {
          Text($r('app.string.empty_select_article'))
            .fontSize(14)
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
                Text($r('app.string.label_title'))
                  .fontSize(12)
                  .fontColor(this.fontTertiary)
                  .layoutWeight(1)
                if (this.translateEnabled && this.article.title.length > 0) {
                  Text('译')
                    .fontSize(11)
                    .fontColor(this.fontAccent)
                    .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                    .borderRadius(6)
                    .border({ width: 1, color: this.fontAccent })
                    .bindTips($r('app.string.translate_action_title'))
                    .onClick(() => {
                      this.openTranslate('title')
                    })
                }
              }
              .width('100%')
              .margin({ bottom: 4 })
              Text(this.article.title)
                .fontSize(13)
                .fontColor(this.fontPrimary)
                .width('100%')
                .copyOption(CopyOptions.LocalDevice)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .margin({ bottom: 14 })

            // 作者
            Column() {
              Text($r('app.string.label_author'))
                .fontSize(12)
                .fontColor(this.fontTertiary)
                .margin({ bottom: 4 })
              Text(this.article.author.length > 0 ? this.article.author : $r('app.string.unknown'))
                .fontSize(13)
                .fontColor(this.fontPrimary)
                .width('100%')
                .copyOption(CopyOptions.LocalDevice)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .margin({ bottom: 14 })

            // 发布日期
            Column() {
              Text($r('app.string.label_publish_date'))
                .fontSize(12)
                .fontColor(this.fontTertiary)
                .margin({ bottom: 4 })
                Text(this.article.publishDate.length > 0 ? RssParser.formatDate(this.article.publishDate) : $r('app.string.unknown'))
                .fontSize(13)
                .fontColor(this.fontPrimary)
                .width('100%')
                .copyOption(CopyOptions.LocalDevice)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .margin({ bottom: 14 })

            // 出版物
            if (this.article.publication.length > 0) {
              Column() {
                Text($r('app.string.label_publication'))
                  .fontSize(12)
                  .fontColor(this.fontTertiary)
                  .margin({ bottom: 4 })
                Text(this.article.publication)
                  .fontSize(13)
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
                  .fontSize(12)
                  .fontColor(this.fontTertiary)
                  .margin({ bottom: 4 })
                Text(this.article.doi)
                  .fontSize(13)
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
                  .fontSize(12)
                  .fontColor(this.fontTertiary)
                  .margin({ bottom: 4 })
                Text(this.article.keywords)
                  .fontSize(13)
                  .fontColor(this.fontPrimary)
                  .width('100%')
                  .copyOption(CopyOptions.LocalDevice)
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .margin({ bottom: 14 })
            }

            // 摘要
            if (this.article.summary.length > 0) {
              Column() {
                Row() {
                  Text($r('app.string.label_abstract'))
                    .fontSize(12)
                    .fontColor(this.fontTertiary)
                    .layoutWeight(1)
                  if (this.translateEnabled) {
                    Text('译')
                      .fontSize(11)
                      .fontColor(this.fontAccent)
                      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                      .borderRadius(6)
                      .border({ width: 1, color: this.fontAccent })
                      .bindTips($r('app.string.translate_action_summary'))
                      .onClick(() => {
                        this.openTranslate('summary')
                      })
                  }
                }
                .width('100%')
                .margin({ bottom: 4 })
                Text(this.article.summary)
                  .fontSize(13)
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
                  .fontSize(12)
                  .fontColor(this.fontTertiary)
                  .margin({ bottom: 4 })
                Text(this.article.link)
                  .fontSize(13)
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
                  .fontSize(12)
                  .fontColor(this.fontTertiary)
                  .margin({ bottom: 4 })
                Text(this.article.pdfLink)
                  .fontSize(13)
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
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Start)
    .backgroundColor(this.componentBackground)
  }
}
