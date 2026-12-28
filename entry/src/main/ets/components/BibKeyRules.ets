import { LayoutMetrics } from '../utils/LayoutMetrics'
import { UIUtils } from '@kit.ArkUI'
import { DBHelper } from '../model/DBHelper'
import { LiteratureItem } from '../model/LiteratureItem'
import { BibKeyService, BibKeyRule } from '../services/BibKeyService'
import { I18nUtil } from '../utils/I18nUtil'

const PRESETS: string[] = ['{author}{year}', '{author}_{year}', '{author}{yy}', '{author}{year}{title}',
  '{author}{author2}{year}']
const SUFFIXES: string[] = ['a, b, c', '_2, _3, _4', '-2, -3, -4']

@Component
export struct BibKeyRules {
  onClose: () => void = () => {}
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageLink('themePageBackground') page: string = ''
  @StorageLink('themeComponentBackground') surface: string = ''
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
  @StorageLink('bibKeyVersion') bibKeyVersion: number = 0
  @StorageProp('bibRulesBack') @Watch('onBackRequest') backSignal: number = 0
  @Prop folded: boolean = false
  @State wide: boolean = false
  @State sheet: boolean = true
  @State tall: boolean = true
  private separators: Resource[] = [$r('app.string.export_ui_no_separator'),
    $r('app.string.export_ui_dash'), $r('app.string.export_ui_underscore')]
  @State busy: boolean = false
  @State saved: string = ''
  @State preset: number = 0
  @State template: string = ''
  @State casing: number = 0
  @State suffix: number = 0
  @State pinyin: boolean = true
  @State fullName: boolean = false
  @State notice: ResourceStr = ''
  private custom: string | undefined = undefined
  private start: number = 0
  private end: number = 0
  private controller: TextInputController | undefined = undefined
  private labels: Resource[] = [$r('app.string.bibkey_rule_standard'), $r('app.string.bibkey_rule_underscore'),
    $r('app.string.bibkey_rule_short'), $r('app.string.bibkey_rule_keyword'), $r('app.string.bibkey_rule_pair')]
  private cases: Resource[] = [$r('app.string.bibkey_rule_original'), $r('app.string.bibkey_rule_lower'),
    $r('app.string.bibkey_rule_upper'), $r('app.string.bibkey_rule_capital')]

  aboutToAppear(): void {
    if (canIUse('SystemCapability.ArkUI.ArkUI.Full')) {
      this.controller = new TextInputController()
    }
    this.loadRule(BibKeyService.read())
    this.saved = JSON.stringify(this.rule())
  }

  private onBackRequest(): void {
    this.close()
  }

  private loadRule(rule: BibKeyRule): void {
    this.template = rule.template
    this.preset = PRESETS.indexOf(rule.template)
    this.custom = this.preset < 0 ? rule.template : undefined
    this.start = this.end = this.template.length
    this.casing = rule.casing
    this.suffix = rule.suffix
    this.pinyin = rule.pinyin
    this.fullName = rule.fullName
  }

  private rule(): BibKeyRule {
    const rule = new BibKeyRule()
    rule.template = this.template
    rule.casing = this.casing
    rule.suffix = this.suffix
    rule.pinyin = this.pinyin
    rule.fullName = this.fullName
    return rule
  }

  private changed(): boolean {
    return this.saved !== JSON.stringify(this.rule())
  }

  private visiblePreset(): number {
    return this.wide || this.preset === 0 || this.preset === 3 ? this.preset : -1
  }

  private choose(index: number): void {
    if (this.preset === index) return
    if (this.preset === -1 || (this.visiblePreset() === -1 && this.custom === undefined)) {
      this.custom = this.template
    }
    this.template = index === -1 ? (this.custom ?? this.template) : PRESETS[index]
    this.preset = index
    this.start = this.end = this.template.length
  }

  private edit(value: string): void {
    this.template = value
    this.custom = value
    this.preset = -1
  }

  private insert(token: string): void {
    const pos = Math.max(0, Math.min(this.start, this.end, this.template.length))
    this.edit(this.template.slice(0, pos) + token + this.template.slice(Math.max(pos, this.start, this.end)))
    const next = pos + token.length
    try {
      // The controller clamps offsets to the rendered text length.
      if (this.controller) {
        UIUtils.flushUIUpdates()
        this.controller.caretPosition(next)
      }
    } catch (_unavailable) {
      // The edited template is still valid if the native caret has to follow on the next frame.
    }
    this.start = this.end = next
  }

