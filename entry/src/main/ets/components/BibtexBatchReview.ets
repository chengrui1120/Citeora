import { PublicationTypes } from '../model/PublicationTypes'
import { BibtexReview } from '../services/BibtexParser'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { LayoutMetrics, FoldInsets } from '../utils/LayoutMetrics'

interface BibtexField {
  key: string
  name: string
  incoming: string
  current: string
}

/** Decisions are applied only when the parent publishes the batch. */
@Component
export struct BibtexBatchReview {
  records: BibtexReview[] = []
  fileName: string = ''
  bytes: number = 0
  @Prop location: string = ''
  @Prop canPublish: boolean = false
  @Prop busy: boolean = false
  @Prop publishing: boolean = false
  @Prop completed: boolean = false
  @Prop created: number = 0
  @Prop linked: number = 0
  @Prop error: ResourceStr = ''
  @Prop progressCount: number = 0
  @Prop linkExisting: boolean = false
  lookupFailed: boolean = false
  onSelect: () => void = () => {}
  onClose: () => void = () => {}
  onLink: (value: boolean) => void = () => {}
  onPublish: () => void = () => {}
  onRetry: () => void = () => {}
  onEdit: (row: BibtexReview) => void = () => {}
  onUntitled: (row: BibtexReview) => void = () => {}
  onDecision: (row: BibtexReview, choice: string) => void = () => {}
  @State overrides: string[] = []
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('themeFontPrimary') ink: string = ''
  @StorageProp('themeFontSecondary') muted: string = ''
  @StorageProp('themeFontWarning') amber: string = ''
  @StorageProp('themeFontError') red: string = ''
  @StorageProp('themeFontSuccess') green: string = ''
  @StorageProp('themeComponentBackground') paper: string = ''
  @StorageProp('themeInputBackground') soft: string = ''
  @StorageProp('themeDividerColor') edge: string = ''
  @StorageProp('themeFontAccent') blue: string = ''
  @StorageProp('themeBrandFill') brand: string = ''
  @StorageProp('themeFontOnBrand') onBrand: string = ''
  @StorageProp('themeRowSelected') tint: string = ''
  @State filter: number = 0
  @State page: number = 0
  @State expanded: number = 0
  @State report: boolean = false
  @State reviewingOne: boolean = false
  @State widthVp: number = 0
  @State heightVp: number = 550
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  private valid: BibtexReview[] = []
  private duplicates: BibtexReview[] = []
  private problems: BibtexReview[] = []
  private existing: number = 0
  private readonly pageSize: number = 32
  private scroller: Scroller = new Scroller()

  aboutToAppear(): void {
    this.valid = this.records.filter((r: BibtexReview) => !r.issue && !r.duplicateOf && !r.existing)
    this.duplicates = this.records.filter((r: BibtexReview) => !r.issue && !!(r.duplicateOf || r.existing))
    this.problems = this.records.filter((r: BibtexReview) => !!r.issue)
    this.existing = this.duplicates.filter((r: BibtexReview) => r.existing > 0).length
    this.filter = this.problems.length > 0 ? 2 : this.duplicates.length > 0 ? 1 : 0
  }

  private t(zh: string, en: string): string {
    return this.zh ? zh : en
  }

  private wide(): boolean {
    return this.widthVp >= (this.fold.expanded ? 570 : 642)
  }

  private group(index: number): BibtexReview[] {
    return index === 2 ? this.problems : index === 1 ? this.duplicates : this.valid
  }

  private queued(): number {
    return this.records.reduce((n: number, row: BibtexReview) => this.active(row) === 'skip' ? n : n + 1, 0)
  }

  private active(row: BibtexReview): string {
    return this.overrides?.[row.ordinal] ?? row.choice(this.linkExisting)
  }

  private links(): number {
    return this.duplicates.filter((row: BibtexReview) => this.active(row) === 'link').length
  }

  // Do not silently discard a possible sibling matched only by a weak
  // citation. The action button takes the user directly to the next one.
  private unresolved(row: BibtexReview): boolean {
    return !this.completed && !row.article.doi.trim() && !row.decision && !this.overrides?.[row.ordinal] &&
      !!row.matched && !row.issue && !(row.existing && this.linkExisting)
  }

