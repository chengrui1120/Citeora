import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { FrameCallback } from '@kit.ArkUI'
import { hilog } from '@kit.PerformanceAnalysisKit'
import common from '@ohos.app.ability.common'
import { Collection } from '../model/Collection'
import { DBHelper } from '../model/DBHelper'
import { ImportCollectionIndex, ImportCollectionRow } from '../model/ImportCollectionIndex'
import { StorageService } from '../services/StorageService'
import { I18nUtil } from '../utils/I18nUtil'
import { PreferencesUtil } from '../utils/PreferencesUtil'


class ListFrame extends FrameCallback {
  private action: () => void

  constructor(action: () => void) {
    super()
    this.action = action
  }

  onIdle(_time: number): void {
    this.action()
  }
}

@CustomDialog
export struct AddToCollectionsDialog {
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  controller: CustomDialogController = new CustomDialogController({ builder: AddToCollectionsDialog() })
  articleId: number = 0
  articleTitle: string = ''
  @StorageLink('themeDialogBackground') paper: string = ''
  @StorageLink('themeComponentBackground') surface: string = ''
  @StorageLink('themeInputBackground') field: string = ''
  @StorageLink('themeRowSelected') selected: string = ''
  @StorageLink('themeFontPrimary') ink: string = ''
  @StorageLink('themeFontSecondary') muted: string = ''
  @StorageLink('themeFontAccent') accent: string = ''
  @StorageLink('themeFontError') danger: string = ''
  @StorageLink('themeBrandPrimary') brand: string = ''
  @StorageLink('themeFontOnBrand') onBrand: string = ''
  @StorageLink('themeButtonSecondaryBg') secondary: string = ''
  @StorageLink('themeDividerColor') divider: string = ''
  @StorageLink('localDataVersion') localDataVersion: number = 0
  @State loading: boolean = true
  @State failed: boolean = false
  @State busy: boolean = false
  @State error: ResourceStr = ''
  @State query: string = ''
  @State reviewing: boolean = false
  @State creating: boolean = false
  @State newName: string = ''
  @State parentId: number = 0
  @State existing: number[] = []
  @State pending: number[] = []
  @State expanded: number[] = []
  @State rows: ImportCollectionRow[] = []
  @State recent: ImportCollectionRow[] = []
  @State shortPanel: boolean = false
  @State data: Collection[] = []
  private index: ImportCollectionIndex = new ImportCollectionIndex([])
  private scroller: Scroller = new Scroller()
  private frame: number = 0
  private searchOffset: number = 0
  private savedOffset: number = 0
  private savedSearchOffset: number = 0
  private savedQuery: string = ''
  private savedReview: boolean = false
  private savedExpanded: number[] = []
  private disposed: boolean = false

  aboutToAppear(): void {
    this.load()
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.frame++
  }

  private async load(): Promise<void> {
    this.loading = true
    this.failed = false
    try {
      const collections: Collection[] = await DBHelper.queryAllCollections()
      const linked: number[] = await DBHelper.queryCollectionIdsByArticleId(this.articleId)
      if (this.disposed) return
      this.data = collections
      this.index = new ImportCollectionIndex(collections)
      this.existing = linked
      this.pending = this.pending.filter((id: number) => !!this.index.get(id) && !linked.includes(id))
      this.expanded = this.expanded.filter((id: number) => !!this.index.get(id))
      this.recent = this.index.recent(PreferencesUtil.getRecentImportCollections())
      if (!this.pending.length) this.reviewing = false
      if (collections.length === 0) this.creating = true
      if (!this.index.get(this.parentId)) this.parentId = 0
      this.refresh()
    } catch (_err) {
      this.failed = true
    } finally {
      this.loading = false
    }
  }

  private flat(): boolean {
    return this.reviewing || this.query.trim().length > 0
  }

