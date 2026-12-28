import { PublicationType, PublicationTypes } from '../model/PublicationTypes'
import { LiteratureItem } from '../model/LiteratureItem'
import { LayoutMetrics } from '../utils/LayoutMetrics'
import { PreferencesUtil } from '../utils/PreferencesUtil'

@Component
export struct PublicationPicker {
  @Prop current: string = ''
  @State query: string = ''
  @State degree: boolean = false
  @State custom: boolean = false
  @State customValue: string = ''
  onSelect: (type: string) => void = () => {}
  onClose: () => void = () => {}
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('themeFontPrimary') ink: string = ''
  @StorageProp('themeFontSecondary') muted: string = ''
  @StorageProp('themeFontAccent') blue: string = ''
  @StorageProp('themeRowSelected') selected: string = ''
  @StorageProp('themeComponentBackground') paper: string = ''
  @StorageProp('themeInputBackground') soft: string = ''
  private zh: boolean = PreferencesUtil.isAppLanguageZh()

  private chosen(key: string): boolean {
    return !this.degree && key === 'unclassifiedThesis' ? PublicationTypes.isThesis(this.current) :
      LiteratureItem.canonicalType(this.current) === key
  }

  private editType(): void {
    this.customValue = this.query.trim() || this.current
    this.custom = true
  }

  private applyCustom(): void {
    const value = this.customValue.trim()
    if (value) this.onSelect(value)
  }

  build() {
    Stack({ alignContent: this.ui.compactWindow ? Alignment.Bottom : Alignment.Center }) {
      Column().width('100%').height('100%').backgroundColor('#44000000').onClick(() => this.onClose())
      Column({ space: 8 }) {
        Row() {
          Text(this.custom ? (this.zh ? '自定义类型' : 'Custom type') :
            this.degree ? (this.zh ? '选择学位' : 'Select degree') :
            (this.zh ? '选择文献类型' : 'Choose type')).layoutWeight(1)
            .fontSize(this.ui.title).fontWeight(FontWeight.Bold).fontColor(this.ink)
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.xmark')).fontSize(16).fontColor([this.muted])
          }.width(this.ui.control).height(this.ui.control).backgroundColor(Color.Transparent)
          .accessibilityText($r('app.string.btn_close')).onClick(() => this.onClose())
        }.width('100%')
        Scroll() {
          Column({ space: 3 }) {
            if (this.custom) {
              TextInput({ text: this.customValue, placeholder: this.zh ? '输入文献类型' : 'Enter a type' })
                .height(this.ui.control).width('100%').fontSize(this.ui.body).fontColor(this.ink)
                .backgroundColor(this.soft).onChange((value: string) => { this.customValue = value })
                .onSubmit(() => this.applyCustom())
              Row({ space: 8 }) {
                Button(this.zh ? '返回列表' : 'Back').layoutWeight(1).height(this.ui.control)
                  .fontSize(this.ui.secondary).fontColor(this.ink).backgroundColor(this.soft)
                  .onClick(() => { this.custom = false })
                Button(this.zh ? '使用此类型' : 'Use type').layoutWeight(1).height(this.ui.control)
                  .fontSize(this.ui.secondary).fontColor(this.blue).backgroundColor(this.selected)
                  .enabled(!!this.customValue.trim()).onClick(() => this.applyCustom())
              }.width('100%').margin({ top: 8 })
            } else if (!this.degree) {
              TextInput({ text: this.query, placeholder: this.zh ? '搜索类型名称或代码，如 D' : 'Search by name or code' })
                .fontSize(this.ui.body).width('100%').height(this.ui.control)
                .backgroundColor(this.soft).fontColor(this.ink).onChange((value: string) => { this.query = value })
              Row({ space: 6 }) {
                Button(this.zh ? '自定义类型' : 'Custom type').layoutWeight(1).height(this.ui.control)
                  .fontSize(this.ui.secondary).fontColor(this.blue).backgroundColor(Color.Transparent)
                  .onClick(() => this.editType())
                if (this.current) {
                  Button(this.zh ? '清空类型' : 'Clear type').layoutWeight(1).height(this.ui.control)
                    .fontSize(this.ui.secondary).fontColor(this.muted).backgroundColor(Color.Transparent)
                    .onClick(() => this.onSelect(''))
                }
              }.width('100%')
            }
            if (!this.custom && !this.degree && !PublicationTypes.find(this.query).length) {
              Text(this.zh ? '未找到文献类型' : 'No types found').fontColor(this.muted).padding(14)
            }
            ForEach(this.custom ? [] : this.degree ? PublicationTypes.degrees : PublicationTypes.find(this.query),
              (type: PublicationType, index: number) => {
                if (!this.degree && !this.query.trim() && (index === 0 || index === 4)) {
                  Text(index === 0 ? (this.zh ? '常用类型' : 'Common') : (this.zh ? '更多类型' : 'More'))
                    .fontSize(this.ui.caption).fontColor(this.muted).width('100%').padding(7)
                }
                Button({ type: ButtonType.Normal }) {
                  Row({ space: 8 }) {
                    Text(this.zh ? type.zh : type.en).layoutWeight(1).fontSize(this.ui.body)
                      .fontColor(this.chosen(type.key) ? this.blue : this.ink)
                    Text('[' + type.code + ']').fontColor(this.muted).fontSize(this.ui.caption)
                    if (!this.degree && type.key === 'unclassifiedThesis') {
                      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([this.blue])
                    } else if (this.chosen(type.key)) {
                      Text('✓').fontColor(this.blue)
                    }
                  }.width('100%').padding(10)
                }.width('100%').height('auto').constraintSize({ minHeight: this.ui.control })
                .backgroundColor(this.chosen(type.key) ? this.selected : Color.Transparent)
                .borderRadius(10).padding(0).accessibilitySelected(this.chosen(type.key))
                .onClick(() => {
                  if (!this.degree && type.key === 'unclassifiedThesis') this.degree = true
                  else this.onSelect(type.key)
                })
              }, (entry: PublicationType) => (this.degree ? 'd:' : 't:') + this.query + ':' + entry.key)
            if (this.degree) {
              Button(this.zh ? '返回类型列表' : 'All types').height(this.ui.control).fontSize(this.ui.secondary)
                .backgroundColor(Color.Transparent).fontColor(this.blue).onClick(() => { this.degree = false })
            }
          }.width('100%')
        }.layoutWeight(1).align(Alignment.Top)
      }.width('100%').constraintSize({ maxWidth: 425, maxHeight: this.custom ? 216 : this.degree ? 320 : 590 })
      .height(this.ui.compactWindow ? '83%' : '94%').padding(14).backgroundColor(this.paper).borderRadius(18)
    }.width('100%').height('100%')
  }
}
