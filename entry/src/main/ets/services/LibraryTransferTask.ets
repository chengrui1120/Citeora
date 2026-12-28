import { common } from '@kit.AbilityKit'
import { LibraryTransferProgress, LibraryTransferResult, LibraryTransferService } from './LibraryTransferService'
import { CloudSyncService } from './CloudSyncService'
import { DirectoryProgress } from './StorageService'
import { I18nUtil } from '../utils/I18nUtil'

/** Small value snapshot. No UI, database rows or document grants are retained. */
export class TransferSnapshot {
  kind: string = ''
  file: string = ''
  started: number = 0
  ended: number = 0
  step: number = 0
  stepTimes: number[] = []
  items: number = 0
  files: number = 0
  total: number = -1
  bytes: number = 0
  size: number = -1
  current: string = ''
  directory?: DirectoryProgress
  result: string = ''
  success: boolean = false
  rollingBack: boolean = false
  failed: number = 0
  merged: number = 0
  missing: number = 0
}

export class LibraryTransferTask {
  private static busy(): boolean {
    return AppStorage.get<boolean>('transferBusy') === true ||
      AppStorage.get<boolean>('storageMigrating') === true
  }

  static show(): void {
    AppStorage.setOrCreate<boolean>('transferTaskVisible', true)
    AppStorage.setOrCreate<boolean>('transferTaskOpen', true)
  }

  /** A preview belongs to its panel. A restore belongs to the application.
   * Both observe the same progress events without sharing mutable task state. */
  static observe(task: TransferSnapshot, publish: () => void): LibraryTransferProgress {
    let last: number = 0
    let pending: number = -1
    const flush = (): void => {
      pending = -1
      if (task.ended > 0) return
      last = Date.now()
      // Disposing the view must never roll back a successful write.
      try {
        publish()
      } catch (_ui) {
      }
    }
    return (step: number, items?: number, files?: number, total?: number,
      current?: string, bytes?: number, size?: number, directory?: DirectoryProgress): void => {
      if (task.ended > 0 || task.rollingBack || step < task.step) return
      const now: number = Date.now()
      const detail = step === 3 && task.kind !== 'export' && task.kind !== 'preview' ? directory : undefined
      const sectionChanged = detail?.phase !== task.directory?.phase
      const firstFile = !!detail?.name && !task.current
      // Rollback is exceptional. Keep the failed stage selected so that later
      // stages never appear completed if the import failed halfway through.
      const rollback: boolean = task.kind !== 'export' && step === 4
      const changed: boolean = task.step !== step
      const byteModeChanged: boolean = (task.size > 0 || task.bytes > 0) !== (bytes !== undefined)
      const firstCount: boolean = (task.total <= 0 && (total ?? 0) > 0) || (!task.items && (items ?? 0) > 0)
      if (rollback) {
        task.rollingBack = true
      } else if (changed) {
        task.step = step
        task.stepTimes[step] = now
      }
      task.items = items ?? task.items
      task.files = files ?? task.files
      task.total = total ?? (detail ? task.total : -1)
      task.bytes = bytes ?? 0
      task.size = size ?? -1
      task.directory = undefined
      task.current = rollback ? '' : (current ?? '').slice(0, 512)
      if (detail) {
        const name = (detail.name ?? '').replace(/\\/g, '/').split('/').pop() ?? ''
        task.current = name.replace(/[\r\n\t]/g, ' ').slice(0, 512)
        const done = Number.isSafeInteger(detail.completed) && detail.completed >= 0 ? detail.completed : 0
        task.directory = { phase: detail.phase, completed: done, name: task.current,
          total: Number.isSafeInteger(detail.total) && detail.total >= done ? detail.total : -1 }
      }
      const complete: boolean = detail ? detail.total > 0 && detail.completed === detail.total :
        bytes !== undefined ? bytes === size : items !== undefined && items === total
      const interval = detail ? 60 : 250
      if (!changed && !sectionChanged && !byteModeChanged && !firstCount && !firstFile &&
        now >= last && now - last < interval && !complete) {
        // Flush the latest name even when a long copy follows a burst of
        // small files and no further events arrive for several seconds.
        if (detail && pending === -1) pending = setTimeout(flush, interval - (now - last))
        return
      }
      if (pending !== -1) clearTimeout(pending)
      flush()
    }
  }

