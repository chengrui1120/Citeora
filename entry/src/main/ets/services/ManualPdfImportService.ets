import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { AsyncHasher, Sha256Compat } from '../utils/Sha256Compat'
import { Attachment } from '../model/Attachment'
import { Collection } from '../model/Collection'
import { BibtexSaveResult, DBHelper, PdfVersionSwitch } from '../model/DBHelper'
import { LiteratureItem } from '../model/LiteratureItem'
import { ReadStatus } from '../model/ReadStatus'
import { StorageService } from './StorageService'

const DOMAIN: number = 0xA000
const TAG: string = 'ManualPdfImportService'

export class ManualPdfImportResult {
  imported: number = 0
  duplicates: number = 0
  failed: number = 0
  cancelled: boolean = false
  syncFailed: boolean = false
  recoveryMessage: string = ''
  firstArticleId: number = 0
  errorMessage: string = ''
  sourceLinks: Array<PdfImportSourceLink> = []
}

export class PdfImportSourceLink {
  sourceUri: string = ''
  articleId: number = 0
}

class StagedPdfImport {
  item: LiteratureItem = new LiteratureItem()
  attachment: Attachment | null = null
  link: BibtexSaveResult = { id: 0, created: true, linked: false }
}

class ExistingPdfCandidate {
  attachment: Attachment = new Attachment()
  path: string = ''
}

