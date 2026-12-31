import { KeyCode } from '@kit.InputKit'
import { DBHelper } from '../model/DBHelper'
import { FeedDraft, FeedManagementPlan, FeedOrder } from '../model/FeedManagement'
import { RssFeed } from '../model/RssFeed'
import { RssParser } from '../services/RssParser'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { PreferencesUtil } from '../utils/PreferencesUtil'

function frequency(minutes: number, zh: boolean): string {
  if (minutes === 0) return zh ? '不自动更新' : 'Off'
  if (minutes === 60) return zh ? '每小时' : 'Hourly'
  if (minutes === 1440) return zh ? '每天' : 'Daily'
  if (minutes % 60 === 0) return zh ? '每 ' + minutes / 60 + ' 小时' : 'Every ' + minutes / 60 + ' h'
  return zh ? '每 ' + minutes + ' 分钟' : 'Every ' + minutes + ' min'
}

function positionLabel(position: number, zh: boolean): string {
  return zh ? '第 ' + position + ' 位' : 'No. ' + position
}

enum Field {
  None,
  Frequency,
  Position,
  Unread,
  Read
}

@Component
struct FeedOption {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('themeInputBackground') field: string = ''
  @StorageProp('themeFontPrimary') primary: string = ''
  @StorageProp('themeFontSecondary') secondary: string = ''
  @StorageProp('themeDividerColor') divider: string = ''
  @Prop label: string
  @Prop value: number
  @Prop total: number = 0
  kind: Field = Field.None
  zh: boolean = true
  onPick: (value: number) => void = () => {}
  onCustom: () => void = () => {}

  private text(value: number): string {
    if (this.kind === Field.Frequency) return frequency(value, this.zh)
    if (this.kind === Field.Position) return positionLabel(value, this.zh)
    return value + (this.zh ? ' 天' : value === 1 ? ' day' : ' days')
  }

  private values(): number[] {
    if (this.kind === Field.Position) {
      if (this.total > 20) {
        const choices = [1, this.value - 1, this.value, this.value + 1, this.total]
        return choices.filter((n: number, i: number) => n > 0 && n <= this.total && choices.indexOf(n) === i)
      }
      const choices: number[] = []
      for (let n = 1; n <= this.total; n++) choices.push(n)
      return choices
    }
    const choices = this.kind === Field.Frequency ? [5, 15, 30, 60, 120, 360, 720, 1440] :
      [1, 3, 7, 14, 30, 60, 90, 180, 365]
    if (choices.indexOf(this.value) < 0) {
      choices.push(this.value)
      choices.sort((a: number, b: number) => a - b)
    }
    return choices
  }

  @Builder
  private options() {
    Menu() {
      MenuItemGroup({ header: this.label }) {
        ForEach(this.values(), (n: number) => {
          MenuItem({ content: this.text(n) }).selected(n === this.value).selectIcon(true)
            .onClick(() => this.onPick(n))
        }, (n: number) => n.toString())
        if (this.kind !== Field.Position || this.total > 20) {
          MenuItem({ content: this.zh ? '自定义…' : 'Custom…' }).onClick(() => this.onCustom())
        }
      }
    }
  }

  build() {
    Column({ space: 5 }) {
      Text(this.label).fontSize(this.ui.secondary).fontColor(this.secondary).width('100%')
      Row({ space: 4 }) {
        Text(this.text(this.value)).fontSize(this.ui.body).fontColor(this.primary).layoutWeight(1)
          .maxLines(2).minFontSize(12).maxFontSize(this.ui.body).textOverflow({ overflow: TextOverflow.Ellipsis })
        SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(13).fontColor([this.secondary])
      }.width('100%').constraintSize({ minHeight: this.ui.control }).padding({ left: 10, right: 9, top: 5, bottom: 5 })
      .border({ width: 1, color: this.divider, radius: 10 }).backgroundColor(this.field)
      .accessibilityGroup(true).accessibilityText(this.label + ' ' + this.text(this.value))
      .focusable(true).bindMenu(this.options, this.ui.choiceMenuOptions)
    }.layoutWeight(1)
  }
}

@Component
struct FeedManagerRow {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('themeFontPrimary') primary: string = ''
  @StorageProp('themeFontSecondary') secondary: string = ''
  @StorageProp('themeFontAccent') accent: string = ''
  @StorageProp('themeAccentBackground') tint: string = ''
  @StorageProp('themeRowSelected') selectedBg: string = ''
  @StorageProp('themeDialogBackground') paper: string = ''
  @StorageProp('themeBrandFill') fill: string = ''
  @StorageProp('themeFontOnBrand') onBrand: string = ''
  @StorageProp('feedUnreadCounts') counts: Record<string, number> = {}
  @ObjectLink draft: FeedDraft
  @Prop index: number
  @Prop total: number
  @Prop compact: boolean
  @Prop selected: boolean
  @Prop dragging: boolean
  @Prop target: number
  @Prop heightVp: number
  @Prop hideMark: boolean
  zh: boolean = true
  onEdit: () => void = () => {}
  onMove: (to: number) => void = () => {}
  onStart: (event: GestureEvent) => void = () => {}
  onDrag: (event: GestureEvent) => void = () => {}
  onGripDrop: (event: GestureEvent) => void = () => {}
  onCancel: () => void = () => {}

  private name(): string {
    return this.draft.title.trim() || this.draft.url.trim() || (this.zh ? '新订阅' : 'New feed')
  }

