import { LayoutMetrics } from '../utils/LayoutMetrics'
import { LiteratureItem } from '../model/LiteratureItem'
import { DBHelper } from '../model/DBHelper'
import { BibKeyService } from '../services/BibKeyService'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { BibKeyField } from './BibKeyField'
import { BibKeyRules } from './BibKeyRules'
import { CitationService } from '../services/CitationService'
import { pasteboard } from '@kit.BasicServicesKit'
import { picker, fileIo as fs } from '@kit.CoreFileKit'
import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { I18nUtil } from '../utils/I18nUtil'

const DOMAIN: number = 0xA000
const TAG: string = 'CitationExportDialog'
const MAX_CLIPBOARD_ARTICLES: number = 500
const MAX_CLIPBOARD_CHARACTERS: number = 4 * 1024 * 1024

@Component
export struct CitationExportDialog {
  @StorageLink('layoutMetrics') ui: LayoutMetrics = AppStorage.get<LayoutMetrics>('layoutMetrics') ?? new LayoutMetrics()
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themePageBackground') page: string = ''
  @StorageLink('themeComponentBackground') paper: string = ''
  @StorageLink('themeRowSelected') selected: string = ''
  @StorageLink('themeFontAccent') accent: string = ''
  @StorageLink('themeFontError') danger: string = ''
  @StorageLink('themeDividerColor') divider: string = ''
  @StorageLink('citationGuard') citationGuard: boolean = false
  @StorageLink('citationRulesOpen') rulesOpen: boolean = false
  @State previewIndex: number = 0
  @Prop folded: boolean = false
  @State wide: boolean = false
  private copyRequest: number = 0
  @State sheet: boolean = true
  @State tall: boolean = true
  @Prop collection: number = -1
  prepare?: (items: LiteratureItem[], collection: number) => Promise<LiteratureItem[]>
  @State preparationFailed: boolean = false
  @State missingCount: number = 0
  @State missingDoi: number = 0
  @State duplicateKeys: number = 0
  @State unusualTypes: number = 0
  @State checkingKeys: boolean = false
  @State keyFailure: boolean = false
  @State success: boolean = false
  @State ruleTemplate: string = ''
  private refreshToken: number = 0
  onKeySaved: (id: number) => void = () => {}
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeInputBackground') inputBackground: string = ''
  @StorageLink('themeFontSuccess') fontSuccess: string = ''
  @Prop articles: Array<LiteratureItem> = []
  @State selectedIndex: number = 0
  @State previewText: string = ''
  @State draftKey: string = ''
  @State inTextCitation: string = ''
  @State isSaving: boolean = false
  @State saveMessage: ResourceStr = ''
  @State hasSaveMessage: boolean = false
  @State useAbbrev: boolean = false
  // formatIndex must remain the same (0=BibTeX, 1=APA, etc.) for backward compatibility
  formats: string[] = ['BibTeX', 'APA 7th', 'MLA 9th', 'Chicago 17th', 'Harvard', 'Vancouver / ICMJE', 'IEEE', 'ACS', 'GB/T 7714-2015', 'RIS', 'EndNote XML', 'CSL JSON', 'Refer/BibIX', 'RefWorks', 'MODS XML', 'COinS', 'Plain Text', 'Nature', 'AIP', 'AMA', 'Chicago Notes', 'GB/T Author-Date']
  // Citation formats (formatted bibliography): indices 1-8, 16-21
  citationFormatIndices: number[] = [1, 2, 3, 4, 5, 6, 7, 8, 16, 17, 18, 19, 20, 21]
  // Data formats (structured data export): indices 0, 9-15
  dataFormatIndices: number[] = [0, 9, 10, 11, 12, 13, 14, 15]
  onClose: () => void = () => {}

  aboutToAppear(): void {
    this.citationGuard = false
    this.rulesOpen = false
    const last: number = PreferencesUtil.getCitationFormat()
    if (Number.isInteger(last) && last >= 0 && last < this.formats.length) this.selectedIndex = last
    this.ruleTemplate = BibKeyService.read().template
    this.refreshKeys()
  }

  aboutToDisappear(): void {
    this.refreshToken++
    this.copyRequest++
    this.rulesOpen = false
    this.citationGuard = false
  }

