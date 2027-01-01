import { LayoutMetrics } from '../utils/LayoutMetrics'
import { LibraryTransferTask, TransferSnapshot } from '../services/LibraryTransferTask'
import { I18nUtil } from '../utils/I18nUtil'

@Component
export struct TransferTaskOverlay {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('transferTaskBack') @Watch('collapse') backRequest: number = 0
  @Prop windowWidth: number = 0
  @Prop settingsOpen: boolean = false
  onMinimize: () => void = () => {}
  @StorageProp('transferSnapshot') task: TransferSnapshot = new TransferSnapshot()
  @StorageLink('transferTaskVisible') visible: boolean = false
  @StorageLink('transferTaskOpen') @Watch('trackClock') opened: boolean = false
  @StorageProp('transferBusy') @Watch('trackClock') busy: boolean = false
  @StorageProp('themeFontPrimary') primary: string = ''
  @StorageProp('themeFontSecondary') secondary: string = ''
  @StorageProp('themeFontWarning') warning: string = ''
  @StorageProp('themeFontError') error: string = ''
  @StorageProp('themeFontSuccess') success: string = ''
  @StorageProp('themeComponentBackground') backgroundTint: string = ''
  @StorageProp('themeInputBackground') soft: string = ''
  @StorageProp('themeDividerColor') divider: string = ''
  @StorageProp('themeBrandPrimary') accent: string = ''
  @StorageProp('themeBrandFill') fill: string = ''
  @StorageProp('themeFontOnBrand') onBrand: string = ''
  @StorageProp('themeShadowColor') shadowTint: string = ''
  @StorageProp('themeRowSelected') selected: string = ''
  @State details: boolean = false
  @State now: number = Date.now()
  private clock: number = -1

  aboutToAppear(): void {
    this.trackClock()
  }

  aboutToDisappear(): void {
    this.stopClock()
  }

  private stopClock(): void {
    if (this.clock !== -1) clearInterval(this.clock)
    this.clock = -1
  }

  private trackClock(): void {
    this.stopClock()
    if (this.opened && this.busy) {
      this.now = Date.now()
      this.details = false
      this.clock = setInterval(() => { this.now = Date.now() }, 1000)
    }
  }

  private titleText(): Resource {
    if (this.task.ended === 0) {
      if (this.task.rollingBack) return $r('app.string.transfer_ui_rollback')
      return this.task.kind === 'export' ? $r('app.string.transfer_ui_saving') : $r('app.string.transfer_ui_loading')
    }
    if (!this.task.success) return $r('app.string.transfer_ui_fail')
    if (this.task.failed > 0) return $r('app.string.transfer_ui_warn')
    return this.task.kind === 'export' ? $r('app.string.transfer_ui_exported') : $r('app.string.transfer_ui_imported')
  }

  private accentColor(): string {
    if (this.task.rollingBack) return this.warning
    if (!this.task.ended) return this.accent
    if (!this.task.success) return this.error
    return this.task.failed > 0 ? this.warning : this.success
  }

  private stages(): Resource[] {
    return LibraryTransferTask.stages(this.task.kind)
  }

  private counts(): string {
    return LibraryTransferTask.counts(this.task, this.getUIContext().getHostContext() as Context)
  }