  private summary(): string {
    if (this.draft.id < 0) return this.zh ? '待添加' : 'New feed'
    if (this.draft.changed) return this.zh ? '修改待保存' : 'Unsaved changes'
    const count = this.counts['feed_' + this.draft.id]
    const interval = frequency(this.draft.refreshIntervalMinutes, this.zh)
    if (count === undefined) return interval
    return interval + ' · ' + (count > 0 ? count + (this.zh ? ' 未读' : ' unread') : (this.zh ? '全部已读' : 'All read'))
  }

  private gripKey(event: KeyEvent): boolean {
    if (event.type !== KeyType.Down) return false
    if (event.keyCode === KeyCode.KEYCODE_ESCAPE && this.dragging) {
      this.onCancel()
      return true
    }
    if (this.dragging || event.getModifierKeyState?.(['Ctrl']) || event.getModifierKeyState?.(['Alt']) ||
      event.getModifierKeyState?.(['Shift'])) return false
    if (event.keyCode === KeyCode.KEYCODE_DPAD_UP) this.onMove(this.index - 1)
    else if (event.keyCode === KeyCode.KEYCODE_DPAD_DOWN) this.onMove(this.index + 1)
    else if (event.keyCode === KeyCode.KEYCODE_MOVE_HOME) this.onMove(0)
    else if (event.keyCode === KeyCode.KEYCODE_MOVE_END) this.onMove(this.total - 1)
    else return false
    return true
  }

  @Builder
  private actions() {
    Menu() {
      MenuItem({ content: $r('app.string.ctx_edit_subscription') }).onClick(() => this.onEdit())
      MenuItem({ content: $r('app.string.ctx_move_top') }).enabled(this.index > 0).onClick(() => this.onMove(0))
      MenuItem({ content: $r('app.string.ctx_move_up') }).enabled(this.index > 0)
        .onClick(() => this.onMove(this.index - 1))
      MenuItem({ content: $r('app.string.ctx_move_down') }).enabled(this.index < this.total - 1)
        .onClick(() => this.onMove(this.index + 1))
      MenuItem({ content: $r('app.string.ctx_move_bottom') }).enabled(this.index < this.total - 1)
        .onClick(() => this.onMove(this.total - 1))
    }
  }

  @Builder
  private grip() {
    Column({ space: 3 }) {
      ForEach([0, 1, 2], (i: number) => {
        Row({ space: 3 }) {
          Row().width(3).height(3).borderRadius(2).backgroundColor(this.dragging ? this.accent : this.secondary)
          Row().width(3).height(3).borderRadius(2).backgroundColor(this.dragging ? this.accent : this.secondary)
        }
      }, (i: number) => i.toString())
    }.width(this.ui.control).height('100%').justifyContent(FlexAlign.Center)
    .id('rss_grip_' + this.draft.id).focusable(true)
    .accessibilityText(this.name() + ' ' + positionLabel(this.index + 1, this.zh) +
      (this.zh ? '，拖动或按上下方向键排序' : ', drag or use the up and down keys to reorder'))
    .onKeyEvent((event: KeyEvent) => this.gripKey(event))
    .bindMenu(this.actions, this.ui.choiceMenuOptions)
    .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Vertical, distance: 5 })
      .onActionStart((event: GestureEvent) => this.onStart(event))
      .onActionUpdate((event: GestureEvent) => this.onDrag(event))
      .onActionEnd((event: GestureEvent) => this.onGripDrop(event))
      .onActionCancel(() => this.onCancel()))
  }

  build() {
    Row() {
      this.grip()
      Row({ space: 9 }) {
        if (!this.hideMark) {
          Stack({ alignContent: Alignment.Center }) {
            Text(Array.from(this.name())[0].toUpperCase()).fontSize(this.ui.title + 1)
              .fontColor(this.accent).fontWeight(FontWeight.Bold).maxLines(1)
          }.width(32).height(32).borderRadius(10).backgroundColor(this.selected ? this.paper : this.tint)
        }
        Column({ space: 4 }) {
          Text(this.name()).fontSize(this.ui.body).fontWeight(this.selected ? FontWeight.Bold : FontWeight.Medium)
            .width('100%').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontColor(this.selected ? this.accent : this.primary)
          Text(this.summary()).fontSize(this.ui.caption).fontColor(this.secondary)
            .maxLines(1).width('100%').textOverflow({ overflow: TextOverflow.Ellipsis })
        }.layoutWeight(1)
      }.layoutWeight(1).height('100%').focusable(true).accessibilityGroup(true).onClick(() => this.onEdit())
      .bindContextMenu(this.actions, ResponseType.RightClick)
      .bindContextMenu(this.actions, ResponseType.LongPress)
      if (this.dragging) {
        Text(positionLabel(this.target + 1, this.zh)).fontSize(this.ui.caption).fontColor(this.onBrand)
          .padding({ left: 6, right: 6, top: 3, bottom: 3 }).margin({ right: 6 })
          .backgroundColor(this.fill).borderRadius(7)
      } else if (this.compact) {
        Button({ type: ButtonType.Normal }) {
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([this.secondary])
        }.height(this.ui.control).width(this.ui.control).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.ctx_edit_subscription')).onClick(() => this.onEdit())
      } else {
        Row() {
          Text('•••').fontSize(12).fontColor(this.secondary)
        }.height(this.ui.control).width(this.ui.control).justifyContent(FlexAlign.Center).focusable(true)
        .accessibilityText(this.zh ? '更多操作' : 'More actions').bindMenu(this.actions, this.ui.choiceMenuOptions)
      }
    }.width('100%').height(this.heightVp - 4).borderRadius(12)
    .backgroundColor(this.dragging ? this.paper : this.selected ? this.selectedBg : Color.Transparent)
    .border({ width: this.dragging ? 1.5 : 0, color: this.accent, radius: 12 })
  }
}

