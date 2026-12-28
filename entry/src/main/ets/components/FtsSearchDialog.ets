import { KeyCode } from '@kit.InputKit'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { LiteratureItem } from '../model/LiteratureItem'
import { Collection } from '../model/Collection'
import { ImportCollectionIndex, ImportCollectionRow } from '../model/ImportCollectionIndex'
import { DBHelper } from '../model/DBHelper'
import { PreferencesUtil } from '../utils/PreferencesUtil'

@CustomDialog
export struct FtsSearchDialog {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('localDataVersion') @Watch('reload') revision: number = 0
  controller: CustomDialogController
  registerBack: (fn: (() => boolean) | null) => void = () => {}
  getQuery: () => string = (): string => ''
  onArticleClick: (articleId: number) => void = () => {}
  onArticleDoubleClick: (articleId: number) => void = () => {}

  @StorageProp('themeComponentBackground') paper: string = ''
  @StorageProp('themeInputBackground') input: string = ''
  @StorageProp('themeDividerColor') line: string = ''
  @StorageProp('themeBrandPrimary') brand: string = ''
  @StorageProp('themeFontOnBrand') onBrand: string = ''
  @StorageProp('themeFontPrimary') ink: string = ''
  @StorageProp('themeFontSecondary') muted: string = ''
  @StorageProp('themeFontAccent') accent: string = ''
  @StorageProp('themeRowSelected') selected: string = ''
  @State widthVp: number = 0
  @State heightVp: number = 0
  @State searchQuery: string = ''
  // Session-only history. Do not persist search text or record every keystroke.
  @StorageLink('recentLibrarySearches') recent: string[] = []
  @State results: LiteratureItem[] = []
  @State total: number = 0
  @State isSearching: boolean = false
  @State failed: boolean = false
  @State field: number = 0
  @State period: number = 0
  @State category: number = 0
  @State order: number = 0
  @State categories: ImportCollectionRow[] = []
  @State index: number = -1
  @State peek: boolean = false
  @State membership: string = ''
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  private timer: number = -1
  private closed: boolean = false
  private generation: number = 0
  private treeVersion: number = 0
  private selection: number = 0
  private list: Scroller = new Scroller()

  private narrow(): boolean {
    return this.widthVp < (this.fold.expanded ? 620 : 680)
  }

  private facets(): boolean {
    return !this.fold.expanded && this.widthVp >= 970
  }

  private hasTerms(): boolean {
    return this.searchQuery.trim().length > 0 || this.category !== 0 || this.period !== 0
  }

  aboutToAppear(): void {
    this.closed = false
    this.registerBack(() => this.backFromPreview())
    this.searchQuery = this.getQuery()
    this.loadCategories()
    if (this.searchQuery.trim()) this.refresh()
  }

  private reload(): void {
    if (this.closed) return
    this.loadCategories()
    this.refresh()
  }

  private async loadCategories(): Promise<void> {
    const token = ++this.treeVersion
    try {
      const all = await DBHelper.queryAllCollections()
      if (token !== this.treeVersion) return
      const tree = new ImportCollectionIndex(all)
      this.categories = tree.visible(all.map((item: Collection) => item.id), '')
      if (this.category > 0 && !tree.get(this.category)) {
        this.category = 0
        this.refresh()
      } else if (this.index >= 0) {
        this.loadMembership(this.results[this.index].id)
      }
    } catch (_) {
      if (token === this.treeVersion) this.membership = '—'
    }
  }

  private async loadMembership(id: number): Promise<void> {
    const token = ++this.selection
    this.membership = '…'
    try {
      const ids = await DBHelper.queryCollectionIdsByArticleId(id)
      if (token !== this.selection) return
      this.membership = ids.length ? this.categories.filter((row: ImportCollectionRow) => ids.includes(row.id))
        .map((row: ImportCollectionRow) => row.path).join(' · ') || '—' : (this.zh ? '未分类' : 'Unfiled')
    } catch (_) {
      if (token === this.selection) this.membership = '—'
    }
  }

