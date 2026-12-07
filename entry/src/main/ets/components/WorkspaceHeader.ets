import { WorkspaceTab } from '../model/WorkspaceTab'
import { WorkspaceSessionManager } from '../services/WorkspaceSessionManager'

@Component
export struct WorkspaceHeader {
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
  @State pdfTabs: Array<WorkspaceTab> = []
  @State activeId: string = 'library'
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
    this.contextTab = WorkspaceSessionManager.getCurrentContext()
    this.pdfTabs = WorkspaceSessionManager.getPdfTabs()
    this.activeId = WorkspaceSessionManager.getActiveTabId()
    this.revealActivePdfTab()
  }

  /**
   * The tab strip is a free horizontal Scroll rather than a paged list. Keep
   * the selected PDF near the third visible slot so that its title and nearby
   * tabs remain available after switching through the menu or document list.
   */
  private revealActivePdfTab(): void {
    if (!this.activeId.startsWith('pdf_')) {
      return
    }
    let activeIndex: number = -1
    for (let i: number = 0; i < this.pdfTabs.length; i++) {
      if (this.pdfTabs[i].id === this.activeId) {
        activeIndex = i
        break
      }
    }
    if (activeIndex < 0) {
      return
    }
    const targetOffset: number = Math.max(0, activeIndex * 191 - 382)
    // Wait until ForEach has laid out a newly opened/selected tab before moving.
    if (this.revealTimerId !== -1) {
      clearTimeout(this.revealTimerId)
    }
    this.revealTimerId = setTimeout(() => {
      this.revealTimerId = -1
      this.tabScroller.scrollTo({
        xOffset: targetOffset,
        yOffset: 0,
        animation: { duration: 180, curve: Curve.EaseOut }
      })
    }, 30)
  }

  private closePdf(id: string): void {
    WorkspaceSessionManager.closeTab(id)
    this.refresh()
  }

  private switchPdf(id: string): void {
    WorkspaceSessionManager.switchTab(id)
    this.refresh()
  }

  build() {
    Row() {
      Row({ space: 7 }) {
        SymbolGlyph(this.contextTab.icon)
          .fontSize(16)
          .fontColor([this.activeId === this.contextTab.id ? this.brandPrimary : this.fontSecondary])

        Text(this.contextTab.label)
          .fontSize(13)
          .fontWeight(this.activeId === this.contextTab.id ? FontWeight.Medium : FontWeight.Regular)
          .fontColor(this.activeId === this.contextTab.id ? this.fontAccent : this.fontPrimary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
      }
      .width(174)
      .height(34)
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
              Row() {
                SymbolGlyph($r('sys.symbol.doc_text'))
                  .fontSize(14)
                  .fontColor([this.fontError])

                Text(tab.label)
                  .fontSize(13)
                  .fontColor(this.activeId === tab.id ? this.fontPrimary : this.fontSecondary)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                  .margin({ left: 6 })
              }
              .height('100%')
              .layoutWeight(1)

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
              .bindTips($r('app.string.tip_close_tab'))
              .accessibilityText($r('app.string.tip_close_tab'))
              .onClick(() => {
                this.closePdf(tab.id)
              })
            }
            .width(188)
            .height(34)
            .padding({ left: 10, right: 5 })
            .borderRadius({ topLeft: 6, topRight: 6, bottomLeft: 3, bottomRight: 3 })
            .backgroundColor(this.activeId === tab.id ? this.componentBackground : this.pageBackground)
            .border({
              width: this.activeId === tab.id ? 1 : 0,
              color: this.activeId === tab.id ? this.dividerColor : this.transparent
            })
            .shadow(this.activeId === tab.id ?
              { radius: 3, color: this.hoverOverlay, offsetY: 1 } :
              { radius: 0, color: this.transparent, offsetY: 0 })
            .onClick(() => {
              this.switchPdf(tab.id)
            })
          }, (tab: WorkspaceTab) => tab.id)
        }
        .justifyContent(FlexAlign.Start)
        .alignItems(VerticalAlign.Center)
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .layoutWeight(1)
      .align(Alignment.Start)

      if (this.pdfTabs.length > 0) {
        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(16)
          .fontColor([this.fontSecondary])
          .width(34)
          .height(34)
          .borderRadius(6)
          .backgroundColor(this.transparent)
          .margin({ left: 5 })
          .bindTips($r('app.string.tip_more_tabs'))
          .accessibilityText($r('app.string.tip_more_tabs'))
          .bindMenu(this.pdfMenuBuilder)
      }
    }
    .layoutWeight(1)
    .height(38)
    .alignItems(VerticalAlign.Center)
    .backgroundColor(this.rowHover)
  }

  @Builder
  pdfMenuBuilder() {
    Menu() {
      ForEach(this.pdfTabs, (tab: WorkspaceTab) => {
        MenuItem({ content: (this.activeId === tab.id ? '✓  ' : '') + this.truncateLabel(tab.label) })
          .onClick(() => {
            this.switchPdf(tab.id)
          })
      }, (tab: WorkspaceTab) => 'menu_' + tab.id)

      if (this.activeId.startsWith('pdf_')) {
        MenuItem({ content: $r('app.string.pdf_close_current') })
          .onClick(() => {
            this.closePdf(this.activeId)
          })
        if (this.pdfTabs.length > 1) {
          MenuItem({ content: $r('app.string.pdf_close_others') })
            .onClick(() => {
              WorkspaceSessionManager.closeOtherPdfs(this.activeId)
              this.refresh()
            })
        }
      }
      MenuItem({ content: $r('app.string.pdf_close_all') })
        .onClick(() => {
          WorkspaceSessionManager.closeAllPdfs()
          this.refresh()
        })
    }
    .width(340)
  }

  private truncateLabel(label: string): string {
    const maxLen: number = 24
    if (label.length <= maxLen) {
      return label
    }
    return label.substring(0, maxLen) + '...'
  }
}
