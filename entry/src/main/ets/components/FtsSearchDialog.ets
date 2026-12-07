import { LiteratureItem } from '../model/LiteratureItem'
import { DBHelper } from '../model/DBHelper'

/**
 * Full-text search dialog — triggered by Ctrl+F or search icon.
 * Uses FTS5 to search title, author, keywords, summary, publication, and DOI.
 */
@CustomDialog
export struct FtsSearchDialog {
  controller: CustomDialogController
  onArticleClick: (articleId: number) => void = () => {}
  onArticleDoubleClick: (articleId: number) => void = () => {}

  @State searchQuery: string = ''
  @State results: Array<LiteratureItem> = []
  @State isSearching: boolean = false
  @State hasSearched: boolean = false

  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themeRowHover') rowHover: string = ''
  @StorageLink('themeTransparent') transparent: string = ''

  private searchTimerId: number = -1
  private searchGeneration: number = 0

  private close(): void {
    this.controller.close()
  }

  aboutToDisappear(): void {
    this.searchGeneration++
    if (this.searchTimerId !== -1) {
      clearTimeout(this.searchTimerId)
      this.searchTimerId = -1
    }
  }

  private onQueryChange(value: string): void {
    this.searchGeneration++
    this.searchQuery = value
    if (this.searchTimerId !== -1) {
      clearTimeout(this.searchTimerId)
    }
    if (value.trim().length === 0) {
      this.results = []
      this.hasSearched = false
      this.isSearching = false
      return
    }
    this.searchTimerId = setTimeout((): void => {
      this.performSearch(value.trim(), this.searchGeneration)
    }, 250)
  }

  private async performSearch(query: string, generation: number): Promise<void> {
    if (query.length === 0) return
    this.isSearching = true
    this.hasSearched = true
    try {
      const ftsResults: Array<LiteratureItem> = await DBHelper.ftsSearchLiteratureItems(query)
      if (generation === this.searchGeneration) this.results = ftsResults
    } catch (e) {
      if (generation === this.searchGeneration) this.results = []
    } finally {
      if (generation === this.searchGeneration) this.isSearching = false
    }
  }

  private handleResultClick(articleId: number): void {
    this.onArticleClick(articleId)
    this.close()
  }

  build() {
    Column() {
      // Search header
      Row() {
        SymbolGlyph($r('sys.symbol.magnifyingglass'))
          .fontSize(16)
          .fontColor([this.fontSecondary])
          .margin({ left: 12, right: 8 })

        TextInput({ placeholder: $r('app.string.ph_fts_search') })
          .fontSize(14)
          .layoutWeight(1)
          .height(40)
          .backgroundColor(this.transparent)
          .border({ width: 0 })
          .onChange((value: string) => { this.onQueryChange(value) })

        if (this.searchQuery.length > 0) {
          SymbolGlyph($r('sys.symbol.xmark_circle_fill'))
            .fontSize(16)
            .fontColor([this.fontSecondary])
            .margin({ right: 8 })
            .onClick(() => {
              this.searchGeneration++
              this.searchQuery = ''
              this.results = []
              this.hasSearched = false
              this.isSearching = false
            })
        }

        Stack() {
          Column()
            .width(28)
            .height(28)
            .borderRadius(14)
            .backgroundColor(this.hoverOverlay)
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(14)
            .fontColor([this.fontSecondary])
        }
        .margin({ right: 12 })
        .onClick(() => {
          this.close()
          })
      }
      .width('100%')
      .height(48)
      .backgroundColor(this.inputBackground)
      .alignItems(VerticalAlign.Center)
      .border({ width: { bottom: 1 }, color: this.dividerColor })

      // Results area
      if (this.isSearching) {
        Column() {
          LoadingProgress()
            .width(24)
            .height(24)
            .color(this.brandPrimary)
          Text($r('app.string.fts_searching'))
            .fontSize(12)
            .fontColor(this.fontTertiary)
            .margin({ top: 8 })
        }
        .width('100%')
        .height(160)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else if (this.hasSearched && this.results.length === 0) {
        Column() {
          SymbolGlyph($r('sys.symbol.doc_text'))
            .fontSize(32)
            .fontColor([this.fontDisabled])
          Text($r('app.string.empty_fts_no_results'))
            .fontSize(14)
            .fontColor(this.fontTertiary)
            .margin({ top: 8 })
          Text($r('app.string.empty_fts_try_other'))
            .fontSize(12)
            .fontColor(this.fontDisabled)
            .margin({ top: 4 })
         }
         .width('100%')
         .height(160)
         .justifyContent(FlexAlign.Center)
         .alignItems(HorizontalAlign.Center)
       } else if (this.results.length > 0) {
        Row() {
          Text($r('app.string.citation_total_prefix'))
            .fontSize(11)
            .fontColor(this.fontTertiary)
          Text(this.results.length.toString())
            .fontSize(11)
            .fontColor(this.fontTertiary)
          Text($r('app.string.citation_total_suffix'))
            .fontSize(11)
            .fontColor(this.fontTertiary)
        }
        .width('100%')
        .padding({ left: 12, top: 6, bottom: 4 })
        .backgroundColor(this.rowHover)

        List({ space: 0 }) {
          ForEach(this.results, (article: LiteratureItem) => {
            ListItem() {
              Column() {
                Row() {
                  Text(article.title.length > 0 ? article.title : $r('app.string.no_title'))
                    .fontSize(13)
                    .fontColor(this.fontPrimary)
                    .fontWeight(FontWeight.Medium)
                    .layoutWeight(1)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })

                  Text(article.year > 0 ? article.year.toString() : '')
                    .fontSize(11)
                    .fontColor(this.fontTertiary)
                    .flexShrink(0)
                    .margin({ left: 8 })
                }
                .width('100%')

                Row({ space: 8 }) {
                  if (article.author.length > 0) {
                    Text(article.author)
                      .fontSize(11)
                      .fontColor(this.fontSecondary)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                   }
                   if (article.publication.length > 0) {
                    Text(article.publication)
                      .fontSize(11)
                      .fontColor(this.fontTertiary)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                  }
                }
                .width('100%')
                .margin({ top: 2 })

                if (article.summary.length > 0) {
                  Text(article.summary)
                    .fontSize(11)
                    .fontColor(this.fontTertiary)
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .lineHeight(16)
                    .width('100%')
                    .margin({ top: 4 })
                }
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 8, bottom: 8 })
              .backgroundColor(this.componentBackground)
            }
            .width('100%')
            .onClick(() => {
              this.handleResultClick(article.id)
            })
          }, (article: LiteratureItem) => 'fts_' + article.id.toString())
        }
        .width('100%')
        .layoutWeight(1)
        .backgroundColor(this.componentBackground)
      } else {
        Column({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.magnifyingglass'))
            .fontSize(32)
            .fontColor([this.fontDisabled])
          Text($r('app.string.empty_fts_start'))
            .fontSize(13)
            .fontColor(this.fontTertiary)
          Text($r('app.string.empty_fts_supports'))
            .fontSize(11)
            .fontColor(this.fontDisabled)
         }
         .width('100%')
         .height(160)
         .justifyContent(FlexAlign.Center)
         .alignItems(HorizontalAlign.Center)
      }
    }
    .width('90%')
    .constraintSize({ minWidth: 300, maxWidth: 540 })
    .height('80%')
    .constraintSize({ maxHeight: 460 })
    .backgroundColor(this.componentBackground)
    .borderRadius(12)
  }
}
