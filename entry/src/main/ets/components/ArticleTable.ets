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
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeTransparent') transparent: string = ''
  @ObjectLink article: RssArticle
  @Prop selectedArticleId: number = 0
  onArticleClick: (id: number) => void = () => {}
  onArticleDoubleClick: (id: number) => void = () => {}
  onContextMenuArticle: (id: number, isRead: boolean) => void = () => {}

  private lastClickTime: number = 0
  private lastClickedId: number = 0

  build() {
    Row() {
      Text(this.article.title.length > 0 ? this.article.title : $r('app.string.no_title'))
        .fontSize(13)
        .fontColor(this.article.isRead ? this.fontTertiary : this.fontPrimary)
        .fontWeight(this.article.isRead ? FontWeight.Normal : FontWeight.Bold)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding({ right: 8 })

      Text(this.article.author)
        .fontSize(12)
        .fontColor(this.article.isRead ? this.fontDisabled : this.fontSecondary)
        .width(140)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .flexShrink(0)

      Text(RssParser.formatDate(this.article.publishDate))
        .fontSize(12)
        .fontColor(this.article.isRead ? this.fontDisabled : this.fontTertiary)
        .width(90)
        .flexShrink(0)
    }
    .width('100%')
    .height(40)
    .padding({ left: 16, right: 16 })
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
    .onMouse((event: MouseEvent) => {
      if (event.button === MouseButton.Right && event.action === MouseAction.Press) {
        this.onContextMenuArticle(this.article.id, this.article.isRead)
      }
    })
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.onContextMenuArticle(this.article.id, this.article.isRead)
      }
    })
  }
}

