import { LayoutMetrics } from '../utils/LayoutMetrics'
import { KeyCode } from '@kit.InputKit'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { LiteratureItem } from '../model/LiteratureItem'
import { ReadStatus } from '../model/ReadStatus'
import { AddToCollectionsDialog } from './AddToCollectionsDialog'
import { DBHelper } from '../model/DBHelper'
import { PdfExportResult, PdfExportService } from '../services/PdfExportService'
import { StorageService } from '../services/StorageService'
import { Attachment } from '../model/Attachment'
import common from '@ohos.app.ability.common'
import { EmptyState } from './EmptyState'

/**
 * IDataSource adapter so the article list can use LazyForEach: rows are only
 * built for the visible viewport instead of the whole filtered/sorted page.
 */
class LiteratureListDataSource implements IDataSource {
  private items: Array<LiteratureItem> = []
  private listeners: Array<DataChangeListener> = []

  totalCount(): number {
    return this.items.length
  }

  getData(index: number): LiteratureItem {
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

  reloadData(items: Array<LiteratureItem>): void {
    this.items = items
    for (let i: number = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded()
    }
  }
}

@Component
struct LocalArticleRow {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @ObjectLink @Watch('onArticleChanged') article: LiteratureItem
  @Prop selectedArticleId: number = 0
  @Prop compact: boolean = false
  @Prop narrowTable: boolean = false
  @Prop isTrashView: boolean = false
  onArticleClick: (id: number) => void = () => {}
  onArticleDoubleClick: (id: number) => void = () => {}
  onContextMenuArticle: (id: number) => void = () => {}
  onShowMenu: (id: number) => void = () => {}
  @BuilderParam moreMenuBuilder: () => void

  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontError') pdfColor: string = ''
  @StorageLink('themeErrorBackground') pdfBackground: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeTransparent') transparent: string = ''

  /** True when the article's PDF file is really present in local storage.
   * A false value with hasPrimaryAttachment=true means "cloud only, tap to
   * pull" — the list must not pretend the file is here when it is not. */
  @State pdfOnDevice: boolean = false
  @StorageLink('pdfStoreReadyVersion') @Watch('onPdfReady') pdfStoreReadyVersion: number = 0
  private pdfCheck: number = 0
  private pdfTimer: number = -1

  private onPdfReady(): void {
    // A ZIP batch may signal many times. Refresh mounted rows without
    // resetting the user's page, search or selection.
    if (this.pdfTimer !== -1) return
    this.pdfTimer = setTimeout((): void => {
      this.pdfTimer = -1
      this.refreshPdfOnDevice()
    }, 150)
  }

  aboutToDisappear(): void {
    this.pdfCheck++
    if (this.pdfTimer !== -1) clearTimeout(this.pdfTimer)
    this.pdfTimer = -1
  }

  private lastClickTime: number = 0
  private lastClickedId: number = 0

  aboutToAppear(): void {
    this.refreshPdfOnDevice()
  }

  /** The list reloaded and rebound this row to a new item object: re-check
   * whether its PDF is now really on the device. */
  onArticleChanged(): void {
    this.refreshPdfOnDevice()
  }

  private refreshPdfOnDevice(): void {
    const check: number = ++this.pdfCheck
    const id: number = this.article.id
    this.pdfOnDevice = false
    if (id <= 0) return
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
    if (!context) return
    // Decide from the attachment table + the same path resolver the open
    // flow uses — the legacy item.filePath field is empty for anything
    // imported through the attachment pipeline, which used to hide the icon.
    DBHelper.queryPrimaryAttachment(id)
      .then((attachment: Attachment | null): void => {
        if (check !== this.pdfCheck || id !== this.article.id || attachment === null) return
        const resolved: string = StorageService.resolveAttachmentPath(attachment, context)
        this.pdfOnDevice = resolved.length > 0
      })
      .catch((_e: Error): void => {
        if (check === this.pdfCheck) this.pdfOnDevice = false
      })
  }

