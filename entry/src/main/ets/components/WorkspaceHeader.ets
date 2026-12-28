import { WorkspaceTab } from '../model/WorkspaceTab'
import { WorkspaceSessionManager } from '../services/WorkspaceSessionManager'
import { LayoutMetrics } from '../utils/LayoutMetrics'
import { KeyCode } from '@kit.InputKit'
import { PreferencesUtil } from '../utils/PreferencesUtil'

@Component
export struct WorkspaceHeader {
  @Prop windowWidth: number = 0
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeRowHover') rowHover: string = ''
  @StorageLink('themeDividerColor') dividerColor: string = ''
  @StorageLink('themeTransparent') transparent: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themePageBackground') pageBackground: string = ''
  @Prop @Watch('onVersionChanged') version: number = 0
  @State contextTab: WorkspaceTab = WorkspaceTab.library()
  @State contextLabel: string = ''
  @State pdfTabs: Array<WorkspaceTab> = []
  @State activeId: string = 'library'
  @State private stripWidth: number = 0
  @StorageProp('workspaceDraftIds') draftIds: string = ''
  @StorageProp('themeFontWarning') warning: string = ''
  @State private listOpen: boolean = false
  @State private menuId: string = ''
  @State private dragId: string = ''
  @State private dropAt: number = -1
  private dragOrder: string[] = []
  private dragScroll: number = 0
  onDismissed: (count: number) => void = () => {}
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  private tabScroller: Scroller = new Scroller()
  private revealTimerId: number = -1

  aboutToAppear(): void {
    this.refresh()
  }

  aboutToDisappear(): void {
    if (this.revealTimerId !== -1) {
      clearTimeout(this.revealTimerId)
      this.revealTimerId = -1
    }
  }

  private onVersionChanged(): void {
    this.refresh()
  }

  private refresh(): void {
    this.dragId = ''
    this.dropAt = -1
    this.contextTab = WorkspaceSessionManager.getCurrentContext()
    this.contextLabel = this.contextTab.label
    this.pdfTabs = WorkspaceSessionManager.getPdfTabs()
    if (!this.pdfTabs.length || this.windowWidth >= 600) this.listOpen = false
    this.activeId = WorkspaceSessionManager.getActiveTabId()
    this.revealActivePdfTab()
  }

  private tabWidth(): number {
    if (this.stripWidth <= 0) return 188
    const count = Math.max(1, this.pdfTabs.length)
    if (this.windowWidth < 440) return this.stripWidth
    const fit = Math.floor((this.stripWidth - 3 * (count - 1)) / count)
    return Math.min(this.stripWidth, Math.min(248, Math.max(this.windowWidth < 820 ? 132 : 164, fit)))
  }

  private sizeStrip(width: number): void {
    if (width <= 0 || this.stripWidth === Math.floor(width)) return
    this.stripWidth = Math.floor(width)
    this.dragId = ''
    this.dropAt = -1
    if (this.windowWidth >= 600) this.listOpen = false
    this.revealActivePdfTab()
  }

  private tabOffset(activeIndex: number, current: number): number {
    const width = this.tabWidth()
    const start = activeIndex * (width + 3)
    const end = start + width
    if (start < current) return start
    if (end > current + this.stripWidth) return Math.max(0, end - this.stripWidth)
    return current
  }

  private revealActivePdfTab(): void {
    if (this.revealTimerId !== -1) clearTimeout(this.revealTimerId)
    this.revealTimerId = -1
    if (!this.activeId.startsWith('pdf_') || this.stripWidth <= 0) return
    // Wait for the strip to lay out its new children. A tab already in full
    // view stays put, including after a side pane or window size change.
    this.revealTimerId = setTimeout(() => {
      this.revealTimerId = -1
      const index = this.pdfTabs.findIndex((tab: WorkspaceTab): boolean => tab.id === this.activeId)
      if (index < 0) return
      const current = this.tabScroller.currentOffset()?.xOffset ?? 0
      const target = this.tabOffset(index, current)
      if (target !== current) this.tabScroller.scrollTo({ xOffset: target, yOffset: 0, animation: false })
    }, 30)
  }

