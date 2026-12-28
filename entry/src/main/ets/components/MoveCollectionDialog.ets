import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { Collection } from '../model/Collection'
import { ImportCollectionIndex, ImportCollectionRow } from '../model/ImportCollectionIndex'
import { I18nUtil } from '../utils/I18nUtil'

/** The caller owns the frozen tree snapshot, database transaction and undo. */
@CustomDialog
export struct MoveCollectionDialog {
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  controller: CustomDialogController = new CustomDialogController({ builder: MoveCollectionDialog() })
  items: Collection[] = []
  movingId: number = 0
  byPosition: boolean = false
  onMove: (newParentId: number, position: number) => void = () => {}
  @StorageLink('themeDialogBackground') paper: string = ''
  @StorageLink('themeComponentBackground') surface: string = ''
  @StorageLink('themeInputBackground') field: string = ''
  @StorageLink('themeFontPrimary') ink: string = ''
  @StorageLink('themeFontSecondary') muted: string = ''
  @StorageLink('themeFontAccent') accent: string = ''
  @StorageLink('themeFontError') danger: string = ''
  @StorageLink('themeBrandPrimary') brand: string = ''
  @StorageLink('themeFontOnBrand') onBrand: string = ''
  @StorageLink('themeRowSelected') selected: string = ''
  @StorageLink('themeButtonSecondaryBg') secondary: string = ''
  @StorageLink('themeDividerColor') divider: string = ''
  @State compact: boolean = false
  @State positionText: string = ''
  @State destination: number = -1
  @State query: string = ''
  @State expanded: number[] = []
  @State rows: ImportCollectionRow[] = []
  private currentParent: number = -1
  private currentPath: string = ''
  private movingName: string = ''
  private currentPosition: number = 0
  private count: number = 0
  private submitted: boolean = false
  private destinations: ImportCollectionIndex = new ImportCollectionIndex([])
  private repeated: Set<string> = new Set<string>()
  private scroller: Scroller = new Scroller()

  aboutToAppear(): void {
    const source: Collection | undefined = this.items.find((c: Collection) => c.id === this.movingId)
    if (!source || source.id <= 0) return
    this.currentParent = source.parentId
    const siblings: Collection[] = this.items.filter((c: Collection) => c.parentId === source.parentId)
    this.count = siblings.length
    this.currentPosition = siblings.findIndex((c: Collection) => c.id === this.movingId) + 1
    this.movingName = source.name
    this.currentPath = new ImportCollectionIndex(this.items).get(source.id)?.path ?? source.name
    if (this.byPosition) return

    // Traverse from the root without entering the moving subtree. Filtering
    // only its root would promote its children to valid top-level targets.
    const children: Map<number, number[]> = new Map<number, number[]>()
    for (const item of this.items) {
      if (item.id <= 0 || item.id === this.movingId) continue
      const ids: number[] = children.get(item.parentId) ?? []
      ids.push(item.id)
      children.set(item.parentId, ids)
    }
    const reachable: Set<number> = new Set<number>()
    const stack: number[] = [0]
    while (stack.length > 0) {
      const parent: number = stack.pop() as number
      for (const id of children.get(parent) ?? []) {
        if (reachable.has(id)) continue
        reachable.add(id)
        stack.push(id)
      }
    }
    const targets: Collection[] = this.items.filter((item: Collection) => reachable.has(item.id))
    this.destinations = new ImportCollectionIndex(targets)
    const names: Set<string> = new Set<string>()
    for (const target of targets) {
      if (names.has(target.name)) this.repeated.add(target.name)
      names.add(target.name)
    }
    this.expanded = this.destinations.reveal([], this.currentParent)
    this.refresh()
  }

  private refresh(): void {
    this.rows = this.destinations.visible(this.expanded, this.query)
  }

  private search(value: string): void {
    this.query = value
    if (!value.trim() && this.destination > 0) {
      this.expanded = this.destinations.reveal(this.expanded, this.destination)
    }
    this.refresh()
    this.scroller.scrollTo({ xOffset: 0, yOffset: 0 })
  }

  private toggle(id: number): void {
    this.expanded = this.expanded.includes(id) ?
      this.expanded.filter((item: number) => item !== id) : this.expanded.concat(id)
    this.refresh()
  }

  private canSelect(id: number): boolean {
    return id !== this.currentParent && (id === 0 || this.destinations.get(id) !== undefined)
  }