@Component
export struct ArticleTable {
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeTransparent') transparent: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeRowHover') rowHover: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @Link @Watch('onArticlesChanged') articles: Array<RssArticle>
  @Prop selectedArticleId: number = 0
  @Prop isRefreshing: boolean = false
  @Prop isLoading: boolean = false
  @Prop hasMore: boolean = false
  @Prop isLoadingMore: boolean = false
  @Prop errorMessage: string = ''
  @Prop feedTitle: string = ''
  onArticleClick: (id: number) => void = () => {}
  onArticleDoubleClick: (id: number) => void = () => {}
  onRefresh: () => void = () => {}
  onMarkAllRead: () => void = () => {}
  onMarkArticleRead: (id: number) => void = () => {}
  onViewArticleOnline: (id: number) => void = () => {}
  onLoadMore: () => void = () => {}

  private listScroller: Scroller = new Scroller()
  private articleSource: RssArticleListDataSource = new RssArticleListDataSource()
  @State contextMenuArticleId: number = 0
  @State contextMenuArticleIsRead: boolean = false

  aboutToAppear(): void {
    this.articleSource.reloadData(this.articles)
  }

  private onArticlesChanged(): void {
    this.articleSource.reloadData(this.articles)
  }

  build() {
    Column() {
      Row() {
        Text(this.feedTitle.length > 0 ? this.feedTitle : $r('app.string.label_article_list'))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.fontPrimary)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        if (this.isRefreshing || this.isLoading) {
          LoadingProgress()
            .width(18)
            .height(18)
            .margin({ right: 8 })
            .color(this.brandPrimary)
        }

        Text($r('app.string.btn_refresh'))
          .fontSize(13)
          .fontColor(this.fontAccent)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .borderRadius(6)
          .backgroundColor(this.accentBackground)
          .onClick(() => {
            this.onRefresh()
          })

        Text($r('app.string.btn_mark_all_read'))
          .fontSize(13)
          .fontColor(this.fontSecondary)
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .margin({ left: 8 })
          .borderRadius(6)
          .backgroundColor(this.buttonSecondaryBg)
          .onClick(() => {
            this.onMarkAllRead()
          })
      }
      .width('100%')
      .height(40)
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)

      Row()
        .width('100%')
        .height(1)
        .backgroundColor(this.dividerColor)

      Row() {
        Text($r('app.string.label_title'))
          .fontSize(12)
          .fontColor(this.fontTertiary)
          .layoutWeight(1)
        Text($r('app.string.label_author'))
          .fontSize(12)
          .fontColor(this.fontTertiary)
          .width(140)
        Text($r('app.string.label_date'))
          .fontSize(12)
          .fontColor(this.fontTertiary)
          .width(90)
      }
      .width('100%')
      .height(28)
      .padding({ top: 8, left: 16, right: 16, bottom: 0 })
      .alignItems(VerticalAlign.Center)
      .backgroundColor(this.rowHover)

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
            .fontSize(14)
            .fontColor(this.fontTertiary)
            .margin({ top: 12 })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else if (this.errorMessage.length > 0) {
        Column() {
          Text($r('app.string.empty_load_failed'))
            .fontSize(16)
            .fontColor(this.fontError)
            .fontWeight(FontWeight.Medium)
          Text(this.errorMessage)
            .fontSize(13)
            .fontColor(this.fontTertiary)
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 8 })
            .padding({ left: 32, right: 32 })
            .textAlign(TextAlign.Center)
          Text($r('app.string.btn_retry'))
            .fontSize(13)
            .fontColor(this.fontAccent)
            .padding({ left: 12, right: 12, top: 6, bottom: 6 })
            .borderRadius(6)
            .backgroundColor(this.accentBackground)
            .margin({ top: 12 })
            .onClick(() => {
              this.onRefresh()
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
          actionLabel: $r('app.string.btn_sync_now'),
          showAction: true,
          sceneType: 'no-data',
          animateIcon: true,
          onAction: (): void => {
            this.onRefresh()
          }
        })
      } else {
        List({ space: 0, scroller: this.listScroller }) {
          LazyForEach(this.articleSource, (article: RssArticle) => {
            ListItem() {
              ArticleRow({
                article: article,
                selectedArticleId: this.selectedArticleId,
                onArticleClick: (id: number): void => { this.onArticleClick(id) },
                onArticleDoubleClick: (id: number): void => { this.onArticleDoubleClick(id) },
                onContextMenuArticle: (id: number, isRead: boolean): void => {
                  this.contextMenuArticleId = id
                  this.contextMenuArticleIsRead = isRead
                }
              })
            }
            .bindContextMenu(
              this.articleContextMenuBuilder,
              ResponseType.RightClick,
              {
                onDisappear: () => {
                  this.contextMenuArticleId = 0
                  this.contextMenuArticleIsRead = false
                }
              }
            )
            .bindContextMenu(
              this.articleContextMenuBuilder,
              ResponseType.LongPress,
              {
                onDisappear: () => {
                  this.contextMenuArticleId = 0
                  this.contextMenuArticleIsRead = false
                }
              }
            )
          }, (article: RssArticle, index: number) => article.id.toString())
        }
        .width('100%')
        .layoutWeight(1)
        .divider({ strokeWidth: 1, color: this.dividerColor, startMargin: 16, endMargin: 16 })
        .onReachEnd(() => {
          if (this.hasMore && !this.isLoadingMore) {
            this.onLoadMore()
          }
        })
      }

      if (this.articles.length > 0) {
        Row() {
          Text(this.articles.length.toString())
            .fontSize(11)
            .fontColor(this.fontTertiary)
          Text($r('app.string.unit_articles'))
            .fontSize(11)
            .fontColor(this.fontTertiary)
          if (this.isLoadingMore) {
            Text($r('app.string.status_loading_more'))
              .fontSize(11)
              .fontColor(this.fontTertiary)
              .margin({ left: 8 })
          } else if (this.hasMore) {
            Text($r('app.string.status_scroll_for_more'))
              .fontSize(11)
              .fontColor(this.fontTertiary)
              .margin({ left: 8 })
          }
        }
        .width('100%')
        .height(24)
        .padding({ left: 16, right: 16 })
        .alignItems(VerticalAlign.Center)
        .backgroundColor(this.rowHover)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.componentBackground)
  }

  @Builder
  articleContextMenuBuilder() {
    Menu() {
      MenuItem({ content: this.contextMenuArticleIsRead ? $r('app.string.ctx_mark_unread') : $r('app.string.ctx_mark_read') })
        .onClick(() => {
          this.onMarkArticleRead(this.contextMenuArticleId)
        })
      MenuItem({ content: $r('app.string.ctx_view_online') })
        .onClick(() => {
          this.onViewArticleOnline(this.contextMenuArticleId)
        })
    }
  }
}
