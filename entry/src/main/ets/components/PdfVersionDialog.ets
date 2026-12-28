import { PdfVersionPreview, PdfVersionService } from '../services/PdfVersionService'
import { LayoutMetrics, FoldInsets } from '../utils/LayoutMetrics'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { Attachment } from '../model/Attachment'
import { DBHelper } from '../model/DBHelper'
import { readerDraftCount } from './PdfReaderView'

@CustomDialog
export struct PdfVersionDialog {
  controller: CustomDialogController
  preview: PdfVersionPreview = new PdfVersionPreview()
  onChoose: (option: number) => void = () => {}
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('themeComponentBackground') paper: string = ''
  @StorageProp('themeInputBackground') field: string = ''
  @StorageProp('themeRowSelected') selected: string = ''
  @StorageProp('themeDividerColor') edge: string = ''
  @StorageProp('themeBrandPrimary') brand: string = ''
  @StorageProp('themeFontOnBrand') onBrand: string = ''
  @StorageProp('themeFontPrimary') ink: string = ''
  @StorageProp('themeFontSecondary') muted: string = ''
  @StorageProp('themeFontAccent') accent: string = ''
  @StorageProp('themeFontError') danger: string = ''
  @State widthVp: number = 0
  @State option: number = 0
  @State scanning: boolean = false
  @State matched: number = -1
  @State failed: boolean = false
  @State unmatched: boolean = false
  @State previousStats: string = ''
  @State incomingStats: string = ''
  private closed: boolean = false
  private zh: boolean = PreferencesUtil.isAppLanguageZh()

  private t(zh: string, en: string): string {
    return this.zh ? zh : en
  }

  private wide(): boolean {
    return this.widthVp >= (this.fold.expanded ? 600 : 670)
  }

  aboutToAppear(): void {
    if (!this.preview.restoring) return
    this.loadStats(this.preview.previous, true)
    this.loadStats(this.preview.incoming, false)
  }

  private async loadStats(file: Attachment, current: boolean): Promise<void> {
    if (!file.id || file.itemId !== this.preview.previous.itemId) return
    let count = '—'
    try {
      const rows = await DBHelper.articleChatPage(file.itemId, 0, 'pdf:' + file.id)
      count = rows.length > 50 ? '50+' : rows.length.toString()
    } catch (_) {
      // A failed lookup must never be presented as zero conversations.
    }
    if (this.closed) return
    const info = readerDraftCount(file.itemId, file.id) + this.t(' 份草稿 · ', ' drafts · ') +
      count + this.t(' 个 AI 会话', ' AI chats')
    if (current) this.previousStats = info
    else this.incomingStats = info
  }

  aboutToDisappear(): void {
    this.preview.cancelled = true
    if (!this.closed) this.onChoose(-1)
    this.closed = true
  }

  private finish(option: number): void {
    if (this.closed) return
    this.closed = true
    this.controller.close()
    this.onChoose(option)
  }

  private async next(): Promise<void> {
    if (this.closed || this.scanning) return
    if (this.option !== 1 || this.matched > 0) {
      this.finish(this.option)
      return
    }
    this.scanning = true
    this.failed = false
    try {
      await PdfVersionService.match(this.preview)
      if (!this.closed) this.matched = this.preview.moved.length
    } catch (_error) {
      if (!this.closed) this.failed = true
    } finally {
      if (!this.closed) this.scanning = false
    }
  }

  private description(file: Attachment, pages: number): string {
    return (pages > 0 ? pages.toString() + this.t(' 页 · ', ' pages · ') : '') +
      (file.fileSize / 1048576).toFixed(2) + ' MB'
  }

  @Builder
  private fileRow(file: Attachment, current: boolean) {
    Row({ space: 8 }) {
      SymbolGlyph($r('sys.symbol.doc_text')).fontSize(21).fontColor([this.danger])
      Column({ space: 4 }) {
        Text(file.fileName).fontSize(this.ui.body).fontColor(this.ink).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.description(file, current ? this.preview.oldPages : this.preview.pages))
          .fontSize(this.ui.caption).fontColor(this.muted)
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      Text(current ? this.t('当前', 'Current') : this.t('新版本', 'New'))
        .fontSize(this.ui.caption).fontColor(current ? this.muted : this.accent)
    }.width('100%').padding(12)
  }

  @Builder
  private metric(value: string, name: string) {
    Column({ space: 2 }) {
      Text(value).fontSize(this.ui.heading).fontWeight(FontWeight.Bold).fontColor(this.ink)
      Text(name).fontSize(this.ui.caption).fontColor(this.muted)
    }.layoutWeight(1)
  }