  private cancel(): void {
    this.generation++
    this.selection++
    if (this.timer !== -1) clearTimeout(this.timer)
    this.timer = -1
    this.isSearching = false
  }

  aboutToDisappear(): void {
    this.registerBack(null)
    this.closed = true
    this.treeVersion++
    this.cancel()
  }

  private dismiss(): void {
    if (this.closed) return
    this.closed = true
    this.treeVersion++
    this.cancel()
    this.controller.close()
  }

  private onQueryChange(value: string): void {
    this.searchQuery = value
    this.refresh(true)
  }

  private reset(clear: boolean): void {
    if (clear) this.searchQuery = ''
    this.field = this.period = this.category = this.order = 0
    this.refresh()
  }

  private refresh(wait: boolean = false): void {
    this.cancel()
    this.peek = false
    this.failed = false
    this.index = -1
    this.results = []
    this.total = 0
    if (!this.hasTerms()) return
    const token = this.generation
    this.isSearching = true
    if (wait) {
      this.timer = setTimeout(() => {
        if (token !== this.generation) return
        this.timer = -1
        this.fetchHits(token, false)
      }, 250)
    } else {
      this.fetchHits(token, false)
    }
  }

  private async fetchHits(token: number, append: boolean): Promise<void> {
    if (token !== this.generation || (append && (this.isSearching || this.results.length >= this.total))) return
    this.isSearching = true
    this.failed = false
    try {
      const page = await DBHelper.searchWorkspace(this.searchQuery, this.field, this.period, this.category,
        this.order, append ? this.results.length : 0)
      if (token !== this.generation) return
      this.results = append ? this.results.concat(page.rows) : page.rows
      this.total = page.rows.length ? page.total : this.results.length
      if (!append && this.results.length) this.choose(0, false)
    } catch (_) {
      if (token === this.generation) this.failed = true
    } finally {
      if (token === this.generation) this.isSearching = false
    }
  }

  private choose(pos: number, open: boolean): void {
    if (pos < 0 || pos >= this.results.length) return
    this.index = pos
    this.peek = open && this.narrow()
    this.loadMembership(this.results[pos].id)
  }

  private activate(pdf: boolean): void {
    const row = this.results[this.index]
    if (!row || this.closed) return
    const term = this.searchQuery.trim()
    if (term && term.length <= 160) {
      this.recent = [term].concat(this.recent.filter((prior: string) => prior !== term)).slice(0, 8)
    }
    this.dismiss()
    if (pdf) this.onArticleDoubleClick(row.id)
    else this.onArticleClick(row.id)
  }

  private backFromPreview(): boolean {
    if (this.closed || !this.peek || !this.narrow()) return false
    this.peek = false
    return true
  }

