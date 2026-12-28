import { common } from '@kit.AbilityKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { DBHelper } from '../model/DBHelper'
import { StorageService } from './StorageService'
import { PdfTextCache } from '../utils/PdfTextCache'
import { Attachment } from '../model/Attachment'

const DOMAIN: number = 0xA000
const TAG: string = 'TrashService'
const TRASH_RETENTION_MS: number = 30 * 24 * 60 * 60 * 1000

export class TrashCleanupResult {
  deleted: number = 0
  failed: number = 0
  // Subset of deleted records whose files could not all be removed.
  pendingFiles: number = 0
  syncFailed: boolean = false
}

/** Coordinates the virtual trash state with canonical and external file storage. */
export class TrashService {
  private static cleanupRunning: boolean = false

  static async moveToTrash(itemId: number, context: common.UIAbilityContext,
    onCommitted?: () => void): Promise<boolean> {
    if (!await StorageService.ensureRecoverableItemFiles(itemId, context)) {
      throw new Error('无法保留待删除文献的 PDF，已取消移入回收站')
    }
    try {
      await DBHelper.moveLiteratureItemToTrash(itemId)
    } catch (e) {
      // The item is still active; a sync removes any just-created external
      // trash copy after verifying its normal category copy.
      await StorageService.syncLibraryStructure(context)
      throw new Error((e as Error).message)
    }
    // The row has left the active library. Updating the view must not wait
    // for all directory mirrors, or prevent their cleanup if the view closed.
    try {
      onCommitted?.()
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'Trash view notification failed: ' + (e as Error).message)
    }
    try {
      return await StorageService.syncLibraryStructure(context)
    } catch (e) {
      // The move already committed. Only the external mirror is pending.
      hilog.warn(DOMAIN, TAG, 'Trash directory sync deferred: ' + (e as Error).message)
      return false
    }
  }

  /** Apply a newer cloud tombstone without creating a second local delete
   * event. Files are still preserved under the normal 30-day trash policy. */
  static async moveToTrashFromCloud(
    itemId: number,
    deletedAt: number,
    context: common.UIAbilityContext
  ): Promise<boolean> {
    if (!await StorageService.ensureRecoverableItemFiles(itemId, context)) {
      throw new Error('无法保留云端删除文献的 PDF，已取消同步删除')
    }
    await DBHelper.moveLiteratureItemToTrashFromCloud(itemId, deletedAt)
    return await StorageService.syncLibraryStructure(context)
  }

  static async restore(itemId: number, context: common.UIAbilityContext): Promise<boolean> {
    const root: string = StorageService.isExternalStorage?.() ? StorageService.getStorageUri() : ''
    if (root) await StorageService.prepareLegacyTrashRestore(itemId, root)
    await DBHelper.restoreLiteratureItemFromTrash(itemId, root)
    return await StorageService.syncLibraryStructure(context, undefined, undefined, itemId, root)
  }

  static async permanentlyDelete(
    itemId: number,
    context: common.UIAbilityContext,
    syncAfter: boolean = true,
    expectedDeletedAt?: number,
    report?: TrashCleanupResult
  ): Promise<boolean> {
    const item = await DBHelper.queryLiteratureItemById(itemId)
    // A hard deletion is deliberately restricted to items already in trash.
    if (item === null || item.deletedAt <= 0 ||
      (expectedDeletedAt !== undefined && item.deletedAt !== expectedDeletedAt)) {
      hilog.warn(DOMAIN, TAG, `refused permanent deletion outside trash: ${itemId}`)
      return false
    }
    // Ensure a verified recovery copy exists before the database transaction.
    // The DB owns the logical delete; file cleanup is post-commit and retryable
    // by orphan cleanup, so a DB failure can never destroy the only PDF copy.
    const purgeDigests: Map<string, string> = new Map<string, string>()
    const recoverable: boolean = await StorageService.ensureRecoverableItemFiles(itemId, context, true, purgeDigests)
    if (!recoverable) {
      hilog.warn(DOMAIN, TAG, `permanent deletion deferred because files are not recoverable: ${itemId}`)
      return false
    }
    const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(itemId)
    if (attachments.length !== Number(purgeDigests.get('count') ?? '0') ||
      attachments.some((row: Attachment): boolean => !purgeDigests.has(row.id) ||
        purgeDigests.get('row:' + row.id) !== JSON.stringify(row))) return false
    const release: Array<() => void> = []
    try {
      for (const row of attachments) release.push(StorageService.reserveImportDirectory(row.id))
      return await TrashService.deleteSnapshot(itemId, item.deletedAt, context, syncAfter, attachments,
        purgeDigests, report)
    } finally {
      for (const finish of release) finish()
    }
  }

  private static async deleteSnapshot(itemId: number, deletedAt: number, context: common.UIAbilityContext,
    syncAfter: boolean, attachments: Attachment[], purgeDigests: Map<string, string>,
    report?: TrashCleanupResult): Promise<boolean> {
    // Reserve the private directory before the DB row can disappear. A
    // crash, failed cache operation or a root switch must not let a later
    // orphan sweep remove bytes which were never checked after commit.
    const guard: string = itemId + ':' + deletedAt
    const guarded: Map<string, string> = new Map<string, string>()
    const plans: Map<string, string> = new Map<string, string>()
    let committed: boolean = false
    try {
      for (const attachment of attachments) {
        const plan: string | undefined = purgeDigests.get('plan:' + attachment.id)
        if (plan) plans.set(attachment.id, plan)
        guarded.set(attachment.id, await DBHelper.guardPrivatePurge(attachment.id, guard))
      }
      committed = await DBHelper.permanentlyDeleteLiteratureItem(itemId, deletedAt,
        undefined, undefined, undefined, attachments, plans)
      if (!committed) return false
    } finally {
      if (!committed) {
        for (const key of guarded.values()) await DBHelper.cancelPrivatePurge(key, guard, itemId)
      }
    }
    let filesDeleted: boolean = true
    const finished: Attachment[] = []
    for (let i: number = 0; i < attachments.length; i++) {
      if (!await StorageService.deleteAttachmentFiles(attachments[i], context, '', undefined, purgeDigests, guard)) {
        filesDeleted = false
      } else if (guarded.has(attachments[i].id)) {
        finished.push(attachments[i])
      }
    }
    try {
      await PdfTextCache.remove(context, itemId)
      if (filesDeleted && !await StorageService.deleteItemFiles(itemId, context, true)) filesDeleted = false
    } catch (_offline) {
      filesDeleted = false
    }
    // Keep the reservation through the final asynchronous item cleanup.
    // A DB lookup failure here cannot undo a committed deletion. Retry once
    // before leaving the guard in place for an unavailable provider.
    for (const row of finished) {
      for (let attempt: number = 0; attempt < 2; attempt++) {
        try {
          const reserved: Set<string> = await DBHelper.migrationReservedPaths(row.id, row.itemId, false, '', true)
          const clear: () => boolean = (): boolean => StorageService.privatePurgeClear(row, context, reserved)
          if (!await DBHelper.releasePrivatePurge(row.id, guard, clear)) filesDeleted = false
          break
        } catch (_offline) {
          if (attempt === 1) filesDeleted = false
        }
      }
    }
    if (syncAfter) {
      try {
        if (!await StorageService.syncLibraryStructure(context)) filesDeleted = false
      } catch (_offline) {
        filesDeleted = false
      }
    }
    if (!filesDeleted) {
      if (report) report.pendingFiles++
      hilog.warn(DOMAIN, TAG, `database item deleted; orphan file cleanup deferred: ${itemId}`)
    }
    return true
  }

  static async emptyTrash(context: common.UIAbilityContext): Promise<TrashCleanupResult> {
    return TrashService.deleteThrough(context, Number.MAX_SAFE_INTEGER)
  }

  private static async deleteThrough(
    context: common.UIAbilityContext, cutoff: number
  ): Promise<TrashCleanupResult> {
    const result: TrashCleanupResult = new TrashCleanupResult()
    const pageSize: number = 100
    let beforeDate: number = 0
    let beforeId: number = 0
    while (true) {
      const page = await DBHelper.queryTrashedLiteratureItemsKeysetPage(beforeDate, beforeId, pageSize, cutoff)
      if (page.length === 0) break
      // Advance past attempted rows, even when a whole page could not be removed.
      beforeDate = page[page.length - 1].deletedAt
      beforeId = page[page.length - 1].id
      for (let i: number = 0; i < page.length; i++) {
        try {
          if (await TrashService.permanentlyDelete(page[i].id, context, false, page[i].deletedAt, result)) result.deleted++
          else result.failed++
        } catch (e) {
          result.failed++
          hilog.warn(DOMAIN, TAG, `trash item ${page[i].id} cleanup failed: ${(e as Error).message}`)
        }
      }
      if (page.length < pageSize) break
    }
    if (result.deleted > 0) {
      try {
        if (!await StorageService.syncLibraryStructure(context)) result.syncFailed = true
      } catch (_offline) {
        result.syncFailed = true
      }
    }
    return result
  }

  static async cleanupExpired(context: common.UIAbilityContext): Promise<TrashCleanupResult> {
    let result: TrashCleanupResult = new TrashCleanupResult()
    if (TrashService.cleanupRunning) return result
    TrashService.cleanupRunning = true
    try {
      const expireBefore: number = Date.now() - TRASH_RETENTION_MS
      result = await TrashService.deleteThrough(context, expireBefore)
      // Sweep AI text-cache files whose article is gone (covers hard deletes
      // outside this service: import rollbacks, transfer overwrites).
      const pruned: number = await PdfTextCache.pruneOrphans(context)
      if (pruned > 0) {
        hilog.info(DOMAIN, TAG, `pruned ${pruned} orphan pdf-text cache files`)
      }
      hilog.info(DOMAIN, TAG, `expired trash cleanup: deleted=${result.deleted}, failed=${result.failed}`)
    } catch (e) {
      result.failed++
      hilog.error(DOMAIN, TAG, `cleanupExpired failed: ${(e as Error).message}`)
    } finally {
      TrashService.cleanupRunning = false
    }
    return result
  }
}
