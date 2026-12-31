import { LayoutMetrics } from '../utils/LayoutMetrics'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { RssArticle } from '../model/RssArticle'
import { RssParser } from '../services/RssParser'
import { EmptyState } from './EmptyState'

/**
 * IDataSource adapter so the RSS article list uses LazyForEach: rows are only
 * built for the visible viewport. Synced from the @Link array via @Watch.
 */
class RssArticleListDataSource implements IDataSource {
  private items: Array<RssArticle> = []
  private listeners: Array<DataChangeListener> = []

  totalCount(): number {
    return this.items.length
  }

  getData(index: number): RssArticle {
    return this.items[index]
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener)
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index: number = this.listeners.indexOf(listener)
    if (index >= 0) {
      this.listeners.splice(index, 1)
    }
  }

  reloadData(items: Array<RssArticle>): void {
    this.items = items
    for (let i: number = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded()
    }
  }
}

@Component
struct ArticleRow {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeTransparent') transparent: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @ObjectLink article: RssArticle
  @Prop stacked: boolean = false
  @Prop selectedArticleId: number = 0
  @Prop readingArticleId: number = 0
  onArticleClick: (id: number) => void = () => {}
  onArticleDoubleClick: (id: number) => void = () => {}

  private lastClickTime: number = 0
  private lastClickedId: number = 0

  private showsUnread(): boolean {
    return !this.article.isRead && this.article.id !== this.readingArticleId
  }

  build() {
    Row() {
      if (this.stacked) {
        Column({ space: 5 }) {
          Row({ space: 6 }) {
            Text(this.article.feedTitle || this.article.publication).layoutWeight(1)
              .fontSize(this.ui.caption).fontColor(this.fontSecondary).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (this.article.inLibrary) {
              Text(PreferencesUtil.isAppLanguageZh() ? '✓ 已入库' : '✓ In library')
                .fontSize(this.ui.caption).fontColor(this.fontAccent)
            }
            if (this.showsUnread()) {
              Row().width(7).height(7).borderRadius(4).backgroundColor(this.fontAccent)
            }
          }.width('100%')
          Text(this.article.title.length > 0 ? this.article.title : $r('app.string.no_title'))
            .fontSize(this.ui.title)
            .fontColor(this.showsUnread() ? this.fontPrimary : this.fontSecondary)
            .fontWeight(this.showsUnread() ? FontWeight.Bold : FontWeight.Normal)
            .width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          Row({ space: 8 }) {
            Text(this.article.author).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
              .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(RssParser.formatDate(this.article.publishDate))
              .fontSize(this.ui.caption).fontColor(this.fontTertiary)
          }.width('100%')
        }.layoutWeight(1).padding({ top: this.ui.rowPadding, bottom: this.ui.rowPadding })
      } else {
        Text(this.article.title.length > 0 ? this.article.title : $r('app.string.no_title'))
          .fontSize(this.ui.body)
          .fontColor(this.showsUnread() ? this.fontPrimary : this.fontSecondary)
          .fontWeight(this.showsUnread() ? FontWeight.Bold : FontWeight.Normal)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .padding({ right: 8 })

        Text(this.article.author)
          .fontSize(this.ui.caption)
          .fontColor(this.showsUnread() ? this.fontSecondary : this.fontDisabled)
          .width(140)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .flexShrink(0)

        Text(RssParser.formatDate(this.article.publishDate))
          .fontSize(this.ui.caption)
          .fontColor(this.showsUnread() ? this.fontTertiary : this.fontDisabled)
          .width(112)
          .flexShrink(0)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: this.ui.control + 4 })
    .padding({ left: this.ui.gutter, right: this.ui.gutter })
    .alignItems(VerticalAlign.Center)
    .backgroundColor(this.selectedArticleId === this.article.id ? this.rowSelected : this.transparent)
    .onClick(() => {
      const now: number = Date.now()
      if (this.lastClickedId === this.article.id && now - this.lastClickTime < 350) {
        this.onArticleDoubleClick(this.article.id)
        this.lastClickTime = 0
        this.lastClickedId = 0
      } else {
        this.onArticleClick(this.article.id)
        this.lastClickTime = now
        this.lastClickedId = this.article.id
      }
    })
  }
}

// Navigation shared by the empty overview and both reading layouts. It fits
// in the title line without bringing back a separate article toolbar.
@Component
export struct FeedManagementLink {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('themeFontAccent') accent: string = ''
  @StorageProp('themeAccentBackground') tint: string = ''
  open: () => void = () => {}

  build() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 5 }) {
        SymbolGlyph($r('sys.symbol.slider_horizontal_2')).fontSize(16).fontColor([this.accent])
        Text($r('app.string.rss_manage')).fontSize(this.ui.secondary).fontColor(this.accent)
          .maxLines(1).minFontSize(12).maxFontSize(this.ui.secondary)
      }
    }.height(this.ui.control).padding({ left: 9, right: 9 }).margin({ left: 6 })
    .backgroundColor(this.tint).borderRadius(10).accessibilityText($r('app.string.rss_manage'))
    .onClick(() => this.open())
  }
}

