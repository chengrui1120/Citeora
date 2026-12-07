import { LiteratureItem } from '../model/LiteratureItem'
import { ReadStatus } from '../model/ReadStatus'
import { Collection } from '../model/Collection'
import { DBHelper } from '../model/DBHelper'
import { StorageService } from '../services/StorageService'
import { Attachment } from '../model/Attachment'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { componentUtils } from '@kit.ArkUI'
import { fileIo as fs } from '@kit.CoreFileKit'
import common from '@ohos.app.ability.common'
import { EmptyState } from './EmptyState'

const DOMAIN: number = 0xA000
const TAG: string = 'LocalArticleTable'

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
  @ObjectLink @Watch('onArticleChanged') article: LiteratureItem
  @Prop selectedArticleId: number = 0
  onArticleClick: (id: number) => void = () => {}
  onArticleDoubleClick: (id: number) => void = () => {}
  onContextMenuArticle: (id: number) => void = () => {}
  isTrashView: boolean = false

  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontSuccess') fontSuccess: string = ''
  @StorageLink('themeFontWarning') fontWarning: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeTransparent') transparent: string = ''

  /** True when the article's PDF file is really present in local storage.
   * A false value with hasPrimaryAttachment=true means "cloud only, tap to
   * pull" — the list must not pretend the file is here when it is not. */
  @State pdfOnDevice: boolean = false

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
    this.pdfOnDevice = false
    if (!this.article.hasPrimaryAttachment) return
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext') ?? undefined
    if (!context) return
    // Decide from the attachment table + the same path resolver the open
    // flow uses — the legacy item.filePath field is empty for anything
    // imported through the attachment pipeline, which used to hide the icon.
    DBHelper.queryPrimaryAttachment(this.article.id)
      .then((attachment: Attachment | null): void => {
        if (attachment === null) return
        const resolved: string = StorageService.resolveAttachmentPath(attachment, context)
        this.pdfOnDevice = resolved.length > 0
      })
      .catch((_e: Error): void => {
        this.pdfOnDevice = false
      })
  }

  build() {
    Row() {
      Text(this.article.title.length > 0 ? this.article.title : $r('app.string.no_title'))
        .fontSize(12)
        .fontColor(this.fontPrimary)
        .layoutWeight(4)
        .constraintSize({ minWidth: 120 })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding({ right: 8 })

      Text(this.article.author)
        .fontSize(12)
        .fontColor(this.fontSecondary)
        .layoutWeight(2)
        .constraintSize({ minWidth: 80 })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

      Text(this.article.publication)
        .fontSize(12)
        .fontColor(this.fontSecondary)
        .layoutWeight(3)
        .constraintSize({ minWidth: 100 })
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

      Text(this.article.year > 0 ? this.article.year.toString() : '')
        .fontSize(12)
        .fontColor(this.fontSecondary)
        .width(52)
        .flexShrink(0)

      if (this.article.hasPrimaryAttachment && this.pdfOnDevice) {
        SymbolGlyph($r('sys.symbol.doc_text'))
          .fontSize(12)
          .fontColor([this.fontSuccess])
          .width(36)
          .flexShrink(0)
      } else {
        // No local PDF — no icon. Cloud-only items no longer exist now that
        // cloud sync carries metadata only.
        Row().width(36).flexShrink(0)
      }
    }
    .width('100%')
    .height(40)
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
    .backgroundColor(this.selectedArticleId === this.article.id ? this.rowSelected : this.transparent)
    .onClick(() => {
      const now: number = Date.now()
      if (!this.isTrashView && this.lastClickedId === this.article.id && now - this.lastClickTime < 350) {
        this.onArticleDoubleClick(this.article.id)
        this.lastClickTime = 0
        this.lastClickedId = 0
      } else {
        this.onArticleClick(this.article.id)
        this.lastClickTime = now
        this.lastClickedId = this.article.id
      }
    })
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
}