  build() {
    // Body, PDF and menu are sibling hit targets. An action must not also
    // select the row or count as the first half of a double click.
    Row() {
      if (this.compact) {
        this.PhoneDetails()
        Column() {
          this.MoreButton()
          if (this.pdfOnDevice) {
            this.PdfButton()
          }
        }
        .width(44)
        .alignItems(HorizontalAlign.Center)
      } else {
        this.TableDetails()
        if (this.pdfOnDevice) {
          this.PdfButton()
        } else {
          Row().width(44)
        }
        this.MoreButton()
      }
    }
    .width('100%')
    .padding({ left: this.compact ? 16 : 12, right: this.compact ? 9 : 6 })
    .alignItems(this.compact ? VerticalAlign.Top : VerticalAlign.Center)
    .backgroundColor(this.selectedArticleId === this.article.id ? this.rowSelected : this.transparent)
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.onContextMenuArticle(this.article.id)
      }
    })
    .onMouse((event: MouseEvent) => {
      if (event.button === MouseButton.Right && event.action === MouseAction.Press) {
        this.onContextMenuArticle(this.article.id)
      }
    })
  }

  @Builder
  PhoneDetails() {
    Column({ space: 4 }) {
      Text(this.article.title.length > 0 ? this.article.title : $r('app.string.no_title'))
        .fontSize(this.ui.title)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.fontPrimary)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      if (this.article.author.length > 0 || this.article.year > 0) {
        Row() {
          if (this.article.author.length > 0) {
            Text(this.article.author)
              .fontSize(this.ui.secondary)
              .fontColor(this.fontSecondary)
              .flexShrink(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          if (this.article.year > 0) {
            Text((this.article.author.length > 0 ? '  ·  ' : '') + this.article.year.toString())
              .fontSize(this.ui.secondary)
              .fontColor(this.fontSecondary)
              .flexShrink(0)
          }
        }
        .width('100%')
      }
      if (this.article.publication.length > 0) {
        Text(this.article.publication)
          .fontSize(this.ui.caption)
          .fontColor(this.fontTertiary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
    }
    .alignItems(HorizontalAlign.Start)
    .justifyContent(FlexAlign.Center)
    .layoutWeight(1)
    .constraintSize({ minHeight: this.pdfOnDevice ? 88 : 64 })
    .padding({ top: this.ui.rowPadding, right: 4, bottom: this.ui.rowPadding })
    .onClick(() => this.openDetails())
  }

  @Builder
  TableDetails() {
    Row() {
      Text(this.article.title.length > 0 ? this.article.title : $r('app.string.no_title'))
        .fontSize(this.ui.body)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.fontPrimary)
        .layoutWeight(5)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding({ right: 8 })

      Text(this.article.author)
        .fontSize(this.ui.secondary)
        .fontColor(this.fontSecondary)
        .layoutWeight(2)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding({ right: 8 })

      if (!this.narrowTable) {
        Text(this.article.publication)
          .fontSize(this.ui.caption)
          .fontColor(this.fontSecondary)
          .layoutWeight(3)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .padding({ right: 8 })
      }

      Text(this.article.year > 0 ? this.article.year.toString() : '')
        .fontSize(this.ui.caption)
        .fontColor(this.fontSecondary)
        .textAlign(TextAlign.Center)
        .width(48)
    }
    .layoutWeight(1)
    .constraintSize({ minHeight: this.ui.tableRow })
    .padding({ top: this.ui.rowPadding, bottom: this.ui.rowPadding })
    .onClick(() => this.openDetails())
  }

  @Builder
  PdfButton() {
    Button({ type: ButtonType.Normal }) {
      Text('PDF')
        .fontSize(this.ui.caption)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.pdfColor)
        .backgroundColor(this.pdfBackground)
        .padding({ left: 5, right: 5, top: 3, bottom: 3 })
        .borderRadius(5)
        .maxLines(1)
    }
    .width(44)
    .height(44)
    .padding(0)
    .backgroundColor(this.transparent)
    .enabled(!this.isTrashView)
    .accessibilityText($r('app.string.ctx_open_pdf'))
    .onClick(() => {
      this.lastClickedId = 0
      if (this.pdfOnDevice && !this.isTrashView) this.onArticleDoubleClick(this.article.id)
    })
  }

  @Builder
  MoreButton() {
    Button({ type: ButtonType.Normal }) {
      Text('···')
        .fontSize(this.ui.heading)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.fontSecondary)
    }
    .width(this.compact ? 44 : 40)
    .height(44)
    .padding(0)
    .backgroundColor(this.transparent)
    .accessibilityText($r('app.string.library_more_actions'))
    .onClick(() => {
      this.lastClickedId = 0
      this.onShowMenu(this.article.id)
    })
    .bindMenu(this.moreMenuBuilder)
  }

  private openDetails(): void {
    const now: number = Date.now()
    if (!this.isTrashView && this.lastClickedId === this.article.id && now - this.lastClickTime < 350) {
      this.lastClickedId = 0
      this.onArticleDoubleClick(this.article.id)
    } else {
      this.lastClickTime = now
      this.lastClickedId = this.article.id
      this.onArticleClick(this.article.id)
    }
  }
}