  private tabKey(id: string, event: KeyEvent): boolean {
    if (event.type !== KeyType.Down || event.getModifierKeyState?.(['Ctrl']) ||
      event.getModifierKeyState?.(['Alt']) || event.getModifierKeyState?.(['Shift'])) return false
    const index = this.pdfTabs.findIndex((tab: WorkspaceTab): boolean => tab.id === id)
    if (index < 0) return false
    const last = this.pdfTabs.length - 1
    let next = index
    if (event.keyCode === KeyCode.KEYCODE_DPAD_LEFT) next = Math.max(0, index - 1)
    else if (event.keyCode === KeyCode.KEYCODE_DPAD_RIGHT) next = Math.min(last, index + 1)
    else if (event.keyCode === KeyCode.KEYCODE_MOVE_HOME) next = 0
    else if (event.keyCode === KeyCode.KEYCODE_MOVE_END) next = last
    else if (event.keyCode !== KeyCode.KEYCODE_ENTER && event.keyCode !== KeyCode.KEYCODE_SPACE) return false
    const target = this.pdfTabs[next].id
    this.switchPdf(target)
    if (target !== id) {
      try {
        this.getUIContext().getFocusController().requestFocus('workspace_tab_' + target)
      } catch (_) {
        // A simultaneous close can remove the focus node before layout.
      }
    }
    return true
  }

  private closePdf(id: string): void {
    this.dismiss(id, 'single')
  }

  private dismiss(id: string, action: string): void {
    this.listOpen = false
    const removed = WorkspaceSessionManager.dismissPdfs(id, action)
    this.onDismissed(removed)
    this.refresh()
  }

  private switchPdf(id: string): void {
    this.listOpen = false
    WorkspaceSessionManager.switchTab(id)
    this.refresh()
  }

  private hasDraft(tab: WorkspaceTab): boolean {
    return this.draftIds.includes(',' + tab.articleId + ',')
  }

  private moveBy(id: string, delta: number): void {
    const order = this.pdfTabs.map((tab: WorkspaceTab) => tab.id)
    if (WorkspaceSessionManager.movePdf(id, order.indexOf(id) + delta, order)) this.refresh()
  }

  private startTabDrag(id: string): void {
    if (this.pdfTabs.length < 2) return
    this.dragOrder = this.pdfTabs.map((tab: WorkspaceTab) => tab.id)
    this.dragId = id
    this.dragScroll = this.tabScroller.currentOffset()?.xOffset ?? 0
    this.dropAt = this.dragOrder.indexOf(id)
  }

  private updateTabDrag(event: GestureEvent, finish: boolean): void {
    if (!this.dragId) return
    const pitch = this.tabWidth() + 3
    const start = this.dragOrder.indexOf(this.dragId)
    const scroll = this.tabScroller.currentOffset()?.xOffset ?? 0
    const dx = event.offsetX + scroll - this.dragScroll
    const center = pitch * start + this.tabWidth() / 2 + dx - scroll
    if (!finish && (center < 20 || center > this.stripWidth - 20)) {
      this.tabScroller.scrollBy(center < 20 ? -18 : 18, 0)
    }
    this.dropAt = Math.abs(event.offsetY) > this.ui.toolbar ? -1 :
      Math.min(this.dragOrder.length - 1, Math.max(0, start + Math.round(dx / pitch)))
    if (finish) {
      WorkspaceSessionManager.movePdf(this.dragId, this.dropAt, this.dragOrder)
      this.dragId = ''
      this.dropAt = -1
      this.refresh()
    }
  }