@Component
export struct ArticleTable {
  @State stacked: boolean = true
  @StorageProp('deviceLayout') @Watch('onArticleDeviceChanged') deviceLayout: number = 0
  private articleWidth: number = 0
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeRowHover') rowHover: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @Link @Watch('onArticlesChanged') articles: Array<RssArticle>
  @Prop selectedArticleId: number = 0
  @Prop readingArticleId: number = 0
  @Prop firstVisible: number = 0
  onPosition: (first: number) => void = () => {}
  private scrollTicket: number = 0
  private restoring: boolean = false
  @Prop isRefreshing: boolean = false
  @Prop isLoading: boolean = false
  @Prop hasMore: boolean = false
  @Prop isLoadingMore: boolean = false
  @Prop errorMessage: string = ''
  @Prop feedTitle: string = ''
  onArticleClick: (id: number) => void = () => {}
  onArticleDoubleClick: (id: number) => void = () => {}
  onRetry: () => void = () => {}
  onViewArticleOnline: (id: number) => void = () => {}
  onMarkFeedRead: (feedId: number) => void = () => {}
  onManageFeeds: () => void = () => {}
  onLoadMore: () => void = () => {}

  private listScroller: Scroller = new Scroller()
  private articleSource: RssArticleListDataSource = new RssArticleListDataSource()
  @State contextMenuArticleId: number = 0

  aboutToAppear(): void {
    this.articleSource.reloadData(this.articles)
  }

  private onArticlesChanged(): void {
    const count = this.articleSource.totalCount()
    // Updating read flags must not align a partially visible row to the top.
    const sameOrder = count === this.articles.length &&
      this.articles.every((row: RssArticle, i: number) => row.id === this.articleSource.getData(i).id)
    if (sameOrder) {
      this.articleSource.reloadData(this.articles)
      return
    }
    const appending = count > 0 && this.articles.length > count &&
      this.articles[0].id === this.articleSource.getData(0).id &&
      this.articles[count - 1].id === this.articleSource.getData(count - 1).id
    const first = this.articleSource.getData(this.firstVisible)
    const anchor = this.firstVisible > 0 && first && !appending ?
      this.articles.findIndex((row: RssArticle) => row.id === first.id) : -1
    // A reader at the top should see new arrivals. Only follow an old row
    // further down, and cancel delayed scrolls from a replaced list.
    if (!appending) {
      this.scrollTicket++
      this.restoring = false
    }
    this.articleSource.reloadData(this.articles)
    if (appending || !this.articles.length || this.isLoading) return
    const target = Math.min(this.articles.length - 1, anchor >= 0 ? anchor : this.firstVisible)
    if (target === 0 && !first) return
    const ticket = this.scrollTicket
    this.restoring = true
    setTimeout((): void => {
      if (this.scrollTicket !== ticket) return
      try {
        if (this.articles.length > target && !this.isLoading) {
          this.listScroller.scrollToIndex(target, false, ScrollAlign.START)
          this.onPosition(target)
        }
      } finally {
        this.restoring = false
      }
    }, 16)
  }

  aboutToDisappear(): void {
    this.scrollTicket++
    this.restoring = false
  }

  private setArticleWidth(width: number): void {
    if (width <= 0) return
    this.articleWidth = width
    this.stacked = this.deviceLayout === 1 || width < 560
  }

  private onArticleDeviceChanged(): void {
    this.setArticleWidth(this.articleWidth)
  }