  private refresh(): void {
    // Keep selected descendants visible even when their parent is collapsed.
    if (this.reviewing && !this.query.trim()) {
      const choices: ImportCollectionRow[] = []
      for (const id of this.pending) {
        const row: ImportCollectionRow | undefined = this.index.get(id)
        if (row) choices.push(row)
      }
      this.rows = choices
      return
    }
    const rows: ImportCollectionRow[] = this.index.visible(this.expanded, this.query)
    if (this.reviewing) {
      const checked: Set<number> = new Set<number>(this.pending)
      this.rows = rows.filter((row: ImportCollectionRow) => checked.has(row.id))
    } else {
      this.rows = rows
    }
  }

  private isChecked(id: number): boolean {
    return this.creating ? this.parentId === id : this.pending.includes(id)
  }

  private locked(id: number): boolean {
    return !this.creating && this.existing.includes(id)
  }

  private rowKey(row: ImportCollectionRow): string {
    return JSON.stringify([row.id, row.path, this.isChecked(row.id), this.locked(row.id),
      row.hasChildren, this.expanded.includes(row.id), this.creating, this.flat()])
  }

  private scroll(offset: number, locateId: number = 0): void {
    const version: number = ++this.frame
    this.getUIContext().postFrameCallback(new ListFrame(() => {
      if (this.disposed || version !== this.frame || this.loading || this.failed) return
      if (locateId > 0) {
        const pos: number = this.rows.findIndex((row: ImportCollectionRow) => row.id === locateId)
        if (pos >= 0) {
          const header: boolean = !this.flat() && (this.creating || this.recent.length > 0)
          this.scroller.scrollToIndex(pos + (header ? 1 : 0), false, ScrollAlign.CENTER)
          return
        }
      }
      this.scroller.scrollTo({ xOffset: 0, yOffset: Math.max(0, offset) })
    }))
  }

  private search(text: string): void {
    const wasEmpty: boolean = this.query.trim().length === 0
    if (wasEmpty && text.trim().length > 0) this.searchOffset = this.scroller.currentOffset().yOffset
    this.query = text
    this.refresh()
    this.scroll(text.trim().length > 0 ? 0 : this.searchOffset)
  }

  private toggle(id: number): void {
    this.expanded = this.expanded.includes(id) ?
      this.expanded.filter((key: number) => key !== id) : this.expanded.concat(id)
    this.refresh()
  }

  private choose(id: number): void {
    if (this.busy || this.locked(id)) return
    if (this.creating) {
      this.parentId = id
      this.error = ''
      return
    }
    if (!this.index.get(id)) return
    this.pending = this.pending.includes(id) ?
      this.pending.filter((key: number) => key !== id) : this.pending.concat(id)
    if (!this.pending.length && this.reviewing) this.switchReview()
    else if (this.reviewing) this.refresh()
  }

  private switchReview(): void {
    this.reviewing = !this.reviewing
    this.query = ''
    this.refresh()
    this.scroll(0)
  }

  private beginCreation(): void {
    this.savedOffset = this.scroller.currentOffset().yOffset
    this.savedQuery = this.query
    this.savedSearchOffset = this.searchOffset
    this.savedExpanded = this.expanded.slice()
    this.savedReview = this.reviewing
    this.parentId = 0
    this.newName = ''
    this.error = ''
    this.creating = true
    this.query = ''
    this.reviewing = false
    this.refresh()
    this.scroll(0)
  }

  private cancel(): void {
    if (this.busy) return
    if (!this.creating || this.data.length === 0) {
      this.controller.close()
      return
    }
    this.creating = false
    this.error = ''
    this.query = this.savedQuery
    this.searchOffset = this.savedSearchOffset
    this.reviewing = this.savedReview
    this.expanded = this.savedExpanded
    this.refresh()
    this.scroll(this.savedOffset)
  }

  private async sync(): Promise<boolean> {
    try {
      const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
      if (context) return await StorageService.syncLibraryStructure(context)
    } catch (_err) {
      hilog.warn(0xA000, 'AddToCollections', 'Library structure sync failed after local commit')
    }
    return false
  }