@CustomDialog
export struct FeedManagerDialog {
  controller: CustomDialogController
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('themeFontPrimary') primary: string = ''
  @StorageProp('themeFontSecondary') secondary: string = ''
  @StorageProp('themeFontAccent') accent: string = ''
  @StorageProp('themeBrandFill') fill: string = ''
  @StorageProp('themeFontOnBrand') onBrand: string = ''
  @StorageProp('themeFontError') danger: string = ''
  @StorageProp('themeDialogBackground') paper: string = ''
  @StorageProp('themeInputBackground') field: string = ''
  @StorageProp('themeSidebarBackground') rail: string = ''
  @StorageProp('themeAccentBackground') tint: string = ''
  @StorageProp('themeFontSuccess') green: string = ''
  @StorageProp('themeDividerColor') line: string = ''
  @State rows: FeedDraft[] = []
  @State active: FeedDraft = new FeedDraft()
  @State compact: boolean = true
  @State narrow: boolean = false
  @State hideMark: boolean = false
  @State editing: boolean = false
  @State loaded: boolean = false
  @State busy: boolean = false
  @State error: string = ''
  @State conflict: boolean = false
  @State progress: string = ''
  @State custom: Field = Field.None
  @State digits: string = ''
  @State from: number = -1
  @State target: number = -1
  @State dragOffset: number = 0
  initialId: () => number = () => 0
  editId: () => number = () => 0
  registerBack: (callback: (() => void) | null) => void = () => {}
  onSaved: (plan: FeedManagementPlan, added: number) => void = () => {}
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  private original: RssFeed[] = []
  private loadRevision: number = 0
  private removed: number[] = []
  private nextId: number = 0
  private ticket: number = 0
  private disposed: boolean = false
  private list: Scroller = new Scroller()
  private details: Scroller = new Scroller()
  private listHeight: number = 0
  private listWidth: number = 0
  private initialScroll: number = 0
  private pointerX: number = 0
  private pointerY: number = 0
  private dragY: number = 0
  private edgeTimer: number = -1
  private scrollTicket: number = 0

  aboutToAppear(): void {
    this.disposed = false
    this.registerBack(() => this.back())
    this.load()
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.ticket++
    this.scrollTicket++
    this.resetDrag()
    this.registerBack(null)
  }

  private t(zh: string, en: string): string {
    return this.zh ? zh : en
  }

  private async load(): Promise<void> {
    const ticket = ++this.ticket
    this.busy = true
    this.error = ''
    this.resetDrag()
    try {
      const feeds = await DBHelper.queryAllFeeds(true)
      if (ticket !== this.ticket) return
      const requested = this.loaded ? 0 : this.editId()
      const selected = requested || this.active.id || this.initialId()
      this.original = feeds
      this.removed = []
      // A reload can replace a draft without changing its ID or position.
      // Rebind row gestures and ObjectLinks to the new objects in that case.
      this.loadRevision++
      this.rows = feeds.map((f: RssFeed) => new FeedDraft(f))
      const matching = this.rows.find((row: FeedDraft) => row.id === selected)
      this.active = matching ?? (selected > 0 ? new FeedDraft() : this.rows[0] ?? new FeedDraft())
      this.editing = requested > 0 && this.active.id === requested
      if (selected > 0 && !matching) {
        this.error = this.t('该订阅已被移除，请重新选择。', 'This feed was removed. Select another feed.')
      }
      this.loaded = true
      this.conflict = false
      this.scrollToActive()
    } catch (_) {
      if (ticket === this.ticket) {
        this.conflict = true
        this.error = this.t('未能加载订阅，请重试。', 'Could not load subscriptions. Try again.')
      }
    } finally {
      if (ticket === this.ticket) this.busy = false
    }
  }

  private changed(): boolean {
    return this.rows.length !== this.original.length || this.active.changed ||
      this.rows.some((row: FeedDraft, i: number) => row.id !== this.original[i].id || row.changed)
  }

  private async confirm(title: string, message: string, action: string): Promise<boolean> {
    if (this.busy || this.disposed) return false
    this.busy = true
    try {
      const result = await this.getUIContext().getPromptAction().showDialog({
        title, message, buttons: [
          { text: $r('app.string.btn_cancel'), color: this.secondary },
          { text: action, color: this.danger }
        ]
      })
      return !this.disposed && result.index === 1
    } catch (_) {
      return false
    } finally {
      this.busy = false
    }
  }

  private async discard(): Promise<boolean> {
    return !this.changed() || this.confirm(this.t('放弃本次修改？', 'Discard changes?'),
      this.t('未保存的排序和订阅设置将恢复原状。', 'Unsaved changes to order and subscriptions will be lost.'),
      this.t('放弃修改', 'Discard'))
  }

  private async reload(): Promise<void> {
    if (!this.busy && await this.discard() && !this.disposed) await this.load()
  }

  private back(): void {
    if (this.progress) {
      this.ticket++
      this.progress = ''
      this.busy = false
      return
    }
    if (this.busy) return
    if (this.custom !== Field.None) this.custom = Field.None
    else if (this.from >= 0) this.resetDrag()
    else if (this.compact && this.editing) {
      this.editing = false
      this.scrollToActive()
    } else this.cancel()
  }

  private async cancel(): Promise<void> {
    if (!this.busy && await this.discard() && !this.disposed) this.controller.close()
  }