  private nextReview(): number {
    return this.duplicates.findIndex((row: BibtexReview) => this.unresolved(row))
  }

  private openReview(index: number): void {
    this.report = false
    this.filter = 1
    this.jump(Math.floor(index / this.pageSize))
    this.expanded = this.duplicates[index].ordinal
    this.reviewingOne = !this.wide()
  }

  private describe(choice: string): string {
    if (choice === 'keep') return this.t('保留两篇', 'Keep both')
    if (choice === 'link') return this.t('关联已有', 'Link existing')
    if (choice === 'new') return this.t('新增', 'Create')
    return this.t('跳过', 'Skip')
  }

  private options(row: BibtexReview): string[] {
    if (row.issue) return ['skip']
    if (!row.duplicateOf && !row.existing) return ['new', 'skip']
    const actions: string[] = []
    if (!row.article.doi.trim()) actions.push('keep')
    if (row.existing > 0) actions.push('link')
    actions.push('skip')
    return actions
  }

  private comparison(row: BibtexReview): BibtexField[] {
    const a = row.article
    const b = row.matched
    if (!b) return []
    const list: BibtexField[] = []
    const add = (name: string, fromFile: string, fromLibrary: string): void => {
      if (!fromFile && !fromLibrary) return
      list.push({ key: name, name: PublicationTypes.fieldLabel(a.itemType, name, this.zh),
        incoming: fromFile || '—', current: fromLibrary || '—' })
    }
    add('title', a.title, b.title)
    add('author', a.author, b.author)
    add('year', a.year ? a.year.toString() : '', b.year ? b.year.toString() : '')
    add('itemType', PublicationTypes.label(a.itemType, this.zh), PublicationTypes.label(b.itemType, this.zh))
    add('DOI', a.doi, b.doi)
    add('publication', a.publication, b.publication)
    add('publisher', a.publisher, b.publisher)
    add('conference', a.conference, b.conference)
    add('volume', a.volume, b.volume)
    add('issue', a.issue, b.issue)
    add('pages', a.pages, b.pages)
    add('place', a.place, b.place)
    add('edition', a.edition, b.edition)
    add('accessDate', a.accessDate, b.accessDate)
    add('link', a.link, b.link)
    add('keywords', a.keywords, b.keywords)
    add('summary', a.summary, b.summary)
    add('BibKey', a.bibKey, b.bibKey)
    return list
  }

  private differences(row: BibtexReview): number {
    return this.comparison(row).filter((field: BibtexField) => field.incoming !== field.current).length
  }

  private skipped(): number {
    return this.records.length - (this.completed ? this.created + this.linked : this.queued())
  }

  private visible(): BibtexReview[] {
    if (this.reviewingOne && this.expanded && !this.wide()) return [this.records[this.expanded - 1]]
    const items = this.report ? this.records : this.group(this.filter)
    return items.slice(this.page * this.pageSize, (this.page + 1) * this.pageSize)
  }

  private pageCount(): number {
    const length = this.report ? this.records.length : this.group(this.filter).length
    return Math.ceil(length / this.pageSize)
  }

  private jump(index: number): void {
    this.page = Math.max(0, Math.min(this.pageCount() - 1, index))
    this.expanded = 0
    this.reviewingOne = false
    this.scroller.scrollEdge(Edge.Top)
  }

  private show(index: number): void {
    this.report = index === 3
    if (!this.report) this.filter = index
    this.jump(0)
  }

  private caption(index: number): string {
    if (index === 0) return this.t('可导入', 'Valid')
    if (index === 1) return this.t('重复', 'Repeat')
    return this.t('异常', 'Errors')
  }

  private color(index: number): string {
    return index === 0 ? this.green : index === 1 ? this.amber : this.red
  }