  private proposedPath(): ResourceStr {
    if (this.destination === 0) return this.movingName
    const row: ImportCollectionRow | undefined = this.destinations.get(this.destination)
    if (!row) return $r('app.string.move_destination_hint')
    return this.parentLabel(row, true) + ' / ' + this.movingName
  }

  private parentLabel(row: ImportCollectionRow, full: boolean): string {
    return (full ? row.path : row.name) + (this.repeated.has(row.name) ? ' (#' + row.id.toString() + ')' : '')
  }

  private targetIndex(): number {
    if (!/^[1-9]\d*$/.test(this.positionText)) return -1
    const value: number = Number(this.positionText)
    return Number.isSafeInteger(value) && value <= this.count ? value - 1 : -1
  }

  private allowed(): boolean {
    if (this.submitted || this.currentPosition <= 0) return false
    if (!this.byPosition) return this.canSelect(this.destination)
    const position: number = this.targetIndex()
    return position >= 0 && position !== this.currentPosition - 1
  }

  private submit(): void {
    if (!this.allowed()) return
    this.submitted = true
    this.onMove(this.byPosition ? this.currentParent : this.destination, this.byPosition ? this.targetIndex() : -1)
    this.controller.close()
  }

  private positionHint(): string {
    return I18nUtil.format(this.getUIContext().getHostContext() as Context,
      $r('app.string.move_position_range').id, this.currentPosition.toString(), this.count.toString())
  }

  @Builder
  PathLine(proposed: boolean) {
    Row({ space: 8 }) {
      Text(proposed ? $r('app.string.move_new_path') : $r('app.string.move_current_path'))
        .fontSize(this.ui.caption).fontColor(this.muted)
      Scroll() {
        Text(proposed ? this.proposedPath() : this.currentPath)
          .fontSize(this.ui.secondary).fontColor(proposed && this.destination >= 0 ? this.accent : this.ink).maxLines(1)
      }
      .layoutWeight(1).scrollable(ScrollDirection.Horizontal).align(Alignment.Start).scrollBar(BarState.Off)
    }
    .width('100%').height(36)
  }

