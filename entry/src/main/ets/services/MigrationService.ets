import { common } from '@kit.AbilityKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { DBHelper } from '../model/DBHelper'
import { LiteratureItem } from '../model/LiteratureItem'
import { Attachment } from '../model/Attachment'
import { StorageService } from './StorageService'
import { ManualPdfImportService } from './ManualPdfImportService'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'MigrationService'

interface MigrationSource {
  key: string
  itemId: number
  primary: string
  retained: string
  remove: () => boolean
}

export class MigrationService {
  private static sourceKey(path: string, context: common.UIAbilityContext, foldCase: boolean = true): string {
    let value: string = path.startsWith('file://') ? StorageService.uriToPath(path) : path
    if (!value || value.includes('://')) return ''
    value = value.replace(/\\/g, '/')
    if (!value.startsWith('/') && context.filesDir) value = context.filesDir + '/' + value
    const parts: string[] = []
    const segments: string[] = value.split('/')
    for (let i: number = 0; i < segments.length; i++) {
      if (!segments[i] || segments[i] === '.') continue
      if (segments[i] === '..') {
        if (!parts.length) return ''
        parts.pop()
      } else {
        parts.push(segments[i])
      }
    }
    const key: string = parts.length ? '/' + parts.join('/') : ''
    return foldCase ? key.toLowerCase() : key
  }

