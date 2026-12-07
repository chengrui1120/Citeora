import { LiteratureItem } from '../model/LiteratureItem'
import { ReadStatus } from '../model/ReadStatus'
import { DoiService } from '../services/DoiService'
import { DBHelper } from '../model/DBHelper'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { I18nUtil } from '../utils/I18nUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'LocalArticleEditDialog'

@Component
export struct LocalArticleEditDialog {
  @Prop article: LiteratureItem = new LiteratureItem()
  @State editTitle: string = ''
  @State editAuthor: string = ''
  @State editYear: string = ''
  @State editPublication: string = ''
  @State editDoi: string = ''
  @State editKeywords: string = ''
  @State editSummary: string = ''
  @State editLink: string = ''
  @State editItemType: string = ''
  @State editVolume: string = ''
  @State editIssue: string = ''
  @State editPages: string = ''
  @State editPublisher: string = ''
  @State editConference: string = ''
  @State isDoiLoading: boolean = false
  @State doiError: ResourceStr = ''

  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeFontError') fontError: string = ''

  onSave: (article: LiteratureItem) => void = () => {}
  onCancel: () => void = () => {}

  aboutToAppear(): void {
    this.editTitle = this.article.title
    this.editAuthor = this.article.author
    this.editYear = this.article.year > 0 ? this.article.year.toString() : ''
    this.editPublication = this.article.publication
    this.editDoi = this.article.doi
    this.editKeywords = this.article.keywords
    this.editSummary = this.article.summary
    this.editLink = this.article.link
    this.editItemType = this.article.itemType
    this.editVolume = this.article.volume
    this.editIssue = this.article.issue
    this.editPages = this.article.pages
    this.editPublisher = this.article.publisher
    this.editConference = this.article.conference
  }

  build() {
    Column() {
      Row() {
        Text($r('app.string.dialog_edit_literature_title'))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
        Stack() {
          Column()
            .width(28)
            .height(28)
            .borderRadius(14)
            .backgroundColor(this.hoverOverlay)
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(14)
            .fontColor([this.fontTertiary])
        }
        .onClick(() => {
          this.onCancel()
        })
      }
      .width('100%')
      .margin({ bottom: 16 })

      Row() {
        TextInput({ placeholder: $r('app.string.ph_enter_doi'), text: this.editDoi })
          .fontSize(13)
          .layoutWeight(1)
          .onChange((value: string) => {
            this.editDoi = value
            this.doiError = ''
          })
        Button($r('app.string.btn_doi_import'))
          .fontSize(12)
          .height(32)
          .backgroundColor(this.brandPrimary)
          .fontColor(this.fontOnBrand)
          .margin({ left: 8 })
          .enabled(!this.isDoiLoading && this.editDoi.length > 0)
          .onClick(() => {
            this.fetchDoiMetadata()
          })
      }
      .width('100%')
      .margin({ bottom: 4 })

      if (this.doiError) {
        Text(this.doiError)
          .fontSize(11)
          .fontColor(this.fontError)
          .width('100%')
          .margin({ bottom: 8 })
      }

      if (this.isDoiLoading) {
        Row() {
          LoadingProgress()
            .width(16)
            .height(16)
            .color(this.brandPrimary)
          Text($r('app.string.msg_fetching_metadata'))
            .fontSize(12)
            .fontColor(this.fontSecondary)
            .margin({ left: 6 })
        }
        .width('100%')
        .margin({ bottom: 8 })
      }

      Scroll() {
        Column() {
          this.editField($r('app.string.label_title'), this.editTitle, (v: string) => { this.editTitle = v })
          this.editField($r('app.string.label_author'), this.editAuthor, (v: string) => { this.editAuthor = v })
          this.editField($r('app.string.label_year'), this.editYear, (v: string) => { this.editYear = v })
          this.editField($r('app.string.label_journal'), this.editPublication, (v: string) => { this.editPublication = v })
          this.editField($r('app.string.label_type'), this.editItemType, (v: string) => { this.editItemType = v })
          this.editField($r('app.string.label_volume'), this.editVolume, (v: string) => { this.editVolume = v })
          this.editField($r('app.string.label_issue'), this.editIssue, (v: string) => { this.editIssue = v })
          this.editField($r('app.string.label_pages'), this.editPages, (v: string) => { this.editPages = v })
          this.editField($r('app.string.label_publisher'), this.editPublisher, (v: string) => { this.editPublisher = v })
          this.editField($r('app.string.label_conference'), this.editConference, (v: string) => { this.editConference = v })
          this.editField($r('app.string.label_keywords'), this.editKeywords, (v: string) => { this.editKeywords = v })
          this.editField($r('app.string.label_link'), this.editLink, (v: string) => { this.editLink = v })

          Text($r('app.string.label_abstract'))
            .fontSize(12)
            .fontColor(this.fontTertiary)
            .width('100%')
            .margin({ bottom: 4 })
          TextArea({ text: this.editSummary })
            .fontSize(13)
            .width('100%')
            .height(80)
            .onChange((value: string) => {
              this.editSummary = value
            })
            .margin({ bottom: 12 })
        }
      }
      .layoutWeight(1)

      Row() {
        Button($r('app.string.btn_cancel'))
          .fontSize(13)
          .height(36)
          .backgroundColor(this.buttonSecondaryBg)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
          .onClick(() => {
            this.onCancel()
          })
        Blank().width(12)
        Button($r('app.string.btn_save'))
          .fontSize(13)
          .height(36)
          .backgroundColor(this.brandPrimary)
          .fontColor(this.fontOnBrand)
          .layoutWeight(1)
          .onClick(() => {
            this.saveArticle()
          })
      }
      .width('100%')
      .margin({ top: 12 })
    }
    .width('100%')
    .height('100%')
    .padding(20)
  }

