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
}

/** Coordinates the virtual trash state with canonical and external file storage. */
export class TrashService {
  private static cleanupRunning: boolean = false

  static async moveToTrash(itemId: number, context: common.UIAbilityContext): Promise<boolean> {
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
    // External mode keeps the recovery PDF under .citeora-trash, never in the
    // private files sandbox. Syncing removes its former category mirrors.
    return await StorageService.syncLibraryStructure(context)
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
    await DBHelper.restoreLiteratureItemFromTrash(itemId)
    return await StorageService.syncLibraryStructure(context)
  }

  static async permanentlyDelete(
    itemId: number,
    context: common.UIAbilityContext,
    syncAfter: boolean = true
  ): Promise<boolean> {
    const item = await DBHelper.queryLiteratureItemById(itemId)
    // A hard deletion is deliberately restricted to items already in trash.
    if (item === null || item.deletedAt <= 0) {
      hilog.warn(DOMAIN, TAG, `refused permanent deletion outside trash: ${itemId}`)
      return false
    }
    // Ensure a verified recovery copy exists before the database transaction.
    // The DB owns the logical delete; file cleanup is post-commit and retryable
    // by orphan cleanup, so a DB failure can never destroy the only PDF copy.
    const recoverable: boolean = await StorageService.ensureRecoverableItemFiles(itemId, context)
    if (!recoverable) {
      hilog.warn(DOMAIN, TAG, `permanent deletion deferred because files are not recoverable: ${itemId}`)
      return false
    }
    const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(itemId)
    await DBHelper.permanentlyDeleteLiteratureItem(itemId)
    await PdfTextCache.remove(context, itemId)
    let filesDeleted: boolean = true
    for (let i: number = 0; i < attachments.length; i++) {
      if (!await StorageService.deleteAttachmentFiles(attachments[i], context)) filesDeleted = false
    }
    if (!await StorageService.deleteItemFiles(itemId, context)) filesDeleted = false
    if (!filesDeleted) {
      hilog.warn(DOMAIN, TAG, `database item deleted; orphan file cleanup deferred: ${itemId}`)
    }
    if (syncAfter) await StorageService.syncLibraryStructure(context)
    return true
  }

  static async emptyTrash(context: common.UIAbilityContext): Promise<TrashCleanupResult> {
    const result: TrashCleanupResult = new TrashCleanupResult()
    const pageSize: number = 100
    let page = await DBHelper.queryTrashedLiteratureItemsPage(0, pageSize)
    while (page.length > 0) {
      let deletedThisPage: number = 0
      for (let i: number = 0; i < page.length; i++) {
        if (await TrashService.permanentlyDelete(page[i].id, context, false)) {
          result.deleted++
          deletedThisPage++
        }
        else result.failed++
      }
      if (deletedThisPage === 0) break
      // Deleting the first page advances the remaining rows to offset zero.
      page = await DBHelper.queryTrashedLiteratureItemsPage(0, pageSize)
    }
    if (result.deleted > 0) await StorageService.syncLibraryStructure(context)
    return result
  }

  static async cleanupExpired(context: common.UIAbilityContext): Promise<TrashCleanupResult> {
    const result: TrashCleanupResult = new TrashCleanupResult()
    if (TrashService.cleanupRunning) return result
    TrashService.cleanupRunning = true
    try {
      const expireBefore: number = Date.now() - TRASH_RETENTION_MS
      const pageSize: number = 100
      let ids: Array<number> = await DBHelper.queryExpiredTrashItemIdsPage(
        expireBefore, 0, 0, pageSize)
      while (ids.length > 0) {
        let deletedThisPage: number = 0
        for (let i: number = 0; i < ids.length; i++) {
          if (await TrashService.permanentlyDelete(ids[i], context, false)) {
            result.deleted++
            deletedThisPage++
          }
          else result.failed++
        }
        // Successfully removed rows disappear; failed rows remain. Fetching the
        // first bounded page again avoids unbounded materialization.
        if (ids.length < pageSize || deletedThisPage === 0) break
        ids = await DBHelper.queryExpiredTrashItemIdsPage(expireBefore, 0, 0, pageSize)
      }
      if (result.deleted > 0) await StorageService.syncLibraryStructure(context)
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
