import { common } from '@kit.AbilityKit'
import { picker } from '@kit.CoreFileKit'
import { DBHelper } from '../model/DBHelper'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { LayoutMetrics, FoldInsets } from '../utils/LayoutMetrics'
import { LibraryTransferTask, TransferSnapshot } from '../services/LibraryTransferTask'
import { BackupRestoreTask, LibraryBackupPreview, LibraryTransferService, LibraryTransferProgress,
  LibraryTransferResult, UnlinkedBackupPdf } from '../services/LibraryTransferService'

@Component
export struct BackupCenter {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
  @StorageProp('foldInsets') fold: FoldInsets = new FoldInsets()
  @StorageProp('themeFontPrimary') ink: string = ''
  @StorageProp('themeFontSecondary') muted: string = ''
  @StorageProp('themeComponentBackground') paper: string = ''
  @StorageProp('themePageBackground') soft: string = ''
  @StorageProp('themeDividerColor') edge: string = ''
  @StorageProp('themeFontAccent') blue: string = ''
  @StorageProp('themeRowSelected') tint: string = ''
  @StorageProp('themeBrandPrimary') brand: string = ''
  @StorageProp('themeFontOnBrand') onBrand: string = ''
  @StorageProp('themeFontWarning') amber: string = ''
  @StorageProp('themeFontSuccess') green: string = ''
  @StorageProp('themeFontError') red: string = ''
  @StorageProp('transferBusy') transferring: boolean = false
  @StorageProp('storageMigrating') migrating: boolean = false
  @StorageProp('transferSnapshot') task: TransferSnapshot = new TransferSnapshot()
  @Prop @Watch('back') backSignal: number = 0
  openPicker: boolean = false
  onReturn: () => void = () => {}
  onRestore: (uri: string, digest: string, policy: string) => Promise<void> = async () => {}
  @State widthVp: number = 0
  @State heightVp: number = 600
  @State localCount: number = -1
  @State uri: string = ''
  @State recent: string[] = []
  @State busy: boolean = false
  @State @Watch('trackCheck') checking: boolean = false
  @State checkTask: TransferSnapshot = new TransferSnapshot()
  @State now: number = 0
  private checkClock: number = -1
  private checkProgress?: LibraryTransferProgress
  @State reviewing: boolean = false
  @State policy: string = 'add'
  @State message: string = ''
  @State preview: LibraryBackupPreview = new LibraryBackupPreview()
  @State showRecent: boolean = false
  @State tasks: BackupRestoreTask[] = []
  @State unlinked: UnlinkedBackupPdf[] = []
  @State recoveryMessage: string = ''
  @State receipt: string = ''
  @State receiptStarted: number = 0
  @State limit: number = 5
  @State issuesShown: number = 0
  private refreshId: number = 0
  private request: number = 0
  private disposed: boolean = false
  private zh: boolean = PreferencesUtil.isAppLanguageZh()
  private panel: Scroller = new Scroller()

  private t(zh: string, en: string): string {
    return this.zh ? zh : en
  }

  private wide(): boolean {
    return this.widthVp >= (this.fold.expanded ? 570 : 660)
  }

  private locked(): boolean {
    return this.transferring || this.migrating || this.busy || this.disposed
  }

  aboutToAppear(): void {
    this.disposed = false
    this.recent = PreferencesUtil.recentBackups()
    this.count()
    if (this.openPicker) this.select()
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.request++
    if (this.checkClock !== -1) clearInterval(this.checkClock)
    this.checkClock = -1
    this.checkProgress = undefined
  }

  private trackCheck(): void {
    if (this.checkClock !== -1) clearInterval(this.checkClock)
    this.checkClock = -1
    this.checkProgress = undefined
    if (!this.checking || this.disposed) return
    const id = this.request
    const task = new TransferSnapshot()
    task.kind = 'preview'
    task.started = Date.now()
    this.now = task.started
    const publish = (): void => {
      if (!this.disposed && this.checking && id === this.request) {
        this.checkTask = JSON.parse(JSON.stringify(task)) as TransferSnapshot
      }
    }
    publish()
    this.checkProgress = LibraryTransferTask.observe(task, publish)
    this.checkClock = setInterval(() => { this.now = Date.now() }, 1000)
  }