  @Builder
  editField(label: ResourceStr, value: string, onChange: (v: string) => void) {
    Text(label)
      .fontSize(12)
      .fontColor(this.fontTertiary)
      .width('100%')
      .margin({ bottom: 4 })
    TextInput({ text: value })
      .fontSize(13)
      .width('100%')
      .margin({ bottom: 12 })
      .onChange(onChange)
  }

  private async fetchDoiMetadata(): Promise<void> {
    this.isDoiLoading = true
    this.doiError = ''
    try {
      const fetched: LiteratureItem | null = await DoiService.fetchMetadataByDoi(this.editDoi)
      if (fetched !== null) {
        if (fetched.title.length > 0) {
          this.editTitle = fetched.title
        }
        if (fetched.author.length > 0) {
          this.editAuthor = fetched.author
        }
        if (fetched.year > 0) {
          this.editYear = fetched.year.toString()
        }
        if (fetched.publication.length > 0) {
          this.editPublication = fetched.publication
        }
        if (fetched.keywords.length > 0) {
          this.editKeywords = fetched.keywords
        }
        if (fetched.summary.length > 0) {
          this.editSummary = fetched.summary
        }
        if (fetched.link.length > 0) {
          this.editLink = fetched.link
        }
        if (fetched.itemType.length > 0) {
          this.editItemType = fetched.itemType
        }
        if (fetched.volume.length > 0) {
          this.editVolume = fetched.volume
        }
        if (fetched.issue.length > 0) {
          this.editIssue = fetched.issue
        }
        if (fetched.pages.length > 0) {
          this.editPages = fetched.pages
        }
        if (fetched.publisher.length > 0) {
          this.editPublisher = fetched.publisher
        }
        if (fetched.conference.length > 0) {
          this.editConference = fetched.conference
        }
      } else {
        this.doiError = $r('app.string.err_doi_not_found')
      }
    } catch (e) {
      this.doiError = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.err_fetch_metadata_detail').id, (e as Error).message)
    } finally {
      this.isDoiLoading = false
    }
  }

  private saveArticle(): void {
    const updated: LiteratureItem = this.article.clone()
    updated.title = this.editTitle
    updated.author = this.editAuthor
    updated.year = parseInt(this.editYear) || 0
    updated.publication = this.editPublication
    updated.doi = this.editDoi
    updated.keywords = this.editKeywords
    updated.summary = this.editSummary
    updated.link = this.editLink
    updated.itemType = this.editItemType
    updated.volume = this.editVolume
    updated.issue = this.editIssue
    updated.pages = this.editPages
    updated.publisher = this.editPublisher
    updated.conference = this.editConference
    this.onSave(updated)
  }
}