  @Builder
  DestinationRow(row: ImportCollectionRow) {
    Row() {
      if (!this.query.trim() && row.hasChildren) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph(this.expanded.includes(row.id) ? $r('sys.symbol.chevron_down') :
            $r('sys.symbol.chevron_right')).fontSize(13).fontColor([this.muted])
        }
        .width(36).height(36).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.tip_expand_collapse')).onClick(() => this.toggle(row.id))
      }
      Row({ space: 7 }) {
        SymbolGlyph($r('sys.symbol.folder')).fontSize(16)
          .fontColor([row.id === this.destination ? this.accent : this.muted])
        Column({ space: 2 }) {
          Text(this.parentLabel(row, false)).fontSize(this.ui.body).fontColor(this.ink)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.query.trim() && row.depth > 0) {
            Text(row.path).fontSize(this.ui.caption).fontColor(this.muted)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (row.id === this.destination) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(15).fontColor([this.accent])
        }
      }
      .layoutWeight(1).constraintSize({ minHeight: 44 })
      .padding({ left: this.query.trim() ? 10 : row.hasChildren ? 0 : 36, right: 10, top: 5, bottom: 5 })
      .enabled(this.canSelect(row.id)).accessibilitySelected(row.id === this.destination)
      .opacity(row.id === this.currentParent ? 0.5 : 1)
      .bindTips(this.parentLabel(row, true)).accessibilityText(this.parentLabel(row, true))
      .onClick(() => { this.destination = row.id })
    }
    .width('100%').borderRadius(8)
    .padding({ left: this.query.trim() ? 0 : Math.min(row.depth, 4) * 16 })
    .backgroundColor(row.id === this.destination ? this.selected : Color.Transparent)
  }

  @Builder
  Destinations() {
    Row({ space: 6 }) {
      SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(15).fontColor([this.muted])
      TextInput({ placeholder: $r('app.string.import_search_category'), text: this.query })
        .layoutWeight(1).height(38).fontSize(this.ui.body).fontColor(this.ink).padding(0)
        .backgroundColor(Color.Transparent).onChange((value: string) => this.search(value))
      if (this.query.length > 0) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.xmark_circle_fill')).fontSize(16).fontColor([this.muted])
        }
        .width(32).height(32).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.import_clear_search')).onClick(() => this.search(''))
      }
    }
    .width('100%').height(40).padding({ left: 12, right: 4 })
    .backgroundColor(this.field).borderRadius(10).margin({ bottom: 8 })
    List({ scroller: this.scroller }) {
      if (!this.query.trim() && this.currentParent !== 0) {
        ListItem() {
          Row({ space: 7 }) {
            SymbolGlyph($r('sys.symbol.folder')).fontSize(16).fontColor([this.accent])
            Text($r('app.string.import_root_category')).fontSize(this.ui.body).fontColor(this.ink).layoutWeight(1)
            if (this.destination === 0) {
              SymbolGlyph($r('sys.symbol.checkmark')).fontSize(15).fontColor([this.accent])
            }
          }
          .width('100%').height(44).padding({ left: 10, right: 10 })
          .backgroundColor(this.destination === 0 ? this.selected : Color.Transparent)
          .borderRadius(8).accessibilitySelected(this.destination === 0).onClick(() => { this.destination = 0 })
        }
      }
      if (!this.rows.length && (this.query.trim().length > 0 || this.currentParent === 0)) {
        ListItem() {
          Text(this.query.trim() ? $r('app.string.empty_no_search_results') : $r('app.string.move_no_destination'))
            .fontSize(this.ui.secondary).fontColor(this.muted).textAlign(TextAlign.Center).padding(16).width('100%')
        }
      }
      ForEach(this.rows, (row: ImportCollectionRow) => {
        ListItem() { this.DestinationRow(row) }
      }, (row: ImportCollectionRow) => JSON.stringify([row.id, this.destination === row.id,
        this.expanded.includes(row.id), this.query.trim().length > 0]))
    }
    .layoutWeight(1).width('100%').padding(4).backgroundColor(this.surface)
    .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
    .border({ color: this.divider, width: 1, radius: 12 })
    this.PathLine(true)
  }

  @Builder
  private panelContents() {
    Column() {
      if (!this.compact) {
        Text(this.byPosition ? $r('app.string.ctx_move_position') : $r('app.string.ctx_move_parent'))
          .fontSize(this.ui.heading).fontWeight(FontWeight.Bold).fontColor(this.ink).width('100%')
        this.PathLine(false)
      }
      if (this.byPosition) {
        Text(this.positionHint()).fontSize(this.ui.secondary).width('100%')
          .fontColor(this.positionText && this.targetIndex() < 0 ? this.danger : this.muted)
        TextInput({ text: this.positionText, placeholder: '1 – ' + this.count.toString() })
          .type(InputType.Number).enterKeyType(EnterKeyType.Done)
          .fontSize(this.ui.title).fontColor(this.ink).height(40).width('100%')
          .backgroundColor(this.field).borderRadius(10).margin({ top: 8, bottom: 12 })
          .accessibilityText(this.positionHint()).onChange((value: string) => { this.positionText = value })
          .onSubmit(() => this.submit())
      } else {
        this.Destinations()
      }
      Row({ space: 10 }) {
        Button($r('app.string.btn_cancel')).layoutWeight(1).height(42)
          .fontSize(this.ui.body).fontColor(this.ink).backgroundColor(this.secondary)
          .onClick(() => this.controller.close())
        Button($r('app.string.move_confirm')).layoutWeight(1.4).height(42)
          .fontSize(this.ui.body).fontColor(this.onBrand).backgroundColor(this.brand)
          .enabled(this.allowed()).onClick(() => this.submit())
      }
      .width('100%')
    }
    .width('100%').height(this.compact ? (this.byPosition ? 154 : 286) : '100%').justifyContent(FlexAlign.Center)
  }

  @Builder
  private panel() {
    Column() {
      if (this.compact) {
        Scroll() {
          this.panelContents()
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
      } else {
        this.panelContents()
      }
    }
    .width('94%').height('92%')
    .constraintSize({ maxWidth: this.byPosition ? 410 : 476, maxHeight: this.byPosition ? 248 : 534 })
    .onAreaChange((_old: Area, area: Area) => {
      if (typeof area.height === 'number') this.compact = area.height < (this.byPosition ? 220 : 296)
    })
    .justifyContent(FlexAlign.Center).backgroundColor(this.paper).borderRadius(20)
    .padding(this.compact ? 10 : 16)
  }

  build() {
    Stack() {
      Column().width('100%').height('100%').onClick(() => { this.controller.close() })
      this.panel()
    }.width('100%').height('100%')
    .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
  }
}
