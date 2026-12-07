import { common } from '@kit.AbilityKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { DBHelper } from '../model/DBHelper'
import { LiteratureItem } from '../model/LiteratureItem'
import { Attachment } from '../model/Attachment'
import { StorageService } from './StorageService'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { hilog } from '@kit.PerformanceAnalysisKit'

const DOMAIN: number = 0xA000
const TAG: string = 'MigrationService'

export class MigrationService {
  /**
   * Check if V2 migration is needed.
   * Returns true if migration has not been completed yet
   * AND there are existing articles with filePath data.
   */
  static async needsMigration(): Promise<boolean> {
    if (PreferencesUtil.isMigrationV2Done()) {
      return false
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
      let afterId: number = 0
      let articles: Array<LiteratureItem> =
        await DBHelper.queryLiteratureItemsWithFilesAfterId(afterId, pageSize)
      while (articles.length > 0) {
        for (let i: number = 0; i < articles.length; i++) {
          const item: LiteratureItem = articles[i]
          afterId = item.id

          // Skip if already migrated (has an Attachment record)
          const existingAttach: Attachment | null = await DBHelper.queryPrimaryAttachment(item.id)
          if (existingAttach !== null) {
            await DBHelper.updateLocalArticleFilePath(item.id, '')
            skipped++
            continue
          }

          if (item.filePath.length === 0) {
            skipped++
            continue
          }

          try {
            const success: boolean = await MigrationService.migrateItem(item, context)
            if (success) {
              migrated++
            } else {
              failed++
            }
          } catch (e) {
            failed++
            hilog.error(DOMAIN, TAG, `migrateItem failed for id=${item.id}: ${(e as Error).message}`)
          }
        }
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, 0)
        })
        articles = await DBHelper.queryLiteratureItemsWithFilesAfterId(afterId, pageSize)
      }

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

  /**
   * Migrate a single item from old filePath to new HEXID-based storage.
   * Returns true on success.
   */
  static async migrateItem(item: LiteratureItem, context: common.UIAbilityContext): Promise<boolean> {
    const oldFilePath: string = StorageService.resolveLegacyFilePath(item.filePath, context)
    if (oldFilePath.length === 0) {
      hilog.warn(DOMAIN, TAG, `migrateItem: old file temporarily inaccessible: ${item.filePath}`)
      // Preserve the only source pointer. External media or its permission can
      // become available again, and the next incremental migration must retry.
      return false
    }

    // Generate HEXID
    const hexId: string = await StorageService.generateHexId()

    // Determine file name — extract from old path
    const fileName: string = StorageService.getFileNameFromUri(oldFilePath)
    const safeFileName: string = fileName.length > 0 ? fileName : 'original.pdf'

    // Save to new HEXID location
    const attachment: Attachment | null = await StorageService.saveFileToHexStorage(
      hexId, oldFilePath, safeFileName, item.id, context
    )

    if (attachment === null) {
      hilog.error(DOMAIN, TAG, `migrateItem: failed to save to hex storage for id=${item.id}`)
      return false
    }

    try {
      // Commit the attachment row and old-path cleanup together. If either DB
      // write fails, remove the new staging copy so the migration can retry.
      await DBHelper.commitMigratedAttachment(attachment)
    } catch (e) {
      await StorageService.deleteAttachmentFiles(attachment, context)
      hilog.error(DOMAIN, TAG,
        `migrateItem: database commit failed for ${item.id}: ${(e as Error).message}`)
      return false
    }

    // Try to delete the old file (non-fatal if fails)
    try {
      await fs.unlink(oldFilePath)
    } catch (_e) {
      // Non-fatal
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