  build() {
    Column() {
      if (this.rulesOpen) {
        BibKeyRules({ folded: this.folded, onClose: () => {
          this.rulesOpen = false
          this.ruleTemplate = BibKeyService.read().template
          this.refreshKeys()
        } })
      } else {
        if (this.sheet && this.tall) {
          Row().width(40).height(4).borderRadius(2).backgroundColor(this.divider).margin({ top: 8 })
        }
        Row({ space: 8 }) {
          Text($r('app.string.export_ui_title')).fontWeight(FontWeight.Bold)
            .fontSize(this.ui.heading).fontColor(this.fontPrimary).maxLines(2).flexShrink(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.articles.length.toString() + ' ' + this.unitLabel()).fontSize(this.ui.secondary).fontColor(this.fontSecondary)
          Blank()
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.xmark')).fontSize(16).fontColor([this.fontSecondary])
          }
          .width(this.ui.control).height(this.ui.control).backgroundColor(Color.Transparent).padding(0)
          .accessibilityText($r('app.string.btn_cancel')).enabled(!this.citationGuard)
          .onClick(() => this.onClose())
        }
        .width('100%').constraintSize({ minHeight: this.tall ? 56 : 44 })
        .padding({ left: this.sheet ? 16 : 22, right: this.sheet ? 6 : 12 })
        Divider().color(this.divider)
        Row() {
          // The editor stays in the same scroll view across folds and window resizes.
          Scroll() {
            Column() {
              Column({ space: 8 }) {
                this.Review()
                this.Formats()
                if (!this.preparationFailed && !this.checkingKeys) { this.Options() }
              }
              .width('100%').padding({ left: this.ui.gutter, right: this.ui.gutter,
                top: this.tall ? 12 : 4, bottom: 12 })
              if (!this.wide && !this.preparationFailed && !this.checkingKeys) { this.Preview() }
            }.width('100%')
          }
          .align(Alignment.Top).width(this.wide ? (this.folded ? '50%' : '40%') : '100%').height('100%')
          if (this.wide) {
            Divider().vertical(true).color(this.divider)
            Scroll() {
              if (!this.preparationFailed && !this.checkingKeys) { this.Preview() }
            }.align(Alignment.Top).layoutWeight(1).height('100%').backgroundColor(this.page)
          }
        }
        .layoutWeight(1).width('100%')
        Divider().color(this.divider)
        this.Actions()
      }
    }
    .width('100%').height('100%').backgroundColor(this.paper)
    .onAreaChange((_old: Area, area: Area) => {
      if (typeof area.width === 'number') {
        this.wide = area.width >= (this.folded ? 570 : 680)
        this.sheet = area.width < 600
      }
      if (typeof area.height === 'number') this.tall = area.height >= 420
    })
  }

  @Builder
  Review() {
    Column({ space: 6 }) {
      Text(this.scopeLabel() + '  ·  ' + this.articles.length + ' ' + this.unitLabel())
        .fontColor(this.accent).fontSize(this.ui.body).fontWeight(FontWeight.Medium).width('100%')
      if (this.checkingKeys) {
        Text(this.locale('正在核对编辑和引用信息…', 'Checking edits and references…'))
          .fontColor(this.fontSecondary).fontSize(this.ui.secondary).width('100%')
      } else if (this.preparationFailed) {
        Text(this.locale('请先保存编辑再重试。若文献范围有变化，请重新选择后导出。', 'Unsaved edits or changed selection. Check and retry.'))
          .fontColor(this.danger).fontSize(this.ui.secondary).width('100%')
      } else {
        Text(this.reviewLabel()).fontSize(this.ui.secondary).fontColor(this.fontSecondary).width('100%')
        if (this.keyFailure) {
          Text(this.duplicateKeys ? this.locale('重复或无效的 BibKey 数量：', 'Invalid or duplicate BibKeys: ') + this.duplicateKeys :
            this.locale('无法核对 BibKey，暂不可导出 BibTeX', 'Cannot verify BibKeys. BibTeX is unavailable.'))
            .fontColor(this.danger).fontSize(this.ui.secondary).width('100%')
        }
        if (this.isDataFormat() && (this.unusualTypes > 0 || this.selectedIndex !== 0)) {
          Text(this.formatWarning()).fontSize(this.ui.caption).fontColor(this.fontSecondary).width('100%')
        }
      }
      if ((this.preparationFailed || this.keyFailure) && !this.checkingKeys) {
        Button($r('app.string.btn_retry')).fontSize(this.ui.secondary).height(this.ui.control)
          .backgroundColor(this.paper).fontColor(this.accent).onClick(() => this.refreshKeys())
      }
    }.alignItems(HorizontalAlign.Start).width('100%').padding(12).borderRadius(12).backgroundColor(this.inputBackground)
  }

  @Builder
  QuickFormat(index: number) {
    Row({ space: 4 }) {
      Text(index === 16 ? $r('app.string.export_ui_plain') : this.formats[index])
        .fontSize(this.ui.body).fontColor(index === this.selectedIndex ? this.accent : this.fontPrimary)
        .fontWeight(index === this.selectedIndex ? FontWeight.Medium : FontWeight.Normal)
        .textAlign(this.wide ? TextAlign.Start : TextAlign.Center).flexShrink(1).maxLines(2)
      if (this.wide) {
        Text(CitationService.getFileExtension(index)).fontSize(this.ui.caption).fontColor(this.fontSecondary)
        Blank()
      }
      if (this.selectedIndex === index) {
        SymbolGlyph($r('sys.symbol.checkmark_circle')).fontSize(15).fontColor([this.accent])
      }
    }
    .width(this.wide ? '100%' : '32%').constraintSize({ minHeight: this.ui.control })
    .padding({ left: this.wide ? 12 : 3, right: this.wide ? 12 : 3, top: 5, bottom: 5 })
    .justifyContent(this.wide ? FlexAlign.Start : FlexAlign.Center)
    .border({ width: 1, radius: 9, color: this.selectedIndex === index ? this.brandPrimary : this.divider })
    .backgroundColor(this.selectedIndex === index ? this.selected : Color.Transparent)
    .accessibilityGroup(true).accessibilitySelected(this.selectedIndex === index)
    .focusable(true).onClick(() => this.selectFormat(index))
  }

  @Builder
  Formats() {
    Column() {
      Row({ space: 6 }) {
        Text($r('app.string.citation_export_format')).fontSize(15)
          .fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
        Blank()
        Text(this.selectedIndex === 0 || this.selectedIndex === 9 || this.selectedIndex === 16 ?
          $r('app.string.export_ui_more') : this.formats[this.selectedIndex])
          .fontSize(14).fontColor(this.accent).maxLines(2).flexShrink(1)
        SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([this.accent])
      }
      .width('100%').constraintSize({ minHeight: this.ui.control }).focusable(true).accessibilityGroup(true)
      .accessibilityDescription($r('app.string.citation_select_format')).bindMenu(this.FormatMenu, this.ui.choiceMenuOptions)
      if (this.wide) {
        Column({ space: 7 }) {
          this.QuickFormat(0)
          this.QuickFormat(9)
          this.QuickFormat(16)
        }.width('100%')
      } else {
        Row() {
          this.QuickFormat(0)
          this.QuickFormat(9)
          this.QuickFormat(16)
        }.width('100%').justifyContent(FlexAlign.SpaceBetween)
      }
    }.width('100%').enabled(!this.citationGuard && !this.checkingKeys)
  }

  @Builder
  FormatMenu() {
    Menu() {
      MenuItemGroup({ header: $r('app.string.citation_category_label') }) {
        ForEach(this.citationFormatIndices, (idx: number) => {
          MenuItem({ content: this.formats[idx] }).selected(this.selectedIndex === idx)
            .onClick(() => this.selectFormat(idx))
        }, (idx: number) => idx.toString())
      }
      MenuItemGroup({ header: $r('app.string.data_category_label') }) {
        ForEach(this.dataFormatIndices, (idx: number) => {
          MenuItem({ content: this.formats[idx] }).selected(this.selectedIndex === idx)
            .onClick(() => this.selectFormat(idx))
        }, (idx: number) => idx.toString())
      }
    }
  }

  @Builder
  Options() {
    if (this.selectedIndex === 0) {
      Row({ space: 6 }) {
        Text('BibKey').fontSize(this.ui.title).fontColor(this.fontPrimary).fontWeight(FontWeight.Medium)
        Blank()
        Text($r('app.string.export_ui_bibkey')).fontSize(this.ui.body).fontColor(this.accent).flexShrink(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(13).fontColor([this.accent])
      }
      .width('100%').constraintSize({ minHeight: this.ui.control }).enabled(!this.citationGuard)
      .focusable(true).accessibilityGroup(true).bindTips(this.ruleTemplate)
      .onClick(() => { this.rulesOpen = true })
      if (this.checkingKeys || (this.keyFailure && this.duplicateKeys === 0)) {
        Text(this.checkingKeys ? $r('app.string.citation_ready') : $r('app.string.citation_reload_failed'))
          .fontSize(13).fontColor(this.keyFailure ? this.danger : this.fontSecondary)
      } else if (this.articles[this.previewIndex]) {
        BibKeyField({
          item: this.articles[this.previewIndex], enabledActions: !this.isSaving, exportMode: true,
          onEdit: (active: boolean) => {
            this.citationGuard = active
            this.draftKey = ''
          },
          onDraft: (value: string) => { this.draftKey = value },
          onSaved: (item: LiteratureItem) => this.replaceItem(item)
        })
      }
    }
    if (this.isDataFormat()) {
      Row() {
        Text($r('app.string.label_use_abbreviated_journal')).fontSize(this.ui.body).fontColor(this.fontPrimary).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.useAbbrev }).selectedColor(this.brandPrimary)
          .accessibilityText($r('app.string.label_use_abbreviated_journal'))
          .onChange((value: boolean) => {
            this.useAbbrev = value
            this.updatePreview()
          })
      }.width('100%').constraintSize({ minHeight: this.ui.control }).enabled(!this.citationGuard)
    }
  }

  @Builder
  Arrow(next: boolean) {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph(next ? $r('sys.symbol.chevron_right') : $r('sys.symbol.chevron_left'))
        .fontSize(14).fontColor([this.fontPrimary])
    }
    .width(this.ui.control).height(this.ui.control).padding(0).backgroundColor(Color.Transparent)
    .enabled(!this.citationGuard && (next ? this.previewIndex + 1 < this.articles.length : this.previewIndex > 0))
    .accessibilityText(next ? $r('app.string.citation_next') : $r('app.string.citation_prev'))
    .onClick(() => this.showArticle(this.previewIndex + (next ? 1 : -1)))
  }

  @Builder
  Preview() {
    Column({ space: 10 }) {
      Row() {
        Text($r('app.string.export_ui_preview')).fontSize(this.ui.title).fontWeight(FontWeight.Medium)
          .fontColor(this.fontPrimary).layoutWeight(1)
        if (this.articles.length > 1) {
          this.Arrow(false)
          Text((this.previewIndex + 1).toString() + ' / ' + this.articles.length.toString())
            .fontSize(this.ui.body).fontColor(this.fontPrimary)
          this.Arrow(true)
        } else {
          Text('UTF-8 · ' + CitationService.getFileExtension(this.selectedIndex))
            .fontSize(this.ui.caption).fontColor(this.fontSecondary)
        }
      }.width('100%').constraintSize({ minHeight: 32 })
      if (this.articles[this.previewIndex]) {
        if (this.articles.length > 1 || this.wide) {
          Column({ space: 3 }) {
            Text(this.articles[this.previewIndex].title).fontSize(15)
              .fontWeight(FontWeight.Medium).fontColor(this.fontPrimary)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.byline()).fontSize(this.ui.secondary).fontColor(this.fontSecondary).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }.width('100%').alignItems(HorizontalAlign.Start)
        }
        if (this.selectedIndex !== 0 || (!this.keyFailure && !this.checkingKeys)) {
          Text() {
            if (this.selectedIndex === 0) {
              ForEach(this.previewWithDraft().split('\n'), (line: string, idx: number) => {
                Span(this.linePrefix(line)).fontColor(line.startsWith('@') ? this.accent : this.fontPrimary)
                Span(this.lineValue(line) + (line === '}' ? '' : '\n'))
                  .fontColor(line.startsWith('@') ? this.fontPrimary : this.fontSuccess)
              }, (line: string, idx: number) => idx.toString() + '_' + line)
            } else {
              Span(this.previewText).fontColor(this.fontPrimary)
            }
          }
          .fontSize(this.isDataFormat() ? this.ui.secondary : this.ui.body).fontFamily(this.isDataFormat() ? 'monospace' : 'sans-serif')
          .wordBreak(WordBreak.BREAK_ALL).copyOption(CopyOptions.InApp)
          .width('100%').padding(this.wide ? 16 : 12).backgroundColor(this.paper)
          .border({ width: 1, color: this.divider, radius: 12 })
          if (this.inTextCitation.length > 0) {
            Row({ space: 8 }) {
              Text($r('app.string.citation_in_text')).fontSize(this.ui.caption).fontColor(this.fontSecondary)
              Text(this.inTextCitation).fontSize(13).fontColor(this.accent).copyOption(CopyOptions.InApp).layoutWeight(1)
            }.width('100%')
          }
        }
      }
    }
    .width('100%').padding(this.ui.gutter).backgroundColor(this.page)
  }

  @Builder
  Actions() {
    Column({ space: 6 }) {
      if (this.hasSaveMessage) {
        Text(this.saveMessage).fontSize(12).fontColor(this.success ? this.fontSuccess : this.danger)
          .width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      Row({ space: 8 }) {
        if (this.wide) {
          Button($r('app.string.btn_cancel')).height(this.ui.control).fontSize(14)
            .fontColor(this.fontSecondary).backgroundColor(Color.Transparent).onClick(() => this.onClose())
          Blank().layoutWeight(2)
        }
        Button(this.isDataFormat() ? $r('app.string.export_ui_copy') :
          this.sheet ? $r('app.string.export_ui_plain') : $r('app.string.btn_copy_plain'))
          .fontSize(this.ui.body).fontColor(this.fontPrimary).backgroundColor(this.buttonSecondaryBg)
          .height(this.ui.control).borderRadius(10)
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body }).layoutWeight(1).constraintSize({ maxWidth: this.wide ? 156 : '100%' }).padding({ left: 4, right: 4 })
          .onClick(() => this.copyToClipboard())
        if (!this.isDataFormat()) {
          Button(this.sheet ? $r('app.string.export_ui_rich') : $r('app.string.btn_copy_rich')).fontSize(this.ui.body)
            .height(this.ui.control).borderRadius(10).fontColor(this.fontPrimary)
            .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body })
            .backgroundColor(this.buttonSecondaryBg).layoutWeight(1).constraintSize({ maxWidth: this.wide ? 156 : '100%' })
            .padding({ left: 4, right: 4 }).onClick(() => this.copyToClipboardHtml())
        }
        Button($r('app.string.export_ui_file')).fontSize(this.ui.body).height(this.ui.control).borderRadius(10)
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body }).fontColor(this.fontOnBrand)
          .backgroundColor(this.brandPrimary).layoutWeight(1).constraintSize({ maxWidth: this.wide ? 156 : '100%' })
          .padding({ left: 4, right: 4 }).onClick(() => this.saveToFile())
      }
      .width('100%').justifyContent(this.wide ? FlexAlign.End : FlexAlign.Center)
      .enabled(!this.citationGuard && !this.preparationFailed && !this.checkingKeys && this.articles.length > 0 &&
        (this.selectedIndex !== 0 || (!this.checkingKeys && !this.keyFailure)))
    }
    .width('100%').padding({ top: this.tall ? 10 : 4, bottom: this.tall ? 12 : 4,
      left: this.ui.gutter, right: this.ui.gutter }).backgroundColor(this.paper)
  }

  private unitLabel(): string {
    return I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.unit_articles').id)
  }

  private previewWithDraft(): string {
    // Only the visible BibTeX header changes. Export always reads committed items.
    const key = this.draftKey.trim()
    if (this.selectedIndex !== 0 || !this.citationGuard || !LiteratureItem.validBibKey(key)) return this.previewText
    const start = this.previewText.indexOf('{')
    const end = this.previewText.indexOf(',')
    if (!this.previewText.startsWith('@') || start < 1 || end <= start) return this.previewText
    return this.previewText.slice(0, start + 1) + key + this.previewText.slice(end)
  }

  private linePrefix(line: string): string {
    const end: number = line.indexOf(line.startsWith('@') ? '{' : '=')
    return end < 0 ? line : line.slice(0, end + 1)
  }

  private lineValue(line: string): string {
    return line.slice(this.linePrefix(line).length)
  }

  private byline(): string {
    const item: LiteratureItem = this.articles[this.previewIndex]
    return [item.author, item.year > 0 ? item.year.toString() : ''].filter((text: string) => !!text).join(' · ')
  }

  private locale(zh: string, en: string): string {
    return PreferencesUtil.isAppLanguageZh() ? zh : en
  }

  private scopeLabel(): string {
    if (this.collection === 0) return this.locale('全部文献', 'All articles')
    return this.collection > 0 ? this.locale('所选分类', 'Selected collection') : this.locale('所选文献', 'Selected articles')
  }

  private reviewLabel(): string {
    const core = this.missingCount ? this.locale('缺标题、作者或年份', 'Missing title, author or year') + ' ' + this.missingCount :
      this.locale('标题、作者、年份齐全', 'Titles, authors and years present')
    return core + (this.missingDoi ? this.locale(' · 无 DOI ', ' · No DOI ') + this.missingDoi : '')
  }

  private formatWarning(): string {
    if (this.selectedIndex === 0) return this.locale('包含扩展文献类型，请确认目标工具支持。', 'Check support for extended entry types.')
    if (this.selectedIndex === 9 || this.selectedIndex === 10 || this.selectedIndex === 11) {
      return this.locale('此格式可能不保留自定义 BibKey 和部分扩展类型。', 'Custom BibKeys and some types may not transfer.')
    }
    return this.locale('部分字段可能省略，请检查输出预览。', 'Some fields may be omitted. Review the preview.')
  }

  private async refreshKeys(): Promise<void> {
    const token: number = ++this.refreshToken
    this.checkingKeys = true
    this.preparationFailed = false
    this.duplicateKeys = 0
    this.keyFailure = false
    this.hasSaveMessage = false
    try {
      let rows = this.articles
      if (this.prepare) {
        try {
          rows = await this.prepare(this.articles, this.collection)
          if (token !== this.refreshToken) return
          this.articles = rows
        } catch (_error) {
          if (token === this.refreshToken) this.preparationFailed = true
          return
        }
      }
      this.missingCount = rows.filter((row: LiteratureItem) => !row.title.trim() || !row.author.trim() || !row.year).length
      this.missingDoi = rows.filter((row: LiteratureItem) => !row.doi.trim()).length
      this.unusualTypes = rows.filter((row: LiteratureItem) =>
        !['journalArticle', 'conferencePaper', 'book', 'bookChapter', 'bookSection', 'thesis', 'mastersthesis', 'report'].includes(row.itemType)).length
      const keys: Map<number, string> = new Map<number, string>()
      if (this.prepare) {
        for (const row of rows) keys.set(row.id, row.bibKey)
      } else {
        const loaded = await DBHelper.queryBibKeys(rows.map((item: LiteratureItem) => item.id))
        loaded.forEach((key: string, id: number) => { keys.set(id, key) })
      }
      if (token !== this.refreshToken) return
      const unique: Set<string> = new Set<string>()
      const items: LiteratureItem[] = []
      for (const item of this.articles) {
        const key: string = keys.get(item.id) ?? ''
        if (!LiteratureItem.validBibKey(key) || unique.has(key.toLowerCase())) this.duplicateKeys++
        unique.add(key.toLowerCase())
        if (key === item.bibKey) items.push(item)
        else {
          const updated: LiteratureItem = item.clone()
          updated.bibKey = key
          items.push(updated)
        }
      }
      this.keyFailure = this.duplicateKeys > 0
      this.articles = items
    } catch (_) {
      if (token === this.refreshToken) this.keyFailure = true
    } finally {
      if (token === this.refreshToken) {
        this.checkingKeys = false
        if (!this.preparationFailed) this.updatePreview()
      }
    }
  }

  private replaceItem(item: LiteratureItem): void {
    if (this.articles[this.previewIndex]?.id !== item.id) return
    this.articles[this.previewIndex] = item
    this.onKeySaved(item.id)
    if (this.prepare) this.refreshKeys()
    else this.updatePreview()
  }

  private selectFormat(index: number): void {
    if (!Number.isInteger(index) || index < 0 || index >= this.formats.length || this.citationGuard || this.checkingKeys) return
    this.selectedIndex = index
    PreferencesUtil.setCitationFormat(index)
    this.updatePreview()
  }

  private showArticle(index: number): void {
    if (this.citationGuard || index < 0 || index >= this.articles.length) return
    this.previewIndex = index
    this.updatePreview()
  }

  private isDataFormat(): boolean {
    return this.selectedIndex === 0 || this.selectedIndex === 9 || this.selectedIndex === 10 ||
      this.selectedIndex === 11 || this.selectedIndex === 12 || this.selectedIndex === 13 ||
      this.selectedIndex === 14 || this.selectedIndex === 15
  }

  private updatePreview(): void {
    this.hasSaveMessage = false
    if (this.articles.length === 0) {
      this.previewText = ''
      this.inTextCitation = ''
      return
    }
    try {
      const item: LiteratureItem = this.articles[this.previewIndex]
      const cslId = this.selectedIndex === 11 ? CitationService.cslIds(this.articles)[this.previewIndex] : ''
      this.previewText = this.articles.length === 1 ? this.formatSingle(item) :
        CitationService.formatSingle(item, this.selectedIndex, this.previewIndex, this.isDataFormat() && this.useAbbrev, cslId)
      // Calculate in-text citation
      this.inTextCitation = CitationService.formatInTextCitations(this.articles, this.selectedIndex)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `updatePreview failed: ${(e as Error).message}`)
      this.previewText = this.articles.length > 0 ? this.articles[0].title : ''
      this.inTextCitation = ''
    }
  }

  private formatSingle(article: LiteratureItem): string {
    const abbrev: boolean = this.isDataFormat() && this.useAbbrev
    switch (this.selectedIndex) {
      case 0: return CitationService.toBibtex(article, abbrev)
      case 1: return CitationService.toApa(article)
      case 2: return CitationService.toMla(article)
      case 3: return CitationService.toChicago(article)
      case 4: return CitationService.toHarvard(article)
      case 5: return CitationService.toVancouver(article)
      case 6: return CitationService.toIeee(article)
      case 7: return CitationService.toAcs(article)
      case 8: return CitationService.toGbt7714(article)
      case 9: return CitationService.toRis(article, abbrev)
      case 10: return CitationService.toEndnoteXml(article, abbrev)
      case 11: return CitationService.toCslJson(article, abbrev)
      case 12: return CitationService.toRefer(article, abbrev)
      case 13: return CitationService.toRefWorks(article, abbrev)
      case 14: return CitationService.toMods(article, abbrev)
      case 15: return CitationService.toCoins(article, abbrev)
      case 16: return CitationService.toPlainTextSingle(article)
      case 17: return CitationService.toNatureSingle(article)
      case 18: return CitationService.toAipSingle(article)
      case 19: return CitationService.toAmaSingle(article)
      case 20: return CitationService.toChicagoNotesSingle(article)
      case 21: return CitationService.toGbtAuthorDate(article)
      default: return ''
    }
  }

  /** Full output for all articles (used when copying or saving). */
  private getFullOutput(): string {
    return CitationService.formatArticles(this.articles, this.selectedIndex, this.isDataFormat() && this.useAbbrev)
  }

  /** HTML output for all articles (rich text). */
  private getFullOutputHtml(): string {
    return CitationService.formatArticlesHtml(this.articles, this.selectedIndex, this.isDataFormat() && this.useAbbrev)
  }

  /** Protect the UI and system pasteboard from an accidental whole-library copy. */
  private canCopyWholeResult(): boolean {
    this.success = false
    if (this.citationGuard || this.preparationFailed || this.checkingKeys || (this.selectedIndex === 0 && this.keyFailure)) return false
    if (this.articles.length > MAX_CLIPBOARD_ARTICLES) {
      this.saveMessage = $r('app.string.citation_clipboard_too_large')
      this.hasSaveMessage = true
      return false
    }
    return true
  }

  private copyToClipboard(): void {
    this.copySnapshot(false)
  }

  private copyToClipboardHtml(): void {
    this.copySnapshot(true)
  }

  private sameCitation(a: LiteratureItem, b: LiteratureItem): boolean {
    return a.id === b.id && a.dateAdded === b.dateAdded && a.bibKey === b.bibKey && a.title === b.title &&
      a.author === b.author && a.year === b.year && a.publication === b.publication && a.doi === b.doi &&
      a.itemType === b.itemType && a.volume === b.volume && a.issue === b.issue && a.pages === b.pages &&
      a.publisher === b.publisher && a.conference === b.conference && a.keywords === b.keywords &&
      a.link === b.link && a.summary === b.summary
  }

  // Recheck all rows together before an external action. Never silently replace an approved preview.
  private async verifyPreview(): Promise<boolean> {
    const shown = this.articles
    const format = this.selectedIndex
    const abbrev = this.useAbbrev
    const request = this.refreshToken + 1
    await this.refreshKeys()
    if (request !== this.refreshToken || this.preparationFailed || this.citationGuard ||
      format !== this.selectedIndex || abbrev !== this.useAbbrev || this.checkingKeys || (this.keyFailure && this.selectedIndex === 0)) return false
    if (shown.length !== this.articles.length ||
      shown.some((row: LiteratureItem, index: number) => !this.sameCitation(row, this.articles[index]))) {
      this.success = false
      this.saveMessage = this.locale('文献信息已变化，请核对新预览后再次导出。', 'References changed. Review the new preview before exporting.')
      this.hasSaveMessage = true
      return false
    }
    return true
  }

  private async copySnapshot(rich: boolean): Promise<void> {
    if (!this.canCopyWholeResult()) return
    if (this.prepare && !await this.verifyPreview()) return
    const request = ++this.copyRequest
    const format = this.selectedIndex
    try {
      const plain = this.getFullOutput()
      const board = pasteboard.getSystemPasteboard()
      const html = rich ? this.getFullOutputHtml() : ''
      if (plain.length + html.length > MAX_CLIPBOARD_CHARACTERS) {
        this.saveMessage = $r('app.string.citation_clipboard_too_large')
        this.hasSaveMessage = true
        return
      }
      if (rich) {
        try {
          const formats: Record<string, pasteboard.ValueType> = {}
          formats[pasteboard.MIMETYPE_TEXT_HTML] = html
          formats[pasteboard.MIMETYPE_TEXT_PLAIN] = plain
          await board.setData(pasteboard.createData(formats))
        } catch (_unsupported) {
          // Use the same text even if the selected style or items have changed.
          if (request !== this.copyRequest) return
          await board.setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, plain))
        }
      } else {
        await board.setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, plain))
      }
      if (request !== this.copyRequest || format !== this.selectedIndex) return
      this.success = true
      this.saveMessage = $r('app.string.msg_copied_to_clipboard')
      this.hasSaveMessage = true
    } catch (_failed) {
      if (request !== this.copyRequest || format !== this.selectedIndex) return
      this.saveMessage = $r('app.string.msg_copy_failed')
      this.hasSaveMessage = true
    }
  }

  private writeRecord(fd: number, text: string): void {
    if (!text.length) return
    const bytes = encodeURIComponent(text).replace(/%[0-9a-f]{2}/gi, '.').length
    try {
      const written = fs.writeSync(fd, text)
      if (typeof written === 'number' && written !== bytes) throw new Error('Incomplete citation record')
    } catch (e) {
      throw new Error('Citation write failed: ' + (e as Error).message)
    }
  }

  // File picker URIs need not support rename. Stage in private storage first,
  // then keep the previous contents until the new size has been verified.
  private copyChecked(from: number, to: number, bytes: number): void {
    try {
      fs.lseek(from, 0, fs.WhenceType.SEEK_SET)
      fs.lseek(to, 0, fs.WhenceType.SEEK_SET)
      const buffer = new ArrayBuffer(131072)
      let done = 0
      while (done < bytes) {
        const count = fs.readSync(from, buffer, { length: Math.min(bytes - done, buffer.byteLength) })
        if (count <= 0 || fs.writeSync(to, buffer, { length: count }) !== count) throw new Error('Short copy')
        done += count
      }
      fs.truncateSync(to, bytes)
      fs.fsyncSync(to)
      if (fs.statSync(to).size !== bytes) throw new Error('Incomplete copy')
    } catch (e) {
      throw new Error('Copy failed: ' + (e as Error).message)
    }
  }

  private publishFile(path: string, uri: string): void {
    try {
      const backup = path + '.previous'
      const size = fs.statSync(path).size
      if (size <= 0) throw new Error('Empty citation file')
      const destination = fs.openSync(uri, fs.OpenMode.READ_WRITE)
      let keepBackup = false
      try {
        const before = fs.statSync(destination.fd).size
        if (before > 0) {
          const previous = fs.openSync(backup, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC)
          try {
            this.copyChecked(destination.fd, previous.fd, before)
          } finally { fs.closeSync(previous.fd) }
        }
        const staged = fs.openSync(path, fs.OpenMode.READ_ONLY)
        try {
          this.copyChecked(staged.fd, destination.fd, size)
        } catch (e) {
          keepBackup = before > 0
          if (before > 0) {
            const previous = fs.openSync(backup, fs.OpenMode.READ_ONLY)
            try {
              this.copyChecked(previous.fd, destination.fd, before)
            } finally { fs.closeSync(previous.fd) }
          } else {
            fs.truncateSync(destination.fd, 0)
          }
          keepBackup = false
          throw e as Error
        } finally { fs.closeSync(staged.fd) }
      } finally {
        fs.closeSync(destination.fd)
        if (!keepBackup) {
          try { fs.unlinkSync(backup) } catch (_absent) {}
        }
      }
    } catch (e) {
      throw new Error('Export failed: ' + (e as Error).message)
    }
  }

  private async saveToFile(): Promise<void> {
    if (this.isSaving || this.citationGuard || this.preparationFailed || this.checkingKeys || (this.selectedIndex === 0 && this.keyFailure)) {
      return
    }
    if (this.prepare && !await this.verifyPreview()) return
    this.isSaving = true
    this.citationGuard = true
    this.success = false
    this.saveMessage = ''
    this.hasSaveMessage = false
    let staging = ''
    try {
      const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext
      const format: number = this.selectedIndex
      const abbrev: boolean = this.isDataFormat() && this.useAbbrev
      const articles = this.articles.map((a: LiteratureItem) => a.clone())
      const ids: string[] = format === 11 ? CitationService.cslIds(articles) : []
      const ext: string = CitationService.getFileExtension(format)
      const fmtName: string = this.formats[format]
      let defaultName: string = 'citations' + ext

      const saveOptions: picker.DocumentSaveOptions = new picker.DocumentSaveOptions()
      saveOptions.newFileNames = [defaultName]
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context)
      const uris: Array<string> = await documentPicker.save(saveOptions)
      if (uris.length === 0) {
        return
      }

      if (context.cacheDir) staging = context.cacheDir + '/citations-' + Date.now() + '-' + Math.random()
      const file = fs.openSync(staging || uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      try {
        // Generate and write one record at a time so saving a large category
        // does not build a second whole-library string on the ArkTS heap.
        if (format === 10) {
          this.writeRecord(file.fd, '<?xml version="1.0" encoding="UTF-8"?>\n<xml>\n  <records>\n')
        } else if (format === 11) {
          this.writeRecord(file.fd, '[')
        } else if (format === 14) {
          this.writeRecord(file.fd,
            '<?xml version="1.0" encoding="UTF-8"?>\n<modsCollection xmlns="http://www.loc.gov/mods/v3">\n')
        }
        for (let i: number = 0; i < articles.length; i++) {
          if (i > 0) {
            if (format === 11) {
              this.writeRecord(file.fd, ',\n')
            } else {
              this.writeRecord(file.fd, format === 10 || format === 14 ? '\n' : '\n\n')
            }
          }
          this.writeRecord(file.fd, CitationService.formatSingle(articles[i], format, i, abbrev, ids[i] ?? ''))
          if ((i + 1) % 100 === 0) {
            await new Promise<void>((resolve: () => void): void => {
              setTimeout(resolve, 0)
            })
          }
        }
        if (format === 10) {
          this.writeRecord(file.fd, '\n  </records>\n</xml>')
        } else if (format === 11) {
          this.writeRecord(file.fd, ']')
        } else if (format === 14) {
          this.writeRecord(file.fd, '\n</modsCollection>')
        }
      } finally {
        fs.closeSync(file.fd)
      }
      if (staging) this.publishFile(staging, uris[0])

      this.success = true
      this.saveMessage = I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.citation_saved_format').id, articles.length.toString(), fmtName)
      this.hasSaveMessage = true
      hilog.info(DOMAIN, TAG, `Citations saved to ${uris[0]}`)
    } catch (e) {
      this.saveMessage = $r('app.string.citation_save_failed')
      this.hasSaveMessage = true
      hilog.error(DOMAIN, TAG, `Save to file failed: ${(e as Error).message}`)
    } finally {
      if (staging) {
        try { fs.unlinkSync(staging) } catch (_absent) {}
      }
      this.isSaving = false
      this.citationGuard = false
    }
  }
}