/** Imports user-selected PDFs as local literature records. */
export class ManualPdfImportService {
  static async pickAndImport(
    collectionId: number,
    context: common.UIAbilityContext
  ): Promise<ManualPdfImportResult> {
    const result: ManualPdfImportResult = new ManualPdfImportResult()
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions()
      options.maxSelectNumber = 50
      options.fileSuffixFilters = ['PDF (*.pdf)|.pdf']
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context)
      const uris: Array<string> = await documentPicker.select(options)
      if (uris.length === 0) {
        result.cancelled = true
        return result
      }
      return await ManualPdfImportService.importUris(uris, collectionId, context)
    } catch (e) {
      const message: string = (e as BusinessError).message
      hilog.error(DOMAIN, TAG, `pickAndImport failed: ${message}`)
      result.failed = 1
      result.errorMessage = message
      return result
    }
  }

  /** Select one PDF and attach it to an existing literature record. */
  static async pickAndAttachToArticle(
    articleId: number,
    context: common.UIAbilityContext,
    review?: (item: LiteratureItem, previous: Attachment, incoming: Attachment) => Promise<PdfVersionSwitch | null>,
    migrate?: (item: LiteratureItem, context: common.UIAbilityContext) => Promise<boolean>
  ): Promise<ManualPdfImportResult> {
    const result: ManualPdfImportResult = new ManualPdfImportResult()
    let newAttachment: Attachment | null = null
    let expectedDoi: string = ''
    try {
      const article: LiteratureItem | null = await DBHelper.queryLiteratureItemById(articleId)
      if (article === null) {
        result.failed = 1
        result.errorMessage = 'Target literature does not exist'
        return result
      }
      expectedDoi = article.doi
      let current: Attachment[] = await DBHelper.queryAttachmentsByItemId(articleId)
      let oldAttachment: Attachment | null = current.find((row: Attachment): boolean => row.isPrimary) ?? null
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions()
      options.maxSelectNumber = 1
      options.fileSuffixFilters = ['PDF (*.pdf)|.pdf']
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context)
      const uris: Array<string> = await documentPicker.select(options)
      if (uris.length === 0) {
        result.cancelled = true
        return result
      }
      const sourceUri: string = uris[0]
      if (!ManualPdfImportService.isValidPdfFile(sourceUri)) {
        throw new Error('The selected file is not a valid PDF')
      }

      if (review && !oldAttachment && article.filePath) {
        if (!migrate || !await migrate(article, context)) throw new Error('无法保留旧版，请检查原 PDF 存储权限')
        current = await DBHelper.queryAttachmentsByItemId(articleId)
        oldAttachment = current.find((row: Attachment): boolean => row.isPrimary) ?? null
        if (!oldAttachment) throw new Error('无法确认当前 PDF 版本，请刷新后重试')
      }
      const hexId: string = await StorageService.generateHexId()
      const title = review && oldAttachment ? ManualPdfImportService.titleFromUri(sourceUri) : article.title
      let fileName: string = StorageService.buildPdfFileName(title)
      // The old published file remains readable until cleanup succeeds.
      // Two distinct rows must not resolve to that same external file.
      if (current.some((row: Attachment): boolean => row.fileName.toLowerCase() === fileName.toLowerCase())) {
        fileName = StorageService.buildPdfFileName(hexId + ' - ' + title)
      }
      newAttachment = await StorageService.saveFileToHexStorage(
        hexId, sourceUri, fileName, articleId, context)
      if (newAttachment === null) throw new Error('Failed to copy the selected PDF')

      // Commit the new attachment before removing the old row so replacement
      // never leaves a valid literature record without a PDF after a DB error.
      let plan: PdfVersionSwitch | undefined = undefined
      if (oldAttachment && review) {
        const valid = ManualPdfImportService.incomingValidator(newAttachment, context)
        if (!valid()) throw new Error('无法读取待替换文件')
        const choice = await review(article, oldAttachment, newAttachment)
        if (!choice) {
          result.cancelled = true
          return result
        }
        plan = choice
      }
      await ManualPdfImportService.registerCopy(newAttachment, context, oldAttachment?.id ?? '', expectedDoi, plan)
      result.imported = 1
      result.firstArticleId = articleId
      if (!plan && oldAttachment !== null && oldAttachment.id !== newAttachment.id) {
        try {
          await DBHelper.deleteAttachment(oldAttachment.id)
          if (!await StorageService.deleteAttachmentFiles(oldAttachment, context)) {
            result.recoveryMessage = '新 PDF 已保存，旧附件文件未完全清理，请检查存储权限'
          }
        } catch (_cleanupError) {
          result.recoveryMessage = '新 PDF 已保存，旧附件清理失败，请检查文献附件'
        }
      }

      result.syncFailed = !(await StorageService.syncLibraryStructure(context).catch((): boolean => false))
      return result
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `pickAndAttachToArticle failed: ${message}`)
      result.failed = 1
      result.errorMessage = message
      return result
    } finally {
      if (!result.imported && newAttachment !== null) {
        try {
          if (!await DBHelper.queryAttachmentById(newAttachment.id)) {
            result.recoveryMessage = await ManualPdfImportService.cleanupUnregistered(newAttachment, context, expectedDoi)
            if (result.recoveryMessage) result.errorMessage = result.recoveryMessage
          }
        } catch (_cleanupError) {
          result.errorMessage = '无法确认 PDF 清理结果，请检查文件 ' + newAttachment.relativePath
          result.recoveryMessage = result.errorMessage
        }
      }
      if (result.recoveryMessage) result.cancelled = false
    }
  }

  // Only for unregistered copies. A later permission error must never turn
  // a known short copy back into a verified one during recovery.
  static matchesIncomingSize(attachment: Attachment, size: number): boolean {
    if (size > 100 && size === attachment.fileSize) return true
    attachment.fileSize = 0
    return false
  }

  // Earlier versions stored rejected downloads as ordinary legacy paths.
  // Only those recovery rows require a structural check before reuse.
  static async isUnverifiedRecovery(item: LiteratureItem, path: string): Promise<boolean> {
    // A partial download can end at a complete earlier incremental save.
    // Its trailer proves nothing about the revision that was lost.
    if (item.fileType === 'pdf-fragment-known') return true
    const marked: boolean = item.fileType === 'pdf-fragment'
    // Managed legacy paths without a primary can outlive a title edit.
    if (!marked && !/^Storage[\\/][a-f0-9]{8}[\\/][^\\/]+$/i.test(item.filePath) &&
      !(item.title && item.title.startsWith('待恢复 - '))) return false
    if (!path) return true
    let before: fs.Stat
    try {
      before = fs.statSync(path)
      const valid: boolean = ManualPdfImportService.isValidPdfFile(path, true, marked)
      if (!ManualPdfImportService.sameSnapshot(before, fs.statSync(path))) {
        throw new Error('Legacy PDF changed during inspection')
      }
      if (!valid) return true
    } catch (e) {
      throw new Error('Cannot verify legacy PDF: ' + (e as Error).message)
    }
    if (!marked) return false
    // Older builds permanently marked some complete files as fragments.
    // Recheck the file and owner inside the writer queue before clearing it.
    const cleared: boolean = await DBHelper.clearRecoveryFragment(item,
      (): boolean => ManualPdfImportService.sameSnapshot(before, fs.statSync(path)))
    if (cleared) item.fileType = 'pdf'
    return !cleared
  }

  // The same pending attachment travels through registration, asynchronous
  // ownership queries and cleanup. Keep its original validator for all three.
  private static readonly pendingChecks: WeakMap<Attachment, () => boolean> = new WeakMap<Attachment, () => boolean>()
  private static readonly replacedCopies: WeakSet<Attachment> = new WeakSet<Attachment>()

  static sameSnapshot(initial: fs.Stat, current: fs.Stat): boolean {
    // A rename can replace a file within the provider's timestamp precision.
    // Some providers omit ino. A change in availability is also inconclusive.
    return initial.ino === current.ino && initial.size === current.size &&
      initial.mtime === current.mtime && initial.ctime === current.ctime
  }

  static incomingValidator(attachment: Attachment, context: common.UIAbilityContext,
    originalPath: string = '', originalStat: fs.Stat | null = null): () => boolean {
    const pending = ManualPdfImportService.pendingChecks.get(attachment)
    if (pending) return pending
    let first: fs.Stat | null = originalStat
    let location: string = originalPath
    const check = (): boolean => {
      const path: string = StorageService.resolveIncomingFilePath(attachment.relativePath, context, true)
      const current: fs.Stat | null = path ? fs.statSync(path) : null
      if (!current || (first && (location !== path || !ManualPdfImportService.sameSnapshot(first, current)))) {
        if (first && current && (location !== path || first.ino !== current.ino || first.size === current.size)) {
          ManualPdfImportService.replacedCopies.add(attachment)
        }
        attachment.fileSize = 0
        return false
      }
      if (!first) {
        first = current
        location = path
      }
      return ManualPdfImportService.matchesIncomingSize(attachment, current.size)
    }
    ManualPdfImportService.pendingChecks.set(attachment, check)
    return check
  }

  // Compare both files in the same synchronous turn before discarding one.
  // Sequential asynchronous hashes alone leave a window for the other file
  // to be rewritten without an observable timestamp or size change.
  static readonly COMPARISON_BLOCK_BYTES: number = 256 * 1024

  static sameRecoveryBytes(first: string, second: string, size: number): boolean {
    let a: fs.File | null = null
    let b: fs.File | null = null
    let matched: boolean = false
    try {
      a = fs.openSync(first, fs.OpenMode.READ_ONLY)
      b = fs.openSync(second, fs.OpenMode.READ_ONLY)
      const wordsPerBlock: number = Math.ceil(Math.min(size, ManualPdfImportService.COMPARISON_BLOCK_BYTES) / 4)
      const left = new Uint32Array(wordsPerBlock)
      const right = new Uint32Array(wordsPerBlock)
      const tailLeft = new Uint8Array(left.buffer)
      const tailRight = new Uint8Array(right.buffer)
      for (let offset: number = 0; offset < size; offset += left.byteLength) {
        const count: number = Math.min(left.byteLength, size - offset)
        if (fs.readSync(a.fd, left.buffer) !== count || fs.readSync(b.fd, right.buffer) !== count) return false
        const words: number = Math.floor(count / 4)
        for (let i: number = 0; i < words; i++) {
          if (left[i] !== right[i]) return false
        }
        for (let i: number = words * 4; i < count; i++) {
          if (tailLeft[i] !== tailRight[i]) return false
        }
      }
      matched = size > 100
    } catch (_unavailable) {
      return false
    } finally {
      try {
        if (a) fs.closeSync(a)
      } catch (_closeError) {
        matched = false
      }
      try {
        if (b) fs.closeSync(b)
      } catch (_closeError) {
        matched = false
      }
    }
    return matched
  }

  private static async registerCopy(attachment: Attachment, context: common.UIAbilityContext,
    expectedId: string, expectedDoi?: string, plan?: PdfVersionSwitch): Promise<void> {
    const check = ManualPdfImportService.incomingValidator(attachment, context)
    if (!check()) throw new Error('Copied PDF is unavailable')
    try {
      await DBHelper.insertAttachment(attachment, true, expectedId, expectedDoi, undefined, false, check, undefined, plan)
    } catch (e) {
      // The write may have failed before the normal pre-commit check.
      check()
      throw e as Error
    }
  }

  static async cleanupUnregistered(attachment: Attachment, context: common.UIAbilityContext,
    expectedDoi?: string, separate: boolean = false, onRetained?: (itemId: number) => void): Promise<string> {
    let unavailable: boolean = false
    const mayExist = (): boolean => {
      try {
        return StorageService.resolveIncomingFilePath(attachment.relativePath, context, true).length > 0
      } catch (_denied) {
        // The copy completed and deletion was not confirmed. Preserve its
        // ownership until the user can restore storage access.
        unavailable = true
        return true
      }
    }
    if (!mayExist()) return ''
    // Keep an unremovable fragment discoverable without claiming it as
    // the requested paper's primary PDF. Permission loss after a verified
    // picker copy is different from observing a truncated file.
    const validateIncoming = ManualPdfImportService.incomingValidator(attachment, context)
    const completeCopy = (): boolean => {
      if (attachment.fileSize <= 100) return false
      try {
        return validateIncoming()
      } catch (_denied) {
        unavailable = true
        return true
      }
    }
    const retainFragment = async (): Promise<string> => {
      const kept: number = await DBHelper.retainFailedImportFile(attachment, mayExist, false, expectedDoi, true)
      if (kept && onRetained) onRetained(kept)
      return kept ? 'PDF 文件不完整，已将路径保留在“待恢复”文献，原附件未替换' : ''
    }
    // Recheck the original snapshot before deleting or retrying a staged
    // copy that may have changed during the ownership lookup.
    if (ManualPdfImportService.replacedCopies.has(attachment) ||
      (attachment.fileSize > 100 && !completeCopy())) return retainFragment()
    if (!separate && StorageService.discardIncomingFile(attachment.relativePath, context)) return ''
    if (!completeCopy()) return retainFragment()
    if (!separate && !unavailable) {
      try {
        await DBHelper.insertAttachment(attachment, true, '', expectedDoi, undefined, true, validateIncoming)
        if (onRetained) onRetained(attachment.itemId)
        return 'PDF 清理失败，已保留文献记录，请检查文件后重试'
      } catch (_retry) {
        // The target may have changed. Recheck ownership in a transaction.
      }
    }
    const reuseCopy = async (saved: Attachment): Promise<boolean> => {
      try {
        const path: string = StorageService.resolveIncomingFilePath(attachment.relativePath, context, true)
        const existing: string = StorageService.resolveAttachmentPath(saved, context, true)
        if (!existing || !path || path === existing || saved.id === attachment.id) return false
        const before: fs.Stat = fs.statSync(path)
        const kept: fs.Stat = fs.statSync(existing)
        const digest: string = await StorageService.sha256File(path, true)
        if (!/^[a-f0-9]{64}$/.test(digest) || digest !== await StorageService.sha256File(existing, true)) return false
        if (!ManualPdfImportService.sameRecoveryBytes(path, existing, before.size)) return false
        if (StorageService.resolveAttachmentPath(saved, context, true) !== existing ||
          StorageService.resolveIncomingFilePath(attachment.relativePath, context, true) !== path) return false
        const current: fs.Stat = fs.statSync(existing)
        if (current.size !== saved.fileSize || !ManualPdfImportService.sameSnapshot(kept, current)) return false
        const after: fs.Stat = fs.statSync(path)
        if (!ManualPdfImportService.matchesIncomingSize(attachment, after.size) ||
          !ManualPdfImportService.sameSnapshot(before, after)) return false
        return StorageService.discardIncomingFile(attachment.relativePath, context)
      } catch (_denied) {
        return false
      }
    }
    let owner: number = 0
    try {
      owner = await DBHelper.retainFailedImportFile(attachment, (): boolean => {
        if (!mayExist()) return false
        if (!completeCopy()) throw new Error('Pending PDF truncated')
        return true
      }, true, expectedDoi, separate, reuseCopy)
    } catch (_cannotRegister) {
      if (!completeCopy()) return retainFragment()
      // If even the attachment table is unavailable keep a discoverable
      // path, but never claim the file was successfully registered.
      owner = await DBHelper.retainFailedImportFile(attachment, mayExist, false, expectedDoi, separate)
      if (!owner) return ''
      if (onRetained) onRetained(owner)
      return 'PDF 登记失败，已保留文件路径，请检查文献和存储权限'
    }
    if (!owner) return ''
    if (onRetained) onRetained(owner)
    if (unavailable) return '无法确认 PDF 清理结果，已保留文献记录，请检查存储权限'
    if (separate) return '下载的 PDF 未通过原附件校验，已保存到“待恢复”文献，原附件未替换'
    if (owner !== attachment.itemId) return 'PDF 清理失败，副本已保留在“待恢复”文献，原附件未替换'
    return 'PDF 清理失败，已保留文献记录，请检查文件后重试'
  }

  static async importUris(
    uris: Array<string>,
    collectionId: number,
    context: common.UIAbilityContext
  ): Promise<ManualPdfImportResult> {
    const result: ManualPdfImportResult = new ManualPdfImportResult()
    if (collectionId > 0) {
      const collection: Collection | null = await DBHelper.queryCollectionById(collectionId)
      if (collection === null) {
        result.failed = uris.length > 0 ? uris.length : 1
        result.errorMessage = 'Target collection does not exist'
        return result
      }
    }

    const staged: Array<StagedPdfImport> = []
    const addedRelations: BibtexSaveResult[] = []
    for (let i: number = 0; i < uris.length; i++) {
      const sourceUri: string = uris[i]
      const imported: StagedPdfImport = new StagedPdfImport()
      let attachment: Attachment | null = null
      try {
        if (!ManualPdfImportService.isValidPdfFile(sourceUri)) {
          throw new Error('The selected file is not a valid PDF')
        }
        const sourceSize: number = fs.statSync(sourceUri).size
        const duplicate: ExistingPdfCandidate | null = await ManualPdfImportService.findDuplicatePdf(
          sourceUri, sourceSize, context)
        if (duplicate !== null) {
          if (collectionId > 0) {
            const link: BibtexSaveResult = { id: duplicate.attachment.itemId, created: false, linked: false }
            if (await DBHelper.addArticleToCollection(link.id, collectionId, true, undefined, link)) {
              addedRelations.push(link)
            }
          }
          result.duplicates++
          const sourceLink: PdfImportSourceLink = new PdfImportSourceLink()
          sourceLink.sourceUri = sourceUri
          sourceLink.articleId = duplicate.attachment.itemId
          result.sourceLinks.push(sourceLink)
          if (result.firstArticleId <= 0) result.firstArticleId = duplicate.attachment.itemId
          continue
        }
        const title: string = ManualPdfImportService.titleFromUri(sourceUri)
        const item: LiteratureItem = imported.item
        item.title = title
        item.itemType = 'journalArticle'
        item.readStatus = ReadStatus.Unread
        item.fileType = 'pdf'
        item.dateAdded = Date.now()
        item.dateModified = item.dateAdded
        const itemId: number = await DBHelper.insertLiteratureItem(item)
        if (itemId <= 0) throw new Error('Failed to create literature record')
        item.id = itemId
        imported.link.id = itemId
        imported.link.createdItem = item

        const hexId: string = await StorageService.generateHexId()
        const fileName: string = StorageService.buildPdfFileName(title)
        attachment = await StorageService.saveFileToHexStorage(
          hexId, sourceUri, fileName, itemId, context)
        if (attachment === null) throw new Error('Failed to copy the selected PDF')

        await ManualPdfImportService.registerCopy(attachment, context, '')
        imported.attachment = attachment
        item.hasPrimaryAttachment = attachment.isPrimary
        item.filePath = attachment.relativePath
        if (collectionId > 0) {
          await DBHelper.addArticleToCollection(itemId, collectionId, true, undefined, imported.link)
        }

        staged.push(imported)
        const sourceLink: PdfImportSourceLink = new PdfImportSourceLink()
        sourceLink.sourceUri = sourceUri
        sourceLink.articleId = itemId
        result.sourceLinks.push(sourceLink)
      } catch (e) {
        result.failed++
        if (result.errorMessage.length === 0) result.errorMessage = (e as Error).message
        hilog.error(DOMAIN, TAG,
          `importUris failed for ${sourceUri}: ${(e as Error).message}`)
        if (imported.item.id > 0) {
          try {
            let warning: string = ''
            if (attachment !== null && imported.attachment === null &&
              !await DBHelper.queryAttachmentById(attachment.id)) {
              warning = await ManualPdfImportService.cleanupUnregistered(attachment, context)
            }
            if (warning) {
              result.errorMessage = warning
              result.recoveryMessage = warning
            } else if (!await ManualPdfImportService.undoCreatedItem(imported, collectionId, context)) {
              result.errorMessage = '导入未完成，已保留文献记录，请检查后重试'
              result.recoveryMessage = result.errorMessage
            }
          } catch (cleanupError) {
            result.errorMessage = '导入未完成，无法确认文件清理结果，请检查文献记录'
            result.recoveryMessage = result.errorMessage
            hilog.error(DOMAIN, TAG,
              `Failed to roll back item ${imported.item.id}: ${(cleanupError as Error).message}`)
          } finally {
            DBHelper.finishImportLink(imported.link, collectionId)
          }
        }
      }
      if ((i + 1) % 10 === 0) {
        await new Promise<void>((resolve: () => void): void => {
          setTimeout(resolve, 0)
        })
      }
    }

    if (staged.length === 0 && result.duplicates === 0) return result
    // Reusing an identical PDF is a successful user operation: no duplicate
    // article/file is created, but the existing item is linked to the target
    // category and the UI still reports the selected PDF as handled.
    result.imported = staged.length + result.duplicates
    if (staged.length > 0) result.firstArticleId = staged[0].item.id
    const synced: boolean = await StorageService.syncLibraryStructure(context).catch((): boolean => false)
    if (!synced) {
      result.syncFailed = true
      let relationsRolledBack: number = 0
      for (let i: number = addedRelations.length - 1; i >= 0; i--) {
        try {
          await DBHelper.removeArticleFromCollection(addedRelations[i].id, collectionId, true, addedRelations[i])
          if (!addedRelations[i].linked) relationsRolledBack++
        } catch (e) {
          hilog.error(DOMAIN, TAG,
            `Failed to roll back collection relation: ${(e as Error).message}`)
        }
      }
      let itemsRolledBack: number = 0
      let itemsRetained: number = 0
      for (let i: number = staged.length - 1; i >= 0; i--) {
        try {
          if (await ManualPdfImportService.undoCreatedItem(staged[i], collectionId, context)) itemsRolledBack++
          else itemsRetained++
        } catch (e) {
          itemsRetained++
          hilog.error(DOMAIN, TAG,
            `Failed to delete rolled-back item ${staged[i].item.id}: ${(e as Error).message}`)
        }
      }
      result.imported = itemsRetained
      result.duplicates = addedRelations.length - relationsRolledBack
      result.failed += itemsRolledBack + relationsRolledBack
      result.errorMessage = itemsRetained > 0 || relationsRolledBack < addedRelations.length ?
        `同步失败；已撤销 ${itemsRolledBack} 篇新文献和 ${relationsRolledBack} 个新分类关系。` +
          `已保留 ${itemsRetained} 篇文献和 ${result.duplicates} 个分类关系，可能存在后续修改或目录权限问题，请重试同步` :
        '同步失败；本次新文献及新增分类关系均已安全撤销'
    }
    for (const stagedItem of staged) DBHelper.finishImportLink(stagedItem.link, collectionId)
    for (const relation of addedRelations) DBHelper.finishImportLink(relation, collectionId)
    hilog.info(DOMAIN, TAG,
      `importUris: imported=${result.imported}, failed=${result.failed}, syncFailed=${result.syncFailed}`)
    return result
  }

  private static async undoCreatedItem(staged: StagedPdfImport, collectionId: number,
    context: common.UIAbilityContext): Promise<boolean> {
    const file: Attachment | null = staged.attachment
    let backup: string = ''
    let protectedCopy: boolean = false
    try {
      const removed: boolean = await DBHelper.rollbackOwnedImport(staged.item,
        staged.link.linked ? collectionId : 0, staged.link, file, async (): Promise<boolean> => {
          if (!file) return true
          const source: string = StorageService.resolveAttachmentPath(file, context, true)
          if (!source || fs.statSync(source).size !== file.fileSize) return false
          // A database delete or commit may still fail after physical cleanup.
          // Keep the verified bytes outside the directories being removed.
          const path: string = context.filesDir + '/.citeora-rollback-' + file.id + '-' +
            Math.random().toString(36).slice(2)
          if (fs.accessSync(path)) return false
          backup = path
          await fs.copyFile(source, path)
          if (!await StorageService.filesMatchBySha256(source, path)) return false
          protectedCopy = true
          return await StorageService.deleteItemFiles(staged.item.id, context)
        }, async (): Promise<void> => {
          if (!file || !protectedCopy) return
          const current: string = StorageService.resolveAttachmentPath(file, context, true)
          if (current) {
            if (!await StorageService.filesMatchBySha256(current, backup)) throw new Error('PDF changed during rollback')
          } else {
            const dir: string = StorageService.ensureHexDirForImport(file.id, context)
            if (!dir) throw new Error('Cannot restore PDF directory')
            // Mode 1 refuses to overwrite an intervening replacement.
            await fs.moveFile(backup, dir + '/' + file.fileName, 1)
            backup = ''
          }
          protectedCopy = false
        })
      if (removed) protectedCopy = false
      return removed
    } finally {
      if (backup && !protectedCopy) {
        try {
          await fs.unlink(backup)
        } catch (_cleanupError) {
          hilog.warn(DOMAIN, TAG, 'Failed to remove temporary PDF copy')
        }
      }
    }
  }

  private static async findDuplicatePdf(
    sourcePath: string,
    sourceSize: number,
    context: common.UIAbilityContext
  ): Promise<ExistingPdfCandidate | null> {
    const sourceHash: string = await ManualPdfImportService.sha256File(sourcePath)
    const pageSize: number = 200
    let afterId: string = ''
    let candidates: Array<Attachment> = await DBHelper.queryAllAttachmentsAfterId(afterId, pageSize)
    while (candidates.length > 0) {
      for (let i: number = 0; i < candidates.length; i++) {
        const attachment: Attachment = candidates[i]
        if (attachment.fileSize !== sourceSize || attachment.mimeType !== 'application/pdf') continue
        const candidatePath: string = StorageService.resolveAttachmentPath(attachment, context)
        if (candidatePath.length === 0) continue
        try {
          const candidateHash: string = await ManualPdfImportService.sha256File(candidatePath)
          if (candidateHash === sourceHash) {
            const match: ExistingPdfCandidate = new ExistingPdfCandidate()
            match.attachment = attachment
            match.path = candidatePath
            return match
          }
        } catch (e) {
          hilog.warn(DOMAIN, TAG,
            `Could not hash existing PDF ${attachment.id}: ${(e as Error).message}`)
          continue
        }
        if ((i + 1) % 10 === 0) await ManualPdfImportService.yieldToUi()
      }
      afterId = candidates[candidates.length - 1].id
      candidates = await DBHelper.queryAllAttachmentsAfterId(afterId, pageSize)
      await ManualPdfImportService.yieldToUi()
    }
    return null
  }

  /** Chunked SHA-256 avoids loading a large PDF into ArkTS heap. */
  private static async sha256File(path: string): Promise<string> {
    let file: fs.File | null = null
    try {
      const hasher: AsyncHasher = Sha256Compat.createHasher()
      file = fs.openSync(path, fs.OpenMode.READ_ONLY)
      const chunkSize: number = 1024 * 1024
      const buffer: ArrayBuffer = new ArrayBuffer(chunkSize)
      while (true) {
        const readCount: number = fs.readSync(file.fd, buffer)
        if (readCount <= 0) break
        await hasher.update(new Uint8Array(buffer, 0, readCount))
        await ManualPdfImportService.yieldToUi()
      }
      return await hasher.digestHex()
    } catch (e) {
      throw new Error(`PDF SHA-256 计算失败：${(e as Error).message}`)
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file.fd)
        } catch (_e) {
        }
      }
    }
  }

  private static async yieldToUi(): Promise<void> {
    await new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, 0)
    })
  }

  /** Derive editable initial metadata from the selected file name. */
  static titleFromUri(uri: string): string {
    let fileName: string = StorageService.getFileNameFromUri(uri)
    const queryIndex: number = fileName.indexOf('?')
    if (queryIndex >= 0) fileName = fileName.substring(0, queryIndex)
    const fragmentIndex: number = fileName.indexOf('#')
    if (fragmentIndex >= 0) fileName = fileName.substring(0, fragmentIndex)
    try {
      fileName = decodeURIComponent(fileName)
    } catch (_e) {
      // Keep the original picker-provided name when it is not URI encoded.
    }
    if (fileName.toLowerCase().endsWith('.pdf')) {
      fileName = fileName.substring(0, fileName.length - 4)
    }
    const title: string = fileName.trim()
    return title.length > 0 ? title : '未命名文献'
  }

  // A file explicitly marked incomplete requires stronger evidence than
  // marker strings alone. Confirm the final offset and its xref table/stream.
  private static hasRecoveryXref(fd: number, tail: string, start: number): boolean {
    const marker: number = tail.lastIndexOf('startxref')
    // Only undo the legacy 4 KiB trailer-window false positive. A short
    // trailer was already visible to that version when it rejected the file.
    if (marker < 0 || tail.length - marker <= 4096) return false
    const match: RegExpMatchArray | null = tail.substring(marker).match(/^startxref\s+(\d+)\s+%%EOF/)
    if (!match) return false
    const offset: number = Number(match[1])
    const length: number = Math.min(4096, start + marker - offset)
    if (!Number.isSafeInteger(offset) || offset <= 0 || length < 16) return false
    const buffer: ArrayBuffer = new ArrayBuffer(length)
    try {
      fs.lseek(fd, offset, fs.WhenceType.SEEK_SET)
      if (fs.readSync(fd, buffer) !== length) throw new Error('Incomplete PDF xref read')
    } catch (e) {
      throw new Error('Cannot inspect PDF xref: ' + (e as Error).message)
    }
    const bytes: Uint8Array = new Uint8Array(buffer)
    let prefix: string = ''
    for (let i: number = 0; i < bytes.length; i++) prefix += String.fromCharCode(bytes[i])
    if (/^xref\s+\d+\s+\d+\s+\d{10}\s+\d{5}\s+[nf]\b/.test(prefix)) {
      return /\btrailer\s*<<[\s\S]*\/(?:Root|Prev)\b/.test(tail.substring(0, marker))
    }
    const stream: number = prefix.indexOf('stream')
    return stream > 0 && /^\d+\s+\d+\s+obj\s*<</.test(prefix) &&
      /\/Type\s*\/XRef\b/.test(prefix.substring(0, stream)) && /\bendstream\s+endobj\s*$/.test(tail.substring(0, marker))
  }

  static isValidPdfFile(uri: string, legacy: boolean = false, marked: boolean = false): boolean {
    let sourceFile: fs.File | null = null
    try {
      const size: number = fs.statSync(uri).size
      if (size < (legacy ? 101 : 500)) return false
      sourceFile = fs.openSync(uri, fs.OpenMode.READ_ONLY)
      const header: ArrayBuffer = new ArrayBuffer(Math.min(size, 256))
      const readCount: number = fs.readSync(sourceFile.fd, header)
      if (legacy && readCount !== header.byteLength) throw new Error('Incomplete PDF header read')
      if (readCount < 5) return false
      const bytes: Uint8Array = new Uint8Array(header)
      const hasHeader: boolean = bytes[0] === 0x25 && bytes[1] === 0x50 && bytes[2] === 0x44 &&
        bytes[3] === 0x46 && bytes[4] === 0x2D
      if (!hasHeader) return false
      // Match the envelope probe's 64 KiB trailing comment/whitespace limit
      // with extra room for startxref and the trailer before it.
      const tailSize: number = Math.min(size, legacy ? 65536 + 4096 : 4096)
      fs.lseek(sourceFile.fd, size - tailSize, fs.WhenceType.SEEK_SET)
      const tailBuffer: ArrayBuffer = new ArrayBuffer(tailSize)
      const tailCount: number = fs.readSync(sourceFile.fd, tailBuffer)
      if (legacy && tailCount !== tailSize) throw new Error('Incomplete PDF trailer read')
      const tailBytes: Uint8Array = new Uint8Array(tailBuffer, 0, tailCount)
      let tail: string = ''
      for (let i: number = 0; i < tailBytes.length; i++) {
        tail += String.fromCharCode(tailBytes[i])
      }
      if (tail.indexOf('startxref') < 0 || tail.indexOf('%%EOF') < 0) return false
      if (!legacy) return true
      return StorageService.hasPdfEnvelope(uri) &&
        (!marked || ManualPdfImportService.hasRecoveryXref(sourceFile.fd, tail, size - tailSize))
    } catch (e) {
      if (legacy) throw e as Error
      hilog.warn(DOMAIN, TAG, `hasValidPdfStructure failed: ${(e as Error).message}`)
      return false
    } finally {
      if (sourceFile !== null) {
        try {
          fs.closeSync(sourceFile.fd)
        } catch (_e) {
        }
      }
    }
  }
}