  private handleKey(event: KeyEvent): boolean {
    if (event.type !== KeyType.Down) return false
    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
      if (!this.backFromPreview()) this.dismiss()
      return true
    }
    const step = event.keyCode === KeyCode.KEYCODE_DPAD_UP ? -1 :
      event.keyCode === KeyCode.KEYCODE_DPAD_DOWN ? 1 : 0
    if (!step || !this.results.length || this.peek && this.narrow()) return false
    this.choose(Math.max(0, Math.min(this.results.length - 1, this.index + step)), false)
    this.list.scrollToIndex(this.index, false, ScrollAlign.CENTER)
    if (this.index === this.results.length - 1 && !this.failed) this.fetchHits(this.generation, true)
    return true
  }

  private labels(kind: string): string[] {
    if (kind === 'field') return this.zh ? ['全部字段', '仅标题', '仅摘要'] : ['All fields', 'Title', 'Abstract']
    if (kind === 'year') return this.zh ? ['全部年份', '2020 年起', '2019 年及以前'] : ['Any year', 'Since 2020', 'Before 2020']
    if (kind === 'order') return this.zh ? ['相关性', '年份降序', '年份升序', '标题升序'] :
      ['Relevance', 'Year ↓', 'Year ↑', 'Title ↑']
    const names: string[] = this.zh ? ['全部分类', '未分类'] : ['All collections', 'Unfiled']
    return names.concat(this.categories.map((row: ImportCollectionRow) => row.path))
  }

  private select(kind: string, pos: number): void {
    if (pos < 0) return
    if (kind === 'field') this.field = pos
    else if (kind === 'year') this.period = pos
    else if (kind === 'order') this.order = pos
    else this.category = pos < 2 ? -pos : this.categories[pos - 2]?.id ?? 0
    this.refresh()
  }

  private selectionFor(kind: string): number {
    if (kind === 'field') return this.field
    if (kind === 'year') return this.period
    if (kind === 'order') return this.order
    return this.category <= 0 ? -this.category :
      this.categories.findIndex((row: ImportCollectionRow) => row.id === this.category) + 2
  }

  @Builder
  private picker(kind: string) {
    Select(this.labels(kind).map((name: string): SelectOption => ({ value: name })))
      .menuAlign(this.ui.selectAlignment).avoidance(this.ui.selectAvoidance)
      .selected(this.selectionFor(kind)).value(this.labels(kind)[this.selectionFor(kind)] ?? '')
      .font({ size: this.ui.caption }).fontColor(this.selectionFor(kind) ? this.accent : this.ink)
      .backgroundColor(this.selectionFor(kind) ? this.selected : this.input).borderRadius(9)
      .height(this.ui.control).layoutWeight(1)
      .onSelect((value: number) => this.select(kind, value))
  }

  @Builder
  private searchBox() {
    Row({ space: 6 }) {
      SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(16).fontColor([this.muted])
      TextInput({ text: this.searchQuery, placeholder: $r('app.string.ph_fts_search') })
        .layoutWeight(1).fontSize(this.ui.body).fontColor(this.ink).padding(0)
        .backgroundColor(Color.Transparent).height(this.ui.control)
        .defaultFocus(true).enterKeyType(EnterKeyType.Search)
        .onChange((value: string) => this.onQueryChange(value))
        .onSubmit(() => {
          if (this.index >= 0) this.activate(true)
          else if (this.timer !== -1) this.refresh()
        })
        .onKeyEvent((event: KeyEvent) => this.handleKey(event))
      if (this.searchQuery.length) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.xmark_circle_fill')).fontSize(16).fontColor([this.muted])
        }.width(this.ui.control).height(this.ui.control).padding(0).backgroundColor(Color.Transparent)
          .accessibilityText(this.zh ? '清空搜索' : 'Clear search').onClick(() => this.onQueryChange(''))
      }
    }.width('100%').padding({ left: 10 }).backgroundColor(this.input).borderRadius(10)
    if (/[+#./%_<>~=!@^&|:*$?\\[\]{}≤≥±≠×÷µ‰-]/.test(this.searchQuery)) {
      Text(this.zh ? '✓ 精确匹配符号' : '✓ Literal symbol matching')
        .width('100%').fontSize(this.ui.caption).fontColor(this.accent)
    }
    Row({ space: 5 }) {
      this.picker('field')
      this.picker('year')
      if (!this.facets()) {
        this.picker('category')
      }
    }.width('100%')
    Row({ space: 6 }) {
      Text(this.zh ? '找到 ' + this.total + ' 篇' : this.total + ' results')
        .fontSize(this.ui.caption).fontColor(this.muted).layoutWeight(1).maxLines(1)
      if (this.field || this.period || this.category || this.order) {
        Button(this.zh ? '重置' : 'Reset').fontSize(this.ui.caption).fontColor(this.accent)
          .backgroundColor(Color.Transparent).height(this.ui.control).padding(4).onClick(() => this.reset(false))
      }
      this.picker('order')
    }.width('100%')
  }

  @Builder
  private categoryRow(id: number, title: string) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 7 }) {
        SymbolGlyph($r('sys.symbol.folder')).fontSize(15).fontColor([id === this.category ? this.accent : this.muted])
        Text(title).fontSize(this.ui.secondary).maxLines(2).layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor(id === this.category ? this.accent : this.ink)
      }.width('100%')
    }.width('100%').constraintSize({ minHeight: this.ui.control }).padding(8).borderRadius(8)
      .backgroundColor(id === this.category ? this.selected : Color.Transparent)
      .onClick(() => { this.category = id; this.refresh() })
  }

  @Builder
  private sidebar() {
    List({ space: 4 }) {
      ListItem() {
        Text(this.zh ? '文献分类' : 'Collections').fontSize(this.ui.caption).fontColor(this.muted).padding(8)
      }
      ListItem() { this.categoryRow(0, this.zh ? '全部分类' : 'All collections') }
      ListItem() { this.categoryRow(-1, this.zh ? '未分类' : 'Unfiled') }
      ForEach(this.categories, (row: ImportCollectionRow) => {
        ListItem() { this.categoryRow(row.id, row.path) }
      }, (row: ImportCollectionRow) => row.id + ':' + row.path)
    }.width(188).height('100%').padding(10).scrollBar(BarState.Auto)
  }
  private before(text: string): number {
    return text.toLowerCase().indexOf(this.searchQuery.trim().toLowerCase())
  }

  @Builder
  private match(text: string, title: boolean) {
    Text() {
      if (this.searchQuery.trim() && this.before(text) >= 0) {
        Span(text.slice(0, this.before(text)))
        Span(text.slice(this.before(text), this.before(text) + this.searchQuery.trim().length))
          .fontColor(this.accent).fontWeight(FontWeight.Bold)
        Span(text.slice(this.before(text) + this.searchQuery.trim().length))
      } else {
        Span(text)
      }
    }.width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      .fontSize(title ? this.ui.body : this.ui.caption).fontColor(title ? this.ink : this.muted)
      .fontWeight(title ? FontWeight.Medium : FontWeight.Normal)
  }

  @Builder
  private hit(item: LiteratureItem, pos: number) {
    Row({ space: 8 }) {
      SymbolGlyph($r('sys.symbol.doc_text')).fontSize(20).fontColor([this.accent])
      Column({ space: 4 }) {
        this.match(item.title || (this.zh ? '无标题' : 'Untitled'), true)
        Text([item.author, item.year > 0 ? item.year.toString() : '', item.publication]
          .filter((value: string) => value.length > 0).join(' · '))
          .width('100%').fontSize(this.ui.caption).fontColor(this.muted)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (item.summary) {
          this.match(item.summary, false)
        }
      }.layoutWeight(1)
    }.width('100%').alignItems(VerticalAlign.Top).padding(12).borderRadius(10)
      .backgroundColor(this.index === pos ? this.selected : Color.Transparent)
      .onClick(() => this.choose(pos, true))
  }

  @Builder
  private resultList() {
    Column({ space: 5 }) {
      if (this.heightVp < 340) {
        Scroll() {
          Column({ space: 5 }) { this.searchBox() }.width('100%')
        }.width('100%').constraintSize({ maxHeight: '60%' }).scrollBar(BarState.Auto)
      } else {
        this.searchBox()
      }
      Divider().color(this.line)
      if (this.results.length > 0) {
        List({ scroller: this.list, space: 5 }) {
          ForEach(this.results, (item: LiteratureItem, pos: number) => {
            ListItem() { this.hit(item, pos) }
          }, (item: LiteratureItem) => this.generation + ':' + item.id)
          if (this.results.length < this.total) {
            ListItem() {
              Button(this.isSearching ? $r('app.string.fts_searching') :
                (this.zh ? '加载更多' : 'Load more')).enabled(!this.isSearching)
                .backgroundColor(this.input).fontColor(this.accent).width('100%')
                .onClick(() => this.fetchHits(this.generation, true))
            }
          }
        }.width('100%').layoutWeight(1).scrollBar(BarState.Auto)
          .onReachEnd(() => { if (!this.failed) this.fetchHits(this.generation, true) })
      } else {
        Scroll() {
          Column({ space: 10 }) {
            if (this.isSearching) {
              LoadingProgress().width(22).height(22).color(this.brand)
              Text($r('app.string.fts_searching')).fontSize(this.ui.body).fontColor(this.muted)
            } else if (this.failed) {
              Text(this.zh ? '搜索失败' : 'Search failed').fontSize(this.ui.body).fontColor(this.muted)
              Button(this.zh ? '重试' : 'Retry').onClick(() => this.refresh())
            } else if (this.hasTerms()) {
              Text($r('app.string.empty_fts_no_results')).fontSize(this.ui.body).fontColor(this.muted)
              Button(this.zh ? '清除搜索条件' : 'Clear filters').fontColor(this.accent)
                .backgroundColor(this.input).onClick(() => this.reset(true))
            } else {
              if (this.recent.length > 0) {
                Row() {
                  Text(this.zh ? '最近搜索' : 'Recent searches').fontSize(this.ui.secondary).fontColor(this.muted).layoutWeight(1)
                  Button(this.zh ? '清除记录' : 'Clear history').fontSize(this.ui.caption)
                    .backgroundColor(Color.Transparent).fontColor(this.accent).height(this.ui.control)
                    .onClick(() => { this.recent = [] })
                }.width('100%')
                ForEach(this.recent, (term: string) => {
                  Button({ type: ButtonType.Normal }) {
                    Text(term).fontColor(this.ink).fontSize(this.ui.body).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  }.width('100%').height(this.ui.control).backgroundColor(this.input).borderRadius(9)
                  .onClick(() => { this.searchQuery = term; this.refresh() })
                }, (term: string) => term)
              }
              SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(26).fontColor([this.muted])
              Text($r('app.string.empty_fts_start')).fontSize(this.ui.body).fontColor(this.muted)
              Text($r('app.string.empty_fts_supports')).fontSize(this.ui.caption).fontColor(this.muted)
            }
          }.width('100%')
        }.width('100%').layoutWeight(1)
      }
    }.padding(12).layoutWeight(1).height('100%')
  }

  @Builder
  private fact(label: string, value: string) {
    Row({ space: 9 }) {
      Text(label).fontSize(this.ui.caption).fontColor(this.muted)
      Text(value || '—').fontSize(this.ui.secondary).fontColor(this.ink)
        .textAlign(TextAlign.End).layoutWeight(1).copyOption(CopyOptions.LocalDevice)
    }.width('100%')
  }

  @Builder
  private details(item: LiteratureItem) {
    Column({ space: 10 }) {
      Scroll() {
        Column({ space: 11 }) {
          Text(this.zh ? '文献预览' : 'Preview').fontSize(this.ui.caption).fontColor(this.muted)
          Text(item.title || (this.zh ? '无标题' : 'Untitled')).fontWeight(FontWeight.Bold)
            .fontSize(this.ui.title).fontColor(this.ink).copyOption(CopyOptions.LocalDevice)
          Text(item.author).fontSize(this.ui.secondary).fontColor(this.muted).copyOption(CopyOptions.LocalDevice)
          this.fact(this.zh ? '年份' : 'Year', item.year ? item.year.toString() : '')
          this.fact(this.zh ? '来源' : 'Source', item.publication)
          this.fact(this.zh ? '分类' : 'Collection', this.membership)
          if (item.doi) {
            this.fact('DOI', item.doi)
          }
          Divider().color(this.line)
          Text($r('app.string.label_abstract')).fontSize(this.ui.secondary).fontColor(this.ink)
          Text(item.summary || '—').fontSize(this.ui.body).fontColor(this.ink).copyOption(CopyOptions.LocalDevice)
        }.alignItems(HorizontalAlign.Start).width('100%')
      }.align(Alignment.Top).layoutWeight(1).width('100%')
      Row({ space: 7 }) {
        Button(this.zh ? '查看详情' : 'Details').fontColor(this.accent).backgroundColor(this.input)
          .fontSize(this.ui.secondary).height(this.ui.control).padding(5).layoutWeight(1)
          .onClick(() => this.activate(false))
        Button(item.hasPrimaryAttachment || item.filePath ? $r('app.string.ctx_open_pdf') : $r('app.string.open_label'))
          .fontColor(this.onBrand).backgroundColor(this.brand).fontSize(this.ui.secondary)
          .height(this.ui.control).padding(5).layoutWeight(1).onClick(() => this.activate(true))
      }.width('100%')
    }.width(this.narrow() ? '100%' : this.fold.expanded ? '49%' : '39%').height('100%').padding(15)
  }

  @Builder
  private panel() {
    Column() {
      Row({ space: 8 }) {
        if (this.narrow() && this.peek) {
          Button('‹').fontSize(26).fontColor(this.accent).backgroundColor(Color.Transparent)
            .accessibilityText(this.zh ? '返回' : 'Back').onClick(() => this.peek = false)
        }
        Text(this.zh ? '文献搜索' : 'Library search').fontSize(this.ui.title)
          .fontColor(this.ink).fontWeight(FontWeight.Bold).layoutWeight(1)
        if (this.facets()) {
          Text(this.zh ? '↑ ↓ 选择　 Enter 打开　 Esc 关闭' : '↑ ↓ Select   Enter Open   Esc Close')
            .fontSize(this.ui.caption).fontColor(this.muted)
        }
        Button('×', { type: ButtonType.Circle }).fontSize(22).fontColor(this.muted)
          .padding(0).width(this.ui.control).height(this.ui.control).backgroundColor(Color.Transparent)
          .accessibilityText($r('app.string.btn_close')).onClick(() => this.dismiss())
      }.width('100%').height(this.ui.toolbar).padding({ left: 16, right: 8 })
      Divider().color(this.line)
      Row() {
        if (this.facets()) {
          this.sidebar()
          Divider().vertical(true).height('100%').color(this.line)
        }
        if (!this.narrow() || !this.peek) {
          this.resultList()
        }
        if (this.index >= 0 && this.index < this.results.length && (!this.narrow() || this.peek)) {
          if (!this.narrow()) {
            Divider().vertical(true).height('100%').color(this.line)
          }
          ForEach([this.results[this.index]], (item: LiteratureItem) => {
            this.details(item)
          }, (item: LiteratureItem) => this.generation + ':' + item.id)
        }
      }.width('100%').layoutWeight(1)
    }
    .width(this.narrow() ? '100%' : Math.min(1000, this.widthVp - 38))
    .height(this.narrow() || this.heightVp < 550 ? '100%' : Math.min(650, this.heightVp - 44))
    .borderRadius(this.narrow() ? 0 : 16).backgroundColor(this.paper).clip(true)
  }

  build() {
    Stack() {
      Stack() {
        Column().width('100%').height('100%').onClick(() => this.dismiss())
        this.panel()
      }.width('100%').height('100%')
        .onAreaChange((_old: Area, area: Area) => {
          this.widthVp = Number(area.width)
          this.heightVp = Number(area.height)
        })
        .onKeyEvent((event: KeyEvent) => {
          if (event.type !== KeyType.Down) return false
          if (event.keyCode === KeyCode.KEYCODE_ENTER && this.index >= 0) {
            this.activate(true)
            return true
          }
          return this.handleKey(event)
        })
    }.width('100%').height('100%')
      .padding({ top: this.fold.top, bottom: this.fold.bottom, left: this.fold.left, right: this.fold.right })
  }
}