  private sample(index: number): LiteratureItem {
    const sample = new LiteratureItem()
    sample.id = 42 + index
    sample.author = index === 0 ? 'John Smith and Alice Jones and Alex Brown' :
      index === 1 ? 'Ashish Vaswani and Noam Shazeer and Niki Parmar' :
      'Kaiming He and Xiangyu Zhang and Shaoqing Ren'
    sample.title = index === 0 ? 'The Dynamics of Water' :
      index === 1 ? 'Attention Is All You Need' : 'Deep Residual Learning for Image Recognition'
    sample.year = index === 0 ? 2024 : index === 1 ? 2017 : 2016
    sample.publication = index === 0 ? 'Nature' : index === 1 ? 'NeurIPS' : 'CVPR'
    sample.volume = index === 0 ? '12' : index === 1 ? '30' : '1'
    sample.pages = index === 0 ? '34-39' : index === 1 ? '5998-6008' : '770-778'
    return sample
  }

  private preview(preset: number = -1, index: number = 0): string {
    const rule = preset < 0 ? this.rule() : new BibKeyRule()
    if (preset >= 0) rule.template = PRESETS[preset]
    return BibKeyService.generate(this.sample(index), rule)
  }

  // Edit the stored template directly. Prefixes, suffixes and explicit literals must survive.
  private separator(): number {
    const gaps: string[] = this.template.match(/\}[^{}]*\{/g) ?? []
    if (gaps.length === 0) return -1
    if (gaps.every((g: string) => g === '}{')) return 0
    if (gaps.every((g: string) => g === '}-{')) return 1
    if (gaps.every((g: string) => g === '}_{')) return 2
    return 3
  }

  private changeSeparator(index: number): void {
    if (index < 0 || index > 2 || this.separator() === index || !BibKeyService.validTemplate(this.template)) return
    const value = this.template.replace(/\}[-_]?\{/g, index === 0 ? '}{' : index === 1 ? '}-{' : '}_{')
    if (value === this.template) return
    this.edit(value)
    this.start = this.end = value.length
  }

  private async confirm(title: Resource, message: Resource, action: Resource): Promise<boolean> {
    try {
      const result = await this.getUIContext().getPromptAction().showDialog({
        title, message, buttons: [
          { text: $r('app.string.btn_cancel'), color: this.muted },
          { text: action, color: this.danger }
        ]
      })
      return result.index === 1
    } catch (_dismissed) {
      return false
    }
  }

  private async close(): Promise<void> {
    if (this.busy) return
    this.busy = true
    const leave = !this.changed() || await this.confirm($r('app.string.bibkey_rule_title'),
      $r('app.string.bibkey_rule_unsaved'), $r('app.string.bibkey_rule_discard'))
    this.busy = false
    if (leave) this.onClose()
  }