  private async count(): Promise<void> {
    this.refreshRecovery()
    try {
      const n = await DBHelper.queryLocalArticleCount()
      if (!this.disposed) this.localCount = n
    } catch (_) {
      if (!this.disposed) this.localCount = -1
    }
  }

  private back(): void {
    if (this.reviewing || this.showRecent) {
      this.reviewing = false
      this.showRecent = false
      this.panel.scrollEdge(Edge.Top)
    } else this.onReturn()
  }

  private name(uri: string): string {
    const part = uri.substring(uri.lastIndexOf('/') + 1)
    try { return decodeURIComponent(part) } catch (_) { return part }
  }

  private reportFailure(message: string): void {
    if (this.disposed) return
    this.reviewing = false
    this.policy = 'add'
    this.preview = new LibraryBackupPreview()
    this.message = message || this.t('请重新选择文件', 'Select a file again')
  }

  private async refreshRecovery(): Promise<void> {
    const id = ++this.refreshId
    try {
      const tasks = await LibraryTransferService.unfinishedRestores()
      const records = await LibraryTransferService.unlinkedPdfs()
      if (this.disposed || id !== this.refreshId) return
      this.tasks = tasks
      this.unlinked = records
      if (!this.reviewing) {
        const interrupted = tasks.some((task: BackupRestoreTask): boolean => task.digest === this.preview.sha256)
        if (interrupted) this.policy = 'resume'
        else if (this.policy === 'resume') this.policy = 'add'
      }
    } catch (e) {
      if (!this.disposed && id === this.refreshId) this.recoveryMessage = (e as Error).message
    }
  }

  private forget(task: BackupRestoreTask): void {
    if (this.locked()) return
    this.getUIContext().showAlertDialog({
      title: this.t('移除未完成任务？', 'Remove unfinished task?'),
      message: this.name(task.fileName) + '\n' + this.t('保留已恢复的内容和原备份。再次恢复时可选择合并缺失内容。',
        'Restored items and the backup file will remain. Use Fill missing content to recover missing files later.'),
      primaryButton: { value: this.t('取消', 'Cancel'), action: () => {} },
      secondaryButton: { value: this.t('移除任务', 'Remove'), action: () => { this.removeTask(task.digest) } }
    })
  }

  private async removeTask(digest: string): Promise<void> {
    if (this.locked()) return
    this.busy = true
    try {
      await DBHelper.forgetBackupRestore(digest)
      if (digest === this.preview.sha256) {
        this.policy = 'add'
        this.reviewing = false
      }
      await this.refreshRecovery()
    } catch (e) {
      this.recoveryMessage = (e as Error).message
    } finally {
      this.busy = false
    }
  }