  @Builder
  private tabActions() {
    Menu() {
      if (this.pdfTabs[0]?.id !== this.menuId) {
        MenuItem({ content: this.zh ? '向左移动' : 'Move left' }).onClick(() => this.moveBy(this.menuId, -1))
      }
      if (this.pdfTabs[this.pdfTabs.length - 1]?.id !== this.menuId) {
        MenuItem({ content: this.zh ? '向右移动' : 'Move right' }).onClick(() => this.moveBy(this.menuId, 1))
      }
      MenuItem({ content: this.zh ? '关闭此标签' : 'Close tab' }).onClick(() => this.closePdf(this.menuId))
      if (this.pdfTabs.length > 1) {
        MenuItem({ content: $r('app.string.pdf_close_others') }).onClick(() => this.dismiss(this.menuId, 'others'))
        MenuItem({ content: $r('app.string.pdf_close_all') }).onClick(() => this.dismiss('', 'all'))
      }
    }
  }

  @Builder
  private openDocuments() {
    Column({ space: 8 }) {
      Text((this.zh ? '已打开的 PDF · ' : 'Open PDFs · ') + this.pdfTabs.length)
        .fontSize(this.ui.heading).fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
        .width('100%').padding({ left: 8, right: 36 })
      List({ space: 4 }) {
        ForEach(this.pdfTabs, (tab: WorkspaceTab) => {
          ListItem() {
            Row({ space: 10 }) {
              SymbolGlyph($r('sys.symbol.doc_text')).fontSize(20).fontColor([this.fontError])
              Column({ space: 4 }) {
                Text(tab.label).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
                  .fontSize(this.ui.body).fontColor(this.activeId === tab.id ? this.brandPrimary : this.fontPrimary)
                Text((this.activeId === tab.id ? '✓  ' : '') +
                  (this.zh ? '第 ' + PreferencesUtil.getPdfReadPage(tab.articleId) + ' 页' :
                    'Page ' + PreferencesUtil.getPdfReadPage(tab.articleId)) +
                  (this.hasDraft(tab) ? (this.zh ? '   ● 未保存批注' : '   ● Unsaved annotation') : ''))
                  .fontSize(this.ui.caption).fontColor(this.hasDraft(tab) ? this.fontError : this.fontSecondary)
              }.layoutWeight(1).alignItems(HorizontalAlign.Start).onClick(() => this.switchPdf(tab.id))
              Button({ type: ButtonType.Circle }) {
                SymbolGlyph($r('sys.symbol.xmark')).fontSize(14).fontColor([this.fontSecondary])
              }.width(this.ui.control).height(this.ui.control).backgroundColor(this.transparent)
                .accessibilityText($r('app.string.tip_close_tab')).onClick(() => this.closePdf(tab.id))
            }.padding({ left: 12, right: 4, top: 9, bottom: 9 }).width('100%').borderRadius(12)
              .backgroundColor(this.activeId === tab.id ? this.rowHover : this.transparent)
          }
        }, (tab: WorkspaceTab) => tab.id + ':' + tab.label + ':' + this.hasDraft(tab))
      }.layoutWeight(1).width('100%')
      Row({ space: 8 }) {
        if (this.activeId.startsWith('pdf_') && this.pdfTabs.length > 1) {
          Button($r('app.string.pdf_close_others')).layoutWeight(1).height(this.ui.control)
            .backgroundColor(this.rowHover).fontColor(this.fontPrimary).fontSize(this.ui.secondary)
            .onClick(() => this.dismiss(this.activeId, 'others'))
        }
        Button($r('app.string.pdf_close_all')).layoutWeight(1).height(this.ui.control)
          .fontSize(this.ui.secondary).backgroundColor(this.rowHover).fontColor(this.fontPrimary)
          .onClick(() => this.dismiss('', 'all'))
      }.width('100%')
    }.padding(14).height('100%').width('100%')
  }

  @Builder
  private countButton() {
    Row({ space: 3 }) {
      Text(this.pdfTabs.length.toString()).fontSize(this.ui.secondary).fontColor(this.fontPrimary)
      SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(13).fontColor([this.fontSecondary])
    }.width(Math.max(this.ui.control, 44)).height(this.ui.control).borderRadius(9)
      .backgroundColor(this.componentBackground).justifyContent(FlexAlign.Center)
      .focusable(true).bindTips($r('app.string.tip_more_tabs')).accessibilityText($r('app.string.tip_more_tabs'))
  }

