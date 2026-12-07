import { fileIo as fs, picker } from '@kit.CoreFileKit'
import { common } from '@kit.AbilityKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { AsyncHasher, Sha256Compat } from '../utils/Sha256Compat'
import { Attachment } from '../model/Attachment'
import { Collection } from '../model/Collection'
import { DBHelper } from '../model/DBHelper'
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
  firstArticleId: number = 0
  errorMessage: string = ''
  sourceLinks: Array<PdfImportSourceLink> = []
}

export class PdfImportSourceLink {
  sourceUri: string = ''
  articleId: number = 0
}

class StagedPdfImport {
  articleId: number = 0
  attachment: Attachment = new Attachment()
}

class ExistingPdfCandidate {
  attachment: Attachment = new Attachment()
  path: string = ''
}

class AddedCollectionRelation {
  articleId: number = 0
  collectionId: number = 0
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
    context: common.UIAbilityContext
  ): Promise<ManualPdfImportResult> {
    const result: ManualPdfImportResult = new ManualPdfImportResult()
    let newAttachment: Attachment | null = null
    try {
      const article: LiteratureItem | null = await DBHelper.queryLiteratureItemById(articleId)
      if (article === null) {
        result.failed = 1
        result.errorMessage = 'Target literature does not exist'
        return result
      }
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

      const oldAttachment: Attachment | null = await DBHelper.queryPrimaryAttachment(articleId)
      const hexId: string = await StorageService.generateHexId()
      const fileName: string = StorageService.buildPdfFileName(article.title)
      newAttachment = await StorageService.saveFileToHexStorage(
        hexId, sourceUri, fileName, articleId, context)
      if (newAttachment === null) throw new Error('Failed to copy the selected PDF')

      // Commit the new attachment before removing the old row so replacement
      // never leaves a valid literature record without a PDF after a DB error.
      await DBHelper.insertAttachment(newAttachment)
      await DBHelper.updateLocalArticleFilePath(articleId, newAttachment.relativePath)
      if (oldAttachment !== null && oldAttachment.id !== newAttachment.id) {
        await DBHelper.deleteAttachment(oldAttachment.id)
        const deleted: boolean = await StorageService.deleteAttachmentFiles(oldAttachment, context)
        if (!deleted) {
          hilog.warn(DOMAIN, TAG, `Old attachment files were not fully removed: ${oldAttachment.id}`)
        }
      }

      article.filePath = newAttachment.relativePath
      article.fileType = 'pdf'
      article.hasPrimaryAttachment = true
      article.dateModified = Date.now()
      await DBHelper.updateLiteratureItem(article)
      result.imported = 1
      result.firstArticleId = articleId
      result.syncFailed = !(await StorageService.syncLibraryStructure(context))
      return result
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `pickAndAttachToArticle failed: ${message}`)
      result.failed = 1
      result.errorMessage = message
      if (newAttachment !== null) {
        const stored: Attachment | null = await DBHelper.queryAttachmentById(newAttachment.id)
        if (stored === null) {
          await StorageService.deleteAttachmentFiles(newAttachment, context)
        }
      }
      return result
    }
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
    const addedRelations: Array<AddedCollectionRelation> = []
    for (let i: number = 0; i < uris.length; i++) {
      const sourceUri: string = uris[i]
      let itemId: number = 0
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
            const alreadyLinked: boolean = await DBHelper.isArticleInCollection(
              duplicate.attachment.itemId, collectionId)
            if (!alreadyLinked) {
              await DBHelper.addArticleToCollection(duplicate.attachment.itemId, collectionId)
              const relation: AddedCollectionRelation = new AddedCollectionRelation()
              relation.articleId = duplicate.attachment.itemId
              relation.collectionId = collectionId
              addedRelations.push(relation)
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
        const item: LiteratureItem = new LiteratureItem()
        item.title = title
        item.itemType = 'journalArticle'
        item.readStatus = ReadStatus.Unread
        item.fileType = 'pdf'
        item.dateAdded = Date.now()
        item.dateModified = item.dateAdded
        itemId = await DBHelper.insertLiteratureItem(item)
        if (itemId <= 0) throw new Error('Failed to create literature record')

        const hexId: string = await StorageService.generateHexId()
        const fileName: string = StorageService.buildPdfFileName(title)
        attachment = await StorageService.saveFileToHexStorage(
          hexId, sourceUri, fileName, itemId, context)
        if (attachment === null) throw new Error('Failed to copy the selected PDF')

        await DBHelper.insertAttachment(attachment)
        await DBHelper.updateLocalArticleFilePath(itemId, attachment.relativePath)
        if (collectionId > 0) {
          await DBHelper.addArticleToCollection(itemId, collectionId)
        }

        const imported: StagedPdfImport = new StagedPdfImport()
        imported.articleId = itemId
        imported.attachment = attachment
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
        let itemFilesDeleted: boolean = true
        if (attachment !== null) {
          itemFilesDeleted = await StorageService.deleteAttachmentFiles(attachment, context)
        }
        if (itemId > 0 && itemFilesDeleted) {
          try {
            await DBHelper.permanentlyDeleteLiteratureItem(itemId)
          } catch (cleanupError) {
            hilog.error(DOMAIN, TAG,
              `Failed to roll back item ${itemId}: ${(cleanupError as Error).message}`)
          }
        } else if (itemId > 0) {
          hilog.error(DOMAIN, TAG,
            `Kept database ownership for item ${itemId} because its PDF could not be removed safely`)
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
    if (staged.length > 0) result.firstArticleId = staged[0].articleId
    const synced: boolean = await StorageService.syncLibraryStructure(context)
    if (!synced) {
      result.syncFailed = true
      let relationsRolledBack: number = 0
      for (let i: number = addedRelations.length - 1; i >= 0; i--) {
        try {
          await DBHelper.removeArticleFromCollection(
            addedRelations[i].articleId, addedRelations[i].collectionId)
          relationsRolledBack++
        } catch (e) {
          hilog.error(DOMAIN, TAG,
            `Failed to roll back collection relation: ${(e as Error).message}`)
        }
      }
      let itemsRolledBack: number = 0
      let itemsRetained: number = 0
      for (let i: number = staged.length - 1; i >= 0; i--) {
        const filesDeleted: boolean = await StorageService.deleteItemFiles(staged[i].articleId, context)
        if (!filesDeleted) {
          itemsRetained++
          continue
        }
        try {
          await DBHelper.permanentlyDeleteLiteratureItem(staged[i].articleId)
          itemsRolledBack++
        } catch (e) {
          itemsRetained++
          hilog.error(DOMAIN, TAG,
            `Failed to delete rolled-back item ${staged[i].articleId}: ${(e as Error).message}`)
        }
      }
      result.imported = itemsRetained
      result.duplicates = addedRelations.length - relationsRolledBack
      result.failed += itemsRolledBack + relationsRolledBack
      result.errorMessage = itemsRetained > 0 || relationsRolledBack < addedRelations.length ?
        `同步失败；已撤销 ${itemsRolledBack} 篇新文献和 ${relationsRolledBack} 个新分类关系。` +
          `另有 ${itemsRetained} 篇因文件无法安全删除而保留数据库所有权，请修复目录授权后重试同步` :
        '同步失败；本次新文献及新增分类关系均已安全撤销'
    }
    hilog.info(DOMAIN, TAG,
      `importUris: imported=${result.imported}, failed=${result.failed}, syncFailed=${result.syncFailed}`)
    return result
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

  static isValidPdfFile(uri: string): boolean {
    let sourceFile: fs.File | null = null
    try {
      const size: number = fs.statSync(uri).size
      if (size < 500) return false
      sourceFile = fs.openSync(uri, fs.OpenMode.READ_ONLY)
      const header: ArrayBuffer = new ArrayBuffer(Math.min(size, 256))
      const readCount: number = fs.readSync(sourceFile.fd, header)
      if (readCount < 5) return false
      const bytes: Uint8Array = new Uint8Array(header)
      const hasHeader: boolean = bytes[0] === 0x25 && bytes[1] === 0x50 && bytes[2] === 0x44 &&
        bytes[3] === 0x46 && bytes[4] === 0x2D
      if (!hasHeader) return false
      const tailSize: number = Math.min(size, 4096)
      fs.lseek(sourceFile.fd, size - tailSize, fs.WhenceType.SEEK_SET)
      const tailBuffer: ArrayBuffer = new ArrayBuffer(tailSize)
      const tailCount: number = fs.readSync(sourceFile.fd, tailBuffer)
      const tailBytes: Uint8Array = new Uint8Array(tailBuffer, 0, tailCount)
      let tail: string = ''
      for (let i: number = 0; i < tailBytes.length; i++) {
        tail += String.fromCharCode(tailBytes[i])
      }
      return tail.indexOf('startxref') >= 0 && tail.indexOf('%%EOF') >= 0
    } catch (e) {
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