  private choose(row: FeedDraft): void {
    if (this.busy || this.from >= 0) return
    const hadDetails = !this.compact && this.active.id !== 0
    this.active = row
    this.editing = true
    if (!this.conflict) this.error = ''
    if (hadDetails) this.details.scrollEdge(Edge.Top)
  }

  private add(): void {
    if (this.busy || this.from >= 0) return
    const blank = this.rows.find((row: FeedDraft) => row.id < 0 && !row.url.trim() && !row.title.trim())
    if (blank) this.choose(blank)
    else {
      const feed = new RssFeed()
      feed.id = --this.nextId
      const added = new FeedDraft(feed)
      this.rows = this.rows.concat([added])
      this.choose(added)
    }
    this.scrollToActive()
  }

  private async remove(): Promise<void> {
    const row = this.active
    if (!row.id || this.busy || this.from >= 0) return
    const existing = row.id > 0
    const action = existing ? this.t('取消订阅', 'Unsubscribe') : this.t('放弃新增', 'Discard new feed')
    if (existing || row.title || row.url) {
      const name = row.original.title || row.title || row.url
      const message = existing ? this.t('保存后将移除「' + name + '」及缓存的文章。已入库的文献不受影响。',
        'Saving removes “' + name + '” and its cached articles. Items in your library are kept.') :
        this.t('已填写的内容将不再保留。', 'The new feed will be discarded.')
      if (!await this.confirm(action + this.t('？', '?'), message, action)) return
    }
    const index = this.indexOf(row.id)
    if (index < 0 || this.disposed) return
    if (existing) this.removed.push(row.id)
    this.rows = this.rows.filter((item: FeedDraft) => item.id !== row.id)
    this.active = this.rows[Math.min(index, this.rows.length - 1)] ?? new FeedDraft()
    this.editing = false
    if (!this.conflict) this.error = ''
    this.scrollToActive()
  }

  private problem(row: FeedDraft): string {
    const code = row.problem(this.rows, this.original)
    if (code === 'address') return this.t('请输入完整的 HTTP 或 HTTPS 订阅地址。', 'Enter a complete HTTP or HTTPS feed URL.')
    if (code === 'name') return this.t('请输入订阅名称。', 'Enter a feed name.')
    if (code === 'duplicate') return this.t('该地址已用于其他订阅。', 'Another feed already uses this address.')
    return ''
  }

  private showProblem(row: FeedDraft, message: string): void {
    if (this.active.id && (!this.compact || this.editing)) this.details.scrollEdge(Edge.Top)
    this.active = row
    this.editing = true
    this.scrollToActive()
    this.error = message
  }

  private async save(): Promise<void> {
    if (!this.loaded || this.busy || this.from >= 0 || this.custom !== Field.None) return
    if (!this.changed()) {
      this.controller.close()
      return
    }
    const invalid = this.rows.find((row: FeedDraft) => !!this.problem(row))
    if (invalid) {
      this.showProblem(invalid, this.problem(invalid))
      return
    }
    const replaced = this.rows.filter((row: FeedDraft) => row.id > 0 && row.addressChanged)
    if (replaced.length && !await this.confirm(this.t('确认更换订阅地址？', 'Change feed address?'),
      this.t('将重新获取 ' + replaced.length + ' 个订阅源。保存后会清除这些源原有的文章缓存和已读记录，已入库的文献不受影响。',
        'Replacing ' + replaced.length + ' feed(s) clears their old articles and read history. Library items are kept.'),
      this.t('确认更换', 'Replace'))) return

    const ticket = ++this.ticket
    this.busy = true
    this.error = ''
    this.conflict = false
    const plan = new FeedManagementPlan(this.original, this.rows, this.removed)
    const downloads = this.rows.filter((row: FeedDraft) => row.addressChanged)
    let checking: FeedDraft | undefined = undefined
    let added = 0
    try {
      for (let i = 0; i < downloads.length; i++) {
        const row = downloads[i]
        checking = row
        this.progress = this.t('正在校验 ', 'Checking ') + (i + 1) + '/' + downloads.length
        const result = await new RssParser().fetchSubscription(row.url.trim())
        if (ticket !== this.ticket) return
        const feed = plan.edits.find((entry: RssFeed) => entry.id === row.id)
        if (!feed) throw new Error('No feed data')
        feed.title = feed.title || result.feedTitle || feed.url
        feed.description = result.feedDescription
        feed.link = result.feedLink
        feed.lastSyncTime = Date.now()
        feed.etag = result.etag
        feed.lastModified = result.lastModified
        plan.articles.set(feed.id, RssParser.articlesForInsert(result.articles))
      }
      checking = undefined
      this.progress = ''
      added = await DBHelper.saveManagedFeeds(plan, () => ticket !== this.ticket)
    } catch (e) {
      if (ticket !== this.ticket) return
      const reason = (e as Error).message
      if (checking) {
        this.showProblem(checking, this.t('无法读取这个订阅源，请检查网络和 RSS/Atom 地址。修改尚未保存。',
          'Cannot read this feed. Check your connection and RSS/Atom URL. Nothing was saved.'))
      } else {
        this.conflict = reason === 'Feed changed' || reason === 'Duplicate feed'
        this.error = this.conflict ?
          this.t('订阅已在其他位置更改。请重新加载后再编辑。', 'Feeds changed elsewhere. Reload before editing.') :
          this.t('保存失败，修改已保留，请重试。', 'Could not save. Your edits are still here. Try again.')
      }
      return
    } finally {
      if (ticket === this.ticket) {
        this.busy = false
        this.progress = ''
      }
    }
    // A committed change must be published even when a window just closed.
    this.onSaved(plan, added)
    if (ticket === this.ticket) this.controller.close()
  }