@Component
export struct LocalArticleTable {
  @Link @Watch('onArticlesChanged') articles: Array<LiteratureItem>
  @Prop selectedArticleId: number = 0
  @Prop feedTitle: ResourceStr = ''
  @Prop hasCustomTitle: boolean = false
  @Prop isTrashView: boolean = false
  @Prop hasMore: boolean = false
  @Prop isLoadingMore: boolean = false
  @State searchQuery: string = ''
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
  onMoveToCollection: (articleId: number, collectionId: number) => void = () => {}
  onOpenContainingFolder: (id: number) => void = () => {}
  onBatchFillAuthors: () => void = () => {}
  onExportArticlesCitation: (articleIds: Array<number>) => void = () => {}
  onUploadPdfToCollection: (collectionId: number) => void = () => {}
  onAttachPdfToArticle: (articleId: number) => void = () => {}
  onAiSummary: (id: number) => void = () => {}
  onLoadMore: () => void = () => {}
  currentCollectionId: number = 0
  @Prop @Watch('onFocusSearchChanged') focusSearchTrigger: number = 0
  @Prop @Watch('onResetSearchChanged') resetSearchTrigger: number = 0
  @State allCollections: Array<Collection> = []
  @State showMoveDialog: boolean = false
  @State pendingMoveArticleId: number = 0

  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontDisabled') fontDisabled: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeRowHover') rowHover: string = ''
  @StorageLink('themeErrorBackground') errorBackground: string = ''
  @StorageLink('themeShadowColor') shadowColor: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  // US5 toggle (change 4, SC-010): mirrors AppStorage('aiEnabled'). Gates the
  // "AI summary" context-menu entry — the AI entry of the Index page. When
  // the user switches AI off in the config dialog, the AppStorage change
  // propagates here instantly (SC-011) and the menu item stops rendering.
  @StorageLink('aiEnabled') aiEnabled: boolean = false

  private lastClickTime: number = 0
  private lastClickedId: number = 0
  private listScroller: Scroller = new Scroller()
  @State contextMenuArticleId: number = 0
  // @SuppressWarnings syscap
  private searchInputController: TextInputController = new TextInputController()

  aboutToAppear(): void {
    this.updateDisplayedArticles()
  }

  private onArticlesChanged(): void {
    this.updateDisplayedArticles()
  }

  private onFocusSearchChanged(): void {
    if (this.focusSearchTrigger > 0) {
      this.searchInputController.caretPosition(0)
    }
  }

  private onResetSearchChanged(): void {
    if (this.resetSearchTrigger > 0) {
      this.searchQuery = ''
      this.updateDisplayedArticles()
    }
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
        if ((item.title ?? '').toLowerCase().indexOf(query) >= 0 ||
          (item.author ?? '').toLowerCase().indexOf(query) >= 0 ||
          (item.keywords ?? '').toLowerCase().indexOf(query) >= 0 ||
          (item.summary ?? '').toLowerCase().indexOf(query) >= 0 ||
          (item.doi ?? '').toLowerCase().indexOf(query) >= 0 ||
          (item.publication ?? '').toLowerCase().indexOf(query) >= 0) {
          filtered.push(item)
        }
      }
      result = filtered
    }

    if (this.sortField === 'title') {
      result.sort((a: LiteratureItem, b: LiteratureItem): number => {
        const compared: number = a.title.localeCompare(b.title)
        if (compared === 0) {
          return this.sortAscending ? a.id - b.id : b.id - a.id
        }
        return this.sortAscending ? compared : -compared
      })
    } else {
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

  build() {
    Stack() {
      Column() {
        Row() {
          Text(this.hasCustomTitle ? this.feedTitle : $r('app.string.nav_my_library'))
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.fontPrimary)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.isTrashView && this.articles.length > 0) {
             Button($r('app.string.clear_trash'))
              .fontSize(11)
              .height(28)
              .padding({ left: 10, right: 10 })
              .backgroundColor(this.errorBackground)
              .fontColor(this.fontError)
              .borderRadius(5)
              .onClick(() => {
                this.onEmptyTrash()
              })
          }
        }
        .width('100%')
        .height(40)
        .padding({ left: 16, right: 16 })
        .alignItems(VerticalAlign.Center)
        .bindContextMenu(
          this.listContextMenuBuilder,
          ResponseType.RightClick
        )
        .bindContextMenu(
          this.listContextMenuBuilder,
          ResponseType.LongPress
        )

        Row()
          .width('100%')
          .height(1)
          .backgroundColor(this.dividerColor)

        Row() {
           TextInput({ placeholder: this.isTrashView ? $r('app.string.ph_search_trash') : $r('app.string.ph_search_literature'), text: this.searchQuery, controller: this.searchInputController })
            .id('localArticleSearchInput')
            .fontSize(13)
            .layoutWeight(1)
            .height(36)
            .padding({ left: 10, right: 10 })
            .onChange((value: string) => {
              this.searchQuery = value
              this.updateDisplayedArticles()
            })

           Button(this.getSortButtonLabel('dateAdded', this.isTrashView ? $r('app.string.sort_delete_time') : $r('app.string.sort_add_time')))
            .fontSize(11)
            .fontColor(this.sortField === 'dateAdded' ? this.brandPrimary : this.fontSecondary)
            .backgroundColor(this.sortField === 'dateAdded' ? this.rowSelected : this.buttonSecondaryBg)
            .borderRadius(4)
            .height(28)
            .padding({ left: 6, right: 6 })
            .onClick(() => {
              this.setSortField('dateAdded')
            })

            Button(this.getSortButtonLabel('title', $r('app.string.filter_sort_label')))
             .fontSize(11)
             .fontColor(this.sortField === 'title' ? this.brandPrimary : this.fontSecondary)
             .backgroundColor(this.sortField === 'title' ? this.rowSelected : this.buttonSecondaryBg)
             .borderRadius(4)
             .height(28)
             .padding({ left: 6, right: 6 })
             .onClick(() => {
               this.setSortField('title')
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
                  selectedArticleId: this.selectedArticleId,
                  onArticleClick: (id: number): void => { this.onArticleClick(id) },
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
            }, (article: LiteratureItem) => article.id.toString())
          }
          .width('100%')
          .layoutWeight(1)
          .divider({ strokeWidth: 1, color: this.dividerColor, startMargin: 16, endMargin: 16 })
          .onReachEnd(() => {
            if (this.hasMore && !this.isLoadingMore && this.searchQuery.length === 0) {
              this.onLoadMore()
            }
          })
        }

        Row() {
           Text(`${this.displayedArticles.length}`)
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
      .width('100%')
      .height('100%')
      .backgroundColor(this.componentBackground)

      if (this.showMoveDialog) {
        Column() {
          Column() {
             Text($r('app.string.ctx_add_to_category'))
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.fontPrimary)
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ bottom: 16 })

            if (this.allCollections.length === 0) {
               EmptyState({
                 icon: $r('sys.symbol.folder_badge_plus'),
                 title: $r('app.string.empty_no_category'),
                 subtitle: '',
                 actionLabel: '',
                 showAction: false,
                 sceneType: 'no-data',
                 animateIcon: true
               })
               .margin({ bottom: 12 })
            } else {
              List() {
                ForEach(this.allCollections, (col: Collection) => {
                  ListItem() {
                    Text(col.name)
                      .fontSize(14)
                      .fontColor(this.fontPrimary)
                      .width('100%')
                      .padding({ left: 12, right: 12, top: 10, bottom: 10 })
                      .borderRadius(6)
                      .onClick(() => {
                        if (this.pendingMoveArticleId > 0) {
                          this.onMoveToCollection(this.pendingMoveArticleId, col.id)
                        }
                        this.showMoveDialog = false
                        this.pendingMoveArticleId = 0
                      })
                  }
                }, (col: Collection) => col.id.toString())
              }
              .width('100%')
              .height(240)
              .divider({ strokeWidth: 1, color: this.dividerColor })
            }

             Button($r('app.string.btn_cancel'))
              .fontSize(14)
              .fontColor(this.fontSecondary)
              .backgroundColor(this.buttonSecondaryBg)
              .width('100%')
              .height(36)
              .borderRadius(8)
              .margin({ top: 8 })
              .onClick(() => {
                this.showMoveDialog = false
                this.pendingMoveArticleId = 0
              })
          }
          .padding(16)
          .backgroundColor(this.componentBackground)
          .borderRadius(12)
          .width(280)
          .shadow({ radius: 20, color: this.shadowColor, offsetY: 4 })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor(this.hoverOverlay)
        .onClick(() => {
          this.showMoveDialog = false
          this.pendingMoveArticleId = 0
        })
      }
    }
    .width('100%')
    .height('100%')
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
            this.pendingMoveArticleId = this.contextMenuArticleId
            this.loadCollectionsAndShowMoveMenu()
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

  private async loadCollectionsAndShowMoveMenu(): Promise<void> {
    try {
      this.allCollections = await DBHelper.queryAllCollections()
      this.showMoveDialog = true
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadCollections failed: ${(e as Error).message}`)
    }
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
    if (this.sortField === field) {
      this.sortAscending = !this.sortAscending
    } else {
      this.sortField = field
      this.sortAscending = field === 'title'
    }
    this.updateDisplayedArticles()
  }

  private getSortButtonLabel(field: string, label: ResourceStr): ResourceStr {
    if (this.sortField !== field) {
      return label
    }
    if (typeof label === 'string') {
      return label + (this.sortAscending ? ' ↓' : ' ↑')
    }
    return label
  }

  private getContextReadLabel(): ResourceStr {
    const article: LiteratureItem | null = this.findArticle(this.contextMenuArticleId)
    if (article === null) { return $r('app.string.status_mark_read') }
    if (article.readStatus === ReadStatus.Unread) { return $r('app.string.status_mark_reading') }
    if (article.readStatus === ReadStatus.Reading) { return $r('app.string.status_mark_read') }
    return $r('app.string.status_mark_unread')
  }
}