  private async reviewRecord(record: UnlinkedBackupPdf): Promise<void> {
    if (this.locked()) return
    this.busy = true
    this.recoveryMessage = ''
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const reviewed = await LibraryTransferService.reviewUnlinked(record, context)
      if (!reviewed.file || this.disposed) return
      const summary = reviewed.title + (reviewed.doi ? '\n' + reviewed.doi : '') + '\n' +
        reviewed.file.fileName + ' · ' + reviewed.digest.slice(0, 12) + '\n' + this.recordSummary(reviewed)
      this.getUIContext().showAlertDialog({
        title: this.t('确认这是原 PDF？', 'Is this the original PDF?'),
        message: summary + '\n\n' + this.t('备份缺少原文件摘要。请先核对版本，版本不同可能导致批注错位。已有批注和阅读进度不会被覆盖。',
          'No original checksum is available. Different editions may misplace annotations. Existing annotations and progress are protected.') +
          (reviewed.keepProgress ? this.t('\n本机已有阅读进度。此次只补充批注，保留本机进度。',
            '\nOnly annotations will be linked. Your local reading position stays unchanged.') : ''),
        primaryButton: { value: this.t('取消', 'Cancel'), action: () => {} },
        secondaryButton: { value: reviewed.keepProgress ? this.t('只补批注', 'Link annotations only') :
          this.t('确认关联', 'Link to PDF'), action: () => { this.bindRecord(reviewed) } }
      })
    } catch (e) {
      this.recoveryMessage = (e as Error).message
    } finally {
      this.busy = false
    }
  }

  private recordSummary(row: UnlinkedBackupPdf): string {
    return this.t('批注 ', 'Annotations ') + row.annotations + (row.page > 0 ? this.t(' · 阅读至第 ', ' · Page ') +
      row.page + this.t(' 页', '') : '')
  }

  private async bindRecord(record: UnlinkedBackupPdf): Promise<void> {
    if (this.locked()) return
    this.busy = true
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      await LibraryTransferService.associateUnlinked(record, context)
      AppStorage.setOrCreate<number>('localDataVersion', (AppStorage.get<number>('localDataVersion') ?? 0) + 1)
      AppStorage.setOrCreate<number>('pdfStoreReadyVersion', (AppStorage.get<number>('pdfStoreReadyVersion') ?? 0) + 1)
      this.recoveryMessage = this.t('阅读记录已关联至 ', 'Reading data linked to ') + record.title
      await this.refreshRecovery()
    } catch (e) {
      this.recoveryMessage = (e as Error).message
    } finally {
      this.busy = false
    }
  }

  private async select(expectedDigest: string = ''): Promise<void> {
    if (this.locked()) return
    this.busy = true
    let selected = ''
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const options = new picker.DocumentSelectOptions()
      options.maxSelectNumber = 1
      options.fileSuffixFilters = ['Citeora (*.citeora, *.zip)|.citeora,.zip']
      const files = await new picker.DocumentViewPicker(context).select(options)
      selected = files[0] ?? ''
    } catch (e) {
      this.reportFailure((e as Error).message)
    } finally {
      if (!this.disposed) this.busy = false
    }
    if (selected) {
      this.receipt = ''
      this.receiptStarted = 0
      await this.verify(selected, expectedDigest)
    }
  }

  private async verify(uri: string, expectedDigest: string = ''): Promise<void> {
    if (!uri || this.locked()) return
    const id = ++this.request
    this.uri = uri
    this.issuesShown = 0
    this.busy = true
    this.message = ''
    this.policy = 'add'
    this.reviewing = false
    this.showRecent = false
    this.preview = new LibraryBackupPreview()
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      this.checking = true
      const preview = await LibraryTransferService.previewLibraryFile(uri, context, this.checkProgress)
      if (id !== this.request) return
      this.preview = preview
      if (preview.valid && preview.sha256) {
        if (expectedDigest && expectedDigest !== preview.sha256) {
          this.reportFailure(this.t('所选文件与未完成任务的摘要不同，请选择原备份。', 'This file differs from the unfinished backup. Select the original.'))
          return
        }
        if (this.tasks.some((task: BackupRestoreTask): boolean => task.digest === preview.sha256)) {
          this.policy = 'resume'
        }
        PreferencesUtil.rememberBackup(uri)
        this.recent = PreferencesUtil.recentBackups()
      } else {
        this.message = preview.message + this.t('。请重新选择有效备份。', '. Select a valid file again.')
      }
    } catch (e) {
      if (id === this.request) this.message = (e as Error).message
    } finally {
      if (id === this.request) {
        this.checking = false
        this.busy = false
      }
    }
  }

  private async createBackup(): Promise<void> {
    if (this.locked()) return
    this.busy = true
    this.message = ''
    let created = ''
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const options = new picker.DocumentSaveOptions()
      options.newFileNames = ['Citeora-Library-' + Date.now() + '.citeora']
      options.fileSuffixChoices = ['Citeora (*.citeora)|.citeora']
      const files = await new picker.DocumentViewPicker(context).save(options)
      if (!files.length || this.disposed) return
      const uri = files[0]
      await LibraryTransferTask.run('export', uri, context,
        async (progress: LibraryTransferProgress): Promise<LibraryTransferResult> => {
          const result = await LibraryTransferService.exportLibraryFile(uri, context, 0, true, progress)
          if (result.success) {
            const check = await LibraryTransferService.previewLibraryFile(uri, context)
            if (check.valid && check.sha256) {
              PreferencesUtil.rememberBackup(uri)
              created = uri
              if (!this.disposed) {
                this.recent = PreferencesUtil.recentBackups()
                this.uri = uri
                this.preview = check
                this.receipt = this.t('备份已创建并校验', 'Backup created and verified')
                this.receiptStarted = 0
                this.policy = 'add'
                this.reviewing = false
                this.showRecent = false
              }
            } else {
              result.success = false
              result.message = this.t('已写入文件，但校验未通过。', 'Written but verification failed. ') + check.message
            }
          }
          return result
        })
      if (!this.disposed && !created) this.reportFailure(this.task.result || this.t('备份未完成', 'Backup incomplete'))
    } catch (e) {
      this.reportFailure((e as Error).message)
    } finally {
      if (!this.disposed) this.busy = false
    }
  }

  private async confirm(): Promise<void> {
    if (this.locked() || !!this.message || !this.uri || !this.preview.valid || !this.preview.sha256) return
    if (!this.reviewing) {
      this.reviewing = true
      this.panel.scrollEdge(Edge.Top)
      return
    }
    this.busy = true
    const digest = this.preview.sha256
    const previous = this.task?.started
    let refresh = false
    try {
      await this.onRestore(this.uri, digest, this.policy)
      if (this.disposed) return
      if (this.task?.kind === 'citeora' && this.task.ended && this.task.started !== previous) {
        this.receiptStarted = this.task.started
        this.receipt = this.task.result || (this.task.success ?
          this.t('恢复完成', 'Restore complete') : this.t('恢复失败', 'Restore failed'))
        // A restore or rollback can change the local library. Retire the
        // approval but keep its receipt until the user requests another check.
        this.preview = new LibraryBackupPreview()
        this.policy = 'add'
      } else {
        // A restore provider without a transfer receipt must refresh the
        // selected backup before its old approval can be used again.
        refresh = true
      }
    } catch (e) {
      this.reportFailure((e as Error).message)
    } finally {
      if (!this.disposed) {
        this.reviewing = false
        this.busy = false
        this.count()
        if (refresh) await this.verify(this.uri)
      }
    }
  }

  @Builder
  private action(label: () => string, id: string, primary: boolean = false) {
    Button(label(), { type: ButtonType.Normal }).layoutWeight(1).height(this.ui.control)
      .fontColor(primary ? this.onBrand : this.blue).fontSize(this.ui.body).borderRadius(10)
      .labelStyle({ maxLines: 2, minFontSize: 12, maxFontSize: this.ui.body })
      .backgroundColor(primary ? this.brand : this.tint)
      .enabled(!this.locked() && (id !== 'confirm' || (this.preview.valid && !!this.preview.sha256)))
      .onClick(() => {
        if (id === 'create') this.createBackup()
        else if (id === 'select') this.select()
        else if (id === 'recent') this.showRecent = !this.showRecent
        else if (id === 'back') this.back()
        else if (id === 'verify') this.verify(this.uri)
        else this.confirm()
      })
  }

  @Builder
  private recovery() {
    if (this.recoveryMessage) {
      Text(this.recoveryMessage).fontSize(this.ui.secondary).fontColor(this.ink).width('100%')
        .padding(10).backgroundColor(this.tint).borderRadius(10)
    }
    if (this.tasks.length) {
      Text(this.t('未完成的恢复', 'Unfinished restores') + ' · ' + this.tasks.length)
        .width('100%').fontColor(this.amber).fontSize(this.ui.body).fontWeight(FontWeight.Medium)
      ForEach(this.tasks.slice(0, this.limit), (task: BackupRestoreTask) => {
        Column({ space: 7 }) {
          Text(this.name(task.fileName)).width('100%').maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
            .fontSize(this.ui.secondary).fontColor(this.ink)
          Text(new Date(task.started).toLocaleString() + ' · ' + task.digest.slice(0, 10))
            .width('100%').fontSize(this.ui.caption).fontColor(this.muted)
          Row({ space: 6 }) {
            Button(this.t('选择原包续传', 'Resume from file')).height(this.ui.control).layoutWeight(1)
              .labelStyle({ maxLines: 2, minFontSize: 11, maxFontSize: this.ui.secondary })
              .backgroundColor(this.tint).fontColor(this.blue).enabled(!this.locked())
              .onClick(() => { this.select(task.digest) })
            Button(this.t('移除任务', 'Remove')).height(this.ui.control).layoutWeight(1)
              .labelStyle({ maxLines: 2, minFontSize: 11, maxFontSize: this.ui.secondary })
              .backgroundColor(this.paper).fontColor(this.muted).enabled(!this.locked())
              .onClick(() => { this.forget(task) })
          }.width('100%')
        }.padding(10).width('100%').borderRadius(12).backgroundColor(this.soft)
      }, (task: BackupRestoreTask) => task.digest + ':' + task.started)
    }
    if (this.unlinked.length) {
      Text(this.t('待关联阅读记录', 'Unlinked reading data') + ' · ' + this.unlinked.length)
        .fontSize(this.ui.body).fontColor(this.amber).fontWeight(FontWeight.Medium).width('100%')
      Text(this.t('请先在文献详情中补齐原 PDF，再核对关联。', 'Attach the original PDF in article details before linking.'))
        .fontColor(this.muted).fontSize(this.ui.caption).width('100%')
      ForEach(this.unlinked.slice(0, this.limit), (row: UnlinkedBackupPdf) => {
        Column({ space: 6 }) {
          Text(row.title).fontSize(this.ui.secondary).fontColor(this.ink).width('100%').maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (row.doi) { Text(row.doi).fontSize(this.ui.caption).fontColor(this.muted).width('100%') }
          Text(this.recordSummary(row)).fontSize(this.ui.caption).fontColor(this.muted).width('100%')
          Button(this.t('核对并关联', 'Review and link')).width('100%').height(this.ui.control)
            .fontSize(this.ui.secondary).backgroundColor(this.tint).fontColor(this.blue).enabled(!this.locked())
            .onClick(() => { this.reviewRecord(row) })
        }.padding(10).borderRadius(12).backgroundColor(this.soft).width('100%')
      }, (row: UnlinkedBackupPdf) => row.key + ':' + row.title + ':' + row.doi)
    }
    if (Math.max(this.tasks.length, this.unlinked.length) > this.limit) {
      Button(this.t('显示更多', 'Show more')).fontSize(this.ui.secondary).fontColor(this.blue)
        .backgroundColor(this.tint).width('100%').height(this.ui.control).onClick(() => { this.limit += 20 })
    }
  }

  @Builder
  private library() {
    Row({ space: 10 }) {
      SymbolGlyph($r('sys.symbol.folder')).fontColor([this.blue]).fontSize(32)
      Column({ space: 4 }) {
        Text(this.t('本机文献库', 'Local library')).fontSize(this.ui.title).fontColor(this.ink).fontWeight(FontWeight.Medium)
        Text((this.localCount < 0 ? '—' : String(this.localCount)) + this.t(' 篇文献', ' articles'))
          .fontSize(this.ui.caption).fontColor(this.muted)
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      if (!this.wide()) { this.action((): string => this.t('完整备份', 'Back up'), 'create') }
    }.width('100%')
    if (this.wide()) {
      Row() { this.action((): string => this.t('＋ 创建完整备份', 'Create full backup'), 'create') }.width('100%')
      Divider().color(this.edge)
    }
    this.recovery()
    Row({ space: 8 }) {
      if (this.wide()) {
        Text(this.t('最近的备份', 'Recent backups')).layoutWeight(1).fontSize(this.ui.secondary).fontColor(this.muted)
      } else if (this.recent.length > 0) {
        this.action((): string => this.showRecent ? this.t('收起', 'Hide') : this.t('最近备份', 'Recent'), 'recent')
      }
      this.action((): string => this.t('选择文件', 'Select file'), 'select')
    }.width('100%')
    if (this.wide() || this.showRecent) {
      ForEach(this.recent, (uri: string) => {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.doc_text')).fontSize(17).fontColor([this.blue])
          Text(this.name(uri)).fontSize(this.ui.secondary).fontColor(uri === this.uri ? this.blue : this.ink)
            .layoutWeight(1).maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (uri === this.uri) {
            SymbolGlyph($r('sys.symbol.checkmark_circle')).fontSize(17).fontColor([this.blue])
          }
        }.width('100%').constraintSize({ minHeight: this.ui.control }).padding(10).borderRadius(10)
        .backgroundColor(uri === this.uri ? this.tint : this.paper).focusable(true).accessibilityGroup(true)
        .enabled(!this.locked()).onClick(() => {
          this.receipt = ''
          this.receiptStarted = 0
          this.verify(uri)
        })
      }, (uri: string) => uri)
    }
  }

  @Builder
  private countRow(label: string, value: number) {
    Row({ space: 9 }) {
      Text(label).fontSize(this.ui.body).fontColor(this.ink).layoutWeight(1)
      Text(String(value)).fontSize(this.ui.body).fontWeight(FontWeight.Medium).fontColor(this.ink)
      SymbolGlyph($r('sys.symbol.checkmark_circle')).fontSize(15).fontColor([this.green])
    }.width('100%').constraintSize({ minHeight: 34 })
  }

  @Builder
  private option(key: string, name: string, description: string) {
    Column({ space: 5 }) {
      Text((this.policy === key ? '●  ' : '○  ') + name).fontColor(this.policy === key ? this.blue : this.ink)
        .fontWeight(FontWeight.Medium).fontSize(this.ui.body).width('100%')
      Text(description).width('100%').fontSize(this.ui.caption).fontColor(this.muted)
    }.padding(12).width('100%').borderRadius(10).backgroundColor(this.policy === key ? this.tint : this.paper)
    .border({ width: 1, radius: 10, color: this.policy === key ? this.blue : this.edge })
    .focusable(true).accessibilityGroup(true).accessibilitySelected(this.policy === key)
    .onClick(() => { this.policy = key })
  }

  @Builder
  private verification() {
    Column({ space: 12 }) {
      Text(this.receipt ? this.t('重新核对备份', 'Rechecking backup') : this.t('正在核对备份', 'Checking backup'))
        .width('100%').fontSize(this.ui.title).fontWeight(FontWeight.Medium).fontColor(this.ink)
      Text(this.name(this.uri)).width('100%').fontSize(this.ui.secondary).fontColor(this.muted)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      Column({ space: 10 }) {
        Row({ space: 8 }) {
          Text(LibraryTransferTask.stage(this.checkTask)).layoutWeight(1)
            .fontColor(this.blue).fontSize(this.ui.body).fontWeight(FontWeight.Medium)
          if (LibraryTransferTask.percent(this.checkTask) >= 0) {
            Text(String(LibraryTransferTask.percent(this.checkTask)) + '%')
              .fontSize(this.ui.title).fontWeight(FontWeight.Bold).fontColor(this.blue)
          } else {
            LoadingProgress().width(24).height(24).color(this.blue)
          }
        }.width('100%')
        if (LibraryTransferTask.percent(this.checkTask) >= 0) {
          Progress({ value: LibraryTransferTask.percent(this.checkTask), total: 100, type: ProgressType.Linear })
            .style({ strokeWidth: 6 }).width('100%').color(this.blue).backgroundColor(this.edge)
        }
        if (this.checkTask.bytes > 0 || this.checkTask.size > 0 || this.checkTask.step >= 2) {
          Text(LibraryTransferTask.counts(this.checkTask, this.getUIContext().getHostContext() as Context))
            .width('100%').fontSize(this.ui.body).fontColor(this.ink)
        }
        if (this.checkTask.current) {
          Text(this.checkTask.current).width('100%').fontSize(this.ui.secondary).fontColor(this.muted)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        Text(this.t('已用时间 ', 'Elapsed ') + LibraryTransferTask.elapsed(this.now - this.checkTask.started))
          .width('100%').fontSize(this.ui.caption).fontColor(this.muted)
      }.width('100%').padding(12).borderRadius(12).backgroundColor(this.tint)
      Text(this.t('核对期间不会写入文库。', 'Checking the backup does not change the library.'))
        .width('100%').fontSize(this.ui.caption).fontColor(this.muted)
      if (this.receipt) {
        Text(this.receipt).width('100%').fontSize(this.ui.secondary).fontColor(this.ink)
      }
    }.width('100%').padding(this.ui.gutter)
  }

  @Builder
  private details() {
    if (this.receipt && !this.busy && !this.reviewing) {
      Text(this.receipt).width('100%').fontSize(this.ui.secondary).fontColor(this.ink)
        .padding(12).borderRadius(10).backgroundColor(this.tint).copyOption(CopyOptions.LocalDevice)
      if (this.receiptStarted > 0 && this.receiptStarted === this.task.started && this.task.ended) {
        Button($r('app.string.transfer_ui_details')).fontSize(this.ui.body).height(this.ui.control)
          .fontColor(this.blue).backgroundColor(this.tint).onClick(() => { LibraryTransferTask.show() })
      }
    }
    if (this.uri) {
      Text(this.name(this.uri)).width('100%').fontSize(this.ui.title).fontWeight(FontWeight.Medium).fontColor(this.ink)
    }
    if (this.busy) {
      LoadingProgress().width(32).height(32).color(this.blue)
      if (this.transferring) {
        Text(LibraryTransferTask.stage(this.task)).fontSize(this.ui.secondary).fontColor(this.muted)
        if (this.task.directory && this.task.directory.phase !== 'commit') {
          Text(LibraryTransferTask.counts(this.task, this.getUIContext().getHostContext() as Context))
            .fontSize(this.ui.body).fontColor(this.ink)
          if (this.task.current) {
            Text(this.task.current).fontSize(this.ui.caption).fontColor(this.muted).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '100%' })
          }
        }
        Button($r('app.string.transfer_ui_details')).fontSize(this.ui.body).height(this.ui.control)
          .fontColor(this.blue).backgroundColor(this.tint).onClick(() => { LibraryTransferTask.show() })
      } else {
        Text(this.t('正在处理，请稍候…', 'Working…')).fontSize(this.ui.secondary).fontColor(this.muted)
      }
    } else if (this.message) {
      Text(this.message).fontSize(this.ui.secondary).fontColor(this.red).width('100%')
    } else if (!this.uri) {
      Text(this.t('完整备份包含文献、附件与历史版本、批注、笔记和阅读进度。选择备份文件后可先校验并预览，不会立即恢复。',
        'Back up articles, PDFs and versions, annotations, notes and reading positions. Select a file to verify and preview it first.'))
        .fontSize(this.ui.body).fontColor(this.muted).width('100%')
    } else if (this.receiptStarted && !this.preview.valid) {
      Text(this.t('再次恢复前，请重新校验备份。', 'Verify the backup again before another restore.'))
        .fontSize(this.ui.secondary).fontColor(this.muted).width('100%')
    } else if (this.preview.valid) {
      Text((this.preview.legacy ? this.t('旧版备份 · 可能缺少历史批注和进度', 'Older backup · some history may be unavailable') :
        this.t('完整性校验通过', 'Integrity check passed')) + '  ·  ' + (this.preview.size / 1048576).toFixed(2) + ' MB')
        .fontSize(this.ui.secondary).fontColor(this.preview.legacy || this.preview.missing ? this.amber : this.green)
        .padding(12).borderRadius(10).backgroundColor(this.soft).width('100%')
      if (this.preview.exportedAt > 0 && this.preview.exportedAt < 8640000000000000) {
        Text(this.t('备份时间  ', 'Backed up  ') + new Date(this.preview.exportedAt).toLocaleString())
          .fontSize(this.ui.caption).fontColor(this.muted).width('100%')
      }
      if (this.preview.missing > 0) {
        Text(this.t('备份时不可用的附件数：', 'Attachments unavailable at backup: ') + this.preview.missing)
          .fontColor(this.amber).fontSize(this.ui.secondary).width('100%')
      }
      if (this.preview.unlinked) {
        Text(this.t('待关联阅读记录 ', 'Unlinked records ') + this.preview.unlinked +
          this.t(' · 恢复后请核对原 PDF', ' · Check the original PDF after restore'))
          .fontColor(this.amber).fontSize(this.ui.secondary).width('100%')
      }
      if (this.preview.issues.length) {
        ForEach(this.preview.issues.slice(0, this.issuesShown), (label: string) => {
          Text(label).width('100%').fontSize(this.ui.caption).fontColor(this.ink)
        }, (label: string, index: number) => String(index) + label)
        Button(this.issuesShown >= this.preview.issues.length ? this.t('收起清单', 'Hide list') :
          this.t('查看缺失与待关联清单', 'Show missing and unlinked records'))
          .fontColor(this.blue).backgroundColor(this.tint).height(this.ui.control).width('100%')
          .labelStyle({ maxLines: 2, minFontSize: 11, maxFontSize: this.ui.secondary })
          .onClick(() => { this.issuesShown = this.issuesShown >= this.preview.issues.length ? 0 : this.issuesShown + 20 })
      }
      if (this.reviewing) {
        Text(this.t('预计变化 · 恢复时将再次核对', 'Estimated changes · rechecked at restore'))
          .fontSize(this.ui.body).fontColor(this.ink).width('100%')
        Column() {
          this.countRow(this.t('新增文献', 'New articles'), this.preview.newItems)
          this.countRow(this.t('同一文献有改动', 'Metadata changed'), this.preview.changed)
          this.countRow(this.t('文献信息相同', 'Matching metadata'), this.preview.matched)
          if (this.preview.uncertain) { this.countRow(this.t('需进一步核对', 'Needs review'), this.preview.uncertain) }
        }.width('100%')
        if (this.tasks.some((task: BackupRestoreTask): boolean => task.digest === this.preview.sha256)) {
          this.option('resume', this.t('继续未完成的恢复', 'Resume restore'),
            this.t('按原任务核对，补齐未完成的内容，不覆盖已有数据或执行删除。',
              'Recheck this backup and complete missing content. Existing data and deletions stay untouched.'))
        }
        this.option('add', this.t('保留本机内容', 'Keep local data'),
          this.tasks.some((task: BackupRestoreTask): boolean => task.digest === this.preview.sha256) ?
            this.t('只新增文献并补齐本包上次新增的记录，其他本机文献保持不变。',
              'Add new articles and complete the ones this backup started. Other articles stay unchanged.') :
            this.t('只添加缺少的文献，已有文献保持不变。', 'Add missing articles only.'))
        this.option('fill', this.t('合并缺失内容', 'Fill missing content'),
          this.t('补充缺失字段、附件、笔记和批注，保留已有记录。', 'Fill missing fields, files, notes and annotations.'))
        this.option('', this.t('按原规则恢复', 'Original restore rules'),
          this.t('按修改时间处理版本冲突，可能覆盖已有内容或应用删除记录。', 'Resolve by revision. May overwrite existing records or apply deletions.'))
      } else {
        Column() {
          this.countRow(this.t('文献', 'Articles'), this.preview.items)
          this.countRow(this.t('分类', 'Collections'), this.preview.collections)
          this.countRow(this.t('附件总数', 'All attachments'), this.preview.attachments)
          this.countRow(this.t('主 PDF', 'Primary PDFs'), this.preview.primary)
          this.countRow(this.t('历史 PDF 版本', 'Historical PDFs'), this.preview.history)
          this.countRow(this.t('批注', 'Annotations'), this.preview.annotations)
          this.countRow(this.t('笔记', 'Notes'), this.preview.notes)
          this.countRow(this.t('阅读进度', 'Reading positions'), this.preview.reading)
        }.width('100%')
      }
    }
  }

  build() {
    Column() {
      Row({ space: 9 }) {
        Button('‹').fontSize(24).width(this.ui.control).height(this.ui.control).padding(0)
          .fontColor(this.ink).backgroundColor(Color.Transparent).onClick(() => this.back())
          .accessibilityText(this.t('返回', 'Back'))
        Text(this.reviewing ? this.t('预览恢复', 'Preview restore') : this.t('备份与恢复中心', 'Backup & restore'))
          .fontSize(this.ui.heading).fontWeight(FontWeight.Medium).layoutWeight(1).fontColor(this.ink)
      }.width('100%').constraintSize({ minHeight: this.ui.toolbar }).padding({ left: 6, right: 12 })
      Divider().color(this.edge)
      Row() {
        if (this.wide()) {
          Scroll() {
            Column({ space: 14 }) { this.library() }.width('100%').padding(this.ui.gutter)
          }.width(this.fold.expanded ? '50%' : '39%').height('100%').backgroundColor(this.soft).align(Alignment.Top)
        }
        Column() {
          if (this.checking) {
            Scroll() {
              this.verification()
            }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)
          } else {
            Scroll(this.panel) {
              Column({ space: 12 }) {
                if (!this.wide() && !this.reviewing) { this.library() }
                this.details()
              }.width('100%').padding(this.ui.gutter)
            }.width('100%').layoutWeight(1).align(Alignment.Top)
          }
          if (this.uri && !this.busy) {
            Divider().color(this.edge)
            Row({ space: 8 }) {
              if (this.reviewing) { this.action((): string => this.t('返回', 'Back'), 'back') }
              else { this.action((): string => this.t('重新校验', 'Verify'), 'verify') }
              if (this.preview.valid && this.preview.sha256) {
                this.action((): string => this.reviewing ? (this.policy === 'resume' ? this.t('继续恢复', 'Resume') :
                  this.t('确认恢复', 'Restore')) : this.t('预览恢复', 'Preview'), 'confirm', true)
              }
            }.width('100%').padding(this.heightVp < 340 ? 4 : 12)
          }
        }.layoutWeight(1).height('100%')
      }.layoutWeight(1).width('100%')
    }.width('100%').height('100%').backgroundColor(this.paper)
    .onAreaChange((_old: Area, area: Area) => {
      this.widthVp = Number(area.width)
      this.heightVp = Number(area.height)
    })
  }
}