  private indexOf(id: number): number {
    return this.rows.findIndex((row: FeedDraft) => row.id === id)
  }

  private rowHeight(): number {
    return Math.max(this.ui.desktop ? 68 : 72, this.ui.body * 2 + 32)
  }

  private scrollToActive(keyboard: boolean = false): void {
    const ticket = ++this.scrollTicket
    const id = this.active.id
    setTimeout(() => {
      if (ticket !== this.scrollTicket || this.disposed || this.from >= 0 ||
        (this.compact && this.editing) || this.active.id !== id || !this.listHeight) return
      const index = this.indexOf(id)
      if (index < 0) return
      const offset = this.list.currentOffset().yOffset
      const y = index * this.rowHeight()
      const bottom = y + this.rowHeight() - this.listHeight
      if (y < offset || bottom > offset) this.list.scrollTo({ xOffset: 0, yOffset: y < offset ? y : bottom })
      if (keyboard) this.focusGrip(id)
    }, 16)
  }

  private focusGrip(id: number): void {
    try {
      this.getUIContext().getFocusController().requestFocus('rss_grip_' + id)
    } catch (_) {
      // A touch drag can continue without keyboard focus.
    }
  }

  private move(row: FeedDraft, to: number, keyboard: boolean = false): void {
    if (this.busy || this.from >= 0) return
    const copy = FeedOrder.move(this.rows, this.indexOf(row.id), to)
    if (copy === this.rows) return
    this.active = row
    this.rows = copy
    if (!this.conflict) this.error = ''
    this.scrollToActive(keyboard)
  }

  private stopEdgeScroll(): void {
    if (this.edgeTimer !== -1) clearInterval(this.edgeTimer)
    this.edgeTimer = -1
  }

  private resetDrag(): void {
    this.stopEdgeScroll()
    this.from = -1
    this.target = -1
    this.dragOffset = 0
  }

  private begin(row: FeedDraft, event: GestureEvent): void {
    if (this.busy || this.disposed || this.from >= 0 || !this.listHeight) return
    const index = this.indexOf(row.id)
    if (index < 0) return
    this.scrollTicket++
    this.from = index
    this.initialScroll = this.list.currentOffset().yOffset
    const finger = event.fingerList[0]
    this.pointerX = finger && Number.isFinite(finger.localX) ? finger.localX - event.offsetX : this.ui.control / 2
    this.pointerY = index * this.rowHeight() - this.initialScroll +
      (finger ? finger.localY - event.offsetY + 2 : this.rowHeight() / 2)
    this.focusGrip(row.id)
    this.drag(row, event)
  }

  private recalculate(): void {
    const scroll = this.list.currentOffset().yOffset - this.initialScroll
    const height = this.rowHeight()
    this.dragOffset = FeedOrder.offset(this.from, this.rows.length, height, this.dragY, scroll)
    this.target = this.from + Math.round(this.dragOffset / height)
  }

  private edgeStep(): number {
    const y = this.pointerY + this.dragY
    const edge = Math.min(40, this.listHeight / 4)
    if (y < edge && this.list.currentOffset().yOffset > 0) return -10
    if (y > this.listHeight - edge && !this.list.isAtEnd()) return 10
    return 0
  }

  private edgeTick(): void {
    if (this.from < 0 || this.disposed) {
      this.stopEdgeScroll()
      return
    }
    const step = this.edgeStep()
    if (step === 0) this.stopEdgeScroll()
    else this.list.scrollBy(0, step)
    this.recalculate()
  }

  private drag(row: FeedDraft, event: GestureEvent): void {
    if (this.from < 0 || this.rows[this.from]?.id !== row.id) return
    const x = this.pointerX + event.offsetX
    const y = this.pointerY + event.offsetY
    if (!Number.isFinite(x) || !Number.isFinite(y) || y < -12 || y > this.listHeight + 12 ||
      x < -12 || x > this.listWidth + 12) {
      this.target = -1
      this.dragOffset = 0
      this.stopEdgeScroll()
      return
    }
    this.dragY = event.offsetY
    this.recalculate()
    if (!this.edgeStep()) this.stopEdgeScroll()
    else if (this.edgeTimer === -1) this.edgeTimer = setInterval(() => this.edgeTick(), 24)
  }

  private drop(row: FeedDraft, event: GestureEvent): void {
    if (this.from < 0 || this.rows[this.from]?.id !== row.id) return
    this.drag(row, event)
    const to = this.target
    this.resetDrag()
    if (to >= 0) this.move(row, to)
  }

  private resizePanel(width: number): void {
    const compact = width < 560
    if (this.compact !== compact) {
      this.resetDrag()
      this.compact = compact
      this.scrollToActive()
    }
    this.narrow = width < 350 || (!compact && width < 625)
  }

  private resizeList(area: Area): void {
    const width = Number(area.width)
    const height = Number(area.height)
    if (width === this.listWidth && height === this.listHeight) return
    this.resetDrag()
    this.listWidth = width
    this.listHeight = height
    this.hideMark = width < (this.ui.desktop ? 228 : 248)
    this.scrollToActive()
  }

  private fieldLabel(key: Field): string {
    if (key === Field.Position) return this.t('显示位置', 'List position')
    if (key === Field.Frequency) return this.t('更新频率', 'Update interval')
    return key === Field.Unread ? this.t('未读文章', 'Unread articles') : this.t('已读文章', 'Read articles')
  }

