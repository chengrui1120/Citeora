import common from '@ohos.app.ability.common'
import { CloudFileIssue, CloudTaskSnapshot, CloudSyncService } from '../services/CloudSyncService'
import { CloudSyncFeedback } from '../model/CloudSyncFailure'
import { OrganizationConflict, OrganizationDecision } from '../model/CloudOrganization'
import { FoldInsets, LayoutMetrics } from '../utils/LayoutMetrics'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { I18nUtil } from '../utils/I18nUtil'

/** Only use measured work for a percentage. Phase changes can legitimately
 * reset the denominator. A deferred pull is never shown as completed. */
export class SyncProgress {
  // Older reports and explicit full checks still use the provider's plan.
  static incremental(task: CloudTaskSnapshot): boolean {
    return task.kind === 'auto' && (task.autoSteps?.length ?? 0) > 0
  }

  static plan(task: CloudTaskSnapshot): string[] {
    if (SyncProgress.incremental(task)) return task.autoSteps
    if (task.kind === 'confirmation') return ['prepare', 'verify']
    if (task.kind === 'restore') return ['prepare', 'pull', 'merge']
    const steps: string[] = ['prepare']
    const retry = task.kind === 'attachment'
    if (!retry) {
      steps.push('pull', 'merge')
      if (task.provider === 'huawei' || task.kind !== 'auto') steps.push('pdfSweep')
      steps.push('export', 'push')
    }
    if (!retry || task.retryUploads) {
      steps.push('pdfUpload')
      if (task.provider === 'huawei') steps.push('zipVerify')
    }
    if (!retry || task.retryDownloads) steps.push('pdfDownload')
    if (!retry) steps.push('verify')
    return steps
  }

  static phaseName(step: string, zh: boolean, incremental: boolean = false): string {
    if (incremental) {
      if (step === 'pdfUpload') return zh ? '核对附件变更' : 'Check attachment changes'
      if (step === 'pdfDownload') return zh ? '检查待下载的 PDF' : 'Check pending PDF downloads'
      if (step === 'pdfSweep') return zh ? '查找缺失的 PDF' : 'Find missing PDFs'
    }
    if (step === 'pull') return zh ? '获取云端变更' : 'Fetch cloud changes'
    if (step === 'merge') return zh ? '合并文库' : 'Merge library'
    if (step === 'pdfSweep') return zh ? '检查缺失的 PDF' : 'Check missing PDFs'
    if (step === 'export') return zh ? '整理文库' : 'Prepare library'
    if (step === 'push') return zh ? '提交文库' : 'Submit library'
    if (step === 'pdfUpload') return zh ? '检查并上传 PDF' : 'Check and upload PDFs'
    if (step === 'zipVerify') return zh ? '核验附件包' : 'Verify attachment packages'
    if (step === 'pdfDownload') return zh ? '检查并下载 PDF' : 'Check and download PDFs'
    if (step === 'verify') return zh ? '确认同步结果' : 'Confirm sync'
    return zh ? '准备同步' : 'Prepare sync'
  }

  static heading(task: CloudTaskSnapshot, zh: boolean): string {
    if (SyncProgress.incremental(task)) return SyncProgress.phaseName(task.step, zh, true)
    const steps = SyncProgress.plan(task)
    const index = steps.indexOf(task.step)
    const number = (index + 1) + '/' + steps.length
    const prefix = index < 0 ? '' : zh ? '第 ' + number + ' 步 · ' : 'Step ' + number + ' · '
    return prefix + SyncProgress.phaseName(task.step, zh)
  }

  static activity(task: CloudTaskSnapshot, zh: boolean): string {
    const part = task.substep
    if (part === 'rollback') return zh ? '正在撤销本次合并' : 'Rolling back this merge'
    if (part === 'dir.folders') return zh ? '同步分类目录' : 'Updating folders'
    if (part === 'dir.mirror') return zh ? '同步本地文件' : 'Updating local files'
    if (part === 'dir.trash') return zh ? '整理回收站' : 'Updating trash'
    if (part === 'dir.verify') return zh ? '核对文件路径' : 'Checking file paths'
    if (part === 'dir.cleanup') return zh ? '清理临时文件' : 'Cleaning up temporary files'
    if (part === 'dir.external') return zh ? '复核外部附件' : 'Checking external attachments'
    if (part === 'dir.finalize') return zh ? '完成附件迁移' : 'Finishing attachment transfer'
    if (part === 'dir.primary') return zh ? '核对主附件' : 'Checking primary attachments'
    if (part === 'dir.commit') return zh ? '保存合并结果' : 'Saving changes'
    if (part === 'catalog') return zh ? '读取分类、订阅和变更记录' : 'Reading collections, feeds and changes'
    if (part === 'records') return zh ? '整理文献信息、标签和笔记' : 'Collecting references, tags and notes'
    if (part === 'versions') return zh ? '核对 PDF 版本、批注和阅读进度' : 'Checking PDF versions, annotations and reading positions'
    if (part === 'feeds') return zh ? '整理订阅阅读状态' : 'Collecting feed read states'
    if (part === 'finalize') return zh ? '汇总文库并生成清单' : 'Creating the library manifest'
    if (part === 'compress') return zh ? '压缩文库包' : 'Compressing library'
    if (part === 'copy') return zh ? '写入本机待上传目录' : 'Writing the local upload copy'
    if (part === 'packageCheck') return zh ? '校验本机文库包' : 'Checking the local archive'
    if (part === 'pack') return zh ? '打包 PDF 附件' : 'Packing PDF attachments'
    if (part === 'submit') return zh ? '提交附件包' : 'Submitting attachment package'
    if (part === 'waitReceipts') return zh ? '等待华为云空间确认附件包' : 'Waiting for Huawei Cloud to confirm packages'
    if (part === 'waitRecheck') return zh ? '文件内容一致，等待云端再次确认版本' : 'Contents match. Waiting for the cloud to confirm again'
    if (part === 'recheck') return zh ? '复核版本标记变化的附件包' : 'Rechecking packages with new version tags'
    if (part === 'receipts') return zh ? '逐包核对版本和文件内容' : 'Checking package versions and contents'
    if (part === 'pending') return zh ? '记录未获确认的附件包' : 'Recording unconfirmed packages'
    if (SyncProgress.incremental(task)) {
      if (task.step === 'pdfUpload') return zh ? '检查有变更或待重试的附件' : 'Checking changed and pending attachments'
      if (task.step === 'pdfDownload') return zh ? '检查云端文件是否已就绪' : 'Checking availability in the cloud'
    }
    if (task.step === 'pdfUpload') return zh ? '检查 PDF 上传队列' : 'Checking the PDF upload queue'
    if (task.step === 'pdfDownload') return zh ? '检查 PDF 下载队列' : 'Checking the PDF download queue'
    return ''
  }

  static summary(task: CloudTaskSnapshot, zh: boolean): string {
    if (task.ended || !Number.isFinite(task.done) || task.done < 0 || task.substep === 'dir.commit') return ''
    const directory = task.substep?.startsWith('dir.')
    const feed = task.substep === 'feeds'
    const zip = task.step === 'zipVerify'
    if (task.substep === 'waitReceipts') {
      return zh ? task.queuedZips + ' 个附件包待云端确认' : task.queuedZips + ' packages awaiting confirmation'
    }
    if (task.substep === 'waitRecheck') {
      return zh ? task.total + ' 个附件包待复核' : task.total + ' packages awaiting recheck'
    }
    const unit = directory ? ' 项' : feed ? ' 个订阅' : zip ? ' 个附件包' : ' 篇'
    const action = task.substep === 'recheck' ? '已复核 ' : task.step === 'export' ? '已整理 ' :
      task.step === 'merge' || task.substep === 'pending' ? '已处理 ' : '已检查 '
    const done = zh ? action + task.done + unit : task.done + (directory ? ' items' : feed ? ' feeds' : zip ? ' packages' : ' references') + ' processed'
    if (!Number.isFinite(task.total) || task.total < 0 || task.total < task.done) {
      return task.done > 0 ? done : ''
    }
    if (task.total === 0) return zh ? '本步骤没有待处理项' : 'No items to process'
    const left = task.total - task.done
    return zh ? done + '，共 ' + task.total + unit + '，剩余 ' + left + unit :
      done + ' of ' + task.total + ' · ' + left + ' remaining'
  }