@Component
export struct LocalArticleTable {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @Link @Watch('onArticlesChanged') articles: Array<LiteratureItem>
  @Prop selectedArticleId: number = 0
  @Prop feedTitle: ResourceStr = ''
  @Prop hasCustomTitle: boolean = false
  @Prop isTrashView: boolean = false
  @Prop hasMore: boolean = false
  @Prop isLoadingMore: boolean = false
  @Prop @Watch('onSearchChanged') searchQuery: string = ''
  onSearchChange: (value: string) => void = () => {}
  onGlobalSearch: () => void = () => {}
  private inputFocused: boolean = false
  private keyCursor: number = 0
  private confirming: boolean = false
  private disposed: boolean = false
  @State sortField: string = 'dateAdded'
  @State sortAscending: boolean = false
  @State displayedArticles: Array<LiteratureItem> = []
  private articleSource: LiteratureListDataSource = new LiteratureListDataSource()
  onArticleClick: (id: number) => void = () => {}
  onArticleDoubleClick: (id: number) => void = () => {}
  onMarkArticleReadStatus: (id: number, status: ReadStatus) => void = () => {}
  onDeleteArticle: (id: number) => void = () => {}
  onRestoreArticle: (id: number) => void = () => {}
  onPermanentlyDeleteArticle: (id: number) => void = () => {}
  onEmptyTrash: () => void = () => {}
  onViewArticleOnline: (id: number) => void = () => {}
  onEditArticle: (id: number) => void = () => {}
  @Prop @Watch('restoreOrder') initialYearOrder: number = 0
  @Prop databaseTitleOrder: boolean = false
  @Prop @Watch('restoreOrder') recentlyRead: boolean = false
  onOrderChange?: (order: number) => void
  onYearOrderChange: (order: number) => void = () => {}
  onOpenContainingFolder: (id: number) => void = () => {}
  onBatchFillAuthors: () => void = () => {}
  onExportArticlesCitation: (articleIds: Array<number>) => void = () => {}
  onUploadPdfToCollection: (collectionId: number) => void = () => {}
  onAttachPdfToArticle: (articleId: number) => void = () => {}
  onAiSummary: (id: number) => void = () => {}
  onLoadMore: () => void = () => {}
  @Prop currentCollectionId: number = 0
  @Prop @Watch('onFocusSearchChanged') focusSearchTrigger: number = 0
  @State compact: boolean = true
  @StorageProp('deviceLayout') @Watch('onListDeviceChanged') deviceLayout: number = 0
  private listWidth: number = 0
  private listHeight: number = 0
  @State narrowTable: boolean = false
  @State searchOpen: boolean = false
  @State shortPanel: boolean = false
  private collectionDialog: CustomDialogController | null = null
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''

  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeRowHover') rowHover: string = ''
  @StorageLink('themeErrorBackground') errorBackground: string = ''
  // US5 toggle (change 4, SC-010): mirrors AppStorage('aiEnabled'). Gates the
  // "AI summary" context-menu entry — the AI entry of the Index page. When
  // the user switches AI off in the config dialog, the AppStorage change
  // propagates here instantly (SC-011) and the menu item stops rendering.
  @StorageLink('aiEnabled') aiEnabled: boolean = false

  private listScroller: Scroller = new Scroller()
  @State contextMenuArticleId: number = 0
  @State private exportingPdf: boolean = false
  // @SuppressWarnings syscap
  private searchInputController: TextInputController = new TextInputController()

  aboutToAppear(): void {
    this.disposed = false
    this.restoreOrder()
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.keyCursor = 0
  }

  private restoreOrder(): void {
    this.sortField = this.recentlyRead && Math.abs(this.initialYearOrder) === 4 ? 'lastRead' :
      Math.abs(this.initialYearOrder) === 2 ? 'title' :
      Math.abs(this.initialYearOrder) === 1 ? 'year' : 'dateAdded'
    this.sortAscending = this.initialYearOrder > 0
    this.updateDisplayedArticles()
  }

  private firstVisible: number = 0

  private onArticlesChanged(): void {
    const anchor = this.firstVisible > 0 ? this.displayedArticles[this.firstVisible] : undefined
    this.updateDisplayedArticles()
    if (!anchor) return
    const next = this.displayedArticles.findIndex((row: LiteratureItem): boolean => row.id === anchor.id)
    if (next >= 0 && next !== this.firstVisible) this.listScroller.scrollToIndex(next, false, ScrollAlign.START)
  }

  // LazyForEach can reuse a cached row when a cloud merge replaces the
  // observed object without changing its ID or modification timestamp.
  private visibleRowKey(item: LiteratureItem): string {
    return item.id.toString() + ':' + item.year.toString() + ':' +
      JSON.stringify([item.title, item.author, item.publication])
  }

  private onFocusSearchChanged(): void {
    if (this.focusSearchTrigger > 0) {
      this.searchOpen = true
      this.searchInputController.caretPosition(0)
    }
  }

  private onSearchChanged(): void {
    this.keyCursor = 0
    if (this.displayedArticles.length > 0) this.listScroller.scrollToIndex(0)
    this.updateDisplayedArticles()
  }