  private issue(row: BibtexReview): string {
    if (row.issue === 'title') return this.t('缺少文献标题', 'Missing title')
    if (row.issue === 'changed') return this.t('库内文献已变化，请重新检查', 'Library changed. Recheck this entry.')
    if (row.issue === 'year') return this.t('年份格式异常', 'Invalid year')
    if (row.issue === 'unclosed') return this.t('条目缺少结束括号', 'Unclosed entry')
    if (row.issue === 'quote') return this.t('缺少结束引号', 'Unclosed quotation')
    if (row.issue === 'opening') return this.t('缺少起始括号', 'Missing opening delimiter')
    if (row.issue === 'ambiguous') return this.t('匹配多条文献，请补充 DOI', 'Multiple matches. Add a DOI.')
    return this.t('未找到标题和作者', 'Missing title and author')
  }

  private detail(row: BibtexReview): string {
    if (row.issue) return this.t('起始行 ', 'Line ') + row.line + ' · ' + row.source.split('\n')[0]
    if (row.duplicateOf) return this.t('与文件内第 ', 'Same as record ') + row.duplicateOf + this.t(' 条重复', '')
    if (row.existing) return this.t('已在文献库中', 'Already in the library')
    return [row.article.author, row.article.year > 0 ? row.article.year.toString() : '', row.article.publication]
      .filter((v: string) => v.length > 0).join(' · ') || this.t('起始行 ', 'Line ') + row.line
  }

  private action(): string {
    if (this.completed) return this.t('完成', 'Done')
    if (this.busy) return this.progressCount ? this.progressCount + ' / ' + this.queued() : this.t('请稍候…', 'Please wait…')
    if (this.nextReview() >= 0) return this.t('核对重复项', 'Review duplicates')
    if (this.queued() === 0) return this.t('关闭', 'Close')
    if (!this.canPublish) return this.t('选择分类', 'Choose collection')
    if (this.links()) return this.t('保存到分类', 'Save to collection')
    return this.t('导入 ', 'Import ') + this.queued() + this.t(' 条', '')
  }