  private stepText(): string {
    return I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.transfer_ui_steps').id,
      String(this.task.step + 1), String(this.stages().length))
  }

  private kindLabel(): Resource {
    if (this.task.kind === 'zotero') return $r('app.string.transfer_ui_zotero')
    if (this.task.kind === 'endnote') return $r('app.string.transfer_ui_endnote')
    return $r('app.string.transfer_ui_backup')
  }

  private collapse(): void {
    this.opened = false
    if (this.task.ended > 0) {
      this.visible = false
    } else {
      this.onMinimize()
    }
  }

  // Leave space for the fixed actions even when a resized window is shorter
  // than the phase list or when the result contains a very long document URI.
  private preferredHeight(): number {
    const timeline: boolean = !this.task.ended || this.details
    const rows: number = this.task.kind === 'export' ? 5 : 4
    const body: number = this.task.ended ? 270 : 260
    return body + this.ui.toolbar + this.ui.control + 32 +
      (timeline ? rows * this.ui.control : 0) + (this.windowWidth < 600 ? 14 : 0)
  }

  @Builder
  Meter() {
    if (LibraryTransferTask.percent(this.task) >= 0) {
      Progress({ value: LibraryTransferTask.percent(this.task), total: 100, type: ProgressType.Linear })
        .style({ strokeWidth: 7 }).width('100%').color(this.accentColor()).backgroundColor(this.soft)
    }
  }

  @Builder
  Percent() {
    if (LibraryTransferTask.percent(this.task) >= 0) {
      Text(String(LibraryTransferTask.percent(this.task)) + '%')
        .fontSize(this.opened ? this.ui.heading + 5 : this.ui.title).fontWeight(FontWeight.Bold).fontColor(this.accentColor())
    } else if (!this.task.ended) {
      LoadingProgress().width(24).height(24).color(this.accent)
    }
  }

  @Builder
  TaskTray() {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        Text(!this.task.ended && (this.task.directory || this.counts()) ? LibraryTransferTask.stage(this.task) : this.titleText())
          .fontSize(this.ui.body).fontWeight(FontWeight.Medium).fontColor(this.accentColor())
          .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        this.Percent()
        Text('›').fontSize(21).fontColor(this.secondary)
      }.width('100%')
      if (!this.task.ended) {
        Text(this.task.directory && this.task.current ? this.counts() + ' · ' + this.task.current :
          this.counts() || this.stages()[this.task.step]).fontSize(this.ui.caption)
          .fontColor(this.secondary).width('100%').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        this.Meter()
      }
    }
    .backgroundColor(this.backgroundTint).padding(12).borderRadius(14)
    .width('100%').shadow({ radius: 14, color: this.shadowTint, offsetY: 3 })
    .onClick(() => {
      this.details = false
      this.opened = true
    })
  }

  private stepDone(index: number): boolean {
    return index < this.task.step || (this.task.ended > 0 && this.task.success)
  }

  private stepStatus(index: number): ResourceStr {
    if (this.task.rollingBack && index === this.task.step) return $r('app.string.transfer_ui_failure')
    if (this.details && this.task.stepTimes[index]) {
      const end: number = this.task.stepTimes[index + 1] ?? (this.task.ended || this.now)
      return LibraryTransferTask.elapsed(end - this.task.stepTimes[index])
    }
    if (this.stepDone(index)) return $r('app.string.transfer_ui_complete')
    if (index > this.task.step) {
      return this.task.ended ? $r('app.string.transfer_ui_skipped') : $r('app.string.transfer_ui_waiting')
    }
    if (this.task.ended) return $r('app.string.transfer_ui_failure')
    return $r('app.string.transfer_ui_working')
  }

  @Builder
  Step(index: number) {
    Row({ space: 12 }) {
      Text(this.stepDone(index) ? '✓' : String(index + 1)).fontSize(this.ui.caption).fontWeight(FontWeight.Medium)
        .fontColor(index > this.task.step ? this.secondary : this.onBrand)
        .backgroundColor(this.stepDone(index) ? this.success : index === this.task.step ? this.fill : this.soft)
        .width(22).height(22).borderRadius(11).textAlign(TextAlign.Center)
      Text(this.stages()[index]).fontSize(this.ui.body).layoutWeight(1)
        .fontWeight(index === this.task.step ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(this.stepDone(index) ? this.primary : index === this.task.step ? this.accentColor() : this.secondary)
      Text(this.stepStatus(index)).fontSize(this.ui.caption).constraintSize({ maxWidth: '36%' })
        .fontColor(this.stepDone(index) ? this.success : index === this.task.step ? this.accentColor() : this.secondary)
    }
    .width('100%').constraintSize({ minHeight: this.ui.control })
  }

  // ArkUI passes ordinary builder arguments by value. Read the snapshot and
  // clock inside Text so its update callback observes subsequent changes.
  @Builder
  Stat(label: Resource, value: () => string) {
    Column({ space: 4 }) {
      Text(label).fontSize(this.ui.caption).fontColor(this.secondary).textAlign(TextAlign.Center)
      Text(value()).fontSize(this.ui.body).fontWeight(FontWeight.Medium).fontColor(this.primary)
        .textAlign(TextAlign.Center).wordBreak(WordBreak.BREAK_ALL)
    }
    .layoutWeight(1)
  }

  @Builder
  BodyContent() {
    Column({ space: 12 }) {
      Row({ space: 12 }) {
        SymbolGlyph(this.task.kind === 'export' ? $r('sys.symbol.share') : $r('sys.symbol.square_and_arrow_down'))
          .fontSize(23).fontColor([this.accent]).padding(10).backgroundColor(this.selected).borderRadius(12)
        Column({ space: 3 }) {
          Text(this.task.file).fontWeight(FontWeight.Medium).fontColor(this.primary).fontSize(this.ui.title)
            .maxLines(this.details ? 5 : 1).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.kindLabel()).fontSize(this.ui.caption).fontColor(this.secondary)
        }
        .layoutWeight(1).alignItems(HorizontalAlign.Start)
        this.Percent()
      }.width('100%')
      this.Meter()
      if (!this.task.ended) {
        Row({ space: 6 }) {
          Text(LibraryTransferTask.stage(this.task))
            .layoutWeight(1).fontSize(this.ui.secondary).fontColor(this.accent)
          Text(this.stepText()).fontSize(this.ui.caption).fontColor(this.secondary).constraintSize({ maxWidth: '48%' })
        }.width('100%')
        if (this.task.bytes > 0 || this.task.size > 0 || (this.task.directory && this.counts())) {
          Text(this.counts())
            .fontSize(this.ui.secondary).fontColor(this.secondary).width('100%')
        }
      } else {
        Text(this.task.result || $r('app.string.transfer_ui_unknown'))
          .fontSize(this.ui.body).fontColor(this.accentColor()).width('100%')
          .wordBreak(WordBreak.BREAK_ALL).copyOption(CopyOptions.LocalDevice)
      }
      Row({ space: 6 }) {
        if (!this.task.rollingBack) {
          if (this.task.ended && this.task.kind !== 'export') {
            this.Stat($r('app.string.transfer_ui_added'), (): string => String(this.task.items))
          } else {
            this.Stat($r('app.string.transfer_ui_items'), (): string => !this.task.ended && this.task.total > 0 ?
              String(this.task.items) + ' / ' + String(this.task.total) : String(this.task.items))
          }
          this.Stat($r('app.string.transfer_ui_files'), (): string => String(this.task.files))
        }
        this.Stat($r('app.string.transfer_ui_elapsed'), (): string =>
          LibraryTransferTask.elapsed((this.task.ended || this.now) - this.task.started))
      }
      .width('100%').backgroundColor(this.soft).padding(12).borderRadius(12)
      if (this.task.ended && (this.task.kind !== 'export' || this.task.failed > 0)) {
        Row({ space: 6 }) {
          if (this.task.kind !== 'export') {
            this.Stat($r('app.string.transfer_ui_merged'), (): string => String(this.task.merged))
            this.Stat($r('app.string.transfer_ui_missing'), (): string => String(this.task.missing))
          }
          this.Stat($r('app.string.transfer_ui_errors'), (): string => String(this.task.failed))
        }.width('100%')
      }
      if (this.task.current.length > 0) {
        Text(this.task.current).fontSize(this.ui.secondary).fontColor(this.secondary).width('100%')
          .maxLines(this.details ? 4 : 1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      if (!this.task.ended || this.details) {
        Divider().color(this.divider)
        Column() {
          this.Step(0)
          this.Step(1)
          this.Step(2)
          this.Step(3)
          if (this.task.kind === 'export') {
            this.Step(4)
          }
        }.width('100%')
      }
    }
    .width('100%').padding({ top: 16, bottom: 16 })
  }

  @Builder
  TaskDialog() {
    Column() {
      if (this.windowWidth < 600) {
        Row().width(40).height(4).borderRadius(2).backgroundColor(this.divider).margin({ top: 10 })
      }
      Row() {
        Text(this.titleText()).fontSize(this.ui.heading).fontWeight(FontWeight.Medium).fontColor(this.primary)
          .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Button(this.task.ended ? '✕' : '−')
          .width(this.ui.control).height(this.ui.control).fontColor(this.secondary).fontSize(20).backgroundColor(Color.Transparent)
          .accessibilityText(this.task.ended ? $r('app.string.transfer_ui_done') : $r('app.string.transfer_ui_collapse'))
          .onClick(() => { this.collapse() })
      }.width('100%').constraintSize({ minHeight: this.ui.toolbar + 6 })
      Divider().color(this.divider)
      Scroll() {
        this.BodyContent()
      }.width('100%').scrollBar(BarState.Auto).layoutWeight(1)
      Divider().color(this.divider)
      Row() {
        Button(this.details ? $r('app.string.transfer_ui_back') : $r('app.string.transfer_ui_details'))
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body })
          .fontSize(this.ui.body).height(this.ui.control).fontColor(this.accent).backgroundColor(Color.Transparent)
          .constraintSize({ maxWidth: '48%' })
          .onClick(() => { this.details = !this.details })
        Blank()
        Button(this.task.ended ? $r('app.string.transfer_ui_done') : $r('app.string.transfer_ui_collapse'))
          .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.title })
          .fontSize(this.ui.title).height(this.ui.control).fontColor(this.onBrand).backgroundColor(this.fill)
          .constraintSize({ minWidth: '38%', maxWidth: '48%' }).borderRadius(10)
          .onClick(() => { this.collapse() })
      }.width('100%').padding({ top: 10, bottom: 12 })
    }
    .width(this.windowWidth < 600 ? '100%' : '90%')
    .height(this.preferredHeight())
    .constraintSize({ maxWidth: this.windowWidth < 600 ? '100%' : 516, maxHeight: '94%' })
    .padding({ left: this.windowWidth < 600 ? this.ui.gutter : this.ui.gutter + 4, right: this.windowWidth < 600 ? this.ui.gutter : this.ui.gutter + 4 })
    .backgroundColor(this.backgroundTint).borderRadius({ topLeft: 20, topRight: 20,
      bottomLeft: this.windowWidth < 600 ? 0 : 20, bottomRight: this.windowWidth < 600 ? 0 : 20 })
    .shadow({ radius: 20, color: this.shadowTint, offsetY: 4 })
    .onClick(() => {})
  }

  build() {
    Stack({ alignContent: this.windowWidth < 600 ? Alignment.Bottom : Alignment.Center }) {
      if (this.visible && this.opened) {
        Column().width('100%').height('100%').backgroundColor($r('app.color.hover_overlay'))
          .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
            [SafeAreaEdge.TOP, SafeAreaEdge.START, SafeAreaEdge.END])
          .onClick(() => { this.collapse() })
        this.TaskDialog()
      } else if (this.visible && !this.settingsOpen) {
        this.TaskTray()
      }
    }
    .width(!this.visible || (!this.opened && this.settingsOpen) ? 0 :
      this.opened ? '100%' : Math.min(344, Math.max(0, this.windowWidth - 24)))
    .height(!this.visible || (!this.opened && this.settingsOpen) ? 0 : this.opened ? '100%' : 'auto')
    .position({ x: this.opened ? 0 : 'calc(100% - 12vp)', y: this.opened ? 0 : 'calc(100% - 12vp)' })
    .translate({ x: this.opened ? 0 : '-100%', y: this.opened ? 0 : '-100%' })
    .zIndex(this.opened ? 220 : 80)
  }
}
