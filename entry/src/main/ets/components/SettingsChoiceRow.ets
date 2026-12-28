import { LayoutMetrics } from '../utils/LayoutMetrics'

// A row opens a native menu. Only choosing a different item commits a value.
@Component
export struct SettingsChoiceRow {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('themeFontPrimary') primary: string = ''
  @StorageProp('themeFontSecondary') secondary: string = ''
  @StorageProp('themeFontAccent') accent: string = ''
  @Prop label: ResourceStr = ''
  @Prop choices: ResourceStr[] = []
  @Prop current: number = 0
  leadingIcon?: Resource
  @Prop minRowHeight: number = 44
  onChoose: (index: number) => void = () => {}

  private choose(index: number): void {
    if (!Number.isInteger(index) || index < 0 || index >= this.choices.length || index === this.current) return
    this.onChoose(index)
  }

  @Builder
  private choiceMenu() {
    Menu() {
      MenuItemGroup({ header: this.label }) {
        ForEach(this.choices, (choice: ResourceStr, index: number) => {
          MenuItem({ content: choice }).selected(this.current === index).selectIcon(true)
            .onClick(() => this.choose(index))
        })
      }
    }
  }

  @Builder
  private choiceContent() {
    if (this.leadingIcon) {
      SymbolGlyph(this.leadingIcon).fontSize(17).fontColor([this.accent])
    }
    Text(this.label).layoutWeight(1).fontColor(this.primary).fontSize(this.ui.body)
    Text(this.choices[this.current] ?? '').fontSize(this.ui.secondary).fontColor(this.secondary)
      .constraintSize({ maxWidth: '55%' }).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
    SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(13).fontColor([this.secondary])
  }

  build() {
    if (this.ui.desktop) {
      Row({ space: 8 }) {
        this.choiceContent()
      }.width('100%').constraintSize({ minHeight: Math.max(this.ui.control, this.minRowHeight) })
      .focusable(true).accessibilityGroup(true).bindMenu(this.choiceMenu, this.ui.choiceMenuOptions)
    } else {
      Row({ space: 8 }) {
        this.choiceContent()
      }.width('100%').constraintSize({ minHeight: Math.max(this.ui.control, this.minRowHeight) })
      .focusable(true).accessibilityGroup(true).bindMenu(this.choiceMenu)
    }
  }
}