  static async run(kind: string, uri: string, context: common.UIAbilityContext,
    work: (progress: LibraryTransferProgress) => Promise<LibraryTransferResult>): Promise<void> {
    if (!uri || LibraryTransferTask.busy()) return
    const task: TransferSnapshot = new TransferSnapshot()
    task.kind = kind
    task.started = Date.now()
    task.stepTimes.push(task.started)
    const name: string = uri.substring(uri.lastIndexOf('/') + 1)
    try {
      task.file = decodeURIComponent(name)
    } catch (_decode) {
      task.file = name
    }
    AppStorage.setOrCreate<boolean>('transferBusy', true)
    // Publish a fresh object each time. A disposed settings component must never
    // be responsible for reporting the result or releasing the operation lock.
    const publish = (): void => {
      AppStorage.setOrCreate<TransferSnapshot>('transferSnapshot', JSON.parse(JSON.stringify(task)) as TransferSnapshot)
    }
    const report = LibraryTransferTask.observe(task, publish)
    try {
      publish()
      LibraryTransferTask.show()
      const result: LibraryTransferResult = await CloudSyncService.withLibraryTransfer(context,
        (): Promise<LibraryTransferResult> => work(report))
      task.success = result.success
      task.result = result.message
      if (kind === 'citeora' && result.success && result.preservedLegacyPdfs > 0) {
        task.result += '\n' + I18nUtil.format(context, $r('app.string.transfer_ui_preserved_pdfs').id,
          String(result.preservedLegacyPdfs))
      }
      task.failed = result.failed
      task.missing = result.missingAttachments
      task.merged = result.merged
      if (kind !== 'export') {
        task.items = result.imported
        task.files = result.attachments
      } else if (result.success && result.archivePath.length > 0) {
        task.result += '\n' + I18nUtil.getString(context, $r('app.string.storage_save_location').id) + result.archivePath
      }
      if (kind === 'zotero') {
        AppStorage.setOrCreate<number>('transferMissingPdf', result.missingAttachments)
        AppStorage.setOrCreate<number>('transferPdfRefs', result.pdfAttachmentReferences)
        AppStorage.setOrCreate<number>('transferLinked', result.missingLinkedAttachments)
        AppStorage.setOrCreate<number>('transferStored', result.missingStoredAttachments)
        AppStorage.setOrCreate<number>('transferExternal', result.missingExternalAttachments)
      }
    } catch (e) {
      task.result = (e as Error).message
    } finally {
      task.ended = Date.now()
      task.rollingBack = false
      task.current = ''
      task.directory = undefined
      AppStorage.setOrCreate<boolean>('transferBusy', false)
      publish()
      if (kind !== 'export') {
        LibraryTransferService.clearImportProgress()
        // Even a failed restore can have committed data before a rollback error.
        const versions: string[] = ['localDataVersion', 'feedDataVersion', 'websiteDataVersion']
        versions.forEach((key: string) => {
          AppStorage.setOrCreate<number>(key, (AppStorage.get<number>(key) ?? 0) + 1)
        })
      }
    }
  }

  static percent(task: TransferSnapshot): number {
    if (task.ended > 0) return task.success ? 100 : -1
    if (task.rollingBack) return -1
    if (task.directory) {
      const part = task.directory
      if (part.phase === 'commit' || part.total <= 0 || part.completed >= part.total) return -1
      return Math.floor(part.completed * 100 / part.total)
    }
    // The percentage describes the current stage only. Completion of a copy
    // is followed by unpacking (import) or destination verification (export).
    if (task.size > 0 && task.bytes < task.size) return Math.floor(task.bytes * 100 / task.size)
    if (task.total <= 0 || task.step !== 2 || task.kind === 'export') return -1
    if (task.items >= task.total) return -1
    return Math.max(0, Math.floor(task.items * 100 / task.total))
  }

  static stages(kind: string): Resource[] {
    if (kind === 'export') {
      return [$r('app.string.transfer_ui_prepare'), $r('app.string.transfer_ui_collect'),
        $r('app.string.transfer_ui_zip'), $r('app.string.transfer_ui_write'), $r('app.string.transfer_ui_verify')]
    }
    if (kind === 'preview') {
      return [$r('app.string.transfer_ui_read'), $r('app.string.transfer_ui_unzip'),
        $r('app.string.transfer_ui_inspect'), $r('app.string.transfer_ui_preview_finish')]
    }
    return [$r('app.string.transfer_ui_read'),
      kind === 'citeora' ? $r('app.string.transfer_ui_unzip') : $r('app.string.transfer_ui_parse'),
      $r('app.string.transfer_ui_import'), $r('app.string.transfer_ui_sync')]
  }

  static stage(task: TransferSnapshot): Resource {
    if (task.rollingBack) return $r('app.string.transfer_ui_rollback')
    switch (task.directory?.phase) {
      case 'folders': return $r('app.string.transfer_ui_folders')
      case 'mirror': return $r('app.string.transfer_ui_mirror')
      case 'trash': return $r('app.string.transfer_ui_trash')
      case 'verify': return $r('app.string.transfer_ui_verify_paths')
      case 'cleanup': return $r('app.string.transfer_ui_cleanup')
      case 'external': return $r('app.string.transfer_ui_external')
      case 'finalize': return $r('app.string.transfer_ui_finalize')
      case 'primary': return $r('app.string.transfer_ui_primary')
      case 'commit': return $r('app.string.transfer_ui_commit')
    }
    return LibraryTransferTask.stages(task.kind)[task.step]
  }

  static counts(task: TransferSnapshot, context: Context): string {
    if (task.rollingBack) return ''
    if (task.directory) {
      const part = task.directory
      if (part.phase === 'commit') return ''
      if (part.total === 0) return I18nUtil.getString(context, $r('app.string.transfer_ui_metadata').id)
      const value: string = String(part.completed) + (part.total > 0 ? ' / ' + part.total : '')
      return I18nUtil.format(context, $r('app.string.transfer_ui_processed').id, value)
    }
    if (task.bytes > 0 || task.size > 0) {
      return LibraryTransferTask.capacity(task.bytes) +
        (task.size > 0 ? ' / ' + LibraryTransferTask.capacity(task.size) : '')
    }
    if (!task.items && !task.files && task.total <= 0) return ''
    const articles = String(task.items) + (task.total > 0 ? ' / ' + task.total : '')
    return I18nUtil.format(context, $r('app.string.transfer_ui_counts').id, articles, String(task.files))
  }

  static capacity(bytes: number): string {
    if (bytes >= 1073741824) return (bytes / 1073741824).toFixed(2) + ' GiB'
    if (bytes >= 1048576) return (bytes / 1048576).toFixed(1) + ' MiB'
    if (bytes >= 1024) return (bytes / 1024).toFixed(1) + ' KiB'
    return String(bytes) + ' B'
  }

  static elapsed(milliseconds: number): string {
    const seconds: number = Math.max(0, Math.floor(milliseconds / 1000))
    return Math.floor(seconds / 60).toString().padStart(2, '0') + ':' + (seconds % 60).toString().padStart(2, '0')
  }
}