  build() {
    Row() {
      Row({ space: 7 }) {
        SymbolGlyph(this.contextTab.icon)
          .fontSize(16)
          .fontColor([this.activeId === this.contextTab.id ? this.brandPrimary : this.fontSecondary])

        if (this.windowWidth >= 440 || !this.pdfTabs.length) {
          Text(this.contextLabel)
            .fontSize(this.ui.secondary)
            .fontWeight(this.activeId === this.contextTab.id ? FontWeight.Medium : FontWeight.Regular)
            .fontColor(this.activeId === this.contextTab.id ? this.fontAccent : this.fontPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
      }
      .width(this.windowWidth < 440 && this.pdfTabs.length ? this.ui.control :
        this.windowWidth < 600 ? Math.max(54, Math.min(128, this.windowWidth * 0.27)) :
          this.pdfTabs.length > 1 && this.windowWidth < 860 ? 112 : 174)
      .justifyContent(FlexAlign.Center).bindTips(this.contextLabel).accessibilityText(this.contextLabel)
      .hoverEffect(HoverEffect.Highlight).focusable(true)
      .height(this.ui.control)
      .padding({ left: 10, right: 10 })
      .borderRadius(6)
      .backgroundColor(this.activeId === this.contextTab.id ? this.componentBackground : this.rowHover)
      .border({ width: 1, color: this.activeId === this.contextTab.id ? this.dividerColor : this.transparent })
      .shadow(this.activeId === this.contextTab.id ?
        { radius: 3, color: this.hoverOverlay, offsetY: 1 } :
        { radius: 0, color: this.transparent, offsetY: 0 })
      .onClick(() => {
        WorkspaceSessionManager.switchToContext()
        this.refresh()
      })

      Divider()
        .vertical(true)
        .height(24)
        .strokeWidth(1)
        .color(this.dividerColor)
        .margin({ left: 8, right: 6 })

      Scroll(this.tabScroller) {
        Row({ space: 3 }) {
          ForEach(this.pdfTabs, (tab: WorkspaceTab) => {
            Row() {
              Row({ space: 4 }) {
                if (this.tabWidth() >= 148) {
                  SymbolGlyph($r('sys.symbol.doc_text')).fontSize(14).fontColor([this.fontError])
                }

                Text(tab.label)
                  .fontSize(this.ui.secondary)
                  .fontColor(this.activeId === tab.id ? this.brandPrimary : this.fontSecondary)
                  .fontWeight(this.activeId === tab.id ? FontWeight.Medium : FontWeight.Regular)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                if (this.hasDraft(tab)) {
                  Row().width(7).height(7).borderRadius(4).backgroundColor(this.warning || '#DA7800')
                    .accessibilityText(this.zh ? '未保存批注' : 'Unsaved annotation')
                }
              }
              .height('100%')
              .layoutWeight(1)
              .id('workspace_tab_' + tab.id)
              .bindTips(tab.label).accessibilityText(tab.label).focusable(true)
              .onKeyEvent((event: KeyEvent) => this.tabKey(tab.id, event))
              .onClick(() => this.switchPdf(tab.id))
              .bindContextMenu(this.tabActions, ResponseType.RightClick, { onAppear: () => { this.menuId = tab.id } })
              .bindContextMenu(this.tabActions, ResponseType.LongPress, { onAppear: () => { this.menuId = tab.id } })
              .priorityGesture(PanGesture({ direction: PanDirection.Horizontal, distance: 5 })
                .allowedTypes([SourceTool.MOUSE])
                .onActionStart(() => this.startTabDrag(tab.id))
                .onActionUpdate((event: GestureEvent) => this.updateTabDrag(event, false))
                .onActionEnd((event: GestureEvent) => this.updateTabDrag(event, true))
                .onActionCancel(() => { this.dragId = ''; this.dropAt = -1 }))

              Stack() {
                Column()
                  .width(22)
                  .height(22)
                  .borderRadius(11)
                  .backgroundColor(this.hoverOverlay)
                SymbolGlyph($r('sys.symbol.xmark'))
                  .fontSize(12)
                  .fontColor([this.fontSecondary])
              }
              .width(this.ui.control).height(this.ui.control)
              .hoverEffect(HoverEffect.Highlight).focusable(true)
              .bindTips($r('app.string.tip_close_tab'))
              .accessibilityText($r('app.string.tip_close_tab'))
              .onClick(() => {
                this.closePdf(tab.id)
              })
            }
            .width(this.tabWidth()).hoverEffect(HoverEffect.Highlight)
            .height(this.ui.control)
            .padding({ left: 10, right: 5 })
            .borderRadius({ topLeft: 6, topRight: 6, bottomLeft: 3, bottomRight: 3 })
            .backgroundColor(this.activeId === tab.id ? this.componentBackground : this.pageBackground)
            .opacity(this.dragId === tab.id ? 0.62 : 1)
            .borderWidth({ top: this.activeId === tab.id ? 3 : 0,
              bottom: this.dropAt >= 0 && this.dragOrder[this.dropAt] === tab.id ? 3 : 0 })
            .borderColor(this.brandPrimary)
            .shadow(this.activeId === tab.id ?
              { radius: 3, color: this.hoverOverlay, offsetY: 1 } :
              { radius: 0, color: this.transparent, offsetY: 0 })
          }, (tab: WorkspaceTab) => tab.id + ':' + tab.label)
        }
        .justifyContent(FlexAlign.Start)
        .alignItems(VerticalAlign.Center)
      }
      .scrollable(ScrollDirection.Horizontal)
      .onAreaChange((_old: Area, area: Area) => {
        if (typeof area.width === 'number') this.sizeStrip(area.width)
      })
      .scrollBar(BarState.Off)
      .layoutWeight(1)
      .align(Alignment.Start)

      if (this.pdfTabs.length > 0) {
        if (this.windowWidth < 600) {
          Row() { this.countButton() }.margin({ left: 4 }).onClick(() => { this.listOpen = true })
            .bindSheet($$this.listOpen, this.openDocuments, { height: '66%', dragBar: true, showClose: true,
              backgroundColor: this.componentBackground })
        } else {
          Row() { this.countButton() }.margin({ left: 4 }).bindMenu(this.pdfMenuBuilder)
        }
      }
    }
    .layoutWeight(1)
    .height(this.ui.control)
    .alignItems(VerticalAlign.Center)
    .backgroundColor(this.rowHover)
  }

  @Builder
  pdfMenuBuilder() {
    Menu() {
      ForEach(this.pdfTabs, (tab: WorkspaceTab) => {
        MenuItem({ content: (this.activeId === tab.id ? '✓  ' : '') + this.truncateLabel(tab.label) +
          (this.hasDraft(tab) ? (this.zh ? ' · 未保存' : ' · Draft') : '') })
          .onClick(() => {
            this.switchPdf(tab.id)
          })
      }, (tab: WorkspaceTab) => 'menu_' + tab.id + ':' + tab.label)

      if (this.activeId.startsWith('pdf_')) {
        MenuItem({ content: $r('app.string.pdf_close_current') })
          .onClick(() => {
            this.closePdf(this.activeId)
          })
        if (this.pdfTabs.length > 1) {
          MenuItem({ content: $r('app.string.pdf_close_others') })
            .onClick(() => {
              this.dismiss(this.activeId, 'others')
            })
        }
      }
      MenuItem({ content: $r('app.string.pdf_close_all') })
        .onClick(() => {
          this.dismiss('', 'all')
        })
    }
    .width(Math.min(340, Math.max(200, this.windowWidth - 24)))
  }

  private truncateLabel(label: string): string {
    const maxLen: number = 24
    if (label.length <= maxLen) {
      return label
    }
    return label.substring(0, maxLen) + '...'
  }
}