  // The exported catalog is a snapshot. Its size is not a count of changes.
  static changes(task: CloudTaskSnapshot, zh: boolean): string {
    const labels: string[] = []
    if (task.autoUploads > 0) labels.push(zh ? '已提交 ' + task.autoUploads + ' 个附件包' :
      'Submitted ' + task.autoUploads + (task.autoUploads === 1 ? ' package' : ' packages'))
    if (task.autoDownloads > 0) labels.push(zh ? '已接收 ' + task.autoDownloads + ' 份 PDF' :
      'Received ' + task.autoDownloads + (task.autoDownloads === 1 ? ' PDF' : ' PDFs'))
    if (task.autoDeletes > 0) labels.push(zh ? '本机删除记录 ' + task.autoDeletes + ' 条' :
      task.autoDeletes + (task.autoDeletes === 1 ? ' local deletion' : ' local deletions'))
    return labels.join(' · ')
  }

  static outstanding(task: CloudTaskSnapshot): boolean {
    return SyncProgress.incremental(task) && (task.canCheck || task.publication === 'prepared' ||
      task.publication === 'waiting' || task.publication === 'unconfirmed' || !!task.fileSyncFailure ||
      task.downloadRequests > 0 || task.queuedZips > task.uploadedZips || task.pdfChecked > task.pdfConfirmed ||
      !!task.partialQueues?.length || !!task.conflicts?.length || !!task.files?.length)
  }

  static complete(task: CloudTaskSnapshot): boolean {
    return task.success && !task.deferred && !SyncProgress.outstanding(task)
  }

  static records(task: CloudTaskSnapshot): number {
    if (SyncProgress.incremental(task)) return 0
    return task.items + task.collections + task.tags + task.marks
  }

  static confirmed(task: CloudTaskSnapshot): number {
    return (task.publication === 'confirmed' ? SyncProgress.records(task) : 0) + task.pdfConfirmed
  }

  static measured(task: CloudTaskSnapshot): number {
    return SyncProgress.records(task) + task.pdfChecked
  }

  static percent(task: CloudTaskSnapshot): number {
    if (task.ended > 0) return SyncProgress.complete(task) ? 100 : -1
    if (task.total <= 0 || task.done < 0 || task.done > task.total || !Number.isFinite(task.total) || !Number.isFinite(task.done)) return -1
    return Math.min(100, Math.floor(task.done * 100 / task.total))
  }

  static counts(task: CloudTaskSnapshot): string {
    return task.total > 0 && task.done >= 0 ? task.done.toString() + ' / ' + task.total.toString() : ''
  }

  // Retain only observed phases. A metadata-only pass can omit all PDF work.
  static observe(steps: string[], step: string): string[] {
    if (steps[steps.length - 1] === step) return steps
    return steps.filter((value: string) => value !== step).concat([step])
  }
}

@Component
export struct CloudSyncOverlay {
  @StorageProp('cloudTaskBack') @Watch('collapse') backRequest: number = 0
  @Prop windowWidth: number = 0
  @Prop windowHeight: number = 0
  @Prop settingsOpen: boolean = false
  onMinimize: () => void = () => {}
  onSettings: () => void = () => {}
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('cloudTaskSnapshot') @Watch('taskChanged') task: CloudTaskSnapshot = new CloudTaskSnapshot()
  @StorageLink('cloudTaskOpen') @Watch('openedChanged') opened: boolean = false
  @StorageProp('transferTaskVisible') transferVisible: boolean = false
  @StorageProp('transferTaskOpen') transferOpen: boolean = false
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
  @State private issueOffset: number = 0
  @State votes: number[] = []
  @State focused: number = 0
  @State private editingOrder: number = -1
  @State private draftOrder: string[] = []
  @State private dragOver: number = -1
  private orders: Map<string, string[]> = new Map<string, string[]>()
  private dragFrom: number = -1
  private reviewScroller: Scroller = new Scroller()
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @State tray: boolean = false
  @State steps: string[] = []
  private stepTimes: number[] = []
  private seen: number = 0
  private timer: number = -1

  aboutToAppear(): void {
    if (!this.task.started) this.opened = false
    if (this.task.started && (!this.task.ended || this.opened)) this.taskChanged()
  }

  aboutToDisappear(): void {
    this.stopTimer()
  }

  private stopTimer(): void {
    if (this.timer !== -1) clearTimeout(this.timer)
    this.timer = -1
  }

  private openedChanged(): void {
    this.details = false
    if (this.opened) {
      this.stopTimer()
      if (this.task.started && !this.steps.length) this.taskChanged()
    } else {
      this.tray = this.task.started > 0 && !this.task.ended
    }
  }

  private taskChanged(): void {
    if (!this.task.started) {
      this.stopTimer()
      this.tray = false
      this.opened = false
      return
    }
    if (this.seen !== this.task.started) {
      this.stopTimer()
      this.seen = this.task.started
      this.focused = 0
      this.issueOffset = 0
      this.votes = []
      this.editingOrder = -1
      this.draftOrder = []
      this.orders = new Map<string, string[]>()
      this.steps = []
      this.stepTimes = []
      this.details = false
      this.tray = true
      if (!this.task.ended) this.opened = this.task.kind !== 'auto'
    }
    if (this.steps[this.steps.length - 1] !== this.task.step) {
      const existing: number = this.steps.indexOf(this.task.step)
      if (existing >= 0) this.stepTimes.splice(existing, 1)
      // Reports reopened after a task finished record its start, not a time
      // for the last phase. Leave unknown phase timestamps blank.
      const late = SyncProgress.incremental(this.task) && this.task.step !== 'prepare'
      this.stepTimes.push(this.steps.length ? Date.now() : late ? 0 : this.task.started)
      this.steps = SyncProgress.observe(this.steps, this.task.step)
    }
    if (!this.opened && this.task.ended) {
      this.stopTimer()
      this.timer = setTimeout(() => {
        this.tray = false
        this.timer = -1
      }, SyncProgress.complete(this.task) ? 3500 : 9000)
    }
  }

  private collapse(): void {
    this.opened = false
    if (!this.task.ended) this.onMinimize()
  }

  private hiddenTray(): boolean {
    return !this.tray || this.settingsOpen || this.transferOpen ||
      (this.transferVisible && this.windowHeight < 280)
  }

  private titleText(): ResourceStr {
    if (!this.task.ended) return SyncProgress.heading(this.task, PreferencesUtil.isAppLanguageZh())
    if (this.task.conflicts.length) return this.textFor('同步待确认', 'Review changes')
    if (this.task.fileSyncFailure) {
      return CloudSyncFeedback.title(this.task.fileSyncFailure, PreferencesUtil.isAppLanguageZh())
    }
    if (this.task.publication === 'waiting') {
      if (SyncProgress.incremental(this.task) && !this.task.autoSteps.includes('push')) {
        return this.textFor('等待云端确认', 'Waiting for cloud confirmation')
      }
      return this.textFor('已提交，等待云端确认', 'Waiting for cloud confirmation')
    }
    if (this.task.publication === 'unconfirmed') return this.textFor('归档未获确认', 'Archive not confirmed')
    if (this.task.files.length) return this.textFor('附件尚未全部同步', 'Some files are pending')
    if (this.task.success && this.task.downloadRequests > 0) {
      if (SyncProgress.incremental(this.task) && this.task.publication !== 'confirmed') {
        return this.textFor('等待接收 PDF', 'Waiting for PDFs')
      }
      return this.textFor('文库已确认，附件待复核', 'Library confirmed, attachments pending')
    }
    if (this.task.kind === 'attachment' && this.task.success) return this.textFor('附件核验完成', 'Files verified')
    if (this.task.deferred) return $r('app.string.cloud_ui_deferred')
    if (this.task.success && SyncProgress.outstanding(this.task)) {
      if (this.task.queuedZips > this.task.uploadedZips) return this.textFor('附件包待确认', 'Packages awaiting confirmation')
      if (this.task.partialQueues.length) return this.textFor('部分变更待处理', 'Some changes are pending')
      return this.textFor('同步尚未完成', 'Sync pending')
    }
    return this.task.success ? $r('app.string.cloud_ui_complete') : $r('app.string.cloud_ui_failed')
  }

  private color(): string {
    if (!this.task.ended) return this.accent
    if (this.task.deferred || this.task.conflicts.length || this.task.publication === 'waiting') return this.warning
    if (this.task.success && SyncProgress.outstanding(this.task)) return this.warning
    return this.task.success ? this.success : this.error
  }