  build() {
    Column() {
      Row() {
        Text(this.feedTitle.length > 0 ? this.feedTitle : $r('app.string.label_article_list'))
          .fontSize(this.ui.title)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        if (this.isRefreshing && !this.isLoading) {
          LoadingProgress()
            .width(18)
            .height(18)
            .margin({ left: 8 })
            .color(this.brandPrimary)
        }
        FeedManagementLink({ open: this.onManageFeeds })
      }
      .width('100%')
      .constraintSize({ minHeight: this.ui.toolbar })
      .padding({ left: this.ui.gutter, right: this.ui.gutter })
      .alignItems(VerticalAlign.Center)

      if (!this.stacked) {
        Row().width('100%').height(1).backgroundColor(this.dividerColor)
        Row() {
          Text($r('app.string.label_title'))
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
            .layoutWeight(1)
          Text($r('app.string.label_author'))
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
            .width(140)
          Text($r('app.string.label_date'))
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
            .width(112)
        }
        .width('100%')
        .constraintSize({ minHeight: 34 })
        .padding({ left: this.ui.gutter, right: this.ui.gutter })
        .alignItems(VerticalAlign.Center)
        .backgroundColor(this.rowHover)
      }

      Row()
        .width('100%')
        .height(1)
        .backgroundColor(this.dividerColor)

      if (this.isLoading) {
        Column() {
          LoadingProgress()
            .width(36)
            .height(36)
            .color(this.brandPrimary)
          Text($r('app.string.empty_loading_articles'))
            .fontSize(this.ui.body)
            .fontColor(this.fontTertiary)
            .margin({ top: 12 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else if (this.errorMessage.length > 0 && !this.articles.length) {
        Column() {
          Text($r('app.string.empty_load_failed'))
            .fontSize(this.ui.title)
            .fontColor(this.fontError)
            .fontWeight(FontWeight.Medium)
          Text(this.errorMessage)
            .fontSize(this.ui.secondary)
            .fontColor(this.fontTertiary)
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 8 })
            .padding({ left: 32, right: 32 })
            .textAlign(TextAlign.Center)
          Text($r('app.string.btn_retry'))
            .fontSize(this.ui.secondary)
            .fontColor(this.fontAccent)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .borderRadius(6)
            .backgroundColor(this.accentBackground)
            .margin({ top: 12 })
            .onClick(() => {
              this.onRetry()
            })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else if (this.articles.length === 0) {
        EmptyState({
          icon: $r('sys.symbol.doc_text'),
          title: $r('app.string.empty_no_articles'),
          subtitle: $r('app.string.empty_no_articles_desc'),
          sceneType: 'no-data',
          animateIcon: true
        })
      } else {
        List({ space: 0, scroller: this.listScroller, initialIndex: Math.min(this.firstVisible, this.articles.length - 1) }) {
          LazyForEach(this.articleSource, (article: RssArticle) => {
            ListItem() {
              ArticleRow({
                article: article,
                stacked: this.stacked,
                selectedArticleId: this.selectedArticleId,
                readingArticleId: this.readingArticleId,
                onArticleClick: (id: number): void => { this.onArticleClick(id) },
                onArticleDoubleClick: (id: number): void => { this.onArticleDoubleClick(id) }
              })
            }
            .bindContextMenu(
              this.articleContextMenuBuilder,
              ResponseType.RightClick,
              {
                onAppear: () => { this.contextMenuArticleId = article.id },
                onDisappear: () => {
                  this.contextMenuArticleId = 0
                }
              }
            )
            .bindContextMenu(
              this.articleContextMenuBuilder,
              ResponseType.LongPress,
              {
                onAppear: () => { this.contextMenuArticleId = article.id },
                onDisappear: () => {
                  this.contextMenuArticleId = 0
                }
              }
            )
          }, (article: RssArticle, index: number) => article.id + ':' + article.feedId + ':' + article.dateAdded +
            ':' + article.inLibrary + ':' + article.feedTitle + ':' + article.isRead)
        }
        .width('100%')
        .layoutWeight(1)
        .divider({ strokeWidth: 1, color: this.dividerColor, startMargin: 16, endMargin: 16 })
        .onScrollIndex((first: number) => {
          if (!this.restoring && first >= 0 && first < this.articles.length) this.onPosition(first)
        })
        .onReachEnd(() => {
          if (this.hasMore && !this.isLoadingMore) {
            this.onLoadMore()
          }
        })
      }

      if (this.articles.length > 0) {
        Row() {
          Text(this.articles.length.toString())
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
          Text($r('app.string.unit_articles'))
            .fontSize(this.ui.caption)
            .fontColor(this.fontTertiary)
          if (this.isLoadingMore) {
            Text($r('app.string.status_loading_more'))
              .fontSize(this.ui.caption)
              .fontColor(this.fontTertiary)
              .margin({ left: 8 })
          } else if (this.hasMore) {
            Text($r('app.string.status_scroll_for_more'))
              .fontSize(this.ui.caption)
              .fontColor(this.fontTertiary)
              .margin({ left: 8 })
          }
        }
        .width('100%')
        .constraintSize({ minHeight: 30 })
        .padding({ left: this.ui.gutter, right: this.ui.gutter })
        .alignItems(VerticalAlign.Center)
        .backgroundColor(this.rowHover)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.componentBackground)
    .onAreaChange((_old: Area, area: Area) => {
      if (typeof area.width === 'number') this.setArticleWidth(area.width)
    })
  }

  private markContextFeedRead(): void {
    // In the combined list the clicked article identifies the feed, not the selected row.
    const target = this.articles.find((item: RssArticle) => item.id === this.contextMenuArticleId)
    if (target && target.feedId > 0) this.onMarkFeedRead(target.feedId)
  }

  @Builder
  articleContextMenuBuilder() {
    Menu() {
      MenuItem({ content: $r('app.string.ctx_view_online') })
        .onClick(() => {
          this.onViewArticleOnline(this.contextMenuArticleId)
        })
      MenuItem({ content: $r('app.string.rss_mark_feed_read') })
        .onClick(() => this.markContextFeedRead())
    }
  }
}