  private updateDisplayedArticles(): void {
    let result: Array<LiteratureItem> = []
    for (let i: number = 0; i < this.articles.length; i++) {
      result.push(this.articles[i])
    }

    if (this.searchQuery.trim().length > 0) {
      const query: string = this.searchQuery.trim().toLowerCase()
      const filtered: Array<LiteratureItem> = []
      for (let i: number = 0; i < result.length; i++) {
        const item: LiteratureItem = result[i]
        if (DBHelper.matchesLibrarySearch(item, query)) {
          filtered.push(item)
        }
      }
      result = filtered
    }

    if (this.sortField === 'lastRead') {
      // The query is already ordered by pdf_reading_states.lastReadTime.
      if (this.sortAscending) result.reverse()
    } else if (this.sortField === 'year') {
      result.sort((a: LiteratureItem, b: LiteratureItem): number => {
        const yearA: number = a.year > 0 ? a.year : 0
        const yearB: number = b.year > 0 ? b.year : 0
        if (yearA === yearB) return b.id - a.id
        if (!yearA || !yearB) return yearA ? -1 : 1
        return this.sortAscending ? yearA - yearB : yearB - yearA
      })
    } else if (this.sortField === 'title' && !this.databaseTitleOrder) {
      result.sort((a: LiteratureItem, b: LiteratureItem): number => {
        const compared: number = a.title.localeCompare(b.title)
        if (compared === 0) {
          return this.sortAscending ? a.id - b.id : b.id - a.id
        }
        return this.sortAscending ? compared : -compared
      })
    } else if (this.sortField !== 'title') {
      result.sort((a: LiteratureItem, b: LiteratureItem): number => {
        const aTime: number = this.isTrashView ? a.deletedAt : a.dateAdded
        const bTime: number = this.isTrashView ? b.deletedAt : b.dateAdded
        const compared: number = aTime - bTime
        if (compared === 0) {
          return this.sortAscending ? a.id - b.id : b.id - a.id
        }
        return this.sortAscending ? compared : -compared
      })
    }
    this.displayedArticles = result
    this.articleSource.reloadData(result)
  }