  private value(key: Field): number {
    if (key === Field.Position) return this.indexOf(this.active.id) + 1
    if (key === Field.Frequency) return this.active.refreshIntervalMinutes
    return key === Field.Unread ? this.active.unreadRetentionDays : this.active.readRetentionDays
  }

  private pick(key: Field, value: number): void {
    if (this.busy || this.from >= 0) return
    if (key === Field.Position) this.move(this.active, value - 1)
    else if (key === Field.Frequency) this.active.refreshIntervalMinutes = value
    else if (key === Field.Unread) this.active.unreadRetentionDays = value
    else if (key === Field.Read) this.active.readRetentionDays = value
    this.custom = Field.None
  }

  private limit(): number {
    return this.custom === Field.Position ? this.rows.length : this.custom === Field.Frequency ? 1440 : 365
  }

  private numberValid(): boolean {
    const n = Number(this.digits)
    return /^[0-9]+$/.test(this.digits) && n >= (this.custom === Field.Frequency ? 5 : 1) && n <= this.limit()
  }

  private range(): string {
    if (this.custom === Field.Position) return '1 – ' + this.limit()
    return this.custom === Field.Frequency ? this.t('5 – 1440 分钟', '5 – 1440 minutes') :
      this.t('1 – 365 天', '1 – 365 days')
  }

  private status(): string {
    if (this.active.id < 0) return this.t('待添加', 'New feed')
    if (this.active.changed || this.original[this.indexOf(this.active.id)]?.id !== this.active.id) {
      return this.t('修改待保存', 'Unsaved changes')
    }
    const time = this.active.original.lastSyncTime
    if (!(time > 0)) return this.t('尚未更新', 'Not updated yet')
    const date = new Date(time)
    const stamp = date.toDateString() === new Date().toDateString() ?
      date.getHours().toString().padStart(2, '0') + ':' + date.getMinutes().toString().padStart(2, '0') :
      date.getFullYear() + '/' + (date.getMonth() + 1) + '/' + date.getDate()
    return this.zh ? stamp + ' 已更新' : 'Updated ' + stamp
  }