  @Builder
  private Bucket(index: number) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 5 }) {
        if (this.wide()) {
          Row().height(9).width(9).borderRadius(5).backgroundColor(this.color(index))
        }
        Text(this.caption(index)).fontSize(this.ui.secondary)
          .fontWeight(this.filter === index && !this.report ? FontWeight.Bold : FontWeight.Regular)
          .fontColor(this.filter === index && !this.report ? this.blue : this.ink)
          .maxLines(1).minFontSize(11).maxFontSize(this.ui.secondary).layoutWeight(1)
          .textAlign(this.wide() ? TextAlign.Start : TextAlign.End)
        Text(this.group(index).length.toString()).fontSize(this.ui.secondary).fontColor(this.color(index))
        if (this.wide()) {
          SymbolGlyph($r('sys.symbol.chevron_right')).fontColor([this.muted]).fontSize(14)
        }
      }.width('100%')
    }
    .width('100%').height(this.ui.control).padding({ left: this.wide() ? 12 : 3, right: this.wide() ? 12 : 5 })
    .borderRadius(9).backgroundColor(this.filter === index && !this.report ? this.paper : Color.Transparent)
    .onClick(() => { this.show(index) })
  }

  @Builder
  private Target() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 8 }) {
        SymbolGlyph($r('sys.symbol.folder')).fontSize(17).fontColor([this.blue])
        Text(this.location).fontSize(this.ui.secondary).fontColor(this.ink).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (!this.completed) {
          SymbolGlyph($r('sys.symbol.chevron_down')).fontColor([this.muted]).fontSize(15)
        }
      }.width('100%')
    }.width('100%').height(this.ui.control).padding({ left: 12, right: 12 })
    .borderRadius(10).backgroundColor(this.wide() ? this.paper : this.soft)
    .bindTips(this.location).enabled(!this.completed && !this.busy)
    .onClick(() => { this.onSelect() })
  }

  @Builder
  private Summary() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        SymbolGlyph(this.completed ? $r('sys.symbol.checkmark_circle') : $r('sys.symbol.doc_text'))
          .fontSize(23).fontColor([this.completed ? this.green : this.blue])
        Column({ space: 3 }) {
          Text(this.fileName || this.t('粘贴的 BibTeX', 'Pasted BibTeX')).fontWeight(FontWeight.Medium)
            .fontColor(this.ink).fontSize(this.ui.body).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.bytes ? 'BibTeX · ' + Math.ceil(this.bytes / 1024) + ' KB' : 'BibTeX')
            .fontColor(this.muted).fontSize(this.ui.caption)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Text(this.completed ? this.t('已完成', 'Done') : this.t('解析完成', 'Parsed'))
          .fontSize(this.ui.caption).fontColor(this.green)
      }.width('100%').borderRadius(12).padding(this.wide() ? 12 : 0).backgroundColor(this.paper)
      Row({ space: 7 }) {
        Text(this.records.length.toString()).fontSize(26).fontWeight(FontWeight.Bold).fontColor(this.ink)
        Text(this.t('条记录', 'records')).fontSize(this.ui.secondary).fontColor(this.ink).layoutWeight(1)
        Text(this.completed ? this.t('新增 ', 'New ') + this.created :
          this.queued() - this.links() + this.t(' 条新增', ' new')).fontColor(this.green).fontSize(this.ui.secondary)
      }.width('100%')
      Row({ space: 2 }) {
        ForEach([0, 1, 2], (k: number) => {
          if (this.group(k).length > 0) {
            Row().height(7).layoutWeight(this.group(k).length).backgroundColor(this.color(k))
          }
        }, (k: number) => k.toString())
      }.width('100%').borderRadius(5).clip(true)
      if (this.completed) {
        Text(this.t('关联已有文献 ', 'Linked ') + this.linked + this.t(' 条，跳过 ', ', skipped ') + this.skipped() +
          this.t(' 条。', '.')).fontSize(this.ui.secondary).fontColor(this.ink).width('100%')
      }
      if (this.wide()) {
        Column({ space: 2 }) {
          this.Bucket(0)
          this.Bucket(1)
          this.Bucket(2)
        }.width('100%')
        Text(this.t('导入到', 'Collection')).fontSize(this.ui.caption).fontColor(this.muted).width('100%')
        this.Target()
      } else {
        Row({ space: 2 }) {
          ForEach([0, 1, 2], (k: number) => {
            Column() {
              this.Bucket(k)
            }.layoutWeight(1)
          }, (k: number) => k.toString())
        }.backgroundColor(this.soft).borderRadius(10).padding(3).width('100%')
      }
      if (this.lookupFailed) {
        Text(this.t('部分库内查重未完成，保存时将重新检查。', 'Some matches are pending. Saving will recheck them.'))
          .fontSize(this.ui.caption).fontColor(this.amber).width('100%')
      }
    }.width('100%')
  }

  @Builder
  private Comparison(item: BibtexReview) {
    Column({ space: 8 }) {
      if (item.matched) {
        Row({ space: 6 }) {
          Text(this.t('字段对比', 'Compare')).fontSize(this.ui.body).fontColor(this.ink)
            .fontWeight(FontWeight.Bold).layoutWeight(1)
          Text(this.differences(item) + this.t(' 处差异', ' differences'))
            .fontSize(this.ui.caption).fontColor(this.amber)
        }.width('100%')
        Row({ space: 6 }) {
          Text(this.t('字段', 'Field')).layoutWeight(0.68).fontSize(this.ui.caption).fontColor(this.muted)
          Text(this.t('本次导入', 'Incoming')).layoutWeight(1).fontSize(this.ui.caption).fontColor(this.blue)
          Text(item.existing ? this.t('文献库', 'Library') : '#' + item.duplicateOf)
            .layoutWeight(1).fontSize(this.ui.caption).fontColor(this.ink)
        }.width('100%').padding(6)
        ForEach(this.comparison(item), (field: BibtexField) => {
          Row({ space: 6 }) {
            Text(field.name).layoutWeight(0.68).fontSize(this.ui.caption).fontColor(this.muted)
            Text(field.incoming).layoutWeight(1).fontSize(this.ui.secondary).fontColor(this.ink)
              .copyOption(CopyOptions.LocalDevice)
            Text(field.current).layoutWeight(1).fontSize(this.ui.secondary).fontColor(this.ink)
              .copyOption(CopyOptions.LocalDevice)
          }.alignItems(VerticalAlign.Top).width('100%').padding(6).borderRadius(6)
          .backgroundColor(field.incoming === field.current ? this.paper : this.tint)
        }, (field: BibtexField) => item.ordinal + ':' + field.key)
        if (item.article.doi.trim() && !this.completed) {
          Text(this.t('同一 DOI 只能对应一篇文献。如为不同文献，请先修正 DOI。',
            'A DOI identifies one work. Correct it first if these are separate papers.'))
            .width('100%').fontSize(this.ui.caption).fontColor(this.amber)
        }
      }
      if (!this.completed) {
        Row({ space: 6 }) {
          ForEach(this.options(item), (option: string) => {
            Button(this.describe(option)).height(this.ui.control).layoutWeight(1).padding(3)
              .labelStyle({ maxLines: 2, minFontSize: 11, maxFontSize: this.ui.secondary })
              .fontColor(!this.unresolved(item) && this.active(item) === option ? this.onBrand : this.blue)
              .backgroundColor(!this.unresolved(item) && this.active(item) === option ? this.brand : this.tint)
              .enabled(!this.busy)
              .onClick(() => {
                this.onDecision(item, option)
                const choices = this.overrides.slice()
                choices[item.ordinal] = option
                this.overrides = choices
              })
          }, (option: string) => item.ordinal + ':' + option)
        }.width('100%')
        if (this.active(item) === 'link') {
          Text(this.t('仅关联到目标分类，文献库原有内容保持不变。', 'Only the collection link will be added.'))
            .fontSize(this.ui.caption).fontColor(this.muted).width('100%')
        }
        Button(this.t('修正此条并重新检查', 'Edit and recheck entry')).fontSize(this.ui.secondary)
          .height(this.ui.control).backgroundColor(this.soft).fontColor(this.blue).enabled(!this.busy)
          .width('100%').onClick(() => this.onEdit(item))
        if (item.issue === 'title' && item.article.author.trim()) {
          Button(this.t('保留空标题并查重', 'Keep untitled and check duplicates')).fontSize(this.ui.secondary)
            .height(this.ui.control).backgroundColor(Color.Transparent).fontColor(this.blue).enabled(!this.busy)
            .width('100%').onClick(() => this.onUntitled(item))
        }
      }
      Text(this.t('起始行 ', 'Line ') + item.line + '\n' + item.source +
        (item.source.length === 1200 ? '…' : ''))
        .fontSize(this.ui.caption).fontFamily('monospace').fontColor(this.ink).width('100%')
        .padding(10).borderRadius(8).backgroundColor(this.soft).copyOption(CopyOptions.LocalDevice)
    }.width('100%')
  }

  @Builder
  private RecordRow(item: BibtexReview) {
    Column({ space: 5 }) {
      Button({ type: ButtonType.Normal }) {
        Row({ space: 9 }) {
          Text('#' + item.ordinal).fontSize(this.ui.caption).fontColor(this.muted).padding(4)
            .borderRadius(5).backgroundColor(this.soft)
          Column({ space: 4 }) {
            Text(item.issue ? this.issue(item) : item.article.title || item.article.author)
              .fontSize(this.ui.body).fontColor(this.ink).fontWeight(FontWeight.Medium)
              .maxLines(this.expanded === item.ordinal ? 6 : 2).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text((this.unresolved(item) ? this.t('待核对', 'Review') : this.describe(this.active(item))) +
              ' · ' + this.detail(item)).fontSize(this.ui.caption)
              .fontColor(item.issue ? this.red : item.existing || item.duplicateOf ? this.amber : this.muted)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          SymbolGlyph(this.expanded === item.ordinal ? $r('sys.symbol.chevron_down') : $r('sys.symbol.chevron_right'))
            .fontSize(14).fontColor([this.muted])
        }.width('100%').padding({ top: 10, bottom: 10 })
      }.width('100%').height('auto').padding(0).backgroundColor(Color.Transparent)
      .constraintSize({ minHeight: this.ui.control })
      .onClick(() => { this.expanded = this.expanded === item.ordinal ? 0 : item.ordinal })
      if (this.expanded === item.ordinal && !this.wide()) {
        this.Comparison(item)
      }
      Divider().color(this.edge)
    }.width('100%')
  }

  @Builder
  private Details() {
    Column({ space: 7 }) {
      Row({ space: 8 }) {
        Text(this.report ? this.t('解析报告', 'Report') : this.caption(this.filter) + ' · ' + this.group(this.filter).length)
          .fontColor(this.ink).fontSize(this.ui.title).fontWeight(FontWeight.Medium).layoutWeight(1)
        Button(this.report ? this.t('返回分组', 'Back') : this.t('查看报告', 'View report'))
          .fontSize(this.ui.secondary).fontColor(this.blue).padding(4)
          .height(this.ui.control).backgroundColor(Color.Transparent)
          .onClick(() => { this.show(this.report ? this.filter : 3) })
      }.width('100%')
      if (!this.report && this.filter === 2 && this.problems.length > 0) {
        if (this.completed || (this.valid.length === 0 && this.existing === 0)) {
          Button(this.t('仅修正并重试异常项', 'Edit and retry failed entries')).fontSize(this.ui.secondary)
            .height(this.ui.control).backgroundColor(this.tint).fontColor(this.blue).enabled(!this.busy)
            .width('100%').onClick(() => this.onRetry())
        }
        Text(this.t('异常记录将跳过，可修正后单独导入。', 'Invalid entries are skipped. Fix and import them separately.'))
          .padding(10).width('100%').fontSize(this.ui.secondary).fontColor(this.amber)
          .borderRadius(10).backgroundColor(this.soft)
      }
      if (!this.report && this.filter === 1 && this.duplicates.length > 0) {
        Text(this.t('请核对无 DOI 的疑似重复项。同一 DOI 默认跳过，库中已有文献不会被覆盖。',
          'Review possible matches without a DOI. Repeated DOIs are skipped by default. Existing items are never overwritten.'))
          .width('100%').fontColor(this.muted).fontSize(this.ui.caption)
        if (this.existing > 0 && !this.completed) {
          Row({ space: 8 }) {
            Text(this.t('将库中已有的 ', 'Link ') + this.existing + this.t(' 条也关联到分类', ' existing items'))
              .fontSize(this.ui.secondary).fontColor(this.ink).layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.linkExisting }).selectedColor(this.brand)
              .enabled(!this.busy).onChange((value: boolean) => { this.onLink(value) })
          }.width('100%').constraintSize({ minHeight: this.ui.control })
        }
      }
      if (this.visible().length === 0) {
        Text(this.t('此分组没有记录', 'No records in this group')).fontColor(this.muted)
          .fontSize(this.ui.body).padding(14)
      } else {
        ForEach(this.visible(), (row: BibtexReview) => {
          this.RecordRow(row)
        }, (row: BibtexReview) => row.ordinal.toString())
      }
      if (this.reviewingOne && this.expanded && !this.wide()) {
        Button(this.t('返回重复项列表', 'Back to duplicates')).height(this.ui.control)
          .fontColor(this.blue).backgroundColor(this.tint).fontSize(this.ui.secondary)
          .onClick(() => { this.jump(this.page) })
      } else if (this.pageCount() > 1) {
        Row({ space: 4 }) {
          Button(this.t('上一页', 'Prev')).enabled(this.page > 0).backgroundColor(this.soft)
            .fontSize(this.ui.secondary).fontColor(this.blue).height(this.ui.control).onClick(() => this.jump(this.page - 1))
          Text((this.page + 1) + ' / ' + this.pageCount()).fontSize(this.ui.caption).fontColor(this.muted)
          Button(this.t('下一页', 'Next')).enabled(this.page + 1 < this.pageCount()).backgroundColor(this.soft)
            .fontSize(this.ui.secondary).fontColor(this.blue).height(this.ui.control).onClick(() => this.jump(this.page + 1))
        }.width('100%').justifyContent(FlexAlign.SpaceBetween)
      }
    }.width('100%')
  }

  @Builder
  private Controls() {
    Column({ space: 5 }) {
      if (!this.wide() && !this.completed && (this.queued() > 0 || this.existing > 0)) {
        this.Target()
      }
      if (this.error && !this.completed) {
        Text(this.error).width('100%').fontSize(this.ui.caption).fontColor(this.red)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).bindTips(this.error)
      } else if (!this.completed && (this.skipped() > 0 || this.links() > 0)) {
        Text(this.t('关联已有 ', 'Link existing ') + this.links() +
          this.t(' 条，跳过 ', ', skip ') + this.skipped() + this.t(' 条', ''))
          .fontSize(this.ui.caption).fontColor(this.muted).width('100%')
      }
      Row({ space: 10 }) {
        if (this.queued() > 0 && !this.completed) {
          Button(this.t('取消导入', 'Cancel')).fontColor(this.ink).backgroundColor(this.soft)
            .height(this.ui.control).fontSize(this.ui.body).layoutWeight(1).enabled(!this.publishing)
            .onClick(() => this.onClose())
        }
        Button(this.action()).fontSize(this.ui.body).fontColor(this.onBrand).backgroundColor(this.brand)
          .height(this.ui.control).layoutWeight(1.4).enabled(!this.busy)
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body })
          .onClick(() => {
            const next = this.nextReview()
            if (next >= 0) this.openReview(next)
            else if (this.completed || this.queued() === 0) this.onClose()
            else this.onPublish()
          })
      }.width('100%').constraintSize({ maxWidth: 330 })
    }.width('100%').alignItems(HorizontalAlign.End).padding({ left: this.ui.gutter,
      right: this.ui.gutter, top: 8, bottom: 12 })
  }

  @Builder
  private Content() {
    Column() {
      Row({ space: 6 }) {
        Text(this.completed ? this.t('导入结果', 'Import results') : this.t('批量导入检查', 'Review import'))
          .layoutWeight(1).fontSize(this.ui.heading).fontColor(this.ink).fontWeight(FontWeight.Bold)
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph($r('sys.symbol.xmark')).fontSize(16).fontColor([this.muted])
        }.width(this.ui.control).height(this.ui.control).backgroundColor(Color.Transparent)
        .accessibilityText($r('app.string.btn_close')).enabled(!this.publishing).onClick(() => this.onClose())
      }.width('100%').padding({ left: this.ui.gutter, right: 8 }).height(this.ui.toolbar)
      Divider().color(this.edge)
      Row() {
        if (this.wide()) {
          Scroll() {
            Column() {
              if (this.expanded > 0) {
                this.Details()
              } else {
                this.Summary()
              }
            }.padding(this.ui.gutter).width('100%')
          }.align(Alignment.Top).width('42%').height('100%').backgroundColor(this.soft)
        }
        Scroll(this.scroller) {
          Column({ space: 8 }) {
            if (!this.wide() && !(this.reviewingOne && this.expanded)) {
              this.Summary()
            }
            if (this.wide() && this.expanded > 0) {
              this.Target()
              Button(this.t('返回导入概览', 'Back to overview')).fontSize(this.ui.secondary)
                .fontColor(this.blue).backgroundColor(this.soft).height(this.ui.control)
                .onClick(() => { this.expanded = 0 })
              this.Comparison(this.records[this.expanded - 1])
            } else {
              this.Details()
            }
          }.width('100%').padding({ left: this.ui.gutter, right: this.ui.gutter,
            top: 12, bottom: this.ui.gutter })
        }.align(Alignment.Top).layoutWeight(1).height('100%')
      }.layoutWeight(1).width('100%')
      Divider().color(this.edge)
      this.Controls()
    }.width('100%').height(Math.max(this.heightVp, this.wide() ? 310 : 395))
  }

  build() {
    Scroll() {
      this.Content()
    }.align(Alignment.Top).width('100%').height('100%')
    .onAreaChange((_old: Area, area: Area) => {
      if (typeof area.width === 'number' && area.width > 0) this.widthVp = Math.floor(area.width)
      if (typeof area.height === 'number' && area.height > 0) this.heightVp = Math.floor(area.height)
    })
  }
}