  @Builder
  LibrarySearch() {
    Row({ space: 6 }) {
      SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(15).fontColor([this.fontSecondary])
      TextInput({ placeholder: this.isTrashView ? $r('app.string.ph_search_trash') :
        $r('app.string.ph_search_literature'), text: this.searchQuery, controller: this.searchInputController })
        .id('localArticleSearchInput')
        .fontSize(this.ui.secondary).fontColor(this.fontPrimary)
        .layoutWeight(1).height(this.ui.control).padding(0)
        .backgroundColor(Color.Transparent)
        .onFocus(() => { this.inputFocused = true })
        .onBlur(() => { this.inputFocused = false })
        .onChange((value: string) => this.onSearchChange(value))
      if (this.searchQuery.length > 0) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.xmark_circle_fill')).fontSize(16).fontColor([this.fontSecondary])
        }
        .width(30).height(30).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.import_clear_search'))
        .onClick(() => this.onSearchChange(''))
      }
    }
    .backgroundColor(this.inputBackground).borderRadius(9)
    .padding({ left: 10, right: 4 }).height(this.ui.control)
    .width(this.compact || this.shortPanel ? '100%' : '38%')
  }

  @Builder
  SortMenu() {
    Menu() {
      if (this.recentlyRead) {
        MenuItem({ content: $r('app.string.nav_recently_read') }).onClick(() => this.setSortField('lastRead'))
      }
      MenuItem({ content: this.isTrashView ? $r('app.string.sort_delete_time') : $r('app.string.sort_add_time') })
        .onClick(() => this.setSortField('dateAdded'))
      MenuItem({ content: $r('app.string.label_title') })
        .onClick(() => this.setSortField('title'))
      MenuItem({ content: $r('app.string.library_sort_year') })
        .onClick(() => this.setSortField('year'))
    }
  }

  @Builder
  SortControl() {
    Row() {
      Button({ type: ButtonType.Normal }) {
        Row({ space: 3 }) {
          Text(this.sortField === 'lastRead' ? $r('app.string.nav_recently_read') :
            this.sortField === 'year' ? $r('app.string.library_sort_year') :
            this.sortField === 'title' ? $r('app.string.label_title') :
            this.isTrashView ? $r('app.string.sort_delete_time') : $r('app.string.sort_add_time'))
            .fontSize(this.ui.caption).fontColor(this.fontSecondary)
          Text(this.sortAscending ? '↑' : '↓').fontSize(this.ui.body).fontColor(this.fontAccent)
            .accessibilityText(this.sortAscending ? $r('app.string.library_sort_asc') :
              $r('app.string.library_sort_desc'))
        }
      }
      .height(32).padding({ left: 4, right: 4 }).backgroundColor(Color.Transparent)
      .onClick(() => this.setSortField(this.sortField))
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([this.fontSecondary])
      }
      .width(32).height(32).padding(0).backgroundColor(this.inputBackground)
      .accessibilityText($r('app.string.filter_sort_label'))
      .bindMenu(this.SortMenu)
    }
  }

  @Builder
  ArticleCount() {
    Row() {
      Text(this.displayedArticles.length.toString() + (this.hasMore ? '+' : ''))
        .fontSize(this.ui.caption).fontColor(this.fontSecondary)
      Text($r('app.string.unit_articles')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
    }
  }

  @Builder
  private shortHeader() {
    Row({ space: 5 }) {
      Row() { this.LibrarySearch() }.layoutWeight(1)
      if (this.isTrashView) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.trash')).fontSize(16).fontColor([this.fontError])
        }.width(this.ui.control).height(this.ui.control).padding(0)
          .backgroundColor(this.errorBackground).enabled(this.articles.length > 0)
          .bindTips($r('app.string.clear_trash')).accessibilityText($r('app.string.clear_trash'))
          .onClick(() => this.onEmptyTrash())
      } else {
        Button(PreferencesUtil.isAppLanguageZh() ? '筛选' : 'Filters')
          .fontSize(this.ui.caption).height(this.ui.control).padding({ left: 6, right: 6 }).borderRadius(8)
          .fontColor(this.fontAccent).backgroundColor(this.inputBackground)
          .accessibilityText(PreferencesUtil.isAppLanguageZh() ? '全库搜索与筛选' : 'Search and filter library')
          .onClick(() => this.onGlobalSearch())
      }
      if (this.isLoadingMore) {
        LoadingProgress().width(18).height(18).color(this.fontAccent)
      } else {
        this.ArticleCount()
      }
      if (this.compact) {
        Button(this.sortAscending ? '↑' : '↓', { type: ButtonType.Circle })
          .width(this.ui.control).height(this.ui.control).fontSize(this.ui.title).padding(0)
          .backgroundColor(this.inputBackground).fontColor(this.fontPrimary)
          .bindTips($r('app.string.filter_sort_label')).accessibilityText($r('app.string.filter_sort_label'))
          .bindMenu(this.SortMenu)
      } else {
        this.SortControl()
      }
    }.width('100%').constraintSize({ minHeight: this.ui.toolbar }).padding({ left: 6, right: 6 })
      .bindContextMenu(this.listContextMenuBuilder, ResponseType.RightClick)
      .bindContextMenu(this.listContextMenuBuilder, ResponseType.LongPress)
    Divider().color(this.dividerColor)
  }

  @Builder
  LibraryHeader() {
    Row({ space: 6 }) {
      Text(this.hasCustomTitle && this.feedTitle !== '' ? this.feedTitle : $r('app.string.nav_my_library'))
        .fontSize(this.ui.heading).fontWeight(FontWeight.Bold)
        .fontColor(this.fontPrimary).layoutWeight(1)
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (this.isTrashView && this.articles.length > 0) {
        Button($r('app.string.clear_trash'))
          .fontSize(this.ui.caption).height(30).padding({ left: 10, right: 10 })
          .backgroundColor(this.errorBackground).fontColor(this.fontError)
          .borderRadius(8).onClick(() => this.onEmptyTrash())
      }
      if (this.compact) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph(this.searchOpen || this.searchQuery.length > 0 ? $r('sys.symbol.xmark') :
            $r('sys.symbol.magnifyingglass')).fontSize(18).fontColor([this.fontPrimary])
        }
        .width(this.ui.control).height(this.ui.control).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText(this.searchOpen || this.searchQuery.length > 0 ? $r('app.string.btn_close') :
          $r('app.string.ph_search_literature'))
        .onClick(() => {
          this.searchOpen = !this.searchOpen && this.searchQuery.length === 0
          if (this.searchQuery.length > 0) this.onSearchChange('')
        })
      } else {
        this.LibrarySearch()
      }
      if (!this.isTrashView) {
        Button(PreferencesUtil.isAppLanguageZh() ? '筛选' : 'Filters')
          .fontSize(this.ui.caption).height(this.ui.control).padding({ left: 9, right: 9 }).borderRadius(9)
          .fontColor(this.fontAccent).backgroundColor(this.inputBackground)
          .accessibilityText(PreferencesUtil.isAppLanguageZh() ? '全库搜索与筛选' : 'Search and filter library')
          .onClick(() => this.onGlobalSearch())
      }
    }
    .width('100%').constraintSize({ minHeight: this.ui.toolbar }).padding({ left: this.ui.gutter, right: 12 })
    .bindContextMenu(this.listContextMenuBuilder, ResponseType.RightClick)
    .bindContextMenu(this.listContextMenuBuilder, ResponseType.LongPress)

    if (this.compact && (this.searchOpen || this.searchQuery.length > 0)) {
      Row() { this.LibrarySearch() }.width('100%').padding({ left: 14, right: 14 })
    }
    if (this.compact) {
      Row() {
        this.ArticleCount()
        Blank()
        this.SortControl()
      }
      .width('100%').constraintSize({ minHeight: this.ui.control }).padding({ left: this.ui.gutter, right: 12 })
    } else {
      Row() {
        Text($r('app.string.label_title')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
          .layoutWeight(5).padding({ right: 8 })
          .onClick(() => this.setSortField('title'))
        Text($r('app.string.label_author')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
          .layoutWeight(2).padding({ right: 8 }).maxLines(1)
        if (!this.narrowTable) {
          Text($r('app.string.library_journal')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
            .layoutWeight(3).padding({ right: 8 }).maxLines(1)
        }
        Button({ type: ButtonType.Normal }) {
          Row({ space: 2 }) {
            Text($r('app.string.library_sort_year')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
            if (this.sortField === 'year') {
              Text(this.sortAscending ? '↑' : '↓').fontSize(this.ui.secondary).fontColor(this.fontAccent)
            }
          }
        }
        .width(48).height(34).padding(0).backgroundColor(Color.Transparent)
        .onClick(() => this.setSortField('year'))
        Text('PDF').width(44).fontSize(this.ui.caption).fontColor(this.fontSecondary).textAlign(TextAlign.Center)
        Row().width(40)
      }
      .width('100%').constraintSize({ minHeight: this.ui.control }).backgroundColor(this.rowHover).padding({ left: 12, right: 6 })
    }
    Divider().color(this.dividerColor)
  }

  private async confirmKeyboardDelete(item: LiteratureItem): Promise<void> {
    if (this.confirming || this.isTrashView || this.disposed) return
    this.confirming = true
    const id = item.id
    const stamp = item.dateAdded
    const title = item.title
    try {
      const choice = await this.getUIContext().getPromptAction().showDialog({
        title: $r('app.string.ctx_move_to_trash'), message: title || $r('app.string.no_title'),
        buttons: [{ text: $r('app.string.btn_cancel'), color: this.fontSecondary },
          { text: $r('app.string.ctx_move_to_trash'), color: this.fontError }]
      })
      if (choice.index !== 1 || this.disposed || this.isTrashView || this.selectedArticleId !== id) return
      if (this.displayedArticles.some((row: LiteratureItem) =>
        row.id === id && row.dateAdded === stamp && row.title === title)) this.onDeleteArticle(id)
    } catch (_) {
      // A dismissed confirmation must have no effect.
    } finally {
      this.confirming = false
    }
  }

  private listKey(event: KeyEvent): boolean {
    if (event.type !== KeyType.Down || this.inputFocused || this.confirming || this.disposed ||
      !this.displayedArticles.length || event.getModifierKeyState?.(['Ctrl']) ||
      event.getModifierKeyState?.(['Alt']) || event.getModifierKeyState?.(['Shift'])) return false
    const id = this.keyCursor || this.selectedArticleId
    const current = this.displayedArticles.findIndex((row: LiteratureItem) => row.id === id)
    const step = event.keyCode === KeyCode.KEYCODE_DPAD_DOWN ? 1 :
      event.keyCode === KeyCode.KEYCODE_DPAD_UP ? -1 : 0
    if (step) {
      const last = this.displayedArticles.length - 1
      const next = current < 0 ? Math.min(this.firstVisible, last) : Math.max(0, Math.min(current + step, last))
      this.keyCursor = this.displayedArticles[next].id
      this.listScroller.scrollToIndex(next, false, ScrollAlign.CENTER)
      this.onArticleClick(this.keyCursor)
      if (next === last && this.hasMore && !this.isLoadingMore) this.onLoadMore()
      return true
    }
    if (current < 0 || this.isTrashView || id !== this.selectedArticleId) return false
    if (event.keyCode === KeyCode.KEYCODE_ENTER) {
      this.onArticleDoubleClick(id)
      return true
    }
    if (event.keyCode === KeyCode.KEYCODE_FORWARD_DEL || event.keyCode === KeyCode.KEYCODE_DEL) {
      this.confirmKeyboardDelete(this.displayedArticles[current])
      return true
    }
    return false
  }

  private setListWidth(width: number): void {
    if (width <= 0) return
    this.listWidth = width
    this.compact = this.deviceLayout === 1 || width < 410
    this.narrowTable = width < 480
  }

  private onListDeviceChanged(): void {
    this.measureList(this.listWidth, this.listHeight)
  }

  private measureList(width: number, height: number): void {
    this.setListWidth(width)
    if (height <= 0) return
    this.listHeight = height
    const short = height < (this.compact ? 272 : 220)
    if (this.shortPanel !== short) {
      this.shortPanel = short
      this.inputFocused = false
    }
  }

  build() {
    Column() {
      if (this.shortPanel) {
        this.shortHeader()
      } else {
        this.LibraryHeader()
      }

      if (this.displayedArticles.length === 0) {
        EmptyState({
          icon: this.isTrashView ? $r('sys.symbol.trash') : $r('sys.symbol.doc_text'),
          title: this.searchQuery.length > 0 ? $r('app.string.empty_no_search_results') :
            (this.isTrashView ? $r('app.string.empty_trash') : $r('app.string.empty_no_literature')),
          subtitle: this.searchQuery.length > 0 ? $r('app.string.empty_try_other_keywords') :
            (this.isTrashView ? $r('app.string.empty_trash_desc') : $r('app.string.empty_library_drag_hint')),
          actionLabel: '',
          showAction: false,
          sceneType: 'no-data',
          animateIcon: true
        })
      } else {
        List({ space: 0, scroller: this.listScroller }) {
          LazyForEach(this.articleSource, (article: LiteratureItem) => {
            ListItem() {
              LocalArticleRow({
                article: article,
                compact: this.compact,
                narrowTable: this.narrowTable,
                moreMenuBuilder: this.moreMenu,
                onShowMenu: (id: number): void => { this.contextMenuArticleId = id },
                selectedArticleId: this.selectedArticleId,
                onArticleClick: (id: number): void => { this.keyCursor = 0; this.onArticleClick(id) },
                onArticleDoubleClick: (id: number): void => { this.onArticleDoubleClick(id) },
                onContextMenuArticle: (id: number): void => { this.contextMenuArticleId = id },
                isTrashView: this.isTrashView
              })
            }
            .id('local_article_' + article.id.toString())
            .bindContextMenu(
              this.articleContextMenuBuilder,
              ResponseType.RightClick
            )
            .bindContextMenu(
              this.articleContextMenuBuilder,
              ResponseType.LongPress,
              {
                onDisappear: () => {
                  this.contextMenuArticleId = 0
                }
              }
            )
          }, (article: LiteratureItem) => this.visibleRowKey(article))
        }
        .width('100%')
        .layoutWeight(1)
        .divider({ strokeWidth: 1, color: this.dividerColor, startMargin: 16, endMargin: 16 })
        .focusable(true)
        .onBlur(() => { this.keyCursor = 0 })
        .onKeyEvent((event: KeyEvent) => this.listKey(event))
        .onScrollIndex((first: number) => { this.firstVisible = first })
        .onReachEnd(() => {
          if (this.hasMore && !this.isLoadingMore) {
            this.onLoadMore()
          }
        })
      }

      if (!this.shortPanel && (!this.compact || this.isLoadingMore || this.hasMore)) {
        Row({ space: 8 }) {
          if (!this.compact) {
            this.ArticleCount()
          }
          if (this.isLoadingMore || this.hasMore) {
            Text(this.isLoadingMore ? $r('app.string.status_loading_more') : $r('app.string.status_scroll_for_more'))
              .fontSize(this.ui.caption).fontColor(this.fontTertiary).layoutWeight(1).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          } else {
            Blank()
          }
          if (!this.compact) {
            this.SortControl()
          }
        }
        .width('100%').constraintSize({ minHeight: this.compact ? 30 : 36 })
        .padding({ left: 14, right: 10 }).backgroundColor(this.rowHover)
      }
    }
    .width('100%').height('100%')
    .backgroundColor(this.componentBackground)
    .onAreaChange((_old: Area, area: Area) => {
      if (typeof area.width === 'number' && typeof area.height === 'number') {
        this.measureList(area.width, area.height)
      }
    })
  }

  @LocalBuilder
  moreMenu() {
    this.articleContextMenuBuilder()
  }

  @Builder
  articleContextMenuBuilder() {
    Menu() {
      if (this.isTrashView) {
         MenuItem({ content: $r('app.string.ctx_restore') })
          .onClick(() => {
            this.onRestoreArticle(this.contextMenuArticleId)
          })
         MenuItem({ content: $r('app.string.btn_permanent_delete') })
          .onClick(() => {
            this.onPermanentlyDeleteArticle(this.contextMenuArticleId)
          })
      } else {
         MenuItem({ content: $r('app.string.ctx_open_pdf') })
          .onClick(() => {
            this.onArticleDoubleClick(this.contextMenuArticleId)
          })
         MenuItem({ content: this.exportingPdf ? $r('app.string.msg_pdf_exporting') : $r('app.string.ctx_export_pdf') })
          .enabled(!this.exportingPdf)
          .onClick(() => { this.exportPdf(this.contextMenuArticleId) })
         MenuItem({ content: $r('app.string.ctx_attach_pdf_to_article') })
          .onClick(() => {
            this.onAttachPdfToArticle(this.contextMenuArticleId)
          })
         MenuItem({ content: $r('app.string.ctx_edit_info') })
          .onClick(() => {
            this.onEditArticle(this.contextMenuArticleId)
          })
         MenuItem({ content: $r('app.string.ctx_add_to_category') })
          .onClick(() => {
            this.openCollectionDialog(this.contextMenuArticleId)
          })
         MenuItem({ content: $r('app.string.ctx_view_online') })
          .onClick(() => {
            this.onViewArticleOnline(this.contextMenuArticleId)
          })
         MenuItem({ content: $r('app.string.ctx_open_folder') })
          .onClick(() => {
            this.onOpenContainingFolder(this.contextMenuArticleId)
          })
         MenuItem({ content: $r('app.string.ctx_export_citation') })
           .onClick(() => {
             this.onExportArticlesCitation([this.contextMenuArticleId])
           })
         // US5 toggle (change 4, SC-010): AI disabled -> the "AI summary"
         // entry is not rendered at all (SC-010 "100% hidden").
         if (this.aiEnabled) {
           MenuItem({ content: $r('app.string.ctx_ai_summary') })
             .onClick(() => {
               this.onAiSummary(this.contextMenuArticleId)
             })
         }
         MenuItem({ content: $r('app.string.ctx_move_to_trash') })
          .onClick(() => {
            this.onDeleteArticle(this.contextMenuArticleId)
          })
      }
    }
  }

  @Builder
  listContextMenuBuilder() {
    Menu() {
      MenuItem({ content: this.currentCollectionId > 0 ?
        $r('app.string.ctx_upload_pdf_to_current_category') :
        $r('app.string.ctx_upload_pdf_to_library') })
        .enabled(!this.isTrashView)
        .onClick(() => {
          if (!this.isTrashView) {
            this.onUploadPdfToCollection(this.currentCollectionId)
          }
        })
    }
  }

  private pdfExportMessage(message: Resource): void {
    if (this.disposed) return
    try {
      this.getUIContext().getPromptAction().showToast({ message })
    } catch (_closed) {}
  }

  private async exportPdf(id: number): Promise<void> {
    if (this.disposed || this.exportingPdf || this.isTrashView) return
    const article = this.findArticle(id)
    if (!article) {
      this.pdfExportMessage($r('app.string.msg_pdf_export_changed'))
      return
    }
    this.exportingPdf = true
    let result: PdfExportResult = 'failed'
    let timer: number = -1
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      result = await PdfExportService.save(id, article.dateAdded, context, (): boolean => !this.disposed, () => {
        timer = setTimeout(() => this.pdfExportMessage($r('app.string.msg_pdf_exporting')), 500)
      })
    } catch (_unavailable) {
      result = 'failed'
    } finally {
      if (timer !== -1) clearTimeout(timer)
      this.exportingPdf = false
    }
    if (result === 'cancelled') return
    this.pdfExportMessage(result === 'saved' ? $r('app.string.msg_pdf_exported') :
      result === 'missing' ? $r('app.string.msg_pdf_export_missing') :
      result === 'invalid' ? $r('app.string.msg_pdf_export_invalid') :
      result === 'changed' ? $r('app.string.msg_pdf_export_changed') :
      result === 'exists' ? $r('app.string.msg_pdf_export_exists') : $r('app.string.msg_pdf_export_failed'))
  }

  private openCollectionDialog(id: number): void {
    const article: LiteratureItem | null = this.findArticle(id)
    if (this.isTrashView || !article) return
    this.collectionDialog = new CustomDialogController({
      builder: AddToCollectionsDialog({ articleId: id, articleTitle: article.title }),
      alignment: this.ui.compactWindow ? DialogAlignment.Bottom : DialogAlignment.Center,
      customStyle: true,
      autoCancel: false
    })
    this.collectionDialog.open()
  }

  private findArticle(id: number): LiteratureItem | null {
    for (let i: number = 0; i < this.displayedArticles.length; i++) {
      if (this.displayedArticles[i].id === id) {
        return this.displayedArticles[i]
      }
    }
    return null
  }

  private setSortField(field: string): void {
    const wasYear: boolean = this.sortField === 'year'
    if (this.sortField === field) {
      this.sortAscending = !this.sortAscending
    } else {
      this.sortField = field
      this.sortAscending = field === 'title'
    }
    if (this.onOrderChange) {
      this.onOrderChange(field === 'lastRead' ? (this.sortAscending ? 4 : -4) :
        field === 'year' ? (this.sortAscending ? 1 : -1) :
        field === 'title' ? (this.sortAscending ? 2 : -2) : (this.sortAscending ? 3 : 0))
    } else if (field === 'year' || wasYear) {
      this.onYearOrderChange(field === 'year' ? (this.sortAscending ? 1 : -1) : 0)
    }
    if (this.displayedArticles.length > 0) this.listScroller.scrollToIndex(0)
    this.updateDisplayedArticles()
  }

  private getContextReadLabel(): ResourceStr {
    const article: LiteratureItem | null = this.findArticle(this.contextMenuArticleId)
    if (article === null) { return $r('app.string.status_mark_read') }
    if (article.readStatus === ReadStatus.Unread) { return $r('app.string.status_mark_reading') }
    if (article.readStatus === ReadStatus.Reading) { return $r('app.string.status_mark_read') }
    return $r('app.string.status_mark_unread')
  }
}
