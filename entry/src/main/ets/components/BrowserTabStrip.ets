import { LayoutMetrics } from '../utils/LayoutMetrics'
import { BrowserTab } from '../model/BrowserTab'

/** Second-level tab strip inside the websites workspace context:
 * horizontally scrollable titles + per-tab close + trailing "new tab" button.
 * Mirrors the TabBar strip form. */
@Component
export struct BrowserTabStrip {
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
  @Prop tabs: Array<BrowserTab> = []
  @Prop activeId: string = ''
  onSwitch: ((id: string) => void) | null = null
  onClose: ((id: string) => void) | null = null
  onNewTab: (() => void) | null = null

  build() {
    Row() {
      Scroll() {
        Row({ space: 2 }) {
          ForEach(this.tabs, (tab: BrowserTab) => {
            Row() {
              Text(tab.title.length > 0 ? tab.title : $r('app.string.browser_new_tab_title'))
                .fontSize(this.ui.caption)
                .fontColor(this.activeId === tab.id ? this.fontAccent : this.fontPrimary)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: 140 })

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
                if (this.onClose !== null) {
                  this.onClose(tab.id)
                }
              })
            }
            .padding({ left: 10, right: 8, top: 5, bottom: 5 })
            .borderRadius(6)
            .backgroundColor(this.activeId === tab.id ? this.accentBackground : this.transparent)
            .onClick(() => {
              if (this.onSwitch !== null) {
                this.onSwitch(tab.id)
              }
            })
          }, (tab: BrowserTab) => tab.id + '_' + tab.title)
        }
        .padding({ left: 8, right: 8 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .align(Alignment.Start)
      .layoutWeight(1)

      Row() {
        SymbolGlyph($r('sys.symbol.plus'))
          .fontSize(14)
          .fontColor([this.fontSecondary])
      }
      .width(28)
      .height(28)
      .borderRadius(6)
      .margin({ left: 4, right: 8 })
      .onClick(() => {
        if (this.onNewTab !== null) {
          this.onNewTab()
        }
      })
    }
    .width('100%')
    .height(36)
    .alignItems(VerticalAlign.Center)
    .backgroundColor(this.cardBackground)
  }
}