  @Builder
  private versionCard(current: boolean) {
    Column({ space: 6 }) {
      Row({ space: 7 }) {
        SymbolGlyph(current || !this.preview.cloud ? $r('sys.symbol.doc_text') : $r('sys.symbol.icloud'))
          .fontSize(18).fontColor([this.accent])
        Text(current ? this.t('本机 · 当前', 'Local · active') : this.preview.cloud ?
          this.t('云端', 'Cloud') : this.t('历史版本', 'Previous'))
          .fontColor(this.accent).fontSize(this.ui.secondary).fontWeight(FontWeight.Medium).layoutWeight(1)
      }.width('100%')
      Text((current ? this.preview.previous : this.preview.incoming).fileName)
        .width('100%').fontSize(this.ui.caption).fontColor(this.muted).maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis }).copyOption(CopyOptions.LocalDevice)
      Text(((current ? this.preview.invalid : this.preview.otherInvalid) ? '—' :
        String(current ? this.preview.marks : this.preview.otherMarks.length)) + this.t(' 条批注', ' marks'))
        .width('100%').fontSize(this.ui.title).fontWeight(FontWeight.Bold).fontColor(this.ink)
      Text(current ? this.previousStats : this.incomingStats)
        .width('100%').fontSize(this.ui.secondary).fontColor(this.muted)
      Text(this.t('第 ', 'Page ') + ((current ? this.preview.currentPage : this.preview.otherPage) || '—') + ' / ' +
        ((current ? this.preview.oldPages : this.preview.pages) || '—') + this.t(' 页', ''))
        .width('100%').fontSize(this.ui.caption).fontColor(this.muted)
      Progress({ value: current ? this.preview.currentPage : this.preview.otherPage,
        total: Math.max(1, current ? this.preview.oldPages : this.preview.pages), type: ProgressType.Linear })
        .color(this.brand).backgroundColor(this.edge).width('100%')
    }.padding(12).backgroundColor(this.field).borderRadius(12).width('100%')
  }

  @Builder
  private syncComparison() {
    Text(this.preview.title).width('100%').fontColor(this.ink).fontSize(this.ui.title).fontWeight(FontWeight.Medium)
      .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
    if (this.wide()) {
      this.versionCard(true)
      this.versionCard(false)
    } else {
      Row({ space: 9 }) {
        Column() { this.versionCard(true) }.layoutWeight(1)
        Column() { this.versionCard(false) }.layoutWeight(1)
      }.width('100%')
    }
    Text(this.t('两个 PDF 内容不同，已暂停合并批注和阅读进度。', 'These PDFs differ. Annotations and progress are kept separately.'))
      .fontSize(this.ui.secondary).fontColor(this.muted).padding(10).backgroundColor(this.field).borderRadius(10).width('100%')
  }

  @Builder
  private comparison() {
    if (this.wide()) {
      Text(this.preview.title).fontColor(this.ink).fontWeight(FontWeight.Medium).fontSize(this.ui.title)
        .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
    }
    Column() {
      this.fileRow(this.preview.previous, true)
      Divider().color(this.edge)
      this.fileRow(this.preview.incoming, false)
    }.width('100%').borderRadius(12).backgroundColor(this.field)
    Row() {
      this.metric(this.preview.invalid ? '—' : this.preview.highlights.toString(), this.t('高亮', 'Highlights'))
      this.metric(this.preview.invalid ? '—' : (this.preview.marks - this.preview.highlights).toString(),
        this.t('其他批注', 'Other marks'))
      this.metric(this.preview.progress.toString() + '%', this.t('阅读进度', 'Progress'))
    }.width('100%').border({ color: this.edge, width: 1, radius: 12 }).padding(10)
    if (this.preview.oldPages && this.preview.pages && this.preview.oldPages !== this.preview.pages) {
      Text(this.t('页数有变化，旧版的页码和标注位置可能不再适用。', 'Page numbers have changed. The old marks may no longer align.'))
        .fontSize(this.ui.caption).fontColor(this.muted).width('100%')
    }
  }

  @Builder
  private choice(index: number, title: string, subtitle: string) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 10 }) {
        Row().width(18).height(18).backgroundColor(this.paper).borderRadius(9)
          .border({ width: this.option === index ? 5 : 1, color: this.option === index ? this.brand : this.muted })
        Column({ space: 4 }) {
          Text(title).fontSize(this.ui.body).fontWeight(FontWeight.Medium)
            .fontColor(this.option === index ? this.accent : this.ink)
          Text(subtitle).fontSize(this.ui.caption).fontColor(this.muted)
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }.padding(12).width('100%')
    }.width('100%').height('auto').padding(0).borderRadius(12)
    .border({ color: this.option === index ? this.brand : this.edge, width: 1 })
    .backgroundColor(this.option === index ? this.selected : this.paper)
    .enabled(!this.scanning && (index !== 1 || (this.preview.pages > 0 && this.preview.marks > 0)))
    .accessibilitySelected(this.option === index)
    .onClick(() => { this.option = index })
  }

  @Builder
  private options() {
    if (this.preview.restoring) {
      Text(this.t('想用哪个版本阅读？', 'Which version would you like to read?')).fontSize(this.ui.body)
        .fontColor(this.ink).fontWeight(FontWeight.Medium).width('100%')
      this.choice(0, this.t('保留两版，继续读本机版', 'Keep both and use local'),
        this.t('分别保存批注和进度。', 'Keep separate annotations and reading positions.'))
      this.choice(2, this.preview.cloud ? this.t('切换到云端版', 'Switch to cloud PDF') :
        this.t('恢复历史版本', 'Restore previous PDF'),
        this.t('恢复该版本的批注和进度，当前版本保留在历史中。', 'Restore its marks and progress. Keep this version in history.'))
      this.choice(1, this.t('迁移批注后切换', 'Copy marks and switch'),
        this.t('按原文定位，保留目标版本已有的批注。', 'Match by text and preserve existing marks.'))
    } else {
      Text(this.t('如何处理原有批注？', 'Existing annotations')).fontSize(this.ui.body).fontColor(this.ink)
        .fontWeight(FontWeight.Medium).width('100%')
      this.choice(0, this.t('保留两个版本', 'Keep both versions'),
        this.t('新版设为主附件，原文件及批注保留在附件中。', 'Use the new PDF as primary and keep the old one with its notes.'))
      this.choice(1, this.t('匹配原文并迁移批注', 'Match quoted passages'),
        this.t('仅复制唯一匹配的原文标注，其他批注保留在旧版。', 'Copy only marks with unique text matches. Keep all originals.'))
      this.choice(2, this.t('从新版本开始阅读', 'Start fresh'),
        this.t('不带入进度和批注，旧版归入历史版本。', 'Archive the old PDF, annotations and progress in version history.'))
    }
    if (this.option === 1 && this.matched >= 0) {
      Text(this.zh ? '可迁移 ' + this.matched.toString() + ' 条，另有 ' +
        (this.preview.marks - this.matched).toString() + ' 条不重复迁移或需保留在旧版。' :
        this.matched.toString() + ' of ' + this.preview.marks.toString() + ' marks can be copied.')
        .fontSize(this.ui.body).fontColor(this.accent).width('100%')
    }
    if (this.option === 1 && this.matched >= 0) {
      Row({ space: 8 }) {
        Button(this.t('可迁移', 'Matched')).layoutWeight(1).height(this.ui.control).fontSize(this.ui.secondary)
          .backgroundColor(!this.unmatched ? this.selected : this.field).fontColor(!this.unmatched ? this.accent : this.muted)
          .onClick(() => { this.unmatched = false })
        Button(this.t('未迁移', 'Not copied')).layoutWeight(1).height(this.ui.control).fontSize(this.ui.secondary)
          .backgroundColor(this.unmatched ? this.selected : this.field).fontColor(this.unmatched ? this.accent : this.muted)
          .onClick(() => { this.unmatched = true })
      }.width('100%')
      ForEach(this.matchRows(), (label: string) => {
        Text(label).fontSize(this.ui.secondary).fontColor(this.ink).width('100%').maxLines(4)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }, (label: string, index: number) => index + label)
    }
    if (this.failed || this.preview.invalid || this.preview.otherInvalid) {
      Text(this.t('无法安全匹配，请选择保留旧版。', 'Unable to match safely. Keep the old version.'))
        .fontColor(this.danger).fontSize(this.ui.caption).width('100%')
    } else if (!this.preview.pages && this.preview.marks > 0) {
      Text(this.t('无法提取新文件的页码，已停用迁移。', 'No page information. Migration unavailable.'))
        .fontColor(this.muted).fontSize(this.ui.caption).width('100%')
    }
    Text(this.t('新文件将重新提取全文。旧版批注保留在本机。', 'The text will be extracted again. Previous marks remain on this device.'))
      .fontColor(this.muted).fontSize(this.ui.caption).width('100%')
  }

  private matchRows(): string[] {
    const pages = new Map<string, number>()
    for (const moved of this.preview.moved) pages.set(String(moved['id']), Number(moved['page']))
    const rows: string[] = []
    for (const item of this.preview.rows) {
      const page = pages.get(String(item['id']))
      if (this.unmatched === (page !== undefined)) continue
      const source = String(item['page'] ?? '—')
      const quote = String(item['quote'] || item['text'] || item['type'] || '')
      const key = this.preview.skipped?.get(String(item['id']).trim())
      const why = key === 'existing' ? this.t('目标版已有同编号批注', 'ID already present') :
        key === 'repeated' ? this.t('原文有多处匹配', 'Multiple matches') :
        key === 'missing' ? this.t('未找到完全匹配的原文', 'No exact match') :
        key === 'quote' ? this.t('缺少可检索的原文', 'No searchable quote') :
        key === 'position' ? this.t('无法确定新版位置', 'Position unavailable') : ''
      rows.push(this.t('页 ', 'p. ') + source + (page ? ' → ' + page : '') +
        (why ? ' · ' + why : '') + '   ' + quote.slice(0, 128))
    }
    return rows
  }

  @Builder
  private actions() {
    Row({ space: 10 }) {
      Button($r('app.string.btn_cancel')).fontSize(this.ui.body).fontColor(this.ink).backgroundColor(this.field)
        .height(this.ui.control).layoutWeight(1).onClick(() => this.finish(-1))
      Button(this.scanning ? this.t('匹配中…', 'Matching…') : this.option === 1 && this.matched < 0 ?
        this.t('预览迁移', 'Preview') : this.preview.restoring ? (this.option === 0 ?
          this.t('保留两版', 'Keep both') : this.option === 1 ? this.t('迁移并切换', 'Copy and switch') :
          this.t('确认切换', 'Switch')) : this.t('确认替换', 'Replace PDF'))
        .fontSize(this.ui.body).fontColor(this.onBrand).backgroundColor(this.brand)
        .height(this.ui.control).layoutWeight(1.5).enabled(!this.scanning && !(this.option === 1 && this.matched === 0) &&
          (!this.preview.otherInvalid || this.option === 0))
        .onClick(() => { this.next() })
    }.width('100%').padding({ left: 15, right: 15, top: 10, bottom: 10 })
  }

  build() {
    Stack({ alignContent: this.ui.compactWindow ? Alignment.Bottom : Alignment.Center }) {
      Column() {
        Row() {
          Text(this.preview.restoring ? this.preview.cloud ? this.t('PDF 版本不一致', 'Different PDF versions') :
            this.t('对比历史版本', 'Compare PDF versions') : this.t('替换 PDF 附件', 'Replace PDF')).fontSize(this.ui.heading)
            .fontWeight(FontWeight.Bold).fontColor(this.ink).layoutWeight(1)
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.xmark')).fontSize(16).fontColor([this.muted])
          }.backgroundColor(Color.Transparent).width(this.ui.control).height(this.ui.control)
          .accessibilityText($r('app.string.btn_close')).onClick(() => this.finish(-1))
        }.width('100%').padding({ left: 18, right: 6, top: 5, bottom: 5 })
        Divider().color(this.edge)
        Row() {
          if (this.wide()) {
            Scroll() {
              Column({ space: 13 }) {
                if (this.preview.restoring) { this.syncComparison() } else { this.comparison() }
              }.width('100%').padding(18)
            }.width(this.fold.expanded ? '50%' : '42%').height('100%').align(Alignment.Top)
          }
          Column() {
            Scroll() {
              Column({ space: 11 }) {
                if (!this.wide()) {
                  if (this.preview.restoring) { this.syncComparison() } else { this.comparison() }
                }
                this.options()
              }.width('100%').padding(16)
            }.width('100%').layoutWeight(1).align(Alignment.Top)
            Divider().color(this.edge)
            this.actions()
          }.layoutWeight(1).height('100%')
        }.layoutWeight(1).width('100%')
      }.width(this.ui.compactWindow ? '100%' : '94%').height('94%')
      .constraintSize({ maxWidth: 816, maxHeight: this.wide() ? 526 : 716 })
      .backgroundColor(this.paper).borderRadius(20)
      .onAreaChange((_old: Area, area: Area) => {
        if (typeof area.width === 'number') this.widthVp = area.width
      })
    }.width('100%').height('100%')
    .padding({ left: this.fold.left, right: this.fold.right, top: this.fold.top, bottom: this.fold.bottom })
  }
}