  private counts(): string {
    return I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.cloud_ui_counts').id,
      this.task.imported.toString(), this.task.merged.toString())
  }

  private stepStatus(step: string): string {
    const incremental = SyncProgress.incremental(this.task)
    // A minimized or reopened view can miss transitions. The task keeps the
    // actual phases, while the local timestamps only cover visible events.
    const observed = incremental ? this.task.autoSteps : this.steps
    if (this.task.ended && this.task.success && this.task.downloadRequests > 0) {
      if (step === 'pdfDownload') return 'waiting'
      if (step === 'verify' && this.task.publication === 'confirmed') return 'done'
    }
    if (this.task.step === step) {
      if (!this.task.ended) return 'current'
      if (this.task.conflicts.length || this.task.deferred) return 'waiting'
      if (incremental && step === 'verify') {
        if (this.task.publication === 'unconfirmed') return 'error'
        if (this.task.canCheck || this.task.publication === 'waiting') return 'waiting'
      }
      if (step === 'verify' && this.task.publication === 'confirmed' && this.task.files.length) return 'issue'
      if (!this.task.success) return 'error'
    }
    if (!observed.includes(step)) {
      const plan = SyncProgress.plan(this.task)
      if (plan.indexOf(step) < plan.indexOf(this.task.step) || (this.task.ended && this.task.success && !this.task.deferred)) return 'skip'
      return this.task.ended ? 'stopped' : 'next'
    }
    if (step === 'push' && this.task.publication === 'prepared') return this.task.ended ? 'stopped' : 'next'
    if (step === 'push' && this.task.publication === 'waiting') return 'waiting'
    if (step === 'push' && this.task.publication === 'unconfirmed') return 'error'
    if (this.task.partialQueues.includes(step)) return 'partial'
    if (this.task.files.some((file: CloudFileIssue): boolean => file.atStep === step)) return 'issue'
    if (incremental && this.task.queuedZips > this.task.uploadedZips &&
      (step === 'pdfUpload' || step === 'zipVerify')) return 'waiting'
    if (step === 'pdfUpload' && this.task.queuedZips &&
      (!observed.includes('zipVerify') || (this.task.step === 'zipVerify' && !this.task.ended))) return 'waiting'
    return 'done'
  }

  private stepColor(step: string): string {
    const status = this.stepStatus(step)
    if (status === 'current') return this.accent
    if (status === 'done') return this.success
    if (status === 'error') return this.error
    if (status === 'issue' || status === 'waiting' || status === 'partial') return this.warning
    return this.secondary
  }

  private stepResult(step: string): ResourceStr {
    const status = this.stepStatus(step)
    if (status === 'next') return this.textFor('待处理', 'Pending')
    if (status === 'stopped') return this.textFor('未执行', 'Not run')
    if (status === 'skip') return this.textFor('已跳过', 'Skipped')
    if (status === 'partial') return this.textFor('仅检查部分', 'Partially checked')
    if (status === 'waiting' && step === 'pdfDownload' && SyncProgress.incremental(this.task) &&
      this.task.downloadRequests > 0) return this.textFor('待接收', 'Awaiting download')
    if (status === 'waiting') return this.textFor('待确认', 'Awaiting confirmation')
    if (status === 'error') return $r('app.string.transfer_ui_failure')
    if (status === 'issue') return this.textFor('有待处理项', 'Needs attention')
    if (status === 'current') return this.textFor('进行中', 'In progress')
    if (step === 'merge' && !SyncProgress.incremental(this.task) && this.task.imported + this.task.merged > 0) return this.counts()
    return $r('app.string.transfer_ui_complete')
  }

  private phaseTime(step: string): string {
    const time = step === 'prepare' && SyncProgress.incremental(this.task) ? this.task.started :
      this.stepTimes[this.steps.indexOf(step)]
    return time ? new Date(time).toLocaleTimeString() : ''
  }

  @Builder
  private meter() {
    if (SyncProgress.percent(this.task) >= 0) {
      Progress({ value: SyncProgress.percent(this.task), total: 100, type: ProgressType.Linear })
        .style({ strokeWidth: this.opened ? 7 : 4 }).width('100%').color(this.color()).backgroundColor(this.soft)
    }
  }

  @Builder
  private percent() {
    if (SyncProgress.percent(this.task) >= 0) {
      Text(SyncProgress.percent(this.task).toString() + '%')
        .fontSize(this.opened ? this.ui.heading + 6 : this.ui.title).fontWeight(FontWeight.Bold)
        .fontColor(this.color()).maxLines(1)
    } else if (!this.task.ended) {
      LoadingProgress().width(22).height(22).color(this.accent)
    }
  }

  @Builder
  private badge() {
    Stack({ alignContent: Alignment.Center }) {
      SymbolGlyph(this.task.ended ? (SyncProgress.complete(this.task) ?
        $r('sys.symbol.checkmark_circle') : $r('sys.symbol.exclamationmark_triangle')) : $r('sys.symbol.icloud'))
        .fontSize(22).fontColor([this.color()])
    }.width(this.ui.control).height(this.ui.control)
      .backgroundColor(this.selected).borderRadius(12)
  }

  @Builder
  private minimized() {
    Row({ space: 9 }) {
      if (this.windowWidth >= 340) {
        this.badge()
      }
      Column({ space: 5 }) {
        Row({ space: 4 }) {
          Text(this.titleText()).fontColor(this.primary).fontSize(this.ui.secondary).fontWeight(FontWeight.Medium)
            .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.width('100%')
        if (this.progressSummary()) {
          Text(this.progressSummary()).fontSize(this.ui.caption).fontColor(this.secondary)
            .width('100%').maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        this.meter()
      }.layoutWeight(1)
      this.percent()
      SymbolGlyph($r('sys.symbol.chevron_up')).fontSize(14).fontColor([this.secondary])
    }.width('100%').padding(12).backgroundColor(this.backgroundTint).borderRadius(15)
    .shadow({ radius: 14, color: this.shadowTint, offsetY: 4 }).onClick(() => { this.opened = true })
  }

  @Builder
  private stepRow(step: string) {
    Column({ space: 2 }) {
      Row({ space: 8 }) {
        Text(this.stepStatus(step) === 'done' ? '✓' : String(SyncProgress.plan(this.task).indexOf(step) + 1))
          .fontColor(this.stepStatus(step) === 'done' ? this.onBrand : this.stepColor(step))
          .fontSize(this.ui.caption).textAlign(TextAlign.Center)
          .width(23).height(23).borderRadius(8)
          .backgroundColor(this.stepStatus(step) === 'done' ? this.success : this.soft)
        Column({ space: 2 }) {
          Text(SyncProgress.phaseName(step, PreferencesUtil.isAppLanguageZh(), SyncProgress.incremental(this.task)))
            .fontSize(this.ui.secondary)
            .fontColor(this.task.step === step ? this.color() : this.primary)
          if (this.phaseTime(step)) {
            Text(this.phaseTime(step)).fontSize(this.ui.caption).fontColor(this.secondary)
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Text(this.stepResult(step)).fontSize(this.ui.caption).fontColor(this.stepColor(step))
          .constraintSize({ maxWidth: '40%' }).textAlign(TextAlign.End)
      }.width('100%').constraintSize({ minHeight: this.ui.control })
      if (this.task.step === step && !this.task.ended && this.progressSummary()) {
        Text(this.progressSummary()).fontSize(this.ui.caption).fontColor(this.accent)
          .width('100%').padding({ left: 31, bottom: 4 })
      }
    }.width('100%').padding({ left: 8, right: 8, top: 3, bottom: 3 }).borderRadius(10)
      .backgroundColor(this.task.step === step && !this.task.ended ? this.selected : Color.Transparent)
  }

  private progressSummary(): string {
    const zh = PreferencesUtil.isAppLanguageZh()
    const summary = SyncProgress.summary(this.task, zh)
    if (!this.opened && SyncProgress.incremental(this.task)) {
      if (this.task.ended) return SyncProgress.changes(this.task, zh)
      if (this.task.substep === 'pack' || this.task.substep === 'submit') {
        return SyncProgress.activity(this.task, zh) + (summary ? ' · ' + summary : '')
      }
    }
    return summary
  }

  private pinProgress(): boolean {
    return !this.task.ended && this.windowHeight >= 600 && this.windowWidth >= 320
  }

  @Builder
  private progressHeader() {
    Column({ space: 8 }) {
      Row({ space: 10 }) {
        if (this.windowWidth >= 360) {
          this.badge()
        }
        Column({ space: 3 }) {
          Text(this.titleText()).fontSize(this.ui.title).fontWeight(FontWeight.Bold).fontColor(this.primary)
          Row({ space: 4 }) {
            Text(this.task.provider === 'huawei' ? $r('app.string.cloud_provider_huawei') :
              $r('app.string.cloud_ui_dav')).fontSize(this.ui.caption).fontColor(this.secondary)
            Text('·').fontSize(this.ui.caption).fontColor(this.secondary)
            Text(this.task.kind === 'auto' ? $r('app.string.cloud_auto_sync') :
              this.task.kind === 'restore' ? $r('app.string.cloud_ui_restore') : $r('app.string.cloud_ui_manual'))
              .fontSize(this.ui.caption).fontColor(this.secondary).layoutWeight(1)
          }.width('100%')
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        this.percent()
      }.width('100%')
      if (!this.task.ended && SyncProgress.activity(this.task, PreferencesUtil.isAppLanguageZh())) {
        Text(SyncProgress.activity(this.task, PreferencesUtil.isAppLanguageZh()))
          .fontSize(this.ui.secondary).fontColor(this.secondary).width('100%')
      }
      if (!this.task.ended && this.task.retryIndex && this.task.retryTotal > 1) {
        Text(this.textFor('正在重试第 ', 'Retrying item ') + this.task.retryIndex + ' / ' + this.task.retryTotal)
          .fontSize(this.ui.secondary).fontColor(this.accent).width('100%')
      }
      this.meter()
      if (this.progressSummary()) {
        Text(this.progressSummary()).fontSize(this.ui.body).fontWeight(FontWeight.Medium)
          .fontColor(this.accent).width('100%')
      }
      if (this.task.current) {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.doc_text')).fontSize(15).fontColor([this.secondary])
          Text(this.task.current).fontSize(this.ui.secondary).fontColor(this.primary).layoutWeight(1)
            .maxLines(this.pinProgress() ? 2 : 4).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.width('100%')
      }
      if (!this.task.ended && !SyncProgress.incremental(this.task) &&
        (this.task.step === 'pdfUpload' || this.task.step === 'zipVerify')) {
        Text(this.textFor('已确认附件包 ', 'Confirmed packages ') + this.task.uploadedZips +
          (this.task.provider === 'huawei' && this.task.step === 'pdfUpload' ?
            this.textFor(' · 待确认 ', ' · Awaiting confirmation ') + this.task.queuedZips : ''))
          .fontSize(this.ui.caption).fontColor(this.secondary).width('100%')
      }
      if (!this.task.ended && this.task.files.length) {
        Text(this.textFor('附件待处理 ', 'Attachment issues ') + this.task.files.length +
          ' · ' + this.fileReason(this.task.files[this.task.files.length - 1]))
          .fontSize(this.ui.secondary).fontColor(this.warning).width('100%')
      }
    }.width('100%').padding({ top: 10, bottom: 10 })
  }

  @Builder
  private content() {
    Column({ space: 12 }) {
      if (!this.pinProgress()) {
        this.progressHeader()
      }
      Divider().color(this.divider)
      Column() {
        ForEach(SyncProgress.plan(this.task), (step: string) => {
          this.stepRow(step)
        }, (step: string) => step)
      }.width('100%')
      if (!SyncProgress.incremental(this.task) && this.task.imported + this.task.merged + this.task.pdfs > 0) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.checkmark_circle')).fontSize(16).fontColor([this.success])
          Text($r('app.string.cloud_ui_merged')).fontSize(this.ui.secondary).fontColor(this.success).layoutWeight(1)
        }.width('100%').padding(10).borderRadius(10).backgroundColor(this.soft)
      }
      if (!SyncProgress.incremental(this.task)) {
        Text(this.counts()).fontSize(this.ui.secondary).fontColor(this.primary).width('100%')
      }
      this.totals()
      if (this.task.ended && (!SyncProgress.incremental(this.task) || this.task.autoDownloads > 0)) {
        Text(this.textFor('每份 PDF 的批注和阅读进度分别保存，可在「文献详情 › 附件」中比较。',
          'Each PDF keeps its annotations and reading position. Compare files under Item details › Attachments.'))
          .fontSize(this.ui.caption).fontColor(this.secondary).width('100%')
      }
      if (this.details || !this.task.ended) {
        Text(new Date(this.task.started).toLocaleString() +
          (this.task.ended ? ' — ' + new Date(this.task.ended).toLocaleTimeString() : ''))
          .fontSize(this.ui.caption).fontColor(this.secondary).width('100%')
      }
      if (this.task.message) {
        Text(this.task.message).fontSize(this.ui.secondary).fontColor(this.color()).width('100%')
      }
      if (this.task.ended && this.task.fileSyncFailure) {
        Text(SyncProgress.phaseName(this.task.fileSyncFailure.step, PreferencesUtil.isAppLanguageZh(),
          SyncProgress.incremental(this.task)) +
          ' · state=' + this.task.fileSyncFailure.state + ' · error=' + this.task.fileSyncFailure.error)
          .fontSize(this.ui.caption).fontColor(this.secondary).width('100%')
      }

      if (this.task.ended && !SyncProgress.complete(this.task)) {
        if (this.task.failedAttachment) {
          Text(this.textFor('附件待重试 · ', 'Attachment pending · ') + this.task.failedAttachment)
            .fontSize(this.ui.secondary).fontColor(this.error).width('100%').maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        if (!this.task.conflicts.length) {
          Button(this.retryLabel()).height(this.ui.control).fontSize(this.ui.body)
            .backgroundColor(this.fill).fontColor(this.onBrand).onClick(() => { this.retry() })
        }
        Button($r('app.string.cloud_ui_title')).height(this.ui.control).fontSize(this.ui.secondary)
          .backgroundColor(this.soft).fontColor(this.accent)
          .onClick(() => { this.opened = false; this.onSettings() })
      }
    }.width('100%').padding({ top: 16, bottom: 16 })
  }

  private textFor(zh: string, en: string): string {
    return PreferencesUtil.isAppLanguageZh() ? zh : en
  }

  private showResult(): boolean {
    return !!this.task.ended && !this.details && !this.task.conflicts.length &&
      (SyncProgress.incremental(this.task) || !!this.task.publication || this.task.files.length > 0 || !!this.task.fileSyncFailure)
  }

  private confirmed(): boolean {
    return this.task.publication === 'confirmed'
  }

  private retryLabel(): string {
    if (this.task.kind === 'restore') return this.textFor('重试恢复', 'Retry restore')
    if (this.task.canCheck) return this.textFor('检查确认', 'Check again')
    if (this.task.files.length && this.confirmed()) return this.textFor('重试失败项', 'Retry failed')
    return this.textFor('重新同步', 'Sync again')
  }

  private fileReason(file: CloudFileIssue): string {
    if (file.verifyReason) return CloudSyncFeedback.packageReason(file.verifyReason, PreferencesUtil.isAppLanguageZh())
    if (file.unconfirmedPdf) return this.textFor('未能核实 PDF 文件，已暂缓上传', 'PDF could not be verified. Upload held.')
    if (file.waiting) return this.textFor('等待核验', 'Awaiting verification')
    if (file.status === 412) return this.textFor('文件版本已变化', 'Revision changed')
    if (file.status === 401) return this.textFor('请重新连接', 'Reconnect your account')
    if (file.status === 409 || file.status === 503) return this.textFor('请求受限，稍后重试', 'Rate limited. Retry later.')
    if (file.status > 0) return 'HTTP ' + file.status
    return file.download ? this.textFor('下载未完成', 'Incomplete download') : this.textFor('上传未完成', 'Incomplete upload')
  }

  private async retryFile(file: CloudFileIssue): Promise<void> {
    if (this.task.target !== PreferencesUtil.cloudTargetPrefix()) {
      this.opened = false
      this.onSettings()
      return
    }
    await CloudSyncService.retryAttachment(this.getUIContext().getHostContext() as common.UIAbilityContext,
      this.task, file)
  }

  @Builder
  private receiptRow(label: string, count: number, confirmed: number) {
    Row({ space: 6 }) {
      Text(label).fontSize(this.ui.secondary).fontColor(this.primary).layoutWeight(1)
      Text(this.task.canCheck && !confirmed ? count.toString() : confirmed + ' / ' + count)
        .fontSize(this.ui.secondary).fontColor(this.primary)
      Text(count === 0 ? '—' : confirmed === count ? this.textFor('✓ 已确认', '✓ Verified') :
        this.textFor('待处理', 'Pending'))
        .fontColor(count === 0 ? this.secondary : confirmed === count ? this.success : this.warning)
        .textAlign(TextAlign.End).width('32%').fontSize(this.ui.caption)
    }.width('100%').constraintSize({ minHeight: this.ui.control })
    Divider().color(this.divider)
  }

  @Builder
  private receiptPanel() {
    Column({ space: 5 }) {
      Row({ space: 10 }) {
        Stack({ alignContent: Alignment.Center }) {
          if (SyncProgress.measured(this.task) > 0) {
            Progress({ value: SyncProgress.confirmed(this.task), total: SyncProgress.measured(this.task),
              type: ProgressType.Ring })
              .style({ strokeWidth: 4 }).width(50).height(50).color(SyncProgress.complete(this.task) ?
                this.success : this.accent).backgroundColor(this.divider)
          }
          SymbolGlyph($r('sys.symbol.icloud')).fontSize(23).fontColor([this.accent])
        }
        Column({ space: 4 }) {
          Text(this.titleText()).fontSize(this.ui.title).fontColor(this.color()).fontWeight(FontWeight.Medium)
          if (this.task.canCheck && !SyncProgress.confirmed(this.task) && SyncProgress.measured(this.task) > 0) {
            Text(SyncProgress.measured(this.task) + this.textFor(' 项待云端确认', ' entries awaiting confirmation'))
              .fontSize(this.ui.body).fontColor(this.primary).fontWeight(FontWeight.Bold)
          } else if (SyncProgress.measured(this.task) > 0) {
            Text(SyncProgress.confirmed(this.task) + ' / ' + SyncProgress.measured(this.task) +
              this.textFor(' 项已确认', ' checked entries verified'))
              .fontSize(this.ui.body).fontColor(this.primary).fontWeight(FontWeight.Bold)
          }
          Text(this.task.provider === 'huawei' ? $r('app.string.cloud_provider_huawei') :
            $r('app.string.cloud_ui_dav')).fontSize(this.ui.caption).fontColor(this.secondary)
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }.width('100%').padding(14).backgroundColor(this.selected).borderRadius(14)
      if (this.task.message && (this.task.fileSyncFailure || this.task.files[0]?.verifyReason ||
        this.task.canCheck || this.task.downloadRequests > 0)) {
        Text(this.task.message).width('100%').fontSize(this.ui.secondary).fontColor(this.primary)
          .backgroundColor(this.soft).padding(12).borderRadius(10)
      }
      if (this.task.publication && !SyncProgress.incremental(this.task)) {
        this.receiptRow(this.textFor('文献', 'Items'), this.task.items, this.confirmed() ? this.task.items : 0)
        this.receiptRow(this.textFor('分类', 'Collections'), this.task.collections, this.confirmed() ? this.task.collections : 0)
        this.receiptRow(this.textFor('标签', 'Tags'), this.task.tags, this.confirmed() ? this.task.tags : 0)
        this.receiptRow(this.textFor('批注', 'Annotations'), this.task.marks, this.confirmed() ? this.task.marks : 0)
      }
      if (this.task.pdfChecked > 0) {
        this.receiptRow(this.textFor('已检查的 PDF', 'PDFs checked'), this.task.pdfChecked, this.task.pdfConfirmed)
      }
      if (this.task.pdfs > 0 && !SyncProgress.incremental(this.task)) {
        Text(this.textFor('本机已下载 PDF · ', 'PDFs downloaded here · ') + this.task.pdfs)
          .fontSize(this.ui.secondary).fontColor(this.primary).width('100%').padding({ top: 8, bottom: 8 })
      }
      if (!SyncProgress.incremental(this.task)) {
        Text(this.textFor('本轮仅统计已处理的记录与附件。', 'Totals include only records and files processed.'))
          .fontSize(this.ui.caption).fontColor(this.secondary).width('100%')
      } else if (this.confirmed()) {
        Text(this.textFor('文库已确认', 'Library confirmed'))
          .fontSize(this.ui.caption).fontColor(this.secondary).width('100%')
      }
    }.width('100%').padding(8).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private issueRow(file: CloudFileIssue) {
    Row({ space: 8 }) {
      SymbolGlyph($r('sys.symbol.doc_text')).fontSize(18).fontColor([file.waiting ? this.warning : this.error])
      Column({ space: 3 }) {
        Text(file.name).fontSize(this.ui.secondary).fontColor(this.primary).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).bindTips(file.name)
        Text((file.count > 1 ? file.count + ' PDF · ' : '') + this.fileReason(file))
          .fontSize(this.ui.caption).fontColor(file.waiting ? this.warning : this.error)
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      Button(this.textFor('重试', 'Retry')).height(this.ui.control).fontSize(this.ui.secondary)
        .fontColor(this.accent).backgroundColor(this.selected).borderRadius(10)
        .accessibilityText(this.textFor('重试 ', 'Retry ') + file.name)
        .onClick(() => this.retryFile(file))
    }.width('100%').padding({ top: 6, bottom: 6 })
    Divider().color(this.divider)
  }

  @Builder
  private recoveryPanel() {
    Column({ space: 12 }) {
      if (this.task.files.length) {
        Text(this.textFor('待处理附件包 · ', 'Pending packages · ') + this.task.files.length)
          .fontSize(this.ui.title).fontColor(this.primary).fontWeight(FontWeight.Medium)
        Text(this.textFor('本机文件已保留，可单独或一起重试。', 'Local files are kept. Retry individually or together.'))
          .fontSize(this.ui.caption).fontColor(this.secondary)
        ForEach(this.task.files.slice(this.issueOffset, this.issueOffset + 10), (file: CloudFileIssue) => {
          this.issueRow(file)
        }, (file: CloudFileIssue) => file.itemId + ':' + String(file.download))
        if (this.task.files.length > 10) {
          Row() {
            Button('‹').height(this.ui.control).fontSize(this.ui.title).fontColor(this.accent).backgroundColor(this.soft)
              .enabled(this.issueOffset > 0).accessibilityText(this.textFor('上一页', 'Previous page'))
              .onClick(() => { this.issueOffset -= 10 })
            Text((this.issueOffset + 1) + '–' + Math.min(this.issueOffset + 10, this.task.files.length))
              .fontColor(this.secondary).fontSize(this.ui.caption)
            Button('›').height(this.ui.control).fontSize(this.ui.title).fontColor(this.accent).backgroundColor(this.soft)
              .enabled(this.issueOffset + 10 < this.task.files.length).accessibilityText(this.textFor('下一页', 'Next page'))
              .onClick(() => { this.issueOffset += 10 })
          }.width('100%').justifyContent(FlexAlign.SpaceBetween)
        }
      } else {
        Text(this.task.kind === 'confirmation' ? this.textFor('上次同步统计', 'Original sync totals') :
          this.textFor('同步摘要', 'Sync summary')).fontSize(this.ui.title).fontColor(this.primary)
          .fontWeight(FontWeight.Medium)
      }
      if (this.task.message && !this.task.fileSyncFailure && !this.task.files[0]?.verifyReason &&
        !this.task.canCheck && !this.task.downloadRequests) {
        Text(this.task.message).width('100%').fontSize(this.ui.secondary).fontColor(this.color())
          .backgroundColor(this.soft).padding(12).borderRadius(10)
      }
      if (!SyncProgress.incremental(this.task)) {
        Text(this.counts()).fontSize(this.ui.secondary).fontColor(this.primary)
      } else if ((!this.task.message || this.task.fileSyncFailure || this.task.canCheck || this.task.downloadRequests) &&
        !this.task.files.length && !this.task.imported && !this.task.arranged &&
        !SyncProgress.changes(this.task, PreferencesUtil.isAppLanguageZh())) {
        ForEach(SyncProgress.plan(this.task), (step: string) => {
          this.stepRow(step)
        }, (step: string) => step)
      }
      this.totals()
      if (!SyncProgress.complete(this.task)) {
        Button($r('app.string.cloud_ui_title')).height(this.ui.control).fontSize(this.ui.secondary)
          .backgroundColor(this.soft).fontColor(this.accent)
          .onClick(() => { this.opened = false; this.onSettings() })
      }
    }.width('100%').padding(8).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private resultPanel() {
    if (this.splitReview()) {
      Row() {
        Scroll() {
          this.receiptPanel()
        }.layoutWeight(1).height('100%').align(Alignment.Top)
        Divider().vertical(true).color(this.divider)
        Scroll() {
          this.recoveryPanel()
        }.layoutWeight(1).height('100%').align(Alignment.Top)
      }.width('100%').layoutWeight(1).padding({ top: 10, bottom: 10 })
    } else {
      Scroll() {
        Column() {
          this.receiptPanel()
          this.recoveryPanel()
        }.width('100%')
      }.width('100%').layoutWeight(1).align(Alignment.Top)
        .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
    }
  }

  private pending(): number {
    return this.task.conflicts.length - this.votes.filter((vote: number): boolean => !!vote).length
  }

  private showReview(): boolean {
    return this.task.ended > 0 && this.task.conflicts.length > 0 && !this.details
  }

  private splitReview(): boolean {
    return this.windowWidth >= 720 || (this.fold.expanded && this.windowWidth >= 624)
  }

  private selectReview(index: number): void {
    if (index < 0 || index >= this.task.conflicts.length) return
    this.focused = index
    this.editingOrder = -1
    this.dragFrom = -1
    this.dragOver = -1
    if (this.splitReview()) this.reviewScroller.scrollEdge(Edge.Top)
  }

  private chooseSide(vote: number): void {
    const next = this.votes.slice()
    next[this.focused] = vote
    this.votes = next
    if (this.task.conflicts[this.focused].globalRename) this.applyTagChoice()
    this.editingOrder = -1
  }

  private sameTag(index: number): boolean {
    const chosen = this.task.conflicts[this.focused]
    const other = this.task.conflicts[index]
    return !!chosen?.tagOrigin && chosen.tagOrigin === other.tagOrigin &&
      chosen.local === other.local && chosen.remote === other.remote
  }

  private sharesRename(): boolean {
    const chosen = this.task.conflicts[this.focused]
    return !!chosen?.tagOrigin && !chosen.globalRename && this.task.conflicts.some((entry: OrganizationConflict): boolean =>
      !!entry.globalRename && entry.tagOrigin === chosen.tagOrigin)
  }

  private matchingTags(): number {
    return this.task.conflicts.filter((_entry: OrganizationConflict, index: number): boolean => this.sameTag(index)).length
  }

  private applyTagChoice(): void {
    const vote = this.votes[this.focused]
    if (!vote) return
    const next = this.votes.slice()
    for (let i = 0; i < this.task.conflicts.length; i++) {
      if (this.sameTag(i)) next[i] = vote
    }
    this.votes = next
  }

  private editOrder(): void {
    const entry = this.task.conflicts[this.focused]
    if (!entry?.orderKeys || !entry.remoteKeys) return
    const selected = this.votes[this.focused]
    const previous = selected === 3 ? this.orders.get(entry.identity) : undefined
    this.draftOrder = (previous ?? (selected === 2 ? entry.remoteKeys : entry.orderKeys)).slice()
    this.editingOrder = this.focused
  }

  private reorder(from: number, to: number): void {
    this.dragFrom = -1
    this.dragOver = -1
    if (from === to || from < 0 || to < 0 || from >= this.draftOrder.length || to >= this.draftOrder.length) return
    const next = this.draftOrder.slice()
    const entry = next.splice(from, 1)[0]
    next.splice(to, 0, entry)
    this.draftOrder = next
    this.saveOrder()
  }

  private saveOrder(): void {
    const conflict = this.task.conflicts[this.focused]
    if (!conflict || this.editingOrder !== this.focused) return
    this.orders.set(conflict.identity, this.draftOrder.slice())
    const next = this.votes.slice()
    next[this.focused] = 3
    this.votes = next
  }

  private orderedNames(vote: number): string[] {
    const entry = this.task.conflicts[this.focused]
    return (vote === 2 ? entry?.remoteOrder : entry?.localOrder) ?? []
  }

  private orderName(key: string): string {
    const entry = this.task.conflicts[this.focused]
    const at = entry?.orderKeys?.indexOf(key) ?? -1
    return entry?.localOrder?.[at] ?? ''
  }

  private async retry(): Promise<void> {
    if (CloudSyncService.isSyncInProgress() || !this.task.ended) return
    if (this.task.target !== PreferencesUtil.cloudTargetPrefix()) {
      this.opened = false
      this.onSettings()
      return
    }
    const choices: OrganizationDecision[] = []
    for (let i = 0; i < this.task.conflicts.length; i++) {
      if (!this.votes[i]) {
        this.selectReview(i)
        return
      }
      const identity = this.task.conflicts[i].identity
      choices.push({ identity: identity, cloud: this.votes[i] === 2,
        order: this.votes[i] === 3 ? this.orders.get(identity) : undefined })
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext
    if (this.task.kind === 'restore') {
      await CloudSyncService.downloadAndRestore(context, choices)
    } else if (!choices.length && this.task.canCheck) {
      await CloudSyncService.checkPublication(this.task)
    } else if (!choices.length && this.task.files?.length && this.task.publication === 'confirmed') {
      await CloudSyncService.retryAttachment(context, this.task)
    } else {
      const result = await CloudSyncService.uploadArchive(context, () => {}, true, false, choices)
      if (result?.deferred) CloudSyncService.scheduleDeferredPullRetry()
      else if (result?.success) CloudSyncService.cancelDeferredPullRetry()
    }
  }

  @Builder
  private totals() {
    Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
      if (SyncProgress.incremental(this.task) && SyncProgress.changes(this.task, PreferencesUtil.isAppLanguageZh())) {
        Text(SyncProgress.changes(this.task, PreferencesUtil.isAppLanguageZh()))
          .fontSize(this.ui.secondary).fontColor(this.primary).width('100%')
      }
      if (!SyncProgress.incremental(this.task) || this.task.uploadedZips > 0) {
        Text(this.textFor('已确认附件包 ', 'Confirmed packages ') + this.task.uploadedZips)
          .fontSize(this.ui.caption).fontColor(this.success).padding(4)
      }
      if (SyncProgress.incremental(this.task) && this.task.queuedZips > this.task.uploadedZips) {
        Text(this.textFor('待确认附件包 ', 'Unconfirmed packages ') + (this.task.queuedZips - this.task.uploadedZips))
          .fontSize(this.ui.caption).fontColor(this.warning).padding(4)
      }
      if (!SyncProgress.incremental(this.task)) {
        Text(this.textFor('↓ 下载 PDF ', '↓ PDFs ') + this.task.pdfs)
          .fontSize(this.ui.caption).fontColor(this.accent).padding(4)
      } else if (this.task.imported > 0) {
        Text(this.textFor('新增文献 ', 'Added references ') + this.task.imported)
          .fontSize(this.ui.caption).fontColor(this.accent).padding(4)
      }
      if (!SyncProgress.incremental(this.task) || this.task.arranged > 0) {
        Text(this.textFor('分类与标签 ', 'Organized ') + this.task.arranged)
          .fontSize(this.ui.caption).fontColor(this.primary).padding(4)
      }
    }.width('100%')
  }

  @Builder
  private queue() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        this.badge()
        Column({ space: 4 }) {
          Text(this.textFor('有 ' + this.pending() + ' 项需要确认', this.pending() + ' to review'))
            .fontSize(this.ui.title).fontColor(this.primary).fontWeight(FontWeight.Bold)
          Text((this.task.provider === 'huawei' ? 'Huawei Cloud' : 'WebDAV') + ' · ' +
            new Date(this.task.ended).toLocaleTimeString()).fontSize(this.ui.caption).fontColor(this.secondary)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }.width('100%')
      this.totals()
      Divider().color(this.divider)
      if (this.splitReview()) {
        Text(this.textFor('变更冲突', 'Conflicting changes')).fontSize(this.ui.caption).fontColor(this.secondary)
        ForEach(this.task.conflicts, (entry: OrganizationConflict, i: number) => {
          Row({ space: 10 }) {
            Text(this.votes[i] ? '✓' : (i + 1).toString()).fontColor(this.votes[i] ? this.success : this.accent)
              .fontSize(this.ui.secondary)
            Column({ space: 4 }) {
              Text(entry.subject).fontColor(i === this.focused ? this.accent : this.primary)
                .fontSize(this.ui.body).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(entry.title).fontSize(this.ui.caption).fontColor(this.secondary)
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
            Text('›').fontColor(this.accent).fontSize(20)
          }.padding(10).width('100%').borderRadius(10).backgroundColor(i === this.focused ? this.selected : Color.Transparent)
          .onClick(() => this.selectReview(i))
        }, (entry: OrganizationConflict) => entry.identity)
      } else {
        Row() {
          Button(this.textFor('上一项', 'Previous')).height(this.ui.control).fontSize(this.ui.secondary)
            .fontColor(this.accent).backgroundColor(this.soft).enabled(this.focused > 0)
            .onClick(() => this.selectReview(this.focused - 1))
          Text((this.focused + 1) + ' / ' + this.task.conflicts.length)
            .fontSize(this.ui.caption).fontColor(this.secondary)
          Button(this.textFor('下一项', 'Next')).height(this.ui.control).fontSize(this.ui.secondary)
            .fontColor(this.accent).backgroundColor(this.soft).enabled(this.focused + 1 < this.task.conflicts.length)
            .onClick(() => this.selectReview(this.focused + 1))
        }.justifyContent(FlexAlign.SpaceBetween).width('100%')
      }
      Button(this.textFor('查看同步记录', 'Sync details')).height(this.ui.control)
        .fontSize(this.ui.secondary).fontColor(this.accent).backgroundColor(Color.Transparent)
        .onClick(() => { this.details = true })
    }.alignItems(HorizontalAlign.Start).width('100%').padding(this.splitReview() ? 14 : 6)
  }

  @Builder
  private choice(vote: number) {
    Row({ space: 10 }) {
      Text(this.votes[this.focused] === vote ? '●' : '○').fontColor(this.accent).fontSize(19)
      Column({ space: 7 }) {
        Row() {
          Text(vote === 1 ? this.textFor('本机', 'Local') : this.textFor('云端', 'Cloud'))
            .fontSize(this.ui.caption).fontColor(this.secondary).layoutWeight(1)
          Text(this.textFor('记录于 ', 'Recorded ') + new Date(vote === 1 ? this.task.conflicts[this.focused].localTime :
            this.task.conflicts[this.focused].remoteTime).toLocaleString())
            .fontSize(this.ui.caption).fontColor(this.secondary).constraintSize({ maxWidth: '72%' })
        }.width('100%')
        Text(vote === 1 ? this.task.conflicts[this.focused].local : this.task.conflicts[this.focused].remote)
          .fontSize(this.ui.body).fontColor(this.primary).fontWeight(FontWeight.Medium)
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
    }.padding(12).width('100%')
    .backgroundColor(this.votes[this.focused] === vote ? this.selected : Color.Transparent)
    .border({ width: 1, color: this.votes[this.focused] === vote ? this.accent : this.divider, radius: 12 })
    .accessibilityGroup(true)
    .accessibilityDescription(this.votes[this.focused] === vote ? this.textFor('已选择', 'Selected') : '')
    .onClick(() => this.chooseSide(vote))
  }

  @Builder
  private orderOption(vote: number) {
    Column({ space: 6 }) {
      Row({ space: 4 }) {
        Text(vote === 1 ? this.textFor('本机', 'Local') : this.textFor('云端', 'Cloud'))
          .fontSize(this.ui.body).fontColor(this.primary).fontWeight(FontWeight.Medium).layoutWeight(1)
        Text(this.votes[this.focused] === vote ? '●' : '○').fontColor(this.accent).fontSize(18)
      }.width('100%')
      Text(new Date(vote === 1 ? this.task.conflicts[this.focused].localTime :
        this.task.conflicts[this.focused].remoteTime).toLocaleTimeString())
        .fontSize(this.ui.caption).fontColor(this.secondary)
      Divider().color(this.divider)
      ForEach(this.orderedNames(vote), (name: string, index: number) => {
        Row({ space: 5 }) {
          Text(String(index + 1)).fontSize(this.ui.caption).fontColor(this.secondary)
          SymbolGlyph($r('sys.symbol.folder')).fontSize(15).fontColor([this.accent])
          Text(name).fontSize(this.ui.secondary).fontColor(this.primary)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1).bindTips(name)
        }.width('100%').constraintSize({ minHeight: 28 })
      }, (name: string, index: number) => index + ':' + name)
    }.alignItems(HorizontalAlign.Start).layoutWeight(1).padding(10)
    .backgroundColor(this.votes[this.focused] === vote ? this.selected : Color.Transparent)
    .border({ width: 1, color: this.votes[this.focused] === vote ? this.accent : this.divider, radius: 12 })
    .accessibilityGroup(true).accessibilitySelected(this.votes[this.focused] === vote)
    .onClick(() => this.chooseSide(vote))
  }

  @Builder
  private editableOrder() {
    Column() {
      ForEach(this.draftOrder, (key: string, index: number) => {
        Row({ space: 4 }) {
          Text('⠿').fontColor(this.secondary).fontSize(22).textAlign(TextAlign.Center)
            .width(40).height(44).accessibilityText($r('app.string.collection_grip'))
            .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Vertical, distance: 5 })
              .onActionStart(() => { this.dragFrom = index; this.dragOver = index })
              .onActionUpdate((event: GestureEvent) => {
                this.dragOver = Math.min(this.draftOrder.length - 1, Math.max(0, this.dragFrom + Math.round(event.offsetY / 44)))
              })
              .onActionEnd(() => this.reorder(this.dragFrom, this.dragOver))
              .onActionCancel(() => { this.dragFrom = -1; this.dragOver = -1 }))
          Text(String(index + 1)).fontSize(this.ui.caption).fontColor(this.secondary)
          Text(this.orderName(key)).fontSize(this.ui.body).fontColor(this.primary).layoutWeight(1)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).bindTips(this.orderName(key))
          Button('↑').width(40).height(44).fontColor(this.accent).backgroundColor(Color.Transparent).padding(0)
            .enabled(index > 0).accessibilityText(this.textFor('上移', 'Move up')).onClick(() => this.reorder(index, index - 1))
          Button('↓').width(40).height(44).fontColor(this.accent).backgroundColor(Color.Transparent).padding(0)
            .enabled(index + 1 < this.draftOrder.length).accessibilityText(this.textFor('下移', 'Move down'))
            .onClick(() => this.reorder(index, index + 1))
        }.width('100%').height(44).borderRadius(10)
        .backgroundColor(index === this.dragOver ? this.selected : Color.Transparent)
      }, (key: string, index: number) => key + ':' + index)
    }.width('100%')
  }

  @Builder
  private compareOrder() {
    Row() {
      Text(this.editingOrder === this.focused ? this.textFor('调整最终顺序', 'Final order') :
        this.textFor('选择同步后的顺序', 'Select order'))
        .fontSize(this.ui.secondary).fontColor(this.primary).layoutWeight(1)
      Button(this.editingOrder === this.focused ? this.textFor('返回对比', 'Compare') :
        this.votes[this.focused] === 3 ? this.textFor('手动顺序 ✓', 'Custom ✓') : this.textFor('手动调整', 'Reorder'))
        .fontColor(this.accent).fontSize(this.ui.secondary).backgroundColor(Color.Transparent)
        .height(this.ui.control).padding({ left: 8, right: 8 }).onClick(() => {
          if (this.editingOrder === this.focused) this.editingOrder = -1
          else this.editOrder()
        })
    }.width('100%')
    if (this.editingOrder === this.focused) {
      this.editableOrder()
    } else {
      Row({ space: 8 }) {
        this.orderOption(1)
        this.orderOption(2)
      }.width('100%').alignItems(VerticalAlign.Top)
    }
    Text(this.textFor('仅调整同一上级下的顺序，文献归属不变。', 'Only sibling order changes. Item membership stays the same.'))
      .fontSize(this.ui.caption).fontColor(this.primary).padding(12).borderRadius(10).backgroundColor(this.selected)
  }

  @Builder
  private reviewItem() {
    Column({ space: 12 }) {
      if (this.task.conflicts[this.focused]) {
        Text(this.task.conflicts[this.focused].title).fontSize(this.ui.title).fontColor(this.primary).fontWeight(FontWeight.Bold)
        Text(this.task.conflicts[this.focused].subject).fontSize(this.ui.secondary).fontColor(this.secondary)
        if (this.task.conflicts[this.focused].orderKeys) {
          this.compareOrder()
        } else {
          if (this.task.conflicts[this.focused].deletion) {
            Text(this.textFor('涉及 ' + this.task.conflicts[this.focused].children + ' 个子分类，' +
              this.task.conflicts[this.focused].affected + ' 篇文献。删除分类会解除这些分类关联。',
              this.task.conflicts[this.focused].children + ' subcollections and ' +
              this.task.conflicts[this.focused].affected + ' linked items. Deletion removes these links.'))
              .fontSize(this.ui.secondary).fontColor(this.warning)
          } else if (this.task.conflicts[this.focused].children !== undefined) {
            Text(this.textFor('云端分类已修改，包含 ' + this.task.conflicts[this.focused].children + ' 个子分类。文献和附件会保留。',
              'The cloud folder has changed with ' + this.task.conflicts[this.focused].children +
                ' subcollections. Items and files are retained.'))
              .fontSize(this.ui.secondary).fontColor(this.warning)
          } else if (this.sharesRename()) {
            Text(this.textFor('这项只决定本篇文献是否保留标签。保留时，名称以同一标签的改名选择为准。',
              'Choose whether to keep this item tagged. The shared rename determines the final name.'))
              .fontSize(this.ui.secondary).fontColor(this.warning)
          } else {
            Text(this.task.conflicts[this.focused].tagRename ?
              this.textFor('同一标签的名称或关联发生变化。请选择这篇文献要保留的结果。',
                'The label or its membership changed. Choose the result for this item.') :
              this.textFor('两台设备的修改不同。请选择要保留的版本。', 'Both devices made changes. Choose which version to keep.'))
              .fontSize(this.ui.secondary).fontColor(this.secondary)
          }
          this.choice(1)
          this.choice(2)
          if (this.task.conflicts[this.focused].globalRename && this.matchingTags() > 1) {
            Text(this.textFor('同一标签的名称会在 ' + this.matchingTags() + ' 篇文献中同时更新。',
              'One tag name applies to all ' + this.matchingTags() + ' matching papers.'))
              .fontSize(this.ui.secondary).fontColor(this.warning)
          } else if (this.task.conflicts[this.focused].tagOrigin && this.matchingTags() > 1) {
            Button(this.textFor('应用到同一标签的 ' + this.matchingTags() + ' 篇文献', 'Apply to ' + this.matchingTags() + ' matching items'))
              .height(this.ui.control).fontColor(this.accent).fontSize(this.ui.secondary)
              .backgroundColor(this.soft).enabled(!!this.votes[this.focused])
              .onClick(() => this.applyTagChoice())
          }
          Text(this.textFor('批注和附件保持关联。确认后将重新检查云端版本。', 'Annotations and files stay linked. The cloud version will be checked again.'))
            .fontSize(this.ui.caption).fontColor(this.primary).padding(12).borderRadius(10).backgroundColor(this.selected)
        }
      }
    }.width('100%').alignItems(HorizontalAlign.Start).padding(this.splitReview() ? 16 : 6)
  }

  @Builder
  private review() {
    if (this.splitReview()) {
      Row() {
        Scroll() {
          this.queue()
        }.layoutWeight(this.fold.expanded ? 1 : 0.8).height('100%').align(Alignment.TopStart).backgroundColor(this.soft)
          .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
        Divider().vertical(true).color(this.divider)
        Scroll(this.reviewScroller) {
          this.reviewItem()
        }.layoutWeight(1).height('100%').align(Alignment.TopStart)
          .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
      }.width('100%').layoutWeight(1)
    } else {
      Scroll() {
        Column() {
          this.queue()
          this.reviewItem()
        }.width('100%')
      }.width('100%').layoutWeight(1).align(Alignment.TopStart)
        .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
    }
  }

  @Builder
  private dialogContents() {
    Column() {
      if (this.windowWidth < 600) {
        Row().width(40).height(4).borderRadius(2).backgroundColor(this.divider).margin({ top: 10 })
      }
      Row() {
        Text(this.showReview() ? this.textFor('分类与标签同步', 'Sync collections and tags') :
          this.task.ended ? this.textFor('同步结果', 'Sync results') : $r('app.string.cloud_ui_progress')).fontSize(this.ui.heading)
          .fontWeight(FontWeight.Medium).fontColor(this.primary).layoutWeight(1)
        Button(this.task.ended ? '✕' : '−').fontColor(this.secondary).fontSize(20)
          .height(this.ui.control).width(this.ui.control).backgroundColor(Color.Transparent)
          .accessibilityText(this.task.ended ? $r('app.string.btn_close') : $r('app.string.transfer_ui_collapse'))
          .onClick(() => { this.collapse() })
      }.width('100%').constraintSize({ minHeight: this.ui.toolbar + 6 })
      Divider().color(this.divider)
      if (this.showReview()) {
        this.review()
      } else if (this.showResult()) {
        this.resultPanel()
      } else {
        if (this.pinProgress()) {
          this.progressHeader()
        }
        Scroll() {
          this.content()
        }.width('100%').layoutWeight(1).scrollBar(BarState.Auto).align(Alignment.TopStart)
          .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
      }
      Divider().color(this.divider)
      Row() {
        if (this.showReview()) {
          Button(this.textFor('稍后处理', 'Later')).fontSize(this.ui.body).height(this.ui.control)
            .backgroundColor(this.soft).fontColor(this.primary).borderRadius(10).constraintSize({ maxWidth: '37%' })
            .onClick(() => { this.collapse() })
          Blank()
          Button(this.pending() ? this.textFor('确认并查看下一项', 'Confirm and next') :
            this.textFor('应用并重新同步', 'Apply and sync'))
            .height(this.ui.control).fontSize(this.ui.secondary).fontColor(this.onBrand)
            .backgroundColor(this.fill).borderRadius(10).enabled(!!this.votes[this.focused])
            .constraintSize({ maxWidth: '62%' }).onClick(() => { this.retry() })
        } else {
          if (this.task.ended && (this.details || this.showResult())) {
            Button(this.details ? $r('app.string.transfer_ui_back') : $r('app.string.transfer_ui_details'))
              .fontSize(this.ui.body).height(this.ui.control).fontColor(this.accent).backgroundColor(Color.Transparent)
              .constraintSize({ maxWidth: '48%' }).onClick(() => { this.details = !this.details })
          }
          Blank()
          if (this.showResult() && !SyncProgress.complete(this.task)) {
            Button(this.retryLabel())
              .fontSize(this.ui.secondary).height(this.ui.control).fontColor(this.onBrand).backgroundColor(this.fill)
              .constraintSize({ minWidth: '38%', maxWidth: '48%' }).borderRadius(10)
              .onClick(() => { this.retry() })
          } else {
            Button(this.task.ended ? $r('app.string.transfer_ui_done') : $r('app.string.cloud_ui_min'))
              .fontSize(this.ui.body).height(this.ui.control).fontColor(this.onBrand).backgroundColor(this.fill)
              .constraintSize({ minWidth: '38%', maxWidth: '48%' }).borderRadius(10)
              .onClick(() => { this.collapse() })
          }
        }
      }.width('100%').padding({ top: 10, bottom: 12 })
    }.width('100%').height(this.windowHeight < 256 ? 240 : '100%')
  }

  @Builder
  private dialog() {
    Column() {
      if (this.windowHeight < 256) {
        Scroll() {
          this.dialogContents()
        }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
      } else {
        this.dialogContents()
      }
    }
    .width(this.windowWidth < 600 || ((this.showReview() || this.showResult()) && this.fold.expanded) ? '100%' : '90%')
    .height(Math.min(this.windowHeight * 0.94, this.showReview() || this.showResult() ? this.splitReview() ? 532 : 720 : this.ui.toolbar + 298 +
      (this.ui.control + 8) * Math.min(8, SyncProgress.plan(this.task).length) + 92))
    .constraintSize({ maxWidth: this.windowWidth < 600 ? '100%' : this.showReview() || this.showResult() ? 812 : 532, maxHeight: '94%' })
    .padding({ left: this.ui.gutter, right: this.ui.gutter })
    .backgroundColor(this.backgroundTint).borderRadius({ topLeft: 20, topRight: 20,
      bottomLeft: this.windowWidth < 600 ? 0 : 20, bottomRight: this.windowWidth < 600 ? 0 : 20 })
    .shadow({ radius: 20, color: this.shadowTint, offsetY: 4 })
  }

  build() {
    Stack({ alignContent: this.windowWidth < 600 ? Alignment.Bottom : Alignment.Center }) {
      if (this.opened && this.task.started) {
        Column().width('100%').height('100%').backgroundColor($r('app.color.hover_overlay'))
          .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
            [SafeAreaEdge.TOP, SafeAreaEdge.START, SafeAreaEdge.END])
          .onClick(() => { this.collapse() })
        this.dialog()
      } else if (!this.hiddenTray()) {
        this.minimized()
      }
    }
    .width(this.opened ? '100%' : this.hiddenTray() ? 0 : Math.min(364, Math.max(0, this.windowWidth - 24)))
    .height(this.opened ? '100%' : this.hiddenTray() ? 0 : 'auto')
    .position({ x: this.opened ? 0 : 'calc(100% - 12vp)',
      y: this.opened ? 0 : this.transferVisible ? 'calc(100% - 134vp)' : 'calc(100% - 12vp)' })
    .translate({ x: this.opened ? 0 : '-100%', y: this.opened ? 0 : '-100%' })
    .hitTestBehavior(!this.opened && this.hiddenTray() ? HitTestMode.None : HitTestMode.Default)
    .zIndex(this.opened ? 222 : 81)
  }
}
