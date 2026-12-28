import { LayoutMetrics } from '../utils/LayoutMetrics'
import { WorkspaceTab } from '../model/WorkspaceTab'
import { TabManager } from '../services/TabManager'

@Component
export struct TabBar {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeAccentBackground') accentBackground: string = ''
  @StorageLink('themeTransparent') transparent: string = ''
  @StorageLink('themeCardBackground') cardBackground: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @Prop @Watch('onVersionChanged') version: number = 0
  @State tabs: Array<WorkspaceTab> = []
  @State activeId: string = 'library'

  aboutToAppear(): void {
    this.refresh()
  }

  private onVersionChanged(): void {
    this.refresh()
  }

  private refresh(): void {
    this.tabs = TabManager.getTabs()
    this.activeId = TabManager.getActiveTabId()
  }

  build() {
    Row() {
      Scroll() {
        Row({ space: 2 }) {
          ForEach(this.tabs, (tab: WorkspaceTab) => {
            Row() {
              SymbolGlyph(tab.icon)
                .fontSize(12)
                .fontColor([this.activeId === tab.id ? this.brandPrimary : this.fontSecondary])

              Text(tab.label)
                .fontSize(this.ui.caption)
                .fontColor(this.activeId === tab.id ? this.fontAccent : this.fontPrimary)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: 120 })

              if (tab.isCloseable) {
                Stack() {
                  Column()
                    .width(18)
                    .height(18)
                    .borderRadius(9)
                    .backgroundColor(this.hoverOverlay)
                  SymbolGlyph($r('sys.symbol.xmark'))
                    .fontSize(12)
                    .fontColor([this.fontTertiary])
                }
                .margin({ left: 4 })
                .onClick(() => {
                  TabManager.closeTab(tab.id)
                  this.refresh()
                })
              }
            }
            .padding({ left: 10, right: 8, top: 5, bottom: 5 })
            .borderRadius(6)
            .backgroundColor(this.activeId === tab.id ? this.accentBackground : this.transparent)
            .onClick(() => {
              TabManager.switchTab(tab.id)
              this.refresh()
            })
          }, (tab: WorkspaceTab) => tab.id)
        }
        .padding({ left: 8, right: 8 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .layoutWeight(1)
    }
    .layoutWeight(1)
    .height(36)
    .alignItems(VerticalAlign.Center)
    .backgroundColor(this.cardBackground)
  }
}