  private static async cleanupSources(sources: MigrationSource[], context: common.UIAbilityContext): Promise<void> {
    if (!sources.length) return
    try {
      await DBHelper.cleanupMigrationSources((path: string): string => MigrationService.sourceKey(path, context),
        async (references: Set<string>, primaries: Map<number, string>,
          forget: (path: string) => Promise<void>): Promise<void> => {
          for (let i: number = 0; i < sources.length; i++) {
            const source: MigrationSource = sources[i]
            if (!references.has(source.key) && primaries.get(source.itemId) === source.primary &&
              source.remove() && source.retained) await forget(source.retained)
            if (i % 16 === 15) await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 0) })
          }
        })
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Keeping legacy files after incomplete reference check: ' + (e as Error).message)
    }
  }

  private static canRemove(path: string, context: common.UIAbilityContext, size: number): boolean {
    if (!path || !context.filesDir || size <= 100 || size > ManualPdfImportService.COMPARISON_BLOCK_BYTES ||
      StorageService.isExternalStorage() || path.includes('://')) return false
    const candidate: string = path.startsWith('/') ? path : context.filesDir + '/' + path
    return candidate.startsWith(context.filesDir + '/') && !candidate.replace(/\\/g, '/').split('/').includes('..')
  }

  /**
   * Check if V2 migration is needed.
   * Returns true if migration has not been completed yet
   * AND there are existing articles with filePath data.
   */
  static async needsMigration(): Promise<boolean> {
    if (PreferencesUtil.isMigrationV2Done()) {
      // An item restored from trash can still have an unfinished transfer.
      return DBHelper.hasPendingMigration()
    }
    return await DBHelper.hasLegacyLiteratureFiles()
  }

  /**
   * Run the V2 migration: move files from collection-folder structure
   * to Storage/HEXID/ structure and create Attachment records.
   * Supports incremental: skips items that already have an Attachment.
   */
  static async runMigration(context: common.UIAbilityContext): Promise<number> {
    hilog.info(DOMAIN, TAG, 'runMigration: starting V2 migration')
    let migrated: number = 0
    let skipped: number = 0
    let failed: number = 0

    try {
      const pageSize: number = 100
      const sources: MigrationSource[] = []
      await DBHelper.prepareMigrationCopies()
      let afterId: number = 0
      let articles: Array<LiteratureItem> =
        await DBHelper.queryLiteratureItemsWithFilesAfterId(afterId, pageSize)
      while (articles.length > 0) {
        for (let i: number = 0; i < articles.length; i++) {
          const item: LiteratureItem = articles[i]
          afterId = item.id

          try {
            // A retry can lose access to one staging folder. Keep the failure
            // local to that article so later pages still migrate and publish.
            const existingAttach: Attachment | null = await DBHelper.queryPrimaryAttachment(item.id)
            if (existingAttach !== null) {
              await MigrationService.retryCopy(item, context, true)
              const retained: string = MigrationService.protectedSource(item.filePath, context)
              const ownFile: boolean = !StorageService.isExternalStorage() && !!retained && !!existingAttach.relativePath &&
                MigrationService.sourceKey(retained, context, false) ===
                MigrationService.sourceKey(existingAttach.relativePath, context, false)
              await DBHelper.finishReplacedMigration(item, existingAttach.id, ownFile ? '' : retained)
              skipped++
              continue
            }

            if (item.filePath.length === 0 || item.fileType === 'pdf-fragment-known') {
              skipped++
              continue
            }

            const success: boolean = await MigrationService.migrateItem(item, context, sources)
            if (success) {
              migrated++
            } else if (item.fileType === 'pdf-fragment') {
              skipped++
            } else {
              failed++
            }
          } catch (e) {
            // A known fragment can be rechecked when opened even after the
            // migration completes. Offline storage must not block other rows.
            if (item.fileType === 'pdf-fragment') skipped++
            else failed++
            hilog.error(DOMAIN, TAG, `migrateItem failed for id=${item.id}: ${(e as Error).message}`)
          }
        }
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, 0)
        })
        articles = await DBHelper.queryLiteratureItemsWithFilesAfterId(afterId, pageSize)
      }

      await MigrationService.cleanupSources(sources, context)
      // Publish every successfully migrated attachment even when another item
      // failed; the completion flag still remains false so failures retry.
      const structureSynced: boolean = await StorageService.syncLibraryStructure(context)
      // Never suppress a retry after a partial migration or an unpublished
      // external attachment. Existing attachment rows are skipped safely on
      // the next run, so this remains incremental.
      await PreferencesUtil.setMigrationV2DoneAndWait(failed === 0 && structureSynced)
      if (!structureSynced && failed === 0) failed++
      hilog.info(DOMAIN, TAG,
        `runMigration: done. migrated=${migrated}, skipped=${skipped}, failed=${failed}`)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `runMigration failed: ${(e as Error).message}`)
    }

    return migrated
  }

  private static protectedSource(path: string, context: common.UIAbilityContext): string {
    const key: string = MigrationService.sourceKey(path, context)
    const base: string = context.filesDir ? MigrationService.sourceKey(context.filesDir, context) : ''
    if (!base || !key.startsWith(base + '/')) return ''
    if (key.startsWith(base + '/storage/')) {
      // The foreground orphan sweep also removes legacy HEXID/temp_ folders.
      // Store their physical sandbox path before clearing the article pointer.
      return MigrationService.sourceKey(path, context, false)
    }
    return key.startsWith(base + '/collections/') || key.startsWith(base + '/citeora/') ? path : ''
  }

  private static async retryCopy(item: LiteratureItem, context: common.UIAbilityContext,
    separate: boolean, pending?: Attachment | null): Promise<Attachment | null> {
    const row: Attachment | null = pending === undefined ? await DBHelper.pendingMigrationCopy(item) : pending
    if (!row) return null
    const saved: string = await DBHelper.migrationCopyPath(row)
    const path: string = StorageService.resolveIncomingFilePath(row.relativePath, context, true, true)
    if (!saved || path !== saved || !/^[0-9a-f]{8}$/i.test(row.id) ||
      row.relativePath !== 'Storage/' + row.id + '/' + row.fileName || await DBHelper.queryAttachmentById(row.id)) {
      // Never rebind an old journal entry to a different root or a folder
      // that acquired a metadata marker while the application was closed.
      await DBHelper.archiveMigrationCopy(item.id)
      return null
    }
    if (!separate) return row
    await DBHelper.releaseMigrationCopy(row, true, pending ? item.filePath : '')
    return null
  }

  /**
   * Migrate a single item from old filePath to new HEXID-based storage.
   * Returns true on success.
   */
  static async migrateItem(item: LiteratureItem, context: common.UIAbilityContext,
    sources?: MigrationSource[]): Promise<boolean> {
    if (item.fileType === 'pdf-fragment-known') return false
    if (!sources) await DBHelper.prepareMigrationCopies()
    const oldFilePath: string = StorageService.resolveLegacyFilePath(item.filePath, context, '', false, item.id)
    if (oldFilePath.length === 0) {
      // Only a confirmed missing original warrants a separate recovery
      // record. A provider denying access must keep the original retry.
      const staged: Attachment | null = await DBHelper.pendingMigrationCopy(item)
      if (staged && await DBHelper.confirmMissingSource(item, staged,
        StorageService.legacySourceMissing(item.filePath, context))) {
        await MigrationService.retryCopy(item, context, true, staged)
      }
      hilog.warn(DOMAIN, TAG, `migrateItem: old file temporarily inaccessible: ${item.filePath}`)
      // Preserve the only source pointer. External media or its permission can
      // become available again, and the next incremental migration must retry.
      return false
    }

    const staged: Attachment | null = await DBHelper.pendingMigrationCopy(item)
    if (staged) await DBHelper.confirmMissingSource(item, staged, false)
    let original: fs.Stat
    try {
      original = fs.statSync(oldFilePath)
    } catch (_offline) {
      return false
    }
    // A recovery path is a pointer for manual inspection, not proof of a
    // usable PDF. Do not turn a rejected browser download into a primary.
    if (await ManualPdfImportService.isUnverifiedRecovery(item, oldFilePath)) {
      if (item.fileType !== 'pdf-fragment' && await DBHelper.markRecoveryFragment(item)) {
        item.fileType = 'pdf-fragment'
      }
      return false
    }

    const sameSource = (): boolean => {
      try {
        return StorageService.resolveLegacyFilePath(item.filePath, context, '', false, item.id) === oldFilePath &&
          ManualPdfImportService.sameSnapshot(original, fs.statSync(oldFilePath))
      } catch (_offline) {
        return false
      }
    }
    if (!sameSource()) return false

    // Determine file name — extract from old path
    const fileName: string = StorageService.getFileNameFromUri(oldFilePath)
    const safeFileName: string = fileName.length > 0 ? fileName : 'original.pdf'

    // Reuse a previously unverified copy only after rechecking its bytes.
    // Do not write a second file on every retry of a read-denied directory.
    let pending: Attachment | null = await MigrationService.retryCopy(item, context, false, staged)
    if (pending) {
      const path: string = await DBHelper.migrationCopyPath(pending)
      if (path === oldFilePath) {
        await DBHelper.releaseMigrationCopy(pending, false)
        pending = null
      } else {
        const digest: string = await StorageService.sha256File(path, true)
        const sourceDigest: string = await StorageService.sha256File(oldFilePath, true)
        if (!/^[a-f0-9]{64}$/.test(digest) || !/^[a-f0-9]{64}$/.test(sourceDigest) || !sameSource()) return false
        if (digest !== sourceDigest || pending.fileName !== safeFileName || pending.fileSize !== original.size) {
          await DBHelper.releaseMigrationCopy(pending, true)
          pending = null
        }
      }
    }
    // The old file may have returned after an automatic recovery was
    // already exposed. Reuse it only while both copies are still identical.
    let returningPath: string = ''
    if (!pending && !staged) {
      const recovery: Attachment | null = await DBHelper.pendingMigrationCopy(item, true)
      if (recovery && recovery.fileName === safeFileName && recovery.fileSize === original.size &&
        recovery.relativePath === 'Storage/' + recovery.id + '/' + safeFileName) {
        const saved: string = await DBHelper.migrationCopyPath(recovery)
        let digest: string = ''
        try {
          const path: string = StorageService.resolveIncomingFilePath(recovery.relativePath, context, true, true)
          if (path && path !== oldFilePath && path === saved) {
            digest = await StorageService.sha256File(path, true)
          }
        } catch (_offline) {
          // A separate recovery may be unreadable. Keep it and migrate the
          // returned source independently, with the usual copy verification.
          hilog.warn(DOMAIN, TAG, 'Keeping inaccessible recovery for item ' + item.id)
        }
        if (/^[a-f0-9]{64}$/.test(digest) && digest === await StorageService.sha256File(oldFilePath, true) && sameSource()) {
          pending = recovery
          returningPath = saved
        }
      }
    }
    const hexId: string = pending ? pending.id : await StorageService.generateHexId()
    const attachment: Attachment | null = pending ?? await StorageService.saveFileToHexStorage(
      hexId, oldFilePath, safeFileName, item.id, context)

    if (attachment === null) {
      hilog.error(DOMAIN, TAG, `migrateItem: failed to save to hex storage for id=${item.id}`)
      return false
    }

    let copy: string = ''
    let copied: fs.Stat | null = null
    const sameCopy = (): boolean => {
      try {
        return copied !== null && !!copy && copy !== oldFilePath &&
          StorageService.resolveIncomingFilePath(attachment.relativePath, context, true, true) === copy &&
          ManualPdfImportService.sameSnapshot(copied, fs.statSync(copy))
      } catch (_offline) {
        return false
      }
    }
    // Providers can report identical timestamps even for in-place edits.
    // Compare the open files without a yield at both destructive boundaries.
    const sameBytes = (): boolean => {
      return sameSource() && sameCopy() &&
        ManualPdfImportService.sameRecoveryBytes(oldFilePath, copy, original.size) &&
        sameSource() && sameCopy()
    }
    let copyDigest: string = ''
    const retained: string = MigrationService.protectedSource(oldFilePath, context)
    try {
      copy = StorageService.resolveIncomingFilePath(attachment.relativePath, context, true, true)
      if (!copy || (pending && copy !== await DBHelper.migrationCopyPath(pending))) {
        throw new Error('Pending migration storage changed')
      }
      copied = fs.statSync(copy)
      copyDigest = await StorageService.sha256File(copy, true)
      if (copied.size !== original.size || copied.size !== attachment.fileSize ||
        !sameSource() || !sameCopy() || !/^[a-f0-9]{64}$/.test(copyDigest) ||
        copyDigest !== await StorageService.sha256File(oldFilePath, true)) {
        throw new Error('Legacy PDF copy cannot be verified')
      }
      await DBHelper.commitMigratedAttachment(attachment, item, (finalCheck: boolean): boolean =>
        finalCheck ? sameBytes() : sameSource() && sameCopy(), retained, returningPath)
    } catch (e) {
      // Only remove our own unpublished copy. A provider can replace either
      // path while the filesystem or writer queue yields.
      if (!pending && copyDigest && sameCopy() && MigrationService.canRemove(copy, context, attachment.fileSize) &&
        await StorageService.sha256File(copy, true).catch((): string => '') === copyDigest &&
        !await DBHelper.queryAttachmentById(attachment.id) && sameCopy() &&
        MigrationService.canRemove(copy, context, attachment.fileSize)) {
        if (!StorageService.discardIncomingFile(attachment.relativePath, context)) {
          await DBHelper.rememberMigrationCopy(item, attachment, copy)
        }
      } else if (!pending && !await DBHelper.queryAttachmentById(attachment.id)) {
        await DBHelper.rememberMigrationCopy(item, attachment, copy)
      }
      hilog.error(DOMAIN, TAG,
        `migrateItem: database commit failed for ${item.id}: ${(e as Error).message}`)
      return false
    }

    // A provider can edit an already-read block without changing stat.
    // Automatically unlink only single-block copies inside the private root.
    const key: string = MigrationService.sourceKey(oldFilePath, context)
    if (key && MigrationService.canRemove(oldFilePath, context, original.size)) {
      const entry: MigrationSource = {
        key: key, itemId: item.id, primary: attachment.id + '/' + attachment.relativePath, retained: retained,
        remove: (): boolean => {
          try {
            if (!StorageService.isExternalStorage() && sameBytes()) {
              fs.unlinkSync(oldFilePath)
              return true
            }
          } catch (_offline) {
            // The new copy is already committed. Leave the old path intact.
          }
          return false
        }
      }
      if (sources) sources.push(entry)
      else await MigrationService.cleanupSources([entry], context)
    }

    hilog.info(DOMAIN, TAG, `migrateItem: migrated item ${item.id} → hexId=${hexId}`)
    return true
  }

  /**
   * Check integrity of all Attachment records.
   * Verifies that the Storage/HEXID/ directory exists for each Attachment.
   * Returns an array of Attachment objects whose files are missing.
   */
  static async integrityCheck(context: common.UIAbilityContext): Promise<Array<Attachment>> {
    const missing: Array<Attachment> = []
    try {
      const isExternal: boolean = StorageService.isExternalStorage()
      const pageSize: number = 200
      let afterId: string = ''
      let checked: number = 0
      let attachments: Array<Attachment> = await DBHelper.queryAllAttachmentsAfterId(afterId, pageSize)
      while (attachments.length > 0) {
        for (let i: number = 0; i < attachments.length; i++) {
        const attachment: Attachment = attachments[i]
        const fullPath: string = StorageService.resolveAttachmentPath(attachment, context)

        if (fullPath.length === 0) {
          missing.push(attachment)
          continue
        }

        let exists: boolean = false
        if (isExternal) {
          try {
            await fs.access(fullPath)
            exists = true
          } catch (_e) {
            exists = false
          }
        } else {
          exists = fs.accessSync(fullPath)
        }

        if (!exists) {
          missing.push(attachment)
          hilog.warn(DOMAIN, TAG, `integrityCheck: missing file for attachment ${attachment.id} at ${fullPath}`)
        }
        }
        checked += attachments.length
        afterId = attachments[attachments.length - 1].id
        attachments = await DBHelper.queryAllAttachmentsAfterId(afterId, pageSize)
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, 0)
        })
      }

      hilog.info(DOMAIN, TAG, `integrityCheck: ${checked} attachments checked, ${missing.length} missing`)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `integrityCheck failed: ${(e as Error).message}`)
    }
    return missing
  }
}