  @Builder
  private heading() {
    Row({ space: 6 }) {
      if (!this.compact) {
        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph($r('sys.symbol.slider_horizontal_2')).fontSize(19).fontColor([this.accent])
        }.width(34).height(34).backgroundColor(this.tint).borderRadius(10)
      } else {
        Button({ type: ButtonType.Normal }) {
          if (this.editing && !this.progress) {
            Row({ space: 2 }) {
              SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(14).fontColor([this.accent])
              Text(this.t('列表', 'List')).fontSize(this.ui.secondary).fontColor(this.accent)
            }
          } else {
            Text($r('app.string.btn_cancel')).fontSize(this.ui.secondary).fontColor(this.secondary)
          }
        }.height(this.ui.control).width(64).padding(0).backgroundColor(Color.Transparent)
        .enabled(!this.busy || !!this.progress).onClick(() => this.back())
      }
      Text(this.compact && this.editing ?
        (this.active.id < 0 ? $r('app.string.dialog_add_subscription_title') :
        $r('app.string.dialog_edit_subscription_title')) : $r('app.string.rss_manage'))
        .layoutWeight(1).fontSize(this.ui.heading).fontWeight(FontWeight.Bold).fontColor(this.primary)
        .textAlign(this.compact ? TextAlign.Center : TextAlign.Start).maxLines(2)
        .minFontSize(13).maxFontSize(this.ui.heading).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (!this.compact) {
        Button($r('app.string.btn_cancel')).fontSize(this.ui.body).fontColor(this.secondary)
          .height(this.ui.control).padding({ left: 12, right: 12 }).backgroundColor(Color.Transparent)
          .enabled(!this.busy || !!this.progress).onClick(() => this.back())
      }
      Button({ type: ButtonType.Normal }) {
        if (this.busy) {
          LoadingProgress().height(19).width(19).color(this.onBrand)
        } else {
          Text(this.changed() ? $r('app.string.btn_save') : this.t('完成', 'Done'))
            .fontSize(this.ui.body).fontWeight(FontWeight.Medium).fontColor(this.onBrand)
            .maxLines(1).minFontSize(12).maxFontSize(this.ui.body)
        }
      }.height(this.ui.control).width(this.compact ? 64 : 72).padding(0).borderRadius(11)
      .backgroundColor(this.fill).enabled(this.loaded && !this.busy && this.from < 0)
      .onClick(() => this.save())
    }.width('100%').constraintSize({ minHeight: this.compact ? 60 : 64 })
    .padding({ left: this.compact ? 6 : 20, right: this.compact ? 10 : 18 })
  }

  @Builder
  private feedList() {
    Column() {
      Row({ space: 8 }) {
        Text(this.t('订阅源', 'Feeds')).fontSize(this.ui.body).fontWeight(FontWeight.Medium)
          .fontColor(this.primary)
        Text(this.rows.length.toString()).fontSize(this.ui.caption).fontColor(this.secondary)
          .backgroundColor(this.paper).borderRadius(6).padding({ left: 6, right: 6, top: 2, bottom: 2 })
        Blank()
        Button({ type: ButtonType.Normal }) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.plus')).fontSize(15).fontColor([this.accent])
            Text($r('app.string.btn_add')).fontSize(this.ui.body).fontColor(this.accent)
          }
        }.height(this.ui.control).padding({ left: 8, right: 8 }).borderRadius(10)
        .backgroundColor(Color.Transparent).enabled(this.from < 0).onClick(() => this.add())
      }.width('100%').height(Math.max(50, this.ui.toolbar)).padding({ left: 12, right: 6 })
      if (this.rows.length === 0) {
        Text(this.t('暂无订阅', 'No feeds yet')).fontSize(this.ui.body).fontColor(this.secondary)
          .layoutWeight(1).width('100%').textAlign(TextAlign.Center)
      } else {
        Scroll(this.list) {
          Column() {
            ForEach(this.rows, (row: FeedDraft, index: number) => {
              Stack({ alignContent: Alignment.Center }) {
                FeedManagerRow({
                  draft: row, total: this.rows.length, index: index, compact: this.compact, zh: this.zh,
                  selected: !this.compact && this.active.id === row.id,
                  dragging: this.from === index && this.target >= 0, target: this.target,
                  hideMark: this.hideMark, heightVp: this.rowHeight(),
                  onEdit: () => this.choose(row),
                  onMove: (to: number) => this.move(row, to, true),
                  onStart: (event: GestureEvent) => this.begin(row, event),
                  onDrag: (event: GestureEvent) => this.drag(row, event),
                  onGripDrop: (event: GestureEvent) => this.drop(row, event),
                  onCancel: () => { if (this.from === index) this.resetDrag() }
                })
                if (this.from === index && this.target >= 0 && this.target !== index) {
                  Row().width('96%').height(3).backgroundColor(this.accent).borderRadius(2)
                    .translate({ y: (this.target > index ? 1 : -1) * (this.rowHeight() / 2 - 2) })
                    .hitTestBehavior(HitTestMode.None)
                }
              }.width('100%').height(this.rowHeight())
              .translate({ y: FeedOrder.shift(index, this.from, this.target, this.rowHeight(), this.dragOffset) })
              .zIndex(this.from === index ? 1 : 0)
            }, (row: FeedDraft, i: number) => this.loadRevision + ':' + row.id + ':' + i)
          }.width('100%')
        }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.None)
        .onAreaChange((_old: Area, area: Area) => this.resizeList(area))
      }
    }.width(this.compact ? '100%' : '41%').height('100%')
    .padding({ left: 8, right: 8, bottom: 10 }).backgroundColor(this.rail)
  }

  @Builder
  private option(key: Field) {
    FeedOption({
      label: this.fieldLabel(key), kind: key, zh: this.zh, value: this.value(key), total: this.rows.length,
      onPick: (value: number) => this.pick(key, value),
      onCustom: () => {
        if (this.busy) return
        this.digits = this.value(key).toString()
        this.custom = key
      }
    })
  }

  @Builder
  private form() {
    Scroll(this.details) {
      Column() {
        Row({ space: 5 }) {
          Text(this.t('订阅信息', 'Feed details')).layoutWeight(1)
            .fontSize(this.ui.title).fontWeight(FontWeight.Medium).fontColor(this.primary)
          if (!this.active.changed && this.active.original.lastSyncTime > 0 &&
            this.original[this.indexOf(this.active.id)]?.id === this.active.id) {
            SymbolGlyph($r('sys.symbol.checkmark_circle')).fontSize(15).fontColor([this.green])
          }
          Text(this.status()).fontSize(this.ui.caption).fontColor(this.secondary).constraintSize({ maxWidth: '58%' })
            .textAlign(TextAlign.End).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.width('100%').constraintSize({ minHeight: 54 })

        Text($r('app.string.label_feed_name')).fontSize(this.ui.secondary).fontColor(this.secondary)
          .width('100%').margin({ bottom: 5 })
        TextInput({ text: this.active.title, placeholder: this.active.id < 0 ?
          $r('app.string.ph_feed_name_optional') : $r('app.string.label_feed_name') })
          .height(this.ui.control).fontSize(this.ui.body).fontColor(this.primary).padding({ left: 10, right: 10 })
          .backgroundColor(this.field).border({ width: 1, color: this.line, radius: 10 })
          .accessibilityText($r('app.string.label_feed_name'))
          .onChange((value: string) => {
            this.active.title = value
            if (!this.conflict) this.error = ''
          })
        Row() {
          Text(this.t('订阅地址', 'Feed URL')).fontSize(this.ui.secondary).fontColor(this.secondary).layoutWeight(1)
          if (this.active.id > 0 && this.active.addressChanged) {
            Button(this.t('恢复原地址', 'Restore URL')).fontSize(this.ui.caption).fontColor(this.accent)
              .padding({ left: 6, right: 6 }).backgroundColor(Color.Transparent).height(this.ui.control)
              .onClick(() => {
                this.active.url = this.active.original.url
                if (!this.conflict) this.error = ''
              })
          }
        }.width('100%').margin({ top: 12, bottom: 5 })
        TextInput({ text: this.active.url, placeholder: 'https://' })
          .height(this.ui.control).fontSize(this.ui.secondary).fontColor(this.primary)
          .padding({ left: 10, right: 10 }).backgroundColor(this.field)
          .border({ width: 1, color: this.line, radius: 10 }).accessibilityText($r('app.string.label_rss_url'))
          .onChange((value: string) => {
            this.active.url = value
            if (!this.conflict) this.error = ''
          })
        if (this.active.url && this.active.addressChanged && !this.error && this.problem(this.active)) {
          Text(this.problem(this.active)).fontSize(this.ui.caption).fontColor(this.danger)
            .width('100%').margin({ top: 5 })
        }
        Row({ space: 12 }) {
          this.option(Field.Frequency)
          this.option(Field.Position)
        }.width('100%').alignItems(VerticalAlign.Bottom).margin({ top: 14 })

        Divider().color(this.line).margin({ top: 18, bottom: 15 })
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.clock')).fontSize(15).fontColor([this.secondary])
          Text(this.t('文章保留时间', 'Article retention')).fontSize(this.ui.title)
            .fontWeight(FontWeight.Medium).fontColor(this.primary).layoutWeight(1)
        }.width('100%').margin({ bottom: 11 })
        Row({ space: 12 }) {
          this.option(Field.Unread)
          this.option(Field.Read)
        }.width('100%').alignItems(VerticalAlign.Bottom)
        Text(this.t('未读从收到时算起，已读从标为已读时算起。1 天为 24 小时，保存后立即清理到期文章，不影响已入库的文献。',
          'Unread time starts on arrival. Read time starts when marked read. Each day is 24 hours. Saving clears expired feed items, keeping your library intact.'))
          .fontSize(this.ui.caption).fontColor(this.secondary).width('100%').margin({ top: 8 })

        Row() {
          Button({ type: ButtonType.Normal }) {
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.trash')).fontSize(15).fontColor([this.danger])
              Text(this.active.id < 0 ? this.t('放弃新增', 'Discard new feed') : $r('app.string.ctx_unsubscribe'))
                .fontSize(this.ui.secondary).fontColor(this.danger)
            }
          }.height(this.ui.control).padding({ left: 2, right: 8 }).backgroundColor(Color.Transparent)
          .onClick(() => this.remove())
        }.width('100%').margin({ top: 20 })
      }.width('100%').padding({ left: this.narrow ? 12 : 19, right: this.narrow ? 12 : 19, bottom: 14 })
    }.layoutWeight(1).height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
  }

  @Builder
  private inputNumber() {
    Stack({ alignContent: Alignment.Center }) {
      Column().width('100%').height('100%').backgroundColor('#45000000')
        .onClick(() => { this.custom = Field.None })
      Scroll() {
        Column({ space: 10 }) {
          Text(this.fieldLabel(this.custom)).fontSize(this.ui.title).fontColor(this.primary)
            .fontWeight(FontWeight.Medium).width('100%')
          Text(this.range()).fontSize(this.ui.secondary).fontColor(this.numberValid() ? this.secondary : this.danger)
            .width('100%')
          TextInput({ text: this.digits, placeholder: this.range() }).type(InputType.Number).fontColor(this.primary)
            .fontSize(this.ui.body).height(this.ui.control).backgroundColor(this.field).borderRadius(10)
            .enterKeyType(EnterKeyType.Done).onChange((value: string) => { this.digits = value })
            .onSubmit(() => { if (this.numberValid()) this.pick(this.custom, Number(this.digits)) })
          Row({ space: 8 }) {
            Button($r('app.string.btn_cancel')).fontColor(this.accent).fontSize(this.ui.body).layoutWeight(1)
              .height(this.ui.control).backgroundColor(Color.Transparent).onClick(() => { this.custom = Field.None })
            Button($r('app.string.btn_confirm')).fontColor(this.onBrand).backgroundColor(this.fill)
              .layoutWeight(1).height(this.ui.control).fontSize(this.ui.body).enabled(this.numberValid())
              .onClick(() => this.pick(this.custom, Number(this.digits)))
          }.width('100%')
        }.padding(18).width('100%')
      }.width('90%').constraintSize({ maxWidth: 330, maxHeight: '94%' })
      .borderRadius(18).backgroundColor(this.paper).scrollBar(BarState.Auto)
    }.width('100%').height('100%')
  }

  @Builder
  private panel() {
    Column() {
      this.heading()
      Divider().color(this.line)
      if (this.progress || this.error) {
        Row({ space: 6 }) {
          Text(this.progress || this.error).fontColor(this.progress ? this.accent : this.danger)
            .fontSize(this.ui.caption).layoutWeight(1)
          if (this.conflict) {
            Button(this.loaded ? this.t('重新加载', 'Reload') : $r('app.string.btn_retry'))
              .height(this.ui.control).fontSize(this.ui.secondary).fontColor(this.accent)
              .backgroundColor(Color.Transparent).enabled(!this.busy).onClick(() => this.reload())
          }
        }.width('100%').padding({ left: 14, right: 12, top: 5, bottom: 5 })
      }
      Row() {
        if (this.loaded) {
          if (!this.compact || !this.editing) {
            this.feedList()
          }
          if (!this.compact) {
            Divider().vertical(true).height('100%').color(this.line)
          }
          if (!this.compact || this.editing) {
            if (this.active.id) {
              this.form()
            } else {
              Text(this.rows.length ? this.t('请选择要编辑的订阅源', 'Select a feed to edit') :
                this.t('添加订阅源后可在这里编辑', 'Add a feed to edit its settings'))
                .fontColor(this.secondary).fontSize(this.ui.body).textAlign(TextAlign.Center)
                .layoutWeight(1).padding(this.ui.gutter)
            }
          }
        }
      }.width('100%').layoutWeight(1).enabled(!this.busy)
    }.width(this.ui.compactWindow ? '96%' : '94%').height('93%')
    .constraintSize({ maxWidth: 720, maxHeight: this.ui.desktop ? 560 : this.compact ? 680 : 590 })
    .backgroundColor(this.paper).borderRadius(20).clip(true).enabled(this.custom === Field.None)
    .onAreaChange((_old: Area, area: Area) => this.resizePanel(Number(area.width)))
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column().width('100%').height('100%').onClick(() => this.back())
      this.panel()
      if (this.custom !== Field.None) {
        this.inputNumber()
      }
    }.width('100%').height('100%')
    .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
  }
}