  private async createCategory(): Promise<void> {
    const name: string = this.newName.trim()
    if (!name || !this.creating || this.busy || this.loading || this.failed) return
    this.busy = true
    this.error = ''
    const item: Collection = new Collection()
    item.name = name
    item.parentId = this.parentId
    try {
      const siblings: Collection[] = await DBHelper.queryCollectionsByParentId(item.parentId)
      for (const sibling of siblings) {
        if (sibling.name === name) {
          this.error = $r('app.string.library_name_exists')
          this.busy = false
          return
        }
        item.sortOrder = Math.max(item.sortOrder, sibling.sortOrder + 1)
      }
      item.id = await DBHelper.insertCollection(name, item.parentId, item.sortOrder)
      if (item.id <= 0) throw new Error('Missing collection id')
    } catch (_err) {
      this.error = $r('app.string.err_create_category_failed')
      this.busy = false
      return
    }
    this.localDataVersion++
    const synced: boolean = await this.sync()
    if (this.disposed) return
    this.data.push(item)
    this.index = new ImportCollectionIndex(this.data)
    this.creating = false
    this.query = ''
    this.pending = this.pending.concat(item.id)
    this.expanded = this.index.reveal(this.savedExpanded, item.id)
    this.refresh()
    this.scroll(0, item.id)
    this.busy = false
    if (!synced) this.error = $r('app.string.msg_category_saved_sync_failed')
  }

  private format(resource: Resource, count: number): string {
    return I18nUtil.format(this.getUIContext().getHostContext() as Context, resource.id, count.toString())
  }

  private async confirm(): Promise<void> {
    if (this.disposed || this.busy || this.loading || this.failed || this.creating || !this.pending.length) return
    this.busy = true
    this.error = ''
    const ids: number[] = this.pending.slice()
    let added: number[]
    try {
      added = await DBHelper.addArticleToCollections(this.articleId, ids)
    } catch (_err) {
      this.error = $r('app.string.library_batch_add_failed')
      await this.load()
      this.busy = false
      return
    }
    // After commit the memberships are durable. A sync warning must not re-submit the batch.
    this.localDataVersion++
    const synced: boolean = await this.sync()
    if (synced) {
      try {
        for (const id of added.slice(-3)) PreferencesUtil.rememberImportCollection(id)
      } catch (_err) {
        hilog.warn(0xA000, 'AddToCollections', 'Unable to save recent categories')
      }
    }
    if (this.disposed) return
    try {
      const message: ResourceStr = !synced ? $r('app.string.library_added_not_synced') :
        added.length === 0 ? $r('app.string.library_already_in_all') :
        this.format($r('app.string.library_added'), added.length)
      this.getUIContext().getPromptAction().showToast({ message })
    } catch (_err) {
      hilog.warn(0xA000, 'AddToCollections', 'Unable to show saved status')
    } finally {
      this.controller.close()
    }
  }

  private summary(): string {
    const choices: ImportCollectionRow[] = []
    const seen: Set<string> = new Set<string>()
    const duplicate: Set<string> = new Set<string>()
    for (const id of this.pending) {
      const row: ImportCollectionRow | undefined = this.index.get(id)
      if (!row) continue
      if (seen.has(row.name)) duplicate.add(row.name)
      seen.add(row.name)
      choices.push(row)
    }
    return choices.map((row: ImportCollectionRow) => duplicate.has(row.name) ? row.path : row.name).join('、')
  }

  private recentLabel(row: ImportCollectionRow): string {
    return this.recent.some((other: ImportCollectionRow) => row.id !== other.id && row.name === other.name) ?
      row.path : row.name
  }