  private notify(message: ResourceStr): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message })
      this.notice = ''
    } catch (_unavailable) {
      this.notice = message
    }
  }

  private async save(): Promise<void> {
    if (this.busy || !BibKeyService.validTemplate(this.template)) return
    this.busy = true
    const rule = this.rule()
    try {
      await BibKeyService.save(rule)
      this.saved = JSON.stringify(rule)
      this.notify($r('app.string.bibkey_rule_saved'))
    } catch (_error) {
      this.notify($r('app.string.bibkey_rule_save_failed'))
    } finally {
      this.busy = false
    }
  }

  private async regenerate(): Promise<void> {
    if (this.busy || this.changed()) return
    this.busy = true
    try {
      if (!await this.confirm($r('app.string.bibkey_rule_update'), $r('app.string.bibkey_rule_update_warning'),
        $r('app.string.bibkey_rule_update_confirm'))) return
      const count = await DBHelper.regenerateBibKeys()
      this.localDataVersion++
      this.bibKeyVersion++
      this.notify(I18nUtil.format(this.getUIContext().getHostContext() as Context,
        $r('app.string.bibkey_rule_updated').id, count.toString()))
    } catch (_error) {
      this.notify($r('app.string.bibkey_rule_update_failed'))
    } finally {
      this.busy = false
    }
  }

  @Builder
  Presets() {
    Menu() {
      ForEach(this.labels, (label: Resource, index: number) => {
        MenuItem({ content: label, labelInfo: this.preview(index) }).selected(this.preset === index)
          .onClick(() => this.choose(index))
      }, (label: Resource) => label.id.toString())
      MenuItem({ content: $r('app.string.bibkey_rule_custom') }).selected(this.preset < 0)
        .onClick(() => this.choose(-1))
    }
  }

  @Builder
  Separators() {
    Menu() {
      ForEach(this.separators, (label: Resource, index: number) => {
        MenuItem({ content: label }).selected(this.separator() === index)
          .onClick(() => this.changeSeparator(index))
      }, (label: Resource) => label.id.toString())
    }
  }

  @Builder
  ExtraFields() {
    Menu() {
      MenuItem({ content: $r('app.string.bibkey_rule_author2') }).onClick(() => this.insert('{author2}'))
      MenuItem({ content: $r('app.string.bibkey_rule_initials') }).onClick(() => this.insert('{initials}'))
      MenuItem({ content: $r('app.string.bibkey_rule_author3') }).onClick(() => this.insert('{author3}'))
      MenuItem({ content: $r('app.string.bibkey_rule_yy') }).onClick(() => this.insert('{yy}'))
      MenuItem({ content: $r('app.string.bibkey_rule_title2') }).onClick(() => this.insert('{title2}'))
      MenuItem({ content: $r('app.string.bibkey_rule_volume') }).onClick(() => this.insert('{volume}'))
      MenuItem({ content: $r('app.string.bibkey_rule_page') }).onClick(() => this.insert('{page}'))
      MenuItem({ content: $r('app.string.bibkey_rule_id') }).onClick(() => this.insert('{id}'))
    }
  }

  @Builder
  Chip(label: Resource, value: string) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 3 }) {
        SymbolGlyph($r('sys.symbol.plus')).fontSize(11).fontColor([this.accent])
        Text(label).fontSize(this.ui.secondary).fontWeight(FontWeight.Medium).fontColor(this.accent)
      }
    }
    .backgroundColor(this.selected).borderRadius(8).constraintSize({ minHeight: 36 })
    .padding({ left: 7, right: 7, top: 5, bottom: 5 }).margin({ right: 5, bottom: 6 })
    .accessibilityText(label).onClick(() => this.insert(value))
  }

  @Builder
  SampleCard(index: number) {
    Column({ space: 5 }) {
      Text(this.sample(index).title + ' · ' + this.sample(index).year.toString())
        .fontSize(this.ui.secondary).fontColor(this.muted).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.preview(-1, index)).fontFamily('monospace').fontSize(this.ui.title)
        .fontWeight(FontWeight.Bold).fontColor(this.accent).wordBreak(WordBreak.BREAK_ALL)
        .copyOption(CopyOptions.InApp)
    }
    .alignItems(HorizontalAlign.Start).width('100%').padding(this.wide ? 14 : 10)
    .backgroundColor(this.surface).border({ width: 1, color: this.divider, radius: 10 })
  }

  @Builder
  Preview() {
    Column({ space: 10 }) {
      Row() {
        Text($r('app.string.bibkey_rule_preview')).fontSize(this.ui.title).fontWeight(FontWeight.Medium)
          .fontColor(this.ink).layoutWeight(1)
        Text($r('app.string.export_ui_example')).fontSize(this.ui.secondary).fontColor(this.muted)
      }.width('100%')
      if (BibKeyService.validTemplate(this.template)) {
        this.SampleCard(0)
        this.SampleCard(1)
        if (this.wide) { this.SampleCard(2) }
      } else {
        Text($r('app.string.export_ui_bad_template')).fontSize(this.ui.body).fontColor(this.danger).width('100%')
      }
      Text($r('app.string.bibkey_rule_hint')).width('100%').fontColor(this.muted).fontSize(this.ui.secondary)
      Button($r('app.string.bibkey_rule_update')).fontSize(this.ui.body).fontColor(this.accent).height(this.ui.control)
        .width('100%').backgroundColor(this.surface).borderRadius(10)
        .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body })
        .enabled(!this.changed()).onClick(() => this.regenerate())
      if (this.changed()) {
        Text($r('app.string.bibkey_rule_update_hint')).fontSize(this.ui.secondary).fontColor(this.muted).width('100%')
      }
    }
    .width('100%').padding(this.ui.gutter).backgroundColor(this.page)
  }

  @Builder
  Cases() {
    Menu() {
      ForEach(this.cases, (label: Resource, index: number) => {
        MenuItem({ content: label }).selected(this.casing === index).onClick(() => { this.casing = index })
      }, (label: Resource) => label.id.toString())
    }
  }

  @Builder
  Suffixes() {
    Menu() {
      ForEach(SUFFIXES, (label: string, index: number) => {
        MenuItem({ content: label }).selected(this.suffix === index).onClick(() => { this.suffix = index })
      }, (label: string) => label)
      MenuItem({ content: $r('app.string.bibkey_suffix_title') }).selected(this.suffix === 3)
        .onClick(() => { this.suffix = 3 })
    }
  }

  private pickerValue(index: number): ResourceStr {
    if (index === 0) return this.preset < 0 ? $r('app.string.bibkey_rule_custom') : this.labels[this.preset]
    if (index === 1) {
      const gap = this.separator()
      return gap < 0 || gap === 3 ? $r('app.string.export_ui_custom_separator') : this.separators[gap]
    }
    if (index === 2) return this.cases[this.casing]
    return this.suffix === 3 ? $r('app.string.bibkey_suffix_title') : SUFFIXES[this.suffix]
  }

  @Builder
  Picker(label: Resource, index: number) {
    Text(label).fontSize(this.ui.body).fontWeight(FontWeight.Medium).fontColor(this.ink).layoutWeight(1)
    Row({ space: 5 }) {
      Text(this.pickerValue(index)).fontSize(this.ui.body).fontColor(this.ink).layoutWeight(1)
      SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([this.muted])
    }.width('54%').padding({ left: 10, right: 9, top: 6, bottom: 6 })
    .border({ width: 1, color: this.divider, radius: 8 })
  }

  @Builder
  SwitchRow(label: Resource, isFull: boolean) {
    Row({ space: 8 }) {
      Text(label).fontSize(this.ui.title).fontWeight(FontWeight.Medium).fontColor(this.ink).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: isFull ? this.fullName : this.pinyin })
        .selectedColor(this.brand).accessibilityText(label).onChange((on: boolean) => {
          if (isFull) this.fullName = on
          else this.pinyin = on
        })
    }
    .width('100%').constraintSize({ minHeight: this.ui.control })
  }

  @Builder
  Editor() {
    Column({ space: 8 }) {
      Row() {
        Text($r('app.string.bibkey_rule_template')).fontSize(this.ui.title).fontWeight(FontWeight.Medium)
          .fontColor(this.ink).layoutWeight(1)
        Button($r('app.string.bibkey_rule_reset')).fontSize(this.ui.secondary).fontColor(this.accent)
          .height(40).padding({ left: 6, right: 6 }).backgroundColor(Color.Transparent)
          .onClick(() => this.loadRule(new BibKeyRule()))
      }.width('100%')
      TextInput({ text: this.template, controller: this.controller })
        .width('100%').height(this.ui.control).fontSize(this.ui.body).fontFamily('monospace').fontColor(this.ink)
        .backgroundColor(this.surface).caretColor(this.brand)
        .border({ color: BibKeyService.validTemplate(this.template) ? this.divider : this.danger, width: 1, radius: 9 })
        .accessibilityText($r('app.string.bibkey_rule_template')).onChange((value: string) => this.edit(value))
        .onTextSelectionChange((start: number, end: number) => {
          this.start = start
          this.end = end
        })
      Flex({ wrap: FlexWrap.Wrap }) {
        this.Chip($r('app.string.bibkey_rule_author'), '{author}')
        this.Chip($r('app.string.label_year'), '{year}')
        this.Chip($r('app.string.export_ui_title_word'), '{title}')
        this.Chip($r('app.string.library_journal'), '{journal}')
        Button('…', { type: ButtonType.Normal }).fontSize(18).fontColor(this.accent).width(36).height(36)
          .padding(0).backgroundColor(this.selected).borderRadius(8).margin({ bottom: 6 })
          .accessibilityText($r('app.string.bibkey_rule_more')).bindMenu(this.ExtraFields)
      }
      .width('100%')
      Column() {
        Row({ space: 8 }) {
          this.Picker($r('app.string.bibkey_rule_presets'), 0)
        }
        .width('100%').constraintSize({ minHeight: this.ui.control }).focusable(true).accessibilityGroup(true)
        .bindMenu(this.Presets, this.ui.choiceMenuOptions)
        if (this.separator() >= 0) {
          Row({ space: 8 }) {
            this.Picker($r('app.string.export_ui_separator'), 1)
          }
          .width('100%').constraintSize({ minHeight: this.ui.control }).focusable(true).accessibilityGroup(true)
          .enabled(BibKeyService.validTemplate(this.template) && /\}[-_]?\{/.test(this.template))
          .bindMenu(this.Separators, this.ui.choiceMenuOptions)
        }
        Row({ space: 8 }) { this.Picker($r('app.string.bibkey_rule_case'), 2) }
          .width('100%').constraintSize({ minHeight: this.ui.control }).focusable(true).accessibilityGroup(true)
          .bindMenu(this.Cases, this.ui.choiceMenuOptions)
        Row({ space: 8 }) {
          this.Picker($r('app.string.bibkey_rule_suffix'), 3)
        }
        .width('100%').constraintSize({ minHeight: this.ui.control }).focusable(true).accessibilityGroup(true)
        .bindMenu(this.Suffixes, this.ui.choiceMenuOptions)
        this.SwitchRow($r('app.string.bibkey_rule_pinyin'), false)
        if (this.pinyin) { this.SwitchRow($r('app.string.bibkey_rule_full'), true) }
      }.width('100%')
      Row({ space: 6 }) {
        SymbolGlyph($r('sys.symbol.lock')).fontSize(this.ui.body).fontColor([this.muted])
        Text($r('app.string.export_ui_keep')).fontSize(this.ui.secondary).fontColor(this.muted).layoutWeight(1)
      }.width('100%')
    }
    .width('100%').padding({ left: this.ui.gutter, right: this.ui.gutter,
      top: this.tall ? 10 : 4, bottom: 14 })
  }

  build() {
    Column() {
      if (this.sheet && this.tall) {
        Row().width(40).height(4).borderRadius(2).backgroundColor(this.divider).margin({ top: 8 })
      }
      Row() {
        Text($r('app.string.bibkey_rule_title')).layoutWeight(1).fontSize(this.ui.heading)
          .fontWeight(FontWeight.Bold).fontColor(this.ink)
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.xmark')).fontSize(16).fontColor([this.muted])
        }
        .backgroundColor(Color.Transparent).width(this.ui.control).height(this.ui.control).padding(0)
        .accessibilityText($r('app.string.tip_pdf_back')).onClick(() => this.close())
      }
      .width('100%').constraintSize({ minHeight: this.tall ? 56 : 44 })
      .padding({ left: this.sheet ? 16 : 22, right: this.sheet ? 6 : 12 })
      Divider().color(this.divider)
      Row() {
        Scroll() {
          Column() {
            this.Editor()
            if (!this.wide) { this.Preview() }
          }.width('100%')
        }
        .width(this.wide ? (this.folded ? '50%' : '53%') : '100%').height('100%').align(Alignment.Top)
        if (this.wide) {
          Divider().vertical(true).color(this.divider)
          Scroll() { this.Preview() }
            .align(Alignment.Top).layoutWeight(1).height('100%').backgroundColor(this.page)
        }
      }
      .layoutWeight(1).width('100%')
      Divider().color(this.divider)
      if (this.notice) {
        Text(this.notice).width('100%').fontSize(this.ui.body).fontColor(this.ink).textAlign(TextAlign.Center)
      }
      Row({ space: 10 }) {
        if (this.wide) { Blank().layoutWeight(2) }
        Button($r('app.string.btn_cancel'), { type: ButtonType.Normal }).height(this.ui.control).layoutWeight(1)
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body })
          .borderRadius(10).fontSize(this.ui.body).fontColor(this.ink).backgroundColor(this.secondary)
          .onClick(() => this.close())
        Button($r('app.string.bibkey_rule_save'), { type: ButtonType.Normal }).height(this.ui.control).layoutWeight(1.3)
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body })
          .borderRadius(10).fontSize(this.ui.body).fontColor(this.onBrand).backgroundColor(this.brand)
          .enabled(BibKeyService.validTemplate(this.template)).onClick(() => this.save())
      }
      .width('100%').padding({ top: this.tall ? 10 : 4, bottom: this.tall ? 12 : 4,
        left: this.ui.gutter, right: this.ui.gutter })
    }
    .width('100%').height('100%').backgroundColor(this.surface).enabled(!this.busy)
    .onAreaChange((_old: Area, area: Area) => {
      this.wide = Number(area.width) >= (this.folded ? 570 : 680)
      this.sheet = Number(area.width) < 600
      this.tall = Number(area.height) >= 420
    })
  }
}