  @Builder
  SearchBar() {
    Row({ space: 8 }) {
      Row({ space: 6 }) {
        SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(16).fontColor([this.muted])
        TextInput({ text: this.query, placeholder: $r('app.string.import_search_category') })
          .layoutWeight(1).fontSize(this.ui.secondary).fontColor(this.ink)
          .backgroundColor(Color.Transparent).padding(0).height(38)
          .onChange((text: string) => this.search(text))
        if (this.query.length > 0) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.xmark_circle_fill')).fontSize(16).fontColor([this.muted])
          }
          .width(30).height(30).padding(0).backgroundColor(Color.Transparent)
          .accessibilityText($r('app.string.import_clear_search'))
          .onClick(() => this.search(''))
        }
      }
      .layoutWeight(1).height(38).borderRadius(10).backgroundColor(this.field)
      .padding({ left: 10, right: 4 })
      if (!this.creating) {
        Button({ type: ButtonType.Normal }) {
          Row({ space: 3 }) {
            SymbolGlyph($r('sys.symbol.plus')).fontSize(13).fontColor([this.accent])
            Text($r('app.string.import_new_category')).fontSize(this.ui.secondary).fontColor(this.accent)
          }
        }
        .backgroundColor(this.selected).borderRadius(10).height(36)
        .padding({ left: 10, right: 10 }).onClick(() => this.beginCreation())
      }
    }
    .width('100%').margin({ bottom: 8 })
  }

  @Builder
  Recent() {
    Column({ space: 6 }) {
      Text($r('app.string.import_recent_categories')).fontSize(this.ui.caption).fontColor(this.muted)
      Scroll() {
        Row({ space: 6 }) {
          ForEach(this.recent, (row: ImportCollectionRow) => {
            Button({ type: ButtonType.Capsule }) {
              Row({ space: 4 }) {
                SymbolGlyph(this.locked(row.id) || this.isChecked(row.id) ?
                  $r('sys.symbol.checkmark') : $r('sys.symbol.clock')).fontSize(13).fontColor([this.accent])
                Text(this.recentLabel(row)).fontSize(this.ui.caption).fontColor(this.ink)
                  .constraintSize({ maxWidth: 136 }).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }
            .height(32).padding({ left: 9, right: 9 })
            .backgroundColor(this.isChecked(row.id) ? this.selected : this.field)
            .bindTips(row.path).accessibilityText(row.path)
            .enabled(!this.locked(row.id)).onClick(() => this.choose(row.id))
          }, (row: ImportCollectionRow) => this.rowKey(row))
        }
      }
      .width('100%').align(Alignment.Start).scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
      Text($r('app.string.import_all_categories')).fontSize(this.ui.caption).fontColor(this.muted)
    }
    .width('100%').alignItems(HorizontalAlign.Start).padding({ top: 5, left: 7, bottom: 4 })
  }

  @Builder
  Mark(id: number) {
    if (this.creating) {
      if (this.isChecked(id)) {
        SymbolGlyph($r('sys.symbol.checkmark')).fontSize(16).fontColor([this.accent])
      }
    } else {
      if (this.locked(id)) {
        Text($r('app.string.library_already_added')).fontSize(this.ui.caption).fontColor(this.muted)
      }
      Row() {
        if (this.locked(id) || this.isChecked(id)) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(12)
            .fontColor([this.locked(id) ? this.muted : this.onBrand])
        }
      }
      .width(17).height(17).justifyContent(FlexAlign.Center)
      .border({ radius: 5, width: this.locked(id) || this.isChecked(id) ? 0 : 1, color: this.muted })
      .backgroundColor(this.isChecked(id) ? this.brand : this.locked(id) ? this.secondary : Color.Transparent)
    }
  }

  @Builder
  CategoryRow(row: ImportCollectionRow) {
    Row() {
      if (!this.flat() && row.hasChildren) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph(this.expanded.includes(row.id) ? $r('sys.symbol.chevron_down') :
            $r('sys.symbol.chevron_right')).fontSize(13).fontColor([this.muted])
        }
        .width(34).height(34).backgroundColor(Color.Transparent).padding(0)
        .accessibilityText($r('app.string.tip_expand_collapse')).onClick(() => this.toggle(row.id))
      }
      Row({ space: 7 }) {
        SymbolGlyph($r('sys.symbol.folder')).fontSize(16)
          .fontColor([this.isChecked(row.id) ? this.accent : this.muted])
        Column({ space: 2 }) {
          Text(row.name).fontSize(this.ui.body).fontColor(this.ink)
            .fontWeight(this.isChecked(row.id) ? FontWeight.Medium : FontWeight.Regular)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.flat() && row.depth > 0) {
            Text(row.path).fontSize(this.ui.caption).fontColor(this.muted)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start).layoutWeight(1)
        this.Mark(row.id)
      }
      .layoutWeight(1).constraintSize({ minHeight: 42 })
      .padding({ left: this.flat() ? 10 : row.hasChildren ? 0 : 34, right: 9, top: 5, bottom: 5 })
      .bindTips(row.path).accessibilityText(row.path)
      .accessibilitySelected(this.locked(row.id) || this.isChecked(row.id))
      .enabled(!this.locked(row.id))
      .onClick(() => this.choose(row.id))
    }
    .width('100%').borderRadius(8)
    .padding({ left: this.flat() ? 0 : Math.min(row.depth, 4) * 17 })
    .backgroundColor(this.isChecked(row.id) ? this.selected : Color.Transparent)
  }

  @Builder
  Tree() {
    List({ scroller: this.scroller }) {
      if (!this.flat()) {
        if (this.creating) {
          ListItem() {
            Row({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.folder')).fontSize(16).fontColor([this.accent])
              Text($r('app.string.import_root_category')).fontSize(this.ui.body).fontColor(this.ink).layoutWeight(1)
              this.Mark(0)
            }
            .padding({ left: 10, right: 10 }).width('100%').height(42).borderRadius(8)
            .backgroundColor(this.parentId === 0 ? this.selected : Color.Transparent)
            .onClick(() => this.choose(0))
          }
        } else if (this.recent.length > 0) {
          ListItem() { this.Recent() }
        }
      }
      if (this.rows.length === 0 && this.flat()) {
        ListItem() {
          Text($r('app.string.empty_no_search_results')).width('100%')
            .padding(16).textAlign(TextAlign.Center).fontSize(this.ui.secondary).fontColor(this.muted)
        }
      }
      ForEach(this.rows, (row: ImportCollectionRow) => {
        ListItem() { this.CategoryRow(row) }
      }, (row: ImportCollectionRow) => this.rowKey(row))
    }
    .layoutWeight(1).width('100%').padding(4)
    .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
    .border({ color: this.divider, radius: 12, width: 1 })
    .backgroundColor(this.surface).scrollBar(BarState.Auto)
  }

  @Builder
  Selection() {
    Row({ space: 6 }) {
      Text(this.creating ? $r('app.string.import_parent_category') :
        this.pending.length ? this.format($r('app.string.library_selected'), this.pending.length) :
        $r('app.string.import_no_category_selected'))
        .fontSize(this.ui.caption).fontColor(this.muted)
      Scroll() {
        Text(this.creating ? this.index.get(this.parentId)?.path ?? $r('app.string.import_root_category') :
          this.summary()).fontSize(this.ui.secondary).fontColor(this.accent).maxLines(1)
      }
      .layoutWeight(1).scrollable(ScrollDirection.Horizontal).align(Alignment.Start).scrollBar(BarState.Off)
      if (this.pending.length > 0 && !this.creating) {
        Button(this.reviewing ? $r('app.string.import_all_categories') : $r('app.string.library_show_selected'))
          .backgroundColor(Color.Transparent).fontColor(this.accent).fontSize(this.ui.caption).padding(3)
          .onClick(() => this.switchReview())
      }
    }
    .height(40).width('100%')
  }

  @Builder
  private panelContents() {
    Column() {
      if (!this.shortPanel) {
        Row() {
          Text(this.creating ? $r('app.string.new_collection') : $r('app.string.ctx_add_to_category'))
            .fontSize(this.ui.heading).fontWeight(FontWeight.Bold).fontColor(this.ink).layoutWeight(1)
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.xmark')).fontSize(14).fontColor([this.muted])
          }
          .height(32).width(32).backgroundColor(this.field).padding(0)
          .accessibilityText($r('app.string.btn_close')).onClick(() => this.controller.close())
        }
        .width('100%').margin({ bottom: 6 })
      }
      if (this.loading) {
        LoadingProgress().color(this.brand).width(32).height(32)
      } else if (this.failed) {
        Text($r('app.string.import_load_categories_failed')).fontColor(this.danger)
        Button($r('app.string.btn_retry')).margin({ top: 10 }).onClick(() => { this.load() })
      } else {
        if (this.creating) {
          TextInput({ text: this.newName, placeholder: $r('app.string.ph_enter_category_name') })
            .fontSize(this.ui.body).fontColor(this.ink).height(40).width('100%').backgroundColor(this.field)
            .borderRadius(10).onChange((text: string) => { this.newName = text })
            .margin({ bottom: 7 })
          if (!this.shortPanel && this.data.length > 0) {
            Text($r('app.string.import_parent_category')).fontSize(this.ui.secondary).fontColor(this.muted)
              .width('100%').margin({ bottom: 6 })
          }
        } else if (!this.shortPanel) {
          Text(this.articleTitle.length ? this.articleTitle : $r('app.string.no_title'))
            .fontSize(this.ui.secondary).fontColor(this.muted).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%').margin({ bottom: 12 })
        }
        if (this.data.length > 0) {
          this.SearchBar()
          this.Tree()
        } else {
          Text($r('app.string.empty_no_category')).fontSize(this.ui.secondary).fontColor(this.muted).width('100%')
        }
        this.Selection()
      }
      if (this.error !== '') {
        Text(this.error).fontColor(this.danger).fontSize(this.ui.caption).maxLines(2)
          .width('100%').margin({ bottom: 6 })
      }
      Row({ space: 10 }) {
        Button($r('app.string.btn_cancel')).fontSize(this.ui.body).fontColor(this.ink)
          .backgroundColor(this.secondary).layoutWeight(1).height(42).onClick(() => this.cancel())
        Button(this.busy ? $r('app.string.msg_saving') : this.creating ?
          $r('app.string.btn_create_and_select') : this.format($r('app.string.library_add_confirm'), this.pending.length))
          .backgroundColor(this.brand).fontColor(this.onBrand).fontSize(this.ui.body).layoutWeight(1.4).height(42)
          .enabled(!this.loading && !this.failed && (this.creating ? this.newName.trim().length > 0 : this.pending.length > 0))
          .onClick(() => {
            if (this.creating) this.createCategory()
            else this.confirm()
          })
      }
      .width('100%')
    }
    .width('100%').height(this.shortPanel ? (this.failed || (!this.loading && !this.data.length) ? 210 : 340) : '100%').justifyContent(FlexAlign.Center)
  }

  @Builder
  private panel() {
    Column() {
      if (this.shortPanel) {
        Scroll() {
          this.panelContents()
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
      } else {
        this.panelContents()
      }
    }
    .enabled(!this.busy)
    .width(this.ui.compactWindow ? '100%' : '92%').height('92%')
    .constraintSize({ maxWidth: 464, maxHeight: this.failed || (!this.loading && !this.data.length) ? 290 :
      this.ui.compactWindow ? 608 : 534 })
    .onAreaChange((_old: Area, area: Area) => {
      if (typeof area.height === 'number') this.shortPanel = area.height < 400
    })
    .justifyContent(FlexAlign.Center).backgroundColor(this.paper)
    .borderRadius(20).padding(this.shortPanel ? 10 : this.ui.compactWindow ? 16 : 20)
  }

  build() {
    Stack() {
      Column().width('100%').height('100%').onClick(() => { this.cancel() })
      this.panel()
    }.width('100%').height('100%')
    .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
  }
}
