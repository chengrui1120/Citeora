import { common } from '@kit.AbilityKit'
import { zlib } from '@kit.BasicServicesKit'
import { ServiceMsg } from '../utils/ServiceMsg'
import { util } from '@kit.ArkTS'
import { fileIo as fs, fileUri, ReadOptions } from '@kit.CoreFileKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { DBHelper } from '../model/DBHelper'
import { LiteratureItem } from '../model/LiteratureItem'
import { PdfReadingState } from '../model/PdfReadingState'
import { Attachment } from '../model/Attachment'
import { Collection } from '../model/Collection'
import { RssFeed } from '../model/RssFeed'
import { Website } from '../model/Website'
import { Tag } from '../model/Tag'
import { Note } from '../model/Note'
import { StorageService } from './StorageService'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import {
  ZoteroRdfAttachment,
  ZoteroRdfCollection,
  ZoteroRdfItem,
  ZoteroRdfLibrary,
  ZoteroRdfParser
} from './ZoteroRdfParser'
import {
  EndnoteXmlAttachment,
  EndnoteXmlItem,
  EndnoteXmlLibrary,
  EndnoteXmlParser
} from './EndnoteXmlParser'
import { EndnoteEnlReader } from './EndnoteEnlReader'

const DOMAIN: number = 0xA000
const TAG: string = 'LibraryTransfer'
const ARCHIVE_KIND: string = 'citeora-library'
const ARCHIVE_SCHEMA_VERSION: number = 2
const ARCHIVE_DATA_FILE: string = 'library.jsonl'
const LEGACY_ARCHIVE_SCHEMA_VERSION: number = 1
const LEGACY_ARCHIVE_DATA_FILE: string = 'library.json'
const ARCHIVE_MANIFEST_FILE: string = 'manifest.json'
const METADATA_FILE: string = 'metadata.json'
const MAX_METADATA_IMPORT_BYTES: number = 256 * 1024 * 1024
const MAX_LEGACY_ARCHIVE_BYTES: number = 32 * 1024 * 1024
const MAX_JSONL_LINE_CHARS: number = 16 * 1024 * 1024
// RDF/XML parsers build a node tree in addition to the decoded source string.
// Keep XML imports below the archive limit until they use a true pull-stream.
// EndNote XML and Zotero RDF still require a cross-record in-memory graph for
// attachment/container/category references. Keep a strict ceiling until a
// disk-backed two-pass index can preserve those semantics with bounded memory.
const MAX_XML_IMPORT_BYTES: number = 16 * 1024 * 1024
const MAX_IMPORT_ITEMS: number = 200000

export class LibraryTransferResult {
  success: boolean = false
  imported: number = 0
  merged: number = 0
  attachments: number = 0
  failed: number = 0
  archivePath: string = ''
  message: string = ''
  pdfAttachmentReferences: number = 0
  missingAttachments: number = 0
  missingLinkedAttachments: number = 0
  missingStoredAttachments: number = 0
  missingExternalAttachments: number = 0
  missingOtherAttachments: number = 0
}

export class SingleItemArchiveDescriptor {
  attachmentRelativePath: string = ''
  attachmentId: string = ''
  attachmentSha256: string = ''
  doi: string = ''
  link: string = ''
  title: string = ''
  dateModified: number = 0
}

class LibraryArchiveHeader {
  kind: string = ARCHIVE_KIND
  schemaVersion: number = ARCHIVE_SCHEMA_VERSION
  exportedAt: number = 0
  itemCount: number = 0
  attachmentCount: number = 0
}

class LibraryArchiveAttachment {
  attachment: Attachment = new Attachment()
  relativePath: string = ''
  sha256: string = ''
}

class LibraryArchiveItem {
  sourceId: number = 0
  item: LiteratureItem = new LiteratureItem()
  collectionIds: Array<number> = []
  tags: Array<Tag> = []
  notes: Array<Note> = []
  attachments: Array<LibraryArchiveAttachment> = []
  annotationsJson: string = '[]'
  readingState: PdfReadingState | null = null
}

class LibraryArchive {
  kind: string = ARCHIVE_KIND
  schemaVersion: number = ARCHIVE_SCHEMA_VERSION
  exportedAt: number = 0
  collections: Array<Collection> = []
  items: Array<LibraryArchiveItem> = []
}

class LegacyMetadataFile {
  schemaVersion: number = 1
  itemKey: string = ''
  item: LiteratureItem = new LiteratureItem()
  attachment: Attachment | null = null
  collections: Array<Collection> = []
  tags: Array<Tag> = []
  notes: Array<Note> = []
}

class LegacyCandidate {
  key: string = ''
  metadata: LegacyMetadataFile = new LegacyMetadataFile()
  sourceFilePath: string = ''
  collectionPaths: Array<string> = []
}

class ImportSessionState {
  createdCollectionIds: Array<number> = []
  createdItemIds: Array<number> = []
  createdAttachments: Array<Attachment> = []
  mergedItemIds: Set<number> = new Set<number>()
  mergedSnapshots: Array<MergedItemSnapshot> = []
}

class MergedItemSnapshot {
  itemId: number = 0
  restoredFieldNames: Array<string> = []
  restoredFieldValues: Array<string | number> = []
  collectionIdsBefore: Set<number> = new Set<number>()
  tagIdsBefore: Set<number> = new Set<number>()
  createdNoteIds: Array<number> = []
  annotationsBefore: string = '[]'
  annotationsChanged: boolean = false
}

class AttachmentImportOutcome {
  imported: number = 0
  failed: number = 0
}

class ImportExecutionState {
  result: LibraryTransferResult = new LibraryTransferResult()
  session: ImportSessionState = new ImportSessionState()
  collectionMap: Map<number, number> = new Map<number, number>()
  itemKeyToId: Map<string, number> = new Map<string, number>()
  importedAttachmentIds: Set<string> = new Set<string>()
  /** Deletions carried by the archive, identity → newest tombstone. */
  tombstones: Map<string, LibraryTombstoneEntry> = new Map<string, LibraryTombstoneEntry>()
  processed: number = 0
}

class JsonlArchiveRecord {
  recordType: string = ''
  kind: string = ''
  schemaVersion: number = 0
  exportedAt: number = 0
  itemCount: number = 0
  attachmentCount: number = 0
  collection: Collection | null = null
  item: LibraryArchiveItem | null = null
  feed: RssFeed | null = null
  website: Website | null = null
  feedUrl: string = ''
  addedKeys: Array<string> = []
  removedKeys: Array<string> = []
  tombstones: Array<LibraryTombstoneEntry> = []
}

/** One deletion intent carried by the archive: the item identified by
 * doi/link/title was trashed on the sending device at deletedAt. */
class LibraryTombstoneEntry {
  key: string = ''
  doi: string = ''
  link: string = ''
  title: string = ''
  deletedAt: number = 0
}

class JsonlImportState {
  execution: ImportExecutionState = new ImportExecutionState()
  collections: Array<Collection> = []
  headerSeen: boolean = false
  endSeen: boolean = false
  declaredItemCount: number = -1
  importedFeeds: number = 0
  importedWebsites: number = 0
  declaredAttachmentCount: number = -1
}

class CreatedTreeRemovalBudget {
  rootPath: string = ''
  entries: number = 0
}

/**
 * Logical library transfer. Source folders are read-only: files are copied to
 * Citeora's private canonical storage before the external category view is rebuilt.
 */
export class LibraryTransferService {
  private static async yieldToUi(): Promise<void> {
    await new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, 0)
    })
  }

  static async exportLibrary(
    selectedFolderUri: string,
    context: common.UIAbilityContext,
    sinceMs: number = 0,
    includeAttachments: boolean = true
  ): Promise<LibraryTransferResult> {
    const result: LibraryTransferResult = new LibraryTransferResult()
    const selectedPath: string = LibraryTransferService.uriToPath(selectedFolderUri)
    if (selectedPath.length === 0) {
      result.message = ServiceMsg.format('lt_no_export_location')
      return result
    }

    const archivePath: string = await LibraryTransferService.uniqueArchivePath(selectedPath)
    const filesRoot: string = archivePath + '/files'
    let archiveFile: fs.File | null = null
    try {
      await LibraryTransferService.ensureDirectory(filesRoot)
      const exportedAt: number = Date.now()
      const collections: Array<Collection> = await DBHelper.queryAllCollections()
      const dataPath: string = archivePath + '/' + ARCHIVE_DATA_FILE
      archiveFile = await fs.open(dataPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      const headerRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
      headerRecord.recordType = 'header'
      headerRecord.kind = ARCHIVE_KIND
      headerRecord.schemaVersion = ARCHIVE_SCHEMA_VERSION
      headerRecord.exportedAt = exportedAt
      await LibraryTransferService.writeJsonlRecord(archiveFile.fd, headerRecord)
      // Tombstones: the trash is the deletion log in metadata-only sync.
      // Recording trashed items in the archive makes receiving devices move
      // the same items into their own trash instead of resurrecting them on
      // their next push, and keeps the cloud snapshot free of deleted items.
      const trashedItems: Array<LiteratureItem> = await DBHelper.queryTrashedLiteratureItems()
      if (trashedItems.length > 0) {
        const tombstoneRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        tombstoneRecord.recordType = 'tombstone'
        for (let i: number = 0; i < trashedItems.length; i++) {
          const trashed: LiteratureItem = trashedItems[i]
          const entry: LibraryTombstoneEntry = new LibraryTombstoneEntry()
          entry.key = LibraryTransferService.itemIdentity(trashed)
          entry.doi = trashed.doi ?? ''
          entry.link = trashed.link ?? ''
          entry.title = trashed.title ?? ''
          entry.deletedAt = trashed.deletedAt
          tombstoneRecord.tombstones.push(entry)
        }
        hilog.info(DOMAIN, TAG,
          `archive carries ${tombstoneRecord.tombstones.length.toString()} tombstone(s)`)
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, tombstoneRecord)
      }
      for (let i: number = 0; i < collections.length; i++) {
        const collectionRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        collectionRecord.recordType = 'collection'
        collectionRecord.collection = collections[i]
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, collectionRecord)
      }
      // Subscriptions and websites ride along in full on every archive — the
      // lists are small and URL-keyed upsert makes replay idempotent.
      const feeds: Array<RssFeed> = await DBHelper.queryAllFeeds()
      for (let i: number = 0; i < feeds.length; i++) {
        const feedRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        feedRecord.recordType = 'feed'
        // Explicit field copy instead of the live object: the consecutive-304
        // streak (notModifiedStreak) is this device's private network state
        // and must never travel via the archive. The copy leaves it at the
        // model default 0; the receiving side preserves its own counter.
        const exportFeed: RssFeed = new RssFeed()
        exportFeed.id = feeds[i].id
        exportFeed.url = feeds[i].url
        exportFeed.title = feeds[i].title
        exportFeed.description = feeds[i].description
        exportFeed.link = feeds[i].link
        exportFeed.lastSyncTime = feeds[i].lastSyncTime
        exportFeed.autoRefreshInterval = feeds[i].autoRefreshInterval
        exportFeed.unreadRetentionDays = feeds[i].unreadRetentionDays
        exportFeed.readRetentionDays = feeds[i].readRetentionDays
        exportFeed.refreshIntervalMinutes = feeds[i].refreshIntervalMinutes
        exportFeed.etag = feeds[i].etag
        exportFeed.lastModified = feeds[i].lastModified
        feedRecord.feed = exportFeed
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, feedRecord)
      }
      // Read-state deltas are emitted after the item records: on replay the
      // articles must exist before their read state can be applied.
      const readStateRecords: Array<JsonlArchiveRecord> = []
      const websites: Array<Website> = await DBHelper.queryAllWebsites()
      for (let i: number = 0; i < websites.length; i++) {
        const websiteRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        websiteRecord.recordType = 'website'
        websiteRecord.website = websites[i]
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, websiteRecord)
      }
      let itemCount: number = 0
      const pageSize: number = 200
      let beforeDateAdded: number = 0
      let beforeId: number = 0
      // Incremental mode (sinceMs > 0) exports only entries modified after the
      // watermark in one batch; full mode keeps the keyset pagination.
      let items: Array<LiteratureItem> = sinceMs > 0 ?
        await DBHelper.queryLiteratureItemsModifiedSince(sinceMs) :
        await DBHelper.queryLiteratureItemsKeysetPage(beforeDateAdded, beforeId, pageSize)
      while (items.length > 0) {
        for (let i: number = 0; i < items.length; i++) {
        const item: LiteratureItem = items[i]
        const record: LibraryArchiveItem = new LibraryArchiveItem()
        record.sourceId = item.id
        record.item = item
        record.collectionIds = await DBHelper.queryCollectionIdsByArticleId(item.id)
        record.tags = await DBHelper.queryTagsByArticleId(item.id)
        record.notes = await DBHelper.queryNotesByArticleId(item.id)
        record.annotationsJson = await DBHelper.queryPdfAnnotationsJson(item.id)
        record.readingState = await DBHelper.queryPdfReadingState(item.id)

        const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(item.id)
        // Cloud sync archives carry metadata only (Zotero-style): the PDFs
        // live once in the per-item cloud artifacts and download on demand,
        // so syncing a library costs kilobytes instead of megabytes. Manual
        // backups include the files.
        if (includeAttachments) {
          for (let j: number = 0; j < attachments.length; j++) {
            const attachment: Attachment = attachments[j]
            const sourcePath: string = StorageService.resolveAttachmentPath(attachment, context)
            if (sourcePath.length === 0 || !await LibraryTransferService.fileExists(sourcePath)) {
              result.failed++
              continue
            }
            const safeId: string = LibraryTransferService.safeSegment(attachment.id, 'attachment')
            const safeName: string = LibraryTransferService.safeSegment(attachment.fileName, 'original.pdf')
            const relativePath: string = 'files/' + safeId + '/' + safeName
            const targetPath: string = archivePath + '/' + relativePath
            await LibraryTransferService.ensureDirectory(filesRoot + '/' + safeId)
            await fs.copyFile(sourcePath, targetPath)
            if (!await StorageService.filesMatchBySha256(sourcePath, targetPath)) {
              await fs.unlink(targetPath)
              result.failed++
              continue
            }
            const archiveAttachment: LibraryArchiveAttachment = new LibraryArchiveAttachment()
            archiveAttachment.attachment = attachment
            archiveAttachment.relativePath = relativePath
            archiveAttachment.sha256 = await StorageService.sha256File(sourcePath)
            record.attachments.push(archiveAttachment)
            result.attachments++
          }
        }
        const itemRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        itemRecord.recordType = 'item'
        itemRecord.item = record
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, itemRecord)
        itemCount++
        if (itemCount % 20 === 0) await LibraryTransferService.yieldToUi()
        }
        const lastItem: LiteratureItem = items[items.length - 1]
        beforeDateAdded = lastItem.dateAdded
        beforeId = lastItem.id
        items = sinceMs > 0 ? [] :
          await DBHelper.queryLiteratureItemsKeysetPage(beforeDateAdded, beforeId, pageSize)
      }
      // Read-state deltas vs the local snapshot: added = newly read,
      // removed = marked unread since the last successful sync. Full mode
      // (sinceMs === 0) exports the complete read set as added.
      for (let i: number = 0; i < feeds.length; i++) {
        const currentKeys: Array<string> =
          await DBHelper.queryReadArticleKeysByFeedId(feeds[i].id)
        const snapshotKeys: Array<string> = sinceMs > 0 ?
          await DBHelper.getReadSnapshotKeys(feeds[i].id) : []
        const added: Array<string> = []
        const removed: Array<string> = []
        for (let k: number = 0; k < currentKeys.length; k++) {
          if (snapshotKeys.indexOf(currentKeys[k]) < 0) added.push(currentKeys[k])
        }
        for (let k: number = 0; k < snapshotKeys.length; k++) {
          if (currentKeys.indexOf(snapshotKeys[k]) < 0) removed.push(snapshotKeys[k])
        }
        if (added.length === 0 && removed.length === 0) continue
        const readRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        readRecord.recordType = 'readstate'
        readRecord.feedUrl = feeds[i].url
        readRecord.addedKeys = added
        readRecord.removedKeys = removed
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, readRecord)
      }
      const endRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
      endRecord.recordType = 'end'
      endRecord.itemCount = itemCount
      endRecord.attachmentCount = result.attachments
      await LibraryTransferService.writeJsonlRecord(archiveFile.fd, endRecord)
      await fs.close(archiveFile)
      archiveFile = null

      const header: LibraryArchiveHeader = new LibraryArchiveHeader()
      header.exportedAt = exportedAt
      header.itemCount = itemCount
      header.attachmentCount = result.attachments
      await LibraryTransferService.writeText(archivePath + '/' + ARCHIVE_MANIFEST_FILE,
        JSON.stringify(header, null, 2))
      result.success = true
      result.archivePath = archivePath
      result.message = result.failed > 0 ?
        ServiceMsg.format('lt_export_done_missing', [String(itemCount), String(result.attachments), String(result.failed)]) :
        ServiceMsg.format('lt_export_done', [String(itemCount), String(result.attachments)])
    } catch (e) {
      if (archiveFile !== null) {
        try {
          await fs.close(archiveFile)
        } catch (_closeError) {
        }
      }
      await LibraryTransferService.removeCreatedTree(archivePath)
      result.message = ServiceMsg.format('lt_export_failed') + (e as Error).message
      hilog.error(DOMAIN, TAG, `exportLibrary failed: ${(e as Error).message}`)
    }
    return result
  }

  /**
   * Export the directory-based archive into one user-visible file.
   * Folder selection is unavailable on phones, so the public transfer flow
   * stages the existing archive in app cache and writes a ZIP-compatible
   * .citeora package returned by DocumentViewPicker.save().
   */
  static async exportLibraryFile(
    destinationFileUri: string,
    context: common.UIAbilityContext,
    sinceMs: number = 0,
    includeAttachments: boolean = true
  ): Promise<LibraryTransferResult> {
    const result: LibraryTransferResult = new LibraryTransferResult()
    const stagingRoot: string = context.cacheDir + '/citeora-export-' + Date.now().toString()
    // zlib's file API requires a conventional .zip path even though the
    // user-visible package keeps Citeora's .citeora extension.
    const packagePath: string = stagingRoot + '/library.zip'
    let operationStage: string = 'prepare'
    try {
      await LibraryTransferService.ensureDirectory(stagingRoot)
      operationStage = 'build archive'
      const staged: LibraryTransferResult = await LibraryTransferService.exportLibrary(
        stagingRoot, context, sinceMs, includeAttachments)
      if (!staged.success || staged.archivePath.length === 0) return staged

      const options: zlib.Options = {
        level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION
      }
      operationStage = 'compress archive'
      await zlib.compressFile(staged.archivePath, packagePath, options)

      // Keep the picker URI intact. fileIo understands file://docs/... URIs,
      // while converting them to FileUri.path drops the provider authority and
      // produces a non-existent /storage/Users/... path on phones.
      const destinationPath: string = destinationFileUri
      operationStage = 'copy to picker destination'
      await LibraryTransferService.copyFileContents(packagePath, destinationPath)
      operationStage = 'verify destination'
      if (!await StorageService.filesMatchBySha256(packagePath, destinationPath)) {
        throw new Error(ServiceMsg.format('ss_target_file_sha_mismatch'))
      }
      staged.archivePath = destinationFileUri
      return staged
    } catch (e) {
      result.message = ServiceMsg.format('lt_export_failed') + (e as Error).message
      hilog.error(DOMAIN, TAG, `exportLibraryFile failed at ${operationStage}: ${(e as Error).message}`)
      return result
    } finally {
      await LibraryTransferService.removeCreatedTree(stagingRoot)
    }
  }

  /** Restore a single .citeora/ZIP package selected with the phone file picker. */
  static async importLibraryFile(
    sourceFileUri: string,
    context: common.UIAbilityContext
  ): Promise<LibraryTransferResult> {
    const result: LibraryTransferResult = new LibraryTransferResult()
    const stagingRoot: string = context.cacheDir + '/citeora-import-' + Date.now().toString()
    const packagePath: string = stagingRoot + '/library.zip'
    const unpackedRoot: string = stagingRoot + '/unpacked'
    try {
      await LibraryTransferService.ensureDirectory(stagingRoot)
      await LibraryTransferService.ensureDirectory(unpackedRoot)
      const sourcePath: string = sourceFileUri
      await LibraryTransferService.copyFileContents(sourcePath, packagePath)
      await zlib.decompressFile(packagePath, unpackedRoot)
      const archiveRoot: string = await LibraryTransferService.findArchivePackageRoot(unpackedRoot)
      if (archiveRoot.length === 0) {
        result.message = ServiceMsg.format('lt_not_library_package')
        return result
      }
      return await LibraryTransferService.importLibrary(archiveRoot, context)
    } catch (e) {
      result.message = ServiceMsg.format('lt_import_failed') + (e as Error).message
      hilog.error(DOMAIN, TAG, `importLibraryFile failed: ${(e as Error).message}`)
      return result
    } finally {
      await LibraryTransferService.removeCreatedTree(stagingRoot)
    }
  }

  static async importLibrary(
    selectedFolderUri: string,
    context: common.UIAbilityContext
  ): Promise<LibraryTransferResult> {
    const rootPath: string = LibraryTransferService.uriToPath(selectedFolderUri)
    const dataPath: string = rootPath + '/' + ARCHIVE_DATA_FILE
    const legacyDataPath: string = rootPath + '/' + LEGACY_ARCHIVE_DATA_FILE
    const result: LibraryTransferResult = new LibraryTransferResult()
    try {
      if (await LibraryTransferService.fileExists(dataPath)) {
        return await LibraryTransferService.importJsonlArchive(dataPath, rootPath, context)
      }
      if (!await LibraryTransferService.fileExists(legacyDataPath)) {
        result.message = ServiceMsg.format('lt_not_library_package')
        return result
      }
      const raw: string = await LibraryTransferService.readMetadataText(
        legacyDataPath, ServiceMsg.format('lt_v1_package_label'), MAX_LEGACY_ARCHIVE_BYTES)
      const archive: LibraryArchive = JSON.parse(raw) as LibraryArchive
      if (archive.kind !== ARCHIVE_KIND || archive.schemaVersion !== LEGACY_ARCHIVE_SCHEMA_VERSION ||
        !archive.items || !archive.collections) {
        result.message = ServiceMsg.format('lt_package_format_unsupported')
        return result
      }
      if (archive.items.length > MAX_IMPORT_ITEMS) {
        result.message = ServiceMsg.format('lt_package_too_many_records_hint', [String(MAX_IMPORT_ITEMS)])
        return result
      }
      return await LibraryTransferService.importArchiveData(archive, rootPath, context)
    } catch (e) {
      result.message = ServiceMsg.format('lt_import_failed') + (e as Error).message
      hilog.error(DOMAIN, TAG, `importLibrary failed: ${(e as Error).message}`)
      return result
    }
  }

  static async importZoteroRdfFolder(
    selectedFolderUri: string,
    context: common.UIAbilityContext,
    pickerFileSelected: boolean = false
  ): Promise<LibraryTransferResult> {
    // DocumentViewPicker already grants this URI. Do not gate it through
    // accessSync(): provider-backed file://docs URIs can be opened even when
    // accessSync reports false on phones.
    const directFileSelected: boolean = pickerFileSelected ||
      LibraryTransferService.hasUriExtension(selectedFolderUri, '.rdf')
    // The picked URI must be converted to its physical path before ANY file
    // work: fs.statSync on a file://docs URI reports size 0 on several builds
    // (aborting the import before anything is written), and the sibling
    // files/ directory of the export can only be reached through the real
    // parent path — never through a URI string.
    const strippedUri: string = LibraryTransferService.stripUriParameters(selectedFolderUri)
    const selectedPath: string = LibraryTransferService.uriToPath(strippedUri)
    const rootPath: string = directFileSelected ?
      LibraryTransferService.parentDirectory(selectedPath) : selectedPath
    // When a FILE was picked, phone sandboxes only authorize that one file:
    // the sibling files/ tree stays reachable (if at all) through the docs
    // URI of its parent folder. Pass it along as a fallback root.
    const altRoot: string = directFileSelected ?
      LibraryTransferService.parentDirectory(strippedUri) : ''
    const result: LibraryTransferResult = new LibraryTransferResult()
    try {
      hilog.info(DOMAIN, TAG, `importZoteroRdf source=${directFileSelected ? 'picker-file' : 'folder'}`)
      const rdfPath: string = directFileSelected ? selectedPath :
        await LibraryTransferService.findZoteroRdfPath(rootPath)
      if (rdfPath.length === 0) {
        result.message = ServiceMsg.format('lt_zotero_rdf_not_found')
        return result
      }
      const parser: ZoteroRdfParser = new ZoteroRdfParser()
      const source: ZoteroRdfLibrary = parser.parse(
        await LibraryTransferService.readMetadataText(rdfPath, 'Zotero RDF', MAX_XML_IMPORT_BYTES), rootPath, altRoot)
      hilog.info(DOMAIN, TAG, `importZoteroRdf parsed items=${source.items.length} ` +
        `pdfRefs=${source.pdfAttachmentReferences} missing=${source.missingAttachments} ` +
        `altRoot=${altRoot.length > 0 ? 'yes' : 'no'}`)
      if (source.items.length === 0) {
        result.message = ServiceMsg.format('lt_zotero_no_records', [String(source.resourceCount), String(source.typedResourceCount)])
        return result
      }
      if (source.items.length > MAX_IMPORT_ITEMS) {
        result.message = ServiceMsg.format('lt_zotero_too_many_records', [String(MAX_IMPORT_ITEMS)])
        return result
      }
      const archive: LibraryArchive = LibraryTransferService.buildZoteroArchive(source)
      const imported: LibraryTransferResult = await LibraryTransferService.importArchiveData(
        archive, rootPath, context, altRoot
      )
      imported.pdfAttachmentReferences = source.pdfAttachmentReferences
      imported.missingAttachments = source.missingAttachments
      imported.missingLinkedAttachments = source.missingLinkedAttachments
      imported.missingStoredAttachments = source.missingStoredAttachments
      imported.missingExternalAttachments = source.missingExternalAttachments
      imported.missingOtherAttachments = source.missingOtherAttachments
      imported.failed += source.missingAttachments
      if (imported.success) {
        imported.message = ServiceMsg.format('lt_zotero_import_done', [String(imported.imported), String(imported.merged), String(imported.attachments)])
        if (source.missingAttachments > 0) {
          imported.message += ServiceMsg.format('lt_zotero_missing_pdf_suffix', [String(source.pdfAttachmentReferences), String(source.missingAttachments)])
          const missingKinds: Array<string> = []
          if (source.missingLinkedAttachments > 0) {
            missingKinds.push(ServiceMsg.format('lt_zotero_missing_linked', [String(source.missingLinkedAttachments)]))
          }
          if (source.missingStoredAttachments > 0) {
            missingKinds.push(ServiceMsg.format('lt_zotero_missing_stored', [String(source.missingStoredAttachments)]))
          }
          if (source.missingExternalAttachments > 0) {
            missingKinds.push(ServiceMsg.format('lt_zotero_missing_absolute', [String(source.missingExternalAttachments)]))
          }
          if (source.missingOtherAttachments > 0) {
            missingKinds.push(ServiceMsg.format('lt_zotero_missing_external', [String(source.missingOtherAttachments)]))
          }
          if (missingKinds.length > 0) imported.message += `（${missingKinds.join('、')}）`
        }
      }
      return imported
    } catch (e) {
      result.message = ServiceMsg.format('lt_zotero_import_failed') + (e as Error).message
      hilog.error(DOMAIN, TAG, `importZoteroRdfFolder failed: ${(e as Error).message}`)
      return result
    }
  }

  static async importEndnoteXmlFolder(
    selectedFolderUri: string,
    context: common.UIAbilityContext,
    pickerFileSelected: boolean = false
  ): Promise<LibraryTransferResult> {
    LibraryTransferService.reportImportProgress(ServiceMsg.format('lt_progress_reading'), -1, true)
    const enlxDirect: boolean =
      LibraryTransferService.hasUriExtension(selectedFolderUri, '.enlx')
    const enlDirect: boolean =
      LibraryTransferService.hasUriExtension(selectedFolderUri, '.enl')
    const directFileSelected: boolean = pickerFileSelected ||
      LibraryTransferService.hasUriExtension(selectedFolderUri, '.xml') ||
      enlxDirect || enlDirect
    // Same URI→path conversion as the Zotero importer: read the metadata and
    // resolve sibling files through physical paths, never through the URI.
    const selectedPath: string = LibraryTransferService.uriToPath(
      LibraryTransferService.stripUriParameters(selectedFolderUri))
    const rootPath: string = directFileSelected ?
      LibraryTransferService.parentDirectory(selectedPath) : selectedPath
    const result: LibraryTransferResult = new LibraryTransferResult()
    try {
      hilog.info(DOMAIN, TAG, `importEndnoteXml source=${directFileSelected ? 'picker-file' : 'folder'}`)
      // .enlx = EndNote's compressed library (ZIP with a SQLite sdb):
      // metadata + attachments import directly, no XML export needed.
      // Priority: XML export (canonical interchange) -> .enlx (compressed
      // library) -> .enl (library database). The latter two are read with
      // the self-contained SQLite parser because relationalStore resets
      // foreign SQLite files. The Zotero import flow shares none of this.
      let enlxPath: string = ''
      let enlPath: string = ''
      let xmlPath: string = ''
      if (enlxDirect) {
        enlxPath = selectedPath
      } else if (enlDirect) {
        enlPath = selectedPath
      } else {
        xmlPath = await LibraryTransferService.findEndnoteXmlPath(rootPath)
        if (xmlPath.length === 0) {
          enlxPath = await LibraryTransferService.findEnlxPath(rootPath)
        }
        if (xmlPath.length === 0 && enlxPath.length === 0) {
          enlPath = await LibraryTransferService.findEnlPath(rootPath)
        }
        if (xmlPath.length === 0 && enlxPath.length === 0 && enlPath.length === 0) {
          // EndNote 20/21 keeps the live table at <name>.Data/rdb/refs.MYD
          // even when the .enl wrapper is missing; read it directly.
          const mydPath: string = await LibraryTransferService.findEndnoteDataRefsPath(rootPath)
          if (mydPath.length > 0) {
            const dataDirPath: string = LibraryTransferService.parentDirectory(
              LibraryTransferService.parentDirectory(mydPath))
            const mydPdfRoot: string = rootPath.toLowerCase().endsWith('.data') ?
              LibraryTransferService.parentDirectory(rootPath) : rootPath
            const dataName: string = LibraryTransferService.fileStem(
              LibraryTransferService.fileName(dataDirPath))
            const source: EndnoteXmlLibrary = await EndnoteEnlReader.readLibrary(
              context, mydPath, mydPdfRoot, dataName)
            return await LibraryTransferService.finishEndnoteImport(
              source, mydPdfRoot, context, mydPath, result)
          }
          // EndNote X9 keeps the whole library (refs + file_res) at
          // <name>.Data/sdb/sdb.eni even when the .enl wrapper is missing.
          const sdbDataPath: string = await LibraryTransferService.findEndnoteSdbPath(rootPath)
          if (sdbDataPath.length > 0) {
            const isDataRoot: boolean = rootPath.toLowerCase().endsWith('.data')
            const sdbPdfRoot: string = isDataRoot ?
              LibraryTransferService.parentDirectory(rootPath) : rootPath
            const sdbName: string = isDataRoot ?
              LibraryTransferService.fileStem(LibraryTransferService.fileName(rootPath)) : ''
            const source: EndnoteXmlLibrary = await EndnoteEnlReader.readLibrary(
              context, sdbDataPath, sdbPdfRoot, sdbName)
            return await LibraryTransferService.finishEndnoteImport(
              source, sdbPdfRoot, context, sdbDataPath, result)
          }
          result.message = '未找到 EndNote 库文件（支持 .xml / .enl / .enlx 或 .Data 数据目录）'
          return result
        }
      }
      if (enlPath.length > 0) {
        const source: EndnoteXmlLibrary = await EndnoteEnlReader.readLibrary(
          context, enlPath, rootPath,
          LibraryTransferService.fileStem(LibraryTransferService.fileName(enlPath)))
        return await LibraryTransferService.finishEndnoteImport(
          source, rootPath, context, enlPath, result)
      }
      if (enlxPath.length > 0) {
        const workDir: string = context.cacheDir + '/citeora-enlx-' + Date.now().toString()
        try {
          await LibraryTransferService.ensureDirectory(workDir)
          const unzipOptions: zlib.Options = {
            level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION
          }
          LibraryTransferService.reportImportProgress(ServiceMsg.format('lt_progress_unzip'), -1, true)
          try {
            await zlib.decompressFile(enlxPath, workDir, unzipOptions)
          } catch (ue) {
            const be = ue as BusinessError
            throw new Error(`解压 EndNote 压缩库失败（code=${be.code}）`)
          }
          const sdbPath: string = await LibraryTransferService.findEnlxSdb(workDir)
          if (sdbPath.length > 0) {
            const source: EndnoteXmlLibrary = await EndnoteEnlReader.readLibrary(
              context, sdbPath, workDir,
              LibraryTransferService.fileStem(LibraryTransferService.fileName(enlxPath)))
            return await LibraryTransferService.finishEndnoteImport(
              source, workDir, context, enlxPath, result)
          }
          // EndNote 20/21 compressed library: the archive carries
          // <name>.enl (a ZIP with the MyISAM refs table) plus
          // <name>.Data/ attachments, not an sdb.eni SQLite database.
          const innerEnl: string = await LibraryTransferService.findEnlPath(workDir)
          let dbPath21: string = innerEnl
          if (dbPath21.length === 0) {
            dbPath21 = await LibraryTransferService.findEndnoteDataRefsPath(workDir)
          }
          if (dbPath21.length === 0) {
            result.message = '压缩库中未找到 EndNote 数据库（sdb.eni / refs.MYD）'
            return result
          }
          let name21: string =
            LibraryTransferService.fileStem(LibraryTransferService.fileName(enlxPath))
          if (innerEnl.length > 0) {
            name21 = LibraryTransferService.fileStem(LibraryTransferService.fileName(innerEnl))
          } else {
            const dataDir21: string = LibraryTransferService.parentDirectory(
              LibraryTransferService.parentDirectory(dbPath21))
            const dataDirName21: string = LibraryTransferService.fileName(dataDir21)
            if (dataDirName21.toLowerCase().endsWith('.data')) {
              name21 = LibraryTransferService.fileStem(dataDirName21)
            }
          }
          const source21: EndnoteXmlLibrary = await EndnoteEnlReader.readLibrary(
            context, dbPath21, workDir, name21)
          return await LibraryTransferService.finishEndnoteImport(
            source21, workDir, context, enlxPath, result)
        } finally {
          await LibraryTransferService.removeCreatedTree(workDir)
        }
      }
      const parser: EndnoteXmlParser = new EndnoteXmlParser()
      const source: EndnoteXmlLibrary = parser.parse(
        await LibraryTransferService.readMetadataText(xmlPath, 'EndNote XML', MAX_XML_IMPORT_BYTES), rootPath)
      return await LibraryTransferService.finishEndnoteImport(source, rootPath, context, xmlPath, result)
    } catch (e) {
      result.message = ServiceMsg.format('lt_endnote_import_failed') + (e as Error).message
      hilog.error(DOMAIN, TAG, `importEndnoteXmlFolder failed: ${(e as Error).message}`)
      return result
    }
  }

  /** First .enlx in a folder (folder-pick path when no XML exists). */
  static async findEnlxPath(rootPath: string): Promise<string> {
    let names: Array<string> = []
    try {
      names = await fs.listFile(rootPath)
    } catch (_e) {
      return ''
    }
    for (let i: number = 0; i < names.length; i++) {
      if (names[i].toLowerCase().endsWith('.enlx')) {
        return rootPath + '/' + names[i]
      }
    }
    return ''
  }

  /** sdb.eni inside an extracted .enlx: prefer sdb/, else largest *.eni. */
  static async findEnlxSdb(workDir: string): Promise<string> {
    const preferred: string = workDir + '/sdb/sdb.eni'
    try {
      if (fs.accessSync(preferred)) return preferred
    } catch (_e) {
    }
    let best: string = ''
    let bestSize: number = -1
    const walk = async (dir: string, depth: number): Promise<void> => {
      if (depth > 3) return
      let names: Array<string> = []
      try {
        names = await fs.listFile(dir)
      } catch (_e) {
        return
      }
      for (let i: number = 0; i < names.length; i++) {
        const child: string = dir + '/' + names[i]
        if (names[i].toLowerCase().endsWith('.eni')) {
          try {
            const size: number = fs.statSync(child).size
            const isSdb: boolean = names[i].toLowerCase().indexOf('sdb') >= 0
            const bestIsSdb: boolean = best.toLowerCase().indexOf('sdb') >= 0
            if (best.length === 0 || (isSdb && !bestIsSdb) || (isSdb === bestIsSdb && size > bestSize)) {
              best = child
              bestSize = size
            }
          } catch (_e) {
          }
        } else {
          let isDir: boolean = false
          try {
            isDir = fs.statSync(child).isDirectory()
          } catch (_e) {
          }
          if (isDir) await walk(child, depth + 1)
        }
      }
    }
    await walk(workDir, 0)
    return best
  }

  /** First .enl in a folder (folder-pick path when no XML/.enlx exists). */
  static async findEnlPath(rootPath: string): Promise<string> {
    let names: Array<string> = []
    try {
      names = await fs.listFile(rootPath)
    } catch (_e) {
      return ''
    }
    for (let i: number = 0; i < names.length; i++) {
      if (names[i].toLowerCase().endsWith('.enl')) {
        return rootPath + '/' + names[i]
      }
    }
    return ''
  }

  /** Live refs table of EndNote 20/21: <name>.Data/rdb/refs.MYD. */
  static async findEndnoteDataRefsPath(rootPath: string): Promise<string> {
    if (rootPath.toLowerCase().endsWith('.data')) {
      const direct: string = rootPath + '/rdb/refs.MYD'
      if (await LibraryTransferService.fileExists(direct)) return direct
    }
    let names: Array<string> = []
    try {
      names = await fs.listFile(rootPath)
    } catch (_e) {
      return ''
    }
    for (let i: number = 0; i < names.length; i++) {
      if (!names[i].toLowerCase().endsWith('.data')) continue
      const candidate: string = rootPath + '/' + names[i] + '/rdb/refs.MYD'
      if (await LibraryTransferService.fileExists(candidate)) return candidate
    }
    return ''
  }

  /** EndNote X9 database: <name>.Data/sdb/sdb.eni (refs + file_res). */
  static async findEndnoteSdbPath(rootPath: string): Promise<string> {
    if (rootPath.toLowerCase().endsWith('.data')) {
      const direct: string = rootPath + '/sdb/sdb.eni'
      if (await LibraryTransferService.fileExists(direct)) return direct
    }
    let names: Array<string> = []
    try {
      names = await fs.listFile(rootPath)
    } catch (_e) {
      return ''
    }
    for (let i: number = 0; i < names.length; i++) {
      if (!names[i].toLowerCase().endsWith('.data')) continue
      const candidate: string = rootPath + '/' + names[i] + '/sdb/sdb.eni'
      if (await LibraryTransferService.fileExists(candidate)) return candidate
    }
    return ''
  }

  /** Shared tail: source records -> archive -> import, with stats/messages. */
  private static async finishEndnoteImport(source: EndnoteXmlLibrary, rootPath: string,
    context: common.UIAbilityContext, nameSourcePath: string,
    result: LibraryTransferResult): Promise<LibraryTransferResult> {
    if (source.items.length === 0) {
      result.message = ServiceMsg.format('lt_endnote_no_records')
      return result
    }
    if (source.items.length > MAX_IMPORT_ITEMS) {
      result.message = ServiceMsg.format('lt_endnote_too_many_records', [String(MAX_IMPORT_ITEMS)])
      return result
    }
    if (source.libraryName.length === 0) {
      source.libraryName = LibraryTransferService.fileStem(LibraryTransferService.fileName(nameSourcePath))
    } else {
      source.libraryName = LibraryTransferService.fileStem(LibraryTransferService.fileName(source.libraryName))
    }
    const archive: LibraryArchive = LibraryTransferService.buildEndnoteArchive(source)
    const imported: LibraryTransferResult = await LibraryTransferService.importArchiveData(
      archive, rootPath, context
    )
    imported.pdfAttachmentReferences = source.pdfAttachmentReferences
    imported.missingAttachments = source.missingAttachments
    imported.missingStoredAttachments = source.missingPortableAttachments
    imported.missingExternalAttachments = source.missingExternalAttachments
    imported.missingOtherAttachments = source.missingOtherAttachments
    imported.failed += source.missingAttachments
    if (imported.success) {
      imported.message = ServiceMsg.format('lt_endnote_import_done', [String(imported.imported), String(imported.merged), String(imported.attachments)])
      if (source.missingAttachments > 0) {
        imported.message += ServiceMsg.format('lt_endnote_missing_pdf_suffix', [String(source.pdfAttachmentReferences), String(source.missingAttachments)])
        const missingKinds: Array<string> = []
        if (source.missingPortableAttachments > 0) {
          missingKinds.push(ServiceMsg.format('lt_endnote_missing_portable', [String(source.missingPortableAttachments)]))
        }
        if (source.missingExternalAttachments > 0) {
          missingKinds.push(ServiceMsg.format('lt_endnote_still_absolute', [String(source.missingExternalAttachments)]))
        }
        if (source.missingOtherAttachments > 0) {
          missingKinds.push(ServiceMsg.format('lt_endnote_unsafe_paths', [String(source.missingOtherAttachments)]))
        }
        if (missingKinds.length > 0) imported.message += `（${missingKinds.join('、')}）`
      }
    }
    return imported
  }

  static async recoverLegacyFolder(
    selectedFolderUri: string,
    context: common.UIAbilityContext
  ): Promise<LibraryTransferResult> {
    const rootPath: string = LibraryTransferService.uriToPath(selectedFolderUri)
    const result: LibraryTransferResult = new LibraryTransferResult()
    try {
      const candidates: Array<LegacyCandidate> = await LibraryTransferService.scanLegacyCandidates(rootPath)
      if (candidates.length === 0) {
        result.message = ServiceMsg.format('lt_legacy_no_records')
        return result
      }
      const archive: LibraryArchive = LibraryTransferService.buildLegacyArchive(candidates, rootPath)
      const imported: LibraryTransferResult = await LibraryTransferService.importArchiveData(
        archive, rootPath, context
      )
      if (imported.success) {
        imported.message = ServiceMsg.format('lt_legacy_restore_done', [String(imported.imported), String(imported.merged), String(imported.attachments)])
        if (imported.failed > 0) imported.message += ServiceMsg.format('lt_legacy_failed_suffix', [String(imported.failed)])
      }
      return imported
    } catch (e) {
      result.message = ServiceMsg.format('lt_legacy_restore_failed') + (e as Error).message
      hilog.error(DOMAIN, TAG, `recoverLegacyFolder failed: ${(e as Error).message}`)
      return result
    }
  }

  // ====================== Import progress (AppStorage) ======================
  // Imports run one at a time; StorageSettingsDialog renders these keys as a
  // text line plus an optional linear progress bar. Updates are throttled so
  // thousands of items cost nothing.
  private static progressLastMs: number = 0
  private static progressTotalItems: number = 0
  private static progressTotalAttachments: number = 0
  private static progressDoneAttachments: number = 0

  static reportImportProgress(text: string, percent: number, force: boolean = false): void {
    const now: number = Date.now()
    if (!force && now - LibraryTransferService.progressLastMs < 400) return
    LibraryTransferService.progressLastMs = now
    try {
      AppStorage.setOrCreate<string>('importProgressText', text)
      AppStorage.setOrCreate<number>('importProgressPercent', percent)
    } catch (_e) {
    }
  }

  static clearImportProgress(): void {
    LibraryTransferService.progressLastMs = 0
    LibraryTransferService.progressTotalItems = 0
    LibraryTransferService.progressTotalAttachments = 0
    LibraryTransferService.progressDoneAttachments = 0
    try {
      AppStorage.setOrCreate<string>('importProgressText', '')
      AppStorage.setOrCreate<number>('importProgressPercent', -1)
    } catch (_e) {
    }
  }

  /** Item-loop progress: attachments dominate the runtime, so blend the
   * per-item position with the attachment completion share. */
  private static reportItemProgress(doneItems: number): void {
    const totalItems: number = LibraryTransferService.progressTotalItems
    const totalAttachments: number = LibraryTransferService.progressTotalAttachments
    const doneAttachments: number = LibraryTransferService.progressDoneAttachments
    let percent: number = 0
    if (totalItems > 0) {
      const attachmentShare: number =
        totalAttachments > 0 ? doneAttachments / totalAttachments : 0
      percent = Math.floor(((doneItems - 1 + attachmentShare) / totalItems) * 100)
      if (percent < 0) percent = 0
      if (percent > 99) percent = 99
    }
    LibraryTransferService.reportImportProgress(ServiceMsg.format('lt_progress_importing', [
      doneItems.toString(), totalItems.toString(),
      doneAttachments.toString(), totalAttachments.toString()
    ]), percent)
  }

  private static async importArchiveData(
    archive: LibraryArchive,
    archiveRoot: string,
    context: common.UIAbilityContext,
    altRoot: string = ''
  ): Promise<LibraryTransferResult> {
    // Before any import, ensure external storage permissions are active.
    // The user may have just picked a *source* folder (not the configured storage
    // root), so persistFolderPermission would NOT have restored
    // externalPermissionHealthy.  Re-activate the configured root here.
    hilog.info(DOMAIN, TAG, `[IMPORT-DEBUG] importArchiveData start: isExternal=${StorageService.isExternalStorage()}, storageAvailable=${StorageService.isExternalStorageAvailable()}`)
    if (StorageService.isExternalStorage() && !StorageService.isExternalStorageAvailable()) {
      hilog.warn(DOMAIN, TAG, `[IMPORT-DEBUG] External permission NOT healthy, attempting re-activation`)
      try {
        await StorageService.activatePersistedPermission()
        hilog.info(DOMAIN, TAG, `[IMPORT-DEBUG] Re-activation result: storageAvailable=${StorageService.isExternalStorageAvailable()}`)
      } catch (e) {
        hilog.error(DOMAIN, TAG, `[IMPORT-DEBUG] Re-activation FAILED: ${(e as Error).message}`)
      }
    }
    const result: LibraryTransferResult = new LibraryTransferResult()
    const session: ImportSessionState = new ImportSessionState()
    try {
    hilog.info(DOMAIN, TAG, `importArchiveData: ${archive.items.length} items, ${archive.collections.length} collections`)
    const collectionMap: Map<number, number> = await LibraryTransferService.importCollections(
      archive.collections, session.createdCollectionIds)
    hilog.info(DOMAIN, TAG, `importArchiveData: collections imported, map size=${collectionMap.size}`)
    // Import progress: totals for the shared dialog indicator.
    LibraryTransferService.progressTotalItems = archive.items.length
    let progressAttachmentTotal: number = 0
    for (let a: number = 0; a < archive.items.length; a++) {
      const probe: LibraryArchiveItem = archive.items[a]
      progressAttachmentTotal += probe.attachments !== undefined ? probe.attachments.length : 0
    }
    LibraryTransferService.progressTotalAttachments = progressAttachmentTotal
    LibraryTransferService.progressDoneAttachments = 0
    LibraryTransferService.reportImportProgress(ServiceMsg.format('lt_progress_importing',
      ['0', String(archive.items.length), '0', String(progressAttachmentTotal)]), 0, true)
    // Keep only identities encountered in this import. Existing identities are
    // resolved through indexed database queries instead of loading the entire
    // library into the ArkTS heap.
    const itemKeyToId: Map<string, number> = new Map<string, number>()
    const importedAttachmentIds: Set<string> = new Set<string>()

    for (let i: number = 0; i < archive.items.length; i++) {
      const record: LibraryArchiveItem = archive.items[i]
      if (!record.item) {
        result.failed++
        continue
      }
      const importedItem: LiteratureItem = LibraryTransferService.normalizeImportedItem(record.item)
      const identity: string = LibraryTransferService.itemIdentity(importedItem)
      let targetItemId: number = itemKeyToId.get(identity) ?? 0
      if (targetItemId <= 0) {
        targetItemId = await DBHelper.findLiteratureItemIdByIdentity(importedItem)
        if (targetItemId > 0) itemKeyToId.set(identity, targetItemId)
      }
      const isNew: boolean = targetItemId <= 0
      let mergeSnapshot: MergedItemSnapshot | null = null
      if (isNew) {
        targetItemId = await DBHelper.insertLocalArticle(importedItem)
        hilog.info(DOMAIN, TAG, `importArchiveData: inserted item id=${targetItemId}, title=${importedItem.title.substring(0, 30)}`)
        if (targetItemId <= 0) {
          result.failed++
          continue
        }
        importedItem.id = targetItemId
        itemKeyToId.set(identity, targetItemId)
        session.createdItemIds.push(targetItemId)
        result.imported++
      } else {
        // Merge: only fill empty fields from imported data, skip if nothing to fill
        const existing: LiteratureItem | null = await DBHelper.queryLiteratureItemById(targetItemId)
        if (existing !== null) {
          mergeSnapshot = await LibraryTransferService.captureMergedItemSnapshot(targetItemId)
          session.mergedSnapshots.push(mergeSnapshot)
          const fieldsToSet: Array<string> = []
          const values: Array<string | number> = []
          LibraryTransferService.addMergeField(existing.author, importedItem.author,
            'author', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.title, importedItem.title,
            'title', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeNumberField(existing.year, importedItem.year,
            'year', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.publication, importedItem.publication,
            'publication', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.volume, importedItem.volume,
            'volume', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.issue, importedItem.issue,
            'issue', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.pages, importedItem.pages,
            'pages', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.publisher, importedItem.publisher,
            'publisher', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.conference, importedItem.conference,
            'conference', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.doi, importedItem.doi,
            'doi', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.summary, importedItem.summary,
            'summary', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.keywords, importedItem.keywords,
            'keywords', fieldsToSet, values, mergeSnapshot)
          LibraryTransferService.addMergeField(existing.link, importedItem.link,
            'link', fieldsToSet, values, mergeSnapshot)
          if (fieldsToSet.length > 0) {
            hilog.info(DOMAIN, TAG, `merge id=${targetItemId}: fields=[${fieldsToSet.join(',')}] author="${importedItem.author.substring(0, 40)}"`)
            await DBHelper.mergeEmptyFields(targetItemId, fieldsToSet, values)
          } else if (importedItem.author.length > 0 || importedItem.title.length > 0) {
            hilog.info(DOMAIN, TAG, `merge id=${targetItemId}: no empty fields to fill (existing author="${existing.author.substring(0, 30)}", imported author="${importedItem.author.substring(0, 30)}")`)
          }
        }
        session.mergedItemIds.add(targetItemId)
        result.merged++
      }

      try {
        await LibraryTransferService.importItemRelations(record, targetItemId, collectionMap, mergeSnapshot)
        await LibraryTransferService.importReadingData(record, targetItemId, mergeSnapshot)
        const attachmentOutcome: AttachmentImportOutcome = await LibraryTransferService.importAttachments(
          record, targetItemId, archiveRoot, context, importedAttachmentIds,
          session.createdAttachments, altRoot
        )
        result.attachments += attachmentOutcome.imported
        result.failed += attachmentOutcome.failed
        LibraryTransferService.progressDoneAttachments +=
          record.attachments !== undefined ? record.attachments.length : 0
        LibraryTransferService.reportItemProgress(i + 1)
      } catch (e) {
        result.failed++
        hilog.error(DOMAIN, TAG,
          `Import item ${record.sourceId ?? 0} failed: ${(e as Error).message}`)
        if (isNew) {
          // Do not leave a half-imported new record or its canonical files.
          const filesDeleted: boolean = await StorageService.deleteItemFiles(targetItemId, context)
          if (!filesDeleted) {
            throw new Error(ServiceMsg.format('lt_item_import_no_rollback', [String(targetItemId)]))
          }
          await DBHelper.permanentlyDeleteLiteratureItem(targetItemId)
          LibraryTransferService.removeNumber(session.createdItemIds, targetItemId)
          result.imported--
        } else {
          // A failed merge must abort the session so every earlier merge can be
          // restored together; continuing would report a partially-mutated item.
          throw new Error(ServiceMsg.format('lt_merge_import_failed', [String(targetItemId), (e as Error).message]))
        }
      }
      if ((i + 1) % 20 === 0) await LibraryTransferService.yieldToUi()
    }

    hilog.info(DOMAIN, TAG, `[IMPORT-DEBUG] Before sync: imported=${result.imported}, merged=${result.merged}, attachments=${result.attachments}, failed=${result.failed}`)
    LibraryTransferService.reportImportProgress(ServiceMsg.format('lt_progress_syncing'), 99, true)
    const structureSynced: boolean = await StorageService.syncLibraryStructure(context)
    hilog.info(DOMAIN, TAG, `[IMPORT-DEBUG] syncLibraryStructure result: ${structureSynced}`)
    const externalFinalized: boolean = structureSynced ?
      await LibraryTransferService.finalizeImportedExternalAttachments(importedAttachmentIds, context) : false
    hilog.info(DOMAIN, TAG, `[IMPORT-DEBUG] finalizeImportedExternalAttachments result: ${externalFinalized}`)
    // Metadata-only deltas (new category/subscription, zero literature) are
    // legitimate successful imports — do not require imported+merged > 0.
    // Metadata-only archives (new category/subscription, zero literature) are
    // legitimate successful imports — do not require imported+merged > 0.
    result.success = result.imported + result.merged > 0 && structureSynced && externalFinalized
    if (!structureSynced) result.failed++
    else if (!externalFinalized) result.failed++
    if (!structureSynced || !externalFinalized) {
      hilog.warn(DOMAIN, TAG, `[IMPORT-DEBUG] Import verification FAILED: structureSynced=${structureSynced}, externalFinalized=${externalFinalized}, isExternal=${StorageService.isExternalStorage()}, storageAvailable=${StorageService.isExternalStorageAvailable()}`)
      const rolledBack: boolean = await LibraryTransferService.rollbackImportSession(session, context)
      hilog.info(DOMAIN, TAG, `[IMPORT-DEBUG] Rollback result: ${rolledBack}`)
      if (rolledBack) {
        result.imported = 0
        result.attachments = 0
        result.merged = 0
        if (!structureSynced && StorageService.isExternalStorage() && !StorageService.isExternalStorageAvailable()) {
          result.message = ServiceMsg.format('lt_import_undone_permission')
        } else if (!structureSynced) {
          result.message = ServiceMsg.format('lt_import_undone_rollback')
        } else {
          result.message = ServiceMsg.format('lt_import_undone_pdf')
        }
        return result
      }
    }
    result.message = result.success ?
      ServiceMsg.format('lt_import_done', [String(result.imported), String(result.merged), String(result.attachments)]) :
      (structureSynced ? ServiceMsg.format('lt_import_incomplete_pdf') :
        ServiceMsg.format('lt_import_incomplete_check'))
    return result
    } catch (e) {
      result.success = false
      result.failed++
      hilog.error(DOMAIN, TAG, `Import session failed: ${(e as Error).message}`)
      const rolledBack: boolean = await LibraryTransferService.rollbackImportSession(session, context)
      if (rolledBack) {
        result.imported = 0
        result.merged = 0
        result.attachments = 0
        result.message = ServiceMsg.format('lt_import_failed_rolled_back', [(e as Error).message])
        return result
      }
       result.message = ServiceMsg.format('lt_import_failed_partial_rollback', [(e as Error).message])
       return result
     }
    finally {
      LibraryTransferService.clearImportProgress()
    }
  }

  private static async importJsonlArchive(
    dataPath: string,
    archiveRoot: string,
    context: common.UIAbilityContext
  ): Promise<LibraryTransferResult> {
    const state: JsonlImportState = new JsonlImportState()
    try {
      await LibraryTransferService.readJsonlRecords(dataPath,
        async (line: string, lineNumber: number): Promise<void> => {
          let record: JsonlArchiveRecord
          try {
            record = JSON.parse(line) as JsonlArchiveRecord
          } catch (e) {
            throw new Error(ServiceMsg.format('lt_line_invalid_json', [String(lineNumber), (e as Error).message]))
          }
          if (record.recordType === 'header') {
            if (state.headerSeen || record.kind !== ARCHIVE_KIND ||
              record.schemaVersion !== ARCHIVE_SCHEMA_VERSION) {
              throw new Error(ServiceMsg.format('lt_jsonl_header_invalid'))
            }
            state.headerSeen = true
            return
          }
          if (!state.headerSeen) throw new Error(ServiceMsg.format('lt_jsonl_header_missing'))
          if (record.recordType === 'feed') {
            if (record.feed !== null) {
              await DBHelper.upsertFeedForSync(record.feed)
              state.importedFeeds++
            }
            return
          }
          if (record.recordType === 'readstate') {
            const all: Array<RssFeed> = await DBHelper.queryAllFeeds()
            let feedId: number = 0
            for (let f: number = 0; f < all.length; f++) {
              if (all[f].url === record.feedUrl) {
                feedId = all[f].id
                break
              }
            }
            if (feedId > 0) {
              // Bidirectional: addedKeys were marked read on the sending
              // device, removedKeys were marked unread there.
              const apply = async (key: string, read: boolean): Promise<void> => {
                const articleId: number = await DBHelper.queryArticleIdByKey(feedId, key)
                if (articleId > 0) {
                  await DBHelper.updateArticleReadStatus(articleId, read)
                }
              }
              for (let k: number = 0; k < record.addedKeys.length; k++) {
                await apply(record.addedKeys[k], true)
              }
              for (let k: number = 0; k < record.removedKeys.length; k++) {
                await apply(record.removedKeys[k], false)
              }
            }
            return
          }
          if (record.recordType === 'website') {
            if (record.website !== null) {
              await DBHelper.upsertWebsiteForSync(record.website)
              state.importedWebsites++
            }
            return
          }
          if (record.recordType === 'tombstone') {
            // Deletions carried by the archive, keyed by the same identity
            // the item merge computes so lookups always line up.
            for (let i: number = 0; i < record.tombstones.length; i++) {
              const entry: LibraryTombstoneEntry = record.tombstones[i]
              const probe: LiteratureItem = new LiteratureItem()
              probe.doi = entry.doi
              probe.link = entry.link
              probe.title = entry.title
              const identity: string = LibraryTransferService.itemIdentity(probe)
              const previous: LibraryTombstoneEntry | undefined =
                state.execution.tombstones.get(identity)
              if (previous === undefined || entry.deletedAt > previous.deletedAt) {
                state.execution.tombstones.set(identity, entry)
              }
            }
            return
          }
          if (record.recordType === 'collection') {
            if (state.execution.processed > 0 || record.collection === null) {
              throw new Error(ServiceMsg.format('lt_line_invalid_collection', [String(lineNumber)]))
            }
            state.collections.push(record.collection)
            return
          }
          if (record.recordType === 'item') {
            if (state.endSeen || record.item === null) throw new Error(ServiceMsg.format('lt_line_invalid_item', [String(lineNumber)]))
            if (state.execution.processed === 0) {
              state.execution.collectionMap = await LibraryTransferService.importCollections(
                state.collections, state.execution.session.createdCollectionIds)
            }
            if (state.execution.processed >= MAX_IMPORT_ITEMS) {
              throw new Error(ServiceMsg.format('lt_package_too_many_records', [String(MAX_IMPORT_ITEMS)]))
            }
            await LibraryTransferService.importOneArchiveItem(
              record.item, archiveRoot, context, state.execution)
            state.execution.processed++
            if (state.execution.processed % 20 === 0) await LibraryTransferService.yieldToUi()
            return
          }
          if (record.recordType === 'end') {
            if (state.endSeen) throw new Error(ServiceMsg.format('lt_jsonl_duplicate_end'))
            state.endSeen = true
            state.declaredItemCount = record.itemCount
            state.declaredAttachmentCount = record.attachmentCount
            return
          }
          throw new Error(ServiceMsg.format('lt_line_unsupported_type', [String(lineNumber)]))
        })
      if (!state.headerSeen || !state.endSeen) throw new Error(ServiceMsg.format('lt_jsonl_incomplete'))
      if (state.execution.processed === 0) {
        state.execution.collectionMap = await LibraryTransferService.importCollections(
          state.collections, state.execution.session.createdCollectionIds)
      }
      if (state.declaredItemCount !== state.execution.processed) {
        throw new Error(ServiceMsg.format('lt_count_mismatch', [String(state.execution.processed), String(state.declaredItemCount)]))
      }
      // Tombstones for items ABSENT from the archive: trash the local copies
      // so another device's deletion survives this device's next push
      // instead of writing the deleted items back into the cloud snapshot.
      const tombstoneEntries: Array<LibraryTombstoneEntry> =
        Array.from(state.execution.tombstones.values())
      for (let i: number = 0; i < tombstoneEntries.length; i++) {
        const entry: LibraryTombstoneEntry = tombstoneEntries[i]
        const probe: LiteratureItem = new LiteratureItem()
        probe.doi = entry.doi
        probe.link = entry.link
        probe.title = entry.title
        const localId: number = await DBHelper.findLiteratureItemIdByIdentity(probe)
        if (localId <= 0) continue
        const row: LiteratureItem | null = await DBHelper.queryLiteratureItemById(localId)
        if (row !== null && row.deletedAt < entry.deletedAt &&
          row.dateModified <= entry.deletedAt) {
          await DBHelper.trashLiteratureItemPreservingModified(localId, entry.deletedAt)
          state.execution.result.merged++
        }
      }
      return await LibraryTransferService.finalizeImportExecution(state.execution, context)
    } catch (e) {
      const result: LibraryTransferResult = state.execution.result
      result.failed++
      const rolledBack: boolean = await LibraryTransferService.rollbackImportSession(
        state.execution.session, context)
      if (rolledBack) {
        result.imported = 0
        result.merged = 0
        result.attachments = 0
        result.message = ServiceMsg.format('lt_import_failed_rolled_back', [(e as Error).message])
      } else {
        result.message = ServiceMsg.format('lt_import_failed_partial_rollback', [(e as Error).message])
      }
      return result
    }
  }

  private static async importOneArchiveItem(
    record: LibraryArchiveItem,
    archiveRoot: string,
    context: common.UIAbilityContext,
    execution: ImportExecutionState
  ): Promise<void> {
    if (!record.item) {
      execution.result.failed++
      return
    }
    const importedItem: LiteratureItem = LibraryTransferService.normalizeImportedItem(record.item)
    const identity: string = LibraryTransferService.itemIdentity(importedItem)
    let targetItemId: number = execution.itemKeyToId.get(identity) ?? 0
    if (targetItemId <= 0) {
      targetItemId = await DBHelper.findLiteratureItemIdByIdentity(importedItem)
      if (targetItemId > 0) execution.itemKeyToId.set(identity, targetItemId)
    }
    // A tombstone newer than the cloud copy means another device deleted this
    // item after its last edit: honor the deletion — trash the local row when
    // this device holds no newer edits — and never re-insert it as live.
    const tombstone: LibraryTombstoneEntry | undefined = execution.tombstones.get(identity)
    const tombstonedAt: number = tombstone !== undefined ? tombstone.deletedAt : 0
    if (tombstonedAt > importedItem.dateModified) {
      if (targetItemId > 0) {
        const existingRow: LiteratureItem | null =
          await DBHelper.queryLiteratureItemById(targetItemId)
        if (existingRow !== null && existingRow.deletedAt < tombstonedAt &&
          existingRow.dateModified <= tombstonedAt) {
          await DBHelper.trashLiteratureItemPreservingModified(targetItemId, tombstonedAt)
          execution.result.merged++
        }
      }
      return
    }
    const isNew: boolean = targetItemId <= 0
    let mergeSnapshot: MergedItemSnapshot | null = null
    if (isNew) {
      targetItemId = await DBHelper.insertLocalArticle(importedItem)
      if (targetItemId <= 0) throw new Error(ServiceMsg.format('lt_cannot_create_item'))
      execution.itemKeyToId.set(identity, targetItemId)
      execution.session.createdItemIds.push(targetItemId)
      execution.result.imported++
    } else {
      const existing: LiteratureItem | null = await DBHelper.queryLiteratureItemById(targetItemId)
      if (existing === null) throw new Error(ServiceMsg.format('lt_existing_item_missing', [String(targetItemId)]))
      mergeSnapshot = await LibraryTransferService.captureMergedItemSnapshot(targetItemId)
      execution.session.mergedSnapshots.push(mergeSnapshot)
      const unpushedLocalEdits: boolean =
        await DBHelper.hasPendingCloudSyncEventForItem(targetItemId)
      const strategy: string = PreferencesUtil.getCloudConflictStrategy()
      if (importedItem.dateModified > existing.dateModified) {
        if (unpushedLocalEdits && strategy !== 'cloud') {
          // TRUE CONFLICT: this device has local edits it never pushed, and
          // the cloud copy is newer. With the default "ask" strategy the
          // local version is preserved as a separate conflict copy; with
          // "local wins" the incoming version is ignored entirely.
          if (strategy === 'local') {
            hilog.info(DOMAIN, TAG,
              `conflict (local wins): kept local item=${targetItemId}`)
            execution.session.mergedItemIds.add(targetItemId)
            execution.result.merged++
            return
          }
          const copy: LiteratureItem = existing.clone()
          copy.id = 0
          copy.title = (copy.title.length > 0 ? copy.title : existing.doi) +
            ' (Conflict copy)'
          copy.dateModified = existing.dateModified
          const copyId: number = await DBHelper.insertLocalArticle(copy)
          hilog.warn(DOMAIN, TAG,
            `conflict copy created: local=${copyId}, incoming=${targetItemId}`)
        }
        // Last-writer-wins: the archived copy carries newer edits, so its full
        // field set replaces the local one (ID and relations stay untouched).
        // Reading progress is deliberately one-way (Unread→Reading→Read): a
        // cloud copy that predates a local "mark as read" must never drag the
        // item back to unread after a sync.
        if ((importedItem.readStatus ?? 0) < (existing.readStatus ?? 0)) {
          importedItem.readStatus = existing.readStatus
          mergeSnapshot.restoredFieldNames.push('read_status_kept')
        }
        await DBHelper.updateLiteratureItemPreservingModified(targetItemId, importedItem)
        mergeSnapshot.restoredFieldNames.push('lww_full')
      } else if (unpushedLocalEdits && strategy === 'cloud' &&
        importedItem.dateModified !== existing.dateModified) {
        // "Cloud wins": the archived copy replaces the local one even when the
        // local revision claims to be newer (no conflict copy is kept).
        // Reading progress stays one-way here as well.
        if ((importedItem.readStatus ?? 0) < (existing.readStatus ?? 0)) {
          importedItem.readStatus = existing.readStatus
        }
        await DBHelper.updateLiteratureItemPreservingModified(targetItemId, importedItem)
        mergeSnapshot.restoredFieldNames.push('lww_force_cloud')
      } else {
        // Local copy is newer (or equally old): keep it, only let the archive
        // fill fields that are still empty locally.
        const fields: Array<string> = []
        const values: Array<string | number> = []
        LibraryTransferService.collectMergeFields(existing, importedItem, fields, values, mergeSnapshot)
        if (fields.length > 0) await DBHelper.mergeEmptyFields(targetItemId, fields, values)
      }
      execution.session.mergedItemIds.add(targetItemId)
      execution.result.merged++
    }
    await LibraryTransferService.importItemRelations(
      record, targetItemId, execution.collectionMap, mergeSnapshot)
    await LibraryTransferService.importReadingData(record, targetItemId, mergeSnapshot)
    const attachmentOutcome: AttachmentImportOutcome = await LibraryTransferService.importAttachments(
      record, targetItemId, archiveRoot, context, execution.importedAttachmentIds,
      execution.session.createdAttachments)
    execution.result.attachments += attachmentOutcome.imported
    execution.result.failed += attachmentOutcome.failed
  }

  private static collectMergeFields(
    existing: LiteratureItem,
    imported: LiteratureItem,
    fields: Array<string>,
    values: Array<string | number>,
    snapshot: MergedItemSnapshot
  ): void {
    LibraryTransferService.addMergeField(existing.author, imported.author, 'author', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.title, imported.title, 'title', fields, values, snapshot)
    LibraryTransferService.addMergeNumberField(existing.year, imported.year, 'year', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.publication, imported.publication,
      'publication', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.volume, imported.volume, 'volume', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.issue, imported.issue, 'issue', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.pages, imported.pages, 'pages', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.publisher, imported.publisher,
      'publisher', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.conference, imported.conference,
      'conference', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.doi, imported.doi, 'doi', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.summary, imported.summary, 'summary', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.keywords, imported.keywords, 'keywords', fields, values, snapshot)
    LibraryTransferService.addMergeField(existing.link, imported.link, 'link', fields, values, snapshot)
  }

  private static async finalizeImportExecution(
    execution: ImportExecutionState,
    context: common.UIAbilityContext
  ): Promise<LibraryTransferResult> {
    const result: LibraryTransferResult = execution.result
    const structureSynced: boolean = await StorageService.syncLibraryStructure(context)
    const externalFinalized: boolean = structureSynced ?
      await LibraryTransferService.finalizeImportedExternalAttachments(
        execution.importedAttachmentIds, context) : false
    result.success = structureSynced && externalFinalized
    if (!structureSynced || !externalFinalized) {
      result.failed++
      const rolledBack: boolean = await LibraryTransferService.rollbackImportSession(execution.session, context)
      if (rolledBack) {
        result.imported = 0
        result.merged = 0
        result.attachments = 0
        result.message = ServiceMsg.format('lt_import_undone_rollback')
      } else {
        result.message = ServiceMsg.format('lt_import_undone_no_rollback')
      }
      return result
    }
    result.message = ServiceMsg.format('lt_import_done',
      [String(result.imported), String(result.merged), String(result.attachments)])
    return result
  }

  private static async readJsonlRecords(
    path: string,
    handler: (line: string, lineNumber: number) => Promise<void>
  ): Promise<void> {
    let file: fs.File | null = null
    try {
      const size: number = (await fs.stat(path)).size
      if (size <= 0) throw new Error(ServiceMsg.format('lt_jsonl_empty'))
      file = await fs.open(path, fs.OpenMode.READ_ONLY)
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8')
      const buffer: ArrayBuffer = new ArrayBuffer(256 * 1024)
      let pending: string = ''
      let lineNumber: number = 0
      while (true) {
        const readCount: number = await fs.read(file.fd, buffer)
        if (readCount <= 0) break
        pending += decoder.decodeToString(new Uint8Array(buffer, 0, readCount), { stream: true })
        if (pending.length > MAX_JSONL_LINE_CHARS) {
          const newlineIndex: number = pending.indexOf('\n')
          if (newlineIndex < 0 || newlineIndex > MAX_JSONL_LINE_CHARS) {
            throw new Error(ServiceMsg.format('lt_jsonl_record_too_large'))
          }
        }
        let newline: number = pending.indexOf('\n')
        while (newline >= 0) {
          lineNumber++
          const line: string = pending.substring(0, newline).replace(/\r$/, '')
          pending = pending.substring(newline + 1)
          if (line.trim().length > 0) await handler(line, lineNumber)
          newline = pending.indexOf('\n')
        }
      }
      pending += decoder.decodeToString(new Uint8Array(0), { stream: false })
      if (pending.trim().length > 0) {
        if (pending.length > MAX_JSONL_LINE_CHARS) throw new Error(ServiceMsg.format('lt_jsonl_last_record_too_large'))
        lineNumber++
        await handler(pending.replace(/\r$/, ''), lineNumber)
      }
    } catch (e) {
      throw new Error(ServiceMsg.format('lt_jsonl_read_failed', [(e as Error).message]))
    } finally {
      if (file !== null) {
        try {
          await fs.close(file.fd)
        } catch (_e) {
        }
      }
    }
  }

  private static async rollbackImportSession(
    session: ImportSessionState,
    context: common.UIAbilityContext
  ): Promise<boolean> {
    let filesDeleted: boolean = true
    for (let i: number = session.createdAttachments.length - 1; i >= 0; i--) {
      const attachment: Attachment = session.createdAttachments[i]
      if (!await StorageService.deleteAttachmentFiles(attachment, context)) filesDeleted = false
    }
    // Preserve database ownership whenever even one external file could not be
    // removed. This avoids turning an inaccessible PDF into an untracked orphan.
    if (!filesDeleted) return false

    let success: boolean = true
    for (let i: number = session.createdAttachments.length - 1; i >= 0; i--) {
      const attachment: Attachment = session.createdAttachments[i]
      try {
        await DBHelper.deleteAttachment(attachment.id)
      } catch (e) {
        success = false
        hilog.warn(DOMAIN, TAG,
          `Failed to roll back imported attachment ${attachment.id}: ${(e as Error).message}`)
      }
    }
    for (let i: number = session.mergedSnapshots.length - 1; i >= 0; i--) {
      if (!await LibraryTransferService.restoreMergedItemSnapshot(session.mergedSnapshots[i])) {
        success = false
      }
    }
    for (let i: number = session.createdItemIds.length - 1; i >= 0; i--) {
      try {
        await DBHelper.permanentlyDeleteLiteratureItem(session.createdItemIds[i])
      } catch (e) {
        success = false
        hilog.warn(DOMAIN, TAG,
          `Failed to roll back imported item ${session.createdItemIds[i]}: ${(e as Error).message}`)
      }
    }
    for (let i: number = session.createdCollectionIds.length - 1; i >= 0; i--) {
      try {
        await DBHelper.deleteCollection(session.createdCollectionIds[i])
      } catch (e) {
        success = false
        hilog.warn(DOMAIN, TAG,
          `Failed to roll back imported collection ${session.createdCollectionIds[i]}: ${(e as Error).message}`)
      }
    }
    return success
  }

  private static async captureMergedItemSnapshot(itemId: number): Promise<MergedItemSnapshot> {
    const snapshot: MergedItemSnapshot = new MergedItemSnapshot()
    snapshot.itemId = itemId
    const collectionIds: Array<number> = await DBHelper.queryCollectionIdsByArticleId(itemId)
    for (let i: number = 0; i < collectionIds.length; i++) snapshot.collectionIdsBefore.add(collectionIds[i])
    const tags: Array<Tag> = await DBHelper.queryTagsByArticleId(itemId)
    for (let i: number = 0; i < tags.length; i++) snapshot.tagIdsBefore.add(tags[i].id)
    snapshot.annotationsBefore = await DBHelper.queryPdfAnnotationsJson(itemId)
    return snapshot
  }

  private static addMergeField(
    existingValue: string,
    importedValue: string,
    fieldName: string,
    fieldsToSet: Array<string>,
    values: Array<string | number>,
    snapshot: MergedItemSnapshot
  ): void {
    if (existingValue.length > 0 || importedValue.length === 0) return
    fieldsToSet.push(fieldName)
    values.push(importedValue)
    snapshot.restoredFieldNames.push(fieldName)
    snapshot.restoredFieldValues.push(existingValue)
  }

  private static addMergeNumberField(
    existingValue: number,
    importedValue: number,
    fieldName: string,
    fieldsToSet: Array<string>,
    values: Array<string | number>,
    snapshot: MergedItemSnapshot
  ): void {
    if (existingValue !== 0 || importedValue <= 0) return
    fieldsToSet.push(fieldName)
    values.push(importedValue)
    snapshot.restoredFieldNames.push(fieldName)
    snapshot.restoredFieldValues.push(existingValue)
  }

  private static async restoreMergedItemSnapshot(snapshot: MergedItemSnapshot): Promise<boolean> {
    let success: boolean = true
    try {
      if (snapshot.restoredFieldNames.length > 0) {
        await DBHelper.mergeEmptyFields(
          snapshot.itemId, snapshot.restoredFieldNames, snapshot.restoredFieldValues)
      }
      const currentCollections: Array<number> = await DBHelper.queryCollectionIdsByArticleId(snapshot.itemId)
      for (let i: number = 0; i < currentCollections.length; i++) {
        if (!snapshot.collectionIdsBefore.has(currentCollections[i])) {
          await DBHelper.removeArticleFromCollection(snapshot.itemId, currentCollections[i])
        }
      }
      const currentTags: Array<Tag> = await DBHelper.queryTagsByArticleId(snapshot.itemId)
      for (let i: number = 0; i < currentTags.length; i++) {
        if (!snapshot.tagIdsBefore.has(currentTags[i].id)) {
          await DBHelper.removeArticleTag(snapshot.itemId, currentTags[i].id)
        }
      }
      for (let i: number = snapshot.createdNoteIds.length - 1; i >= 0; i--) {
        await DBHelper.deleteNote(snapshot.createdNoteIds[i])
      }
      if (snapshot.annotationsChanged) {
        await DBHelper.savePdfAnnotationsJson(snapshot.itemId, snapshot.annotationsBefore)
      }
    } catch (e) {
      success = false
      hilog.error(DOMAIN, TAG,
        `Failed to restore merged item ${snapshot.itemId}: ${(e as Error).message}`)
    }
    return success
  }

  private static removeNumber(values: Array<number>, target: number): void {
    const index: number = values.indexOf(target)
    if (index >= 0) values.splice(index, 1)
  }

  private static async finalizeImportedExternalAttachments(
    importedAttachmentIds: Set<string>,
    context: common.UIAbilityContext
  ): Promise<boolean> {
    if (!StorageService.isExternalStorage() || importedAttachmentIds.size === 0) return true
    const ids: Array<string> = Array.from(importedAttachmentIds.values())
    const verified: Array<Attachment> = []
    for (let i: number = 0; i < ids.length; i++) {
      const attachment: Attachment | null = await DBHelper.queryAttachmentById(ids[i])
      if (attachment === null) continue
      const externalPath: string = StorageService.resolveExternalAttachmentPath(attachment)
      if (externalPath.length === 0) {
        hilog.error(DOMAIN, TAG, `External publication missing for attachment ${attachment.id}`)
        return false
      }
      try {
        const externalSize: number = (await fs.stat(externalPath)).size
        if (externalSize <= 0 || (attachment.fileSize > 0 && externalSize !== attachment.fileSize)) {
          hilog.error(DOMAIN, TAG, `External publication size mismatch for attachment ${attachment.id}`)
          return false
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG,
          `External publication verification failed for ${attachment.id}: ${(e as Error).message}`)
        return false
      }
      verified.push(attachment)
    }
    for (let i: number = 0; i < verified.length; i++) {
      if (!await StorageService.removePrivateAttachmentCopy(verified[i], context)) return false
    }
    return true
  }

  private static async importCollections(
    collections: Array<Collection>,
    createdCollectionIds: Array<number>
  ): Promise<Map<number, number>> {
    const mapping: Map<number, number> = new Map<number, number>()
    const existing: Array<Collection> = await DBHelper.queryAllCollections()
    const pending: Array<Collection> = collections.slice()
    let guard: number = 0
    while (pending.length > 0 && guard < collections.length + 2) {
      guard++
      let progressed: boolean = false
      for (let i: number = pending.length - 1; i >= 0; i--) {
        const source: Collection = pending[i]
        if (source.parentId > 0 && !mapping.has(source.parentId)) continue
        const targetParentId: number = source.parentId > 0 ? (mapping.get(source.parentId) ?? 0) : 0
        const sourceName: string = source.name ?? '未命名分类'
        let targetId: number = LibraryTransferService.findCollectionId(existing, sourceName, targetParentId)
        if (targetId <= 0) {
          targetId = await DBHelper.insertCollection(sourceName, targetParentId,
            source.sortOrder ?? 0, source.dateAdded ?? 0)
          const inserted: Collection = new Collection()
          inserted.id = targetId
          inserted.name = sourceName
          inserted.parentId = targetParentId
          inserted.sortOrder = source.sortOrder ?? 0
          inserted.dateAdded = source.dateAdded ?? 0
          existing.push(inserted)
          createdCollectionIds.push(targetId)
        }
        mapping.set(source.id, targetId)
        pending.splice(i, 1)
        progressed = true
      }
      if (!progressed) break
    }
    for (let i: number = 0; i < pending.length; i++) {
      const source: Collection = pending[i]
      const sourceName: string = source.name ?? '未命名分类'
      let targetId: number = LibraryTransferService.findCollectionId(existing, sourceName, 0)
      if (targetId <= 0) {
        targetId = await DBHelper.insertCollection(
          sourceName, 0, source.sortOrder ?? 0, source.dateAdded ?? 0
        )
        createdCollectionIds.push(targetId)
      }
      mapping.set(source.id, targetId)
    }
    return mapping
  }

  private static async importItemRelations(
    record: LibraryArchiveItem,
    itemId: number,
    collectionMap: Map<number, number>,
    mergeSnapshot: MergedItemSnapshot | null
  ): Promise<void> {
    const collectionIds: Array<number> = record.collectionIds ?? []
    for (let i: number = 0; i < collectionIds.length; i++) {
      const mappedId: number = collectionMap.get(collectionIds[i]) ?? 0
      if (mappedId > 0) await DBHelper.addArticleToCollection(itemId, mappedId)
    }

    const tags: Array<Tag> = record.tags ?? []
    for (let i: number = 0; i < tags.length; i++) {
      const name: string = (tags[i].name ?? '').trim()
      if (name.length === 0) continue
      let tag: Tag | null = await DBHelper.queryTagByName(name)
      if (tag === null) {
        const tagId: number = await DBHelper.insertTag(name)
        tag = new Tag()
        tag.id = tagId
        tag.name = name
      }
      if (tag.id > 0) await DBHelper.addArticleTag(itemId, tag.id)
    }

    const existingNotes: Array<Note> = await DBHelper.queryNotesByArticleId(itemId)
    const notes: Array<Note> = record.notes ?? []
    for (let i: number = 0; i < notes.length; i++) {
      const content: string = notes[i].content ?? ''
      if (content.trim().length === 0 || LibraryTransferService.hasNote(existingNotes, content)) continue
      const noteId: number = await DBHelper.insertNote(
        itemId, content, notes[i].dateAdded ?? 0, notes[i].dateModified ?? 0)
      if (mergeSnapshot !== null && noteId > 0) mergeSnapshot.createdNoteIds.push(noteId)
    }
  }

  private static async importReadingData(
    record: LibraryArchiveItem,
    itemId: number,
    mergeSnapshot: MergedItemSnapshot | null
  ): Promise<void> {
    // Reading progress travels with the archive; last-writer-wins by
    // lastReadTime so an older device cannot drag the position backwards.
    const readingState: PdfReadingState | null = record.readingState
    if (readingState !== null && readingState !== undefined) {
      const existingState: PdfReadingState | null = await DBHelper.queryPdfReadingState(itemId)
      if (existingState === null || readingState.lastReadTime > existingState.lastReadTime) {
        readingState.articleId = itemId
        await DBHelper.savePdfReadingState(readingState)
      }
    }
    const annotations: string = record.annotationsJson ?? '[]'
    if (annotations.length > 2) {
      try {
        const parsed: Object = JSON.parse(annotations) as Object
        if (Array.isArray(parsed)) {
          const existingAnnotations: string = await DBHelper.queryPdfAnnotationsJson(itemId)
          if (existingAnnotations.length <= 2) {
            await DBHelper.savePdfAnnotationsJson(itemId, annotations)
            if (mergeSnapshot !== null) mergeSnapshot.annotationsChanged = true
          }
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `Ignored invalid annotation data for item ${itemId}`)
      }
    }
  }

  /**
   * Imports every attachment that is not already present on the target item.
   * Zotero records can contain multiple PDFs, and a repeated import must be
   * able to fill files that were absent from an earlier incomplete export.
   */
  private static async importAttachments(
    record: LibraryArchiveItem,
    itemId: number,
    archiveRoot: string,
    context: common.UIAbilityContext,
    importedAttachmentIds: Set<string>,
    createdAttachments: Array<Attachment>,
    altRoot: string = ''
  ): Promise<AttachmentImportOutcome> {
    const outcome: AttachmentImportOutcome = new AttachmentImportOutcome()
    const existing: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(itemId)
    const attachments: Array<LibraryArchiveAttachment> = record.attachments ?? []
    if (attachments.length === 0) return outcome
    let hasPrimary: boolean = false
    for (let i: number = 0; i < existing.length; i++) {
      if (existing[i].isPrimary) hasPrimary = true
    }
    const sourceFileNames: Set<string> = new Set<string>()
    for (let i: number = 0; i < existing.length; i++) {
      sourceFileNames.add((existing[i].fileName ?? '').trim().toLowerCase())
    }
    for (let i: number = 0; i < attachments.length; i++) {
      const source: LibraryArchiveAttachment = attachments[i]
      if (!source.attachment || !LibraryTransferService.isSafeRelativePath(source.relativePath)) {
        outcome.failed++
        continue
      }
      const sourcePath: string = await LibraryTransferService.resolveFirstExisting(
        archiveRoot + '/' + source.relativePath,
        altRoot.length > 0 ? altRoot + '/' + source.relativePath : '')
      if (sourcePath.length === 0) {
        outcome.failed++
        continue
      }
      const matchingContentAttachmentId: string =
        await LibraryTransferService.findMatchingAttachmentIdByContent(
          existing, sourcePath, context)
      if (matchingContentAttachmentId.length > 0) {
        importedAttachmentIds.add(matchingContentAttachmentId)
        continue
      }
      const baseFileName: string = LibraryTransferService.safeSegment(
        source.attachment.fileName ?? '', 'original.pdf'
      )
      const normalizedBaseName: string = baseFileName.toLowerCase()
      const duplicateSourceName: boolean = sourceFileNames.has(normalizedBaseName)
      let fileName: string = duplicateSourceName ?
        LibraryTransferService.uniqueSourceFileName(baseFileName, source.relativePath) : baseFileName
      let collisionIndex: number = 1
      while (sourceFileNames.has(fileName.toLowerCase())) {
        fileName = LibraryTransferService.uniqueSourceFileName(
          baseFileName, source.relativePath + '#' + collisionIndex.toString())
        collisionIndex++
      }
      sourceFileNames.add(fileName.toLowerCase())
      let hexId: string = source.attachment.id ?? ''
      if (!/^[0-9a-fA-F]{8}$/.test(hexId) || await DBHelper.queryAttachmentById(hexId) !== null) {
        hexId = await StorageService.generateHexId()
      }
      const imported: Attachment | null = await StorageService.saveFileToHexStorage(
        hexId, sourcePath, fileName, itemId, context
      )
      if (imported === null) {
        outcome.failed++
        continue
      }
      const mimeType: string = source.attachment.mimeType ?? ''
      imported.mimeType = mimeType.length > 0 ? source.attachment.mimeType : imported.mimeType
      imported.createdTime = source.attachment.createdTime ?? 0
      imported.isPrimary = !hasPrimary && (source.attachment.isPrimary || outcome.imported === 0)
      if (imported.isPrimary) hasPrimary = true
      try {
        await DBHelper.insertAttachment(imported)
        existing.push(imported)
        createdAttachments.push(imported)
        importedAttachmentIds.add(imported.id)
        outcome.imported++
      } catch (e) {
        outcome.failed++
        await StorageService.deleteAttachmentFiles(imported, context)
        hilog.error(DOMAIN, TAG,
          `Attachment import rolled back for ${hexId}: ${(e as Error).message}`)
      }
    }
    return outcome
  }

  /**
   * File names and local attachment IDs are not stable across devices. Use the
   * PDF bytes as the final duplicate check so independently imported copies of
   * the same document converge to one attachment on the target item.
   */
  private static async findMatchingAttachmentIdByContent(
    attachments: Array<Attachment>,
    sourcePath: string,
    context: common.UIAbilityContext
  ): Promise<string> {
    let sourceSha256: string = ''
    try {
      sourceSha256 = await StorageService.sha256File(sourcePath)
    } catch (sourceHashError) {
      hilog.warn(DOMAIN, TAG,
        `Source attachment hash failed: ${(sourceHashError as Error).message}`)
      return ''
    }
    for (let i: number = 0; i < attachments.length; i++) {
      const candidatePath: string = StorageService.resolveAttachmentPath(attachments[i], context)
        if (candidatePath.length === 0 || !await LibraryTransferService.fileExists(candidatePath)) continue
      try {
        const candidateSha256: string = await StorageService.sha256File(candidatePath)
        if (candidateSha256 === sourceSha256) return attachments[i].id
      } catch (candidateHashError) {
        hilog.warn(DOMAIN, TAG,
          `Existing attachment hash failed: ${(candidateHashError as Error).message}`)
      }
    }
    return ''
  }

  private static uniqueSourceFileName(fileName: string, sourcePath: string): string {
    let hash: number = 0
    for (let i: number = 0; i < sourcePath.length; i++) {
      hash = ((hash * 31) + sourcePath.charCodeAt(i)) & 0x7FFFFFFF
    }
    const token: string = hash.toString(16).padStart(8, '0').substring(0, 8)
    const dot: number = fileName.lastIndexOf('.')
    const base: string = dot > 0 ? fileName.substring(0, dot) : fileName
    const extension: string = dot > 0 ? fileName.substring(dot) : ''
    return base + ' [' + token + ']' + extension
  }

  private static async scanLegacyCandidates(rootPath: string): Promise<Array<LegacyCandidate>> {
    const candidatesByKey: Map<string, LegacyCandidate> = new Map<string, LegacyCandidate>()
    await LibraryTransferService.scanLegacyDirectory(rootPath, rootPath, candidatesByKey)
    const candidates: Array<LegacyCandidate> = Array.from(candidatesByKey.values())
    for (let i: number = 0; i < candidates.length; i++) {
      if (candidates[i].collectionPaths.length === 0 && candidates[i].metadata.collections) {
        for (let j: number = 0; j < candidates[i].metadata.collections.length; j++) {
          const name: string = (candidates[i].metadata.collections[j].name ?? '').trim()
          if (name.length > 0 && candidates[i].collectionPaths.indexOf(name) < 0) {
            candidates[i].collectionPaths.push(name)
          }
        }
      }
    }
    return candidates
  }

  private static async scanLegacyDirectory(
    rootPath: string,
    directoryPath: string,
    candidates: Map<string, LegacyCandidate>
  ): Promise<void> {
    if (!await LibraryTransferService.fileExists(directoryPath)) return
    let names: Array<string> = []
    try {
      names = await fs.listFile(directoryPath)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `scanLegacyDirectory list failed for ${directoryPath}: ${(e as Error).message}`)
      return
    }
    let metadataPath: string = ''
    for (let i: number = 0; i < names.length; i++) {
      const path: string = names[i].startsWith(directoryPath) ? names[i] : directoryPath + '/' + names[i]
      let isDirectory: boolean = true
      let baseName: string = ''
      try {
        const stat: fs.Stat = await fs.stat(path)
        isDirectory = stat.isDirectory()
        baseName = LibraryTransferService.fileName(path)
      } catch (e) {
        continue
      }
      if (!isDirectory && baseName === METADATA_FILE) {
        metadataPath = path
        break
      }
    }
    if (metadataPath.length > 0) {
      await LibraryTransferService.addLegacyCandidate(rootPath, directoryPath, metadataPath, candidates)
      return
    }
    for (let i: number = 0; i < names.length; i++) {
      const path: string = names[i].startsWith(directoryPath) ? names[i] : directoryPath + '/' + names[i]
      let isDir: boolean = false
      try {
        isDir = (await fs.stat(path)).isDirectory()
      } catch (e) {
        continue
      }
      if (isDir) {
        await LibraryTransferService.scanLegacyDirectory(rootPath, path, candidates)
      }
    }
  }

  private static async addLegacyCandidate(
    rootPath: string,
    itemDirectory: string,
    metadataPath: string,
    candidates: Map<string, LegacyCandidate>
  ): Promise<void> {
    try {
      const metadata: LegacyMetadataFile = JSON.parse(await fs.readText(metadataPath)) as LegacyMetadataFile
      if (!metadata.item) return
      const metadataKey: string = metadata.itemKey ?? ''
      const attachmentId: string = metadata.attachment ? (metadata.attachment.id ?? '') : ''
      const key: string = metadataKey.length > 0 ? metadataKey :
        (attachmentId.length > 0 ? attachmentId :
          LibraryTransferService.itemIdentity(metadata.item))
      let candidate: LegacyCandidate | undefined = candidates.get(key)
      if (candidate === undefined) {
        candidate = new LegacyCandidate()
        candidate.key = key
        candidate.metadata = metadata
        candidate.sourceFilePath = await LibraryTransferService.findLegacyAttachment(itemDirectory, metadata.attachment)
        candidates.set(key, candidate)
      } else if (candidate.sourceFilePath.length === 0) {
        candidate.sourceFilePath = await LibraryTransferService.findLegacyAttachment(itemDirectory, metadata.attachment)
      }
      const collectionPath: string = LibraryTransferService.legacyCollectionPath(rootPath, itemDirectory)
      if (collectionPath.length > 0 && candidate.collectionPaths.indexOf(collectionPath) < 0) {
        candidate.collectionPaths.push(collectionPath)
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `skip invalid metadata ${metadataPath}: ${(e as Error).message}`)
    }
  }

  private static buildLegacyArchive(candidates: Array<LegacyCandidate>, rootPath: string): LibraryArchive {
    const archive: LibraryArchive = new LibraryArchive()
    archive.exportedAt = Date.now()
    const collectionPathToId: Map<string, number> = new Map<string, number>()
    let nextCollectionId: number = 1
    for (let i: number = 0; i < candidates.length; i++) {
      for (let j: number = 0; j < candidates[i].collectionPaths.length; j++) {
        const segments: Array<string> = candidates[i].collectionPaths[j].split('/').filter(
          (value: string): boolean => value.length > 0 && value !== '未分类'
        )
        let parentPath: string = ''
        let parentId: number = 0
        for (let k: number = 0; k < segments.length; k++) {
          const path: string = parentPath.length > 0 ? parentPath + '/' + segments[k] : segments[k]
          let collectionId: number = collectionPathToId.get(path) ?? 0
          if (collectionId <= 0) {
            collectionId = nextCollectionId++
            collectionPathToId.set(path, collectionId)
            const collection: Collection = new Collection()
            collection.id = collectionId
            collection.name = segments[k]
            collection.parentId = parentId
            collection.sortOrder = archive.collections.length
            collection.dateAdded = Date.now()
            archive.collections.push(collection)
          }
          parentId = collectionId
          parentPath = path
        }
      }
    }

    for (let i: number = 0; i < candidates.length; i++) {
      const candidate: LegacyCandidate = candidates[i]
      const record: LibraryArchiveItem = new LibraryArchiveItem()
      record.sourceId = candidate.metadata.item.id
      record.item = candidate.metadata.item
      record.tags = candidate.metadata.tags ?? []
      record.notes = candidate.metadata.notes ?? []
      for (let j: number = 0; j < candidate.collectionPaths.length; j++) {
        const mappedId: number = collectionPathToId.get(candidate.collectionPaths[j]) ?? 0
        if (mappedId > 0) record.collectionIds.push(mappedId)
      }
      if (candidate.metadata.attachment !== null && candidate.sourceFilePath.length > 0) {
        const attachment: LibraryArchiveAttachment = new LibraryArchiveAttachment()
        attachment.attachment = candidate.metadata.attachment
        attachment.relativePath = LibraryTransferService.relativePath(rootPath, candidate.sourceFilePath)
        record.attachments.push(attachment)
      }
      archive.items.push(record)
    }
    return archive
  }

  private static buildZoteroArchive(source: ZoteroRdfLibrary): LibraryArchive {
    const archive: LibraryArchive = new LibraryArchive()
    archive.exportedAt = Date.now()
    const collectionKeyToId: Map<string, number> = new Map<string, number>()
    for (let i: number = 0; i < source.collections.length; i++) {
      collectionKeyToId.set(source.collections[i].key, i + 1)
    }
    for (let i: number = 0; i < source.collections.length; i++) {
      const sourceCollection: ZoteroRdfCollection = source.collections[i]
      const collection: Collection = new Collection()
      collection.id = collectionKeyToId.get(sourceCollection.key) ?? (i + 1)
      collection.name = sourceCollection.name
      collection.parentId = sourceCollection.parentKey.length > 0 ?
        (collectionKeyToId.get(sourceCollection.parentKey) ?? 0) : 0
      collection.sortOrder = i
      collection.dateAdded = Date.now()
      archive.collections.push(collection)
    }
    for (let i: number = 0; i < source.items.length; i++) {
      const sourceItem: ZoteroRdfItem = source.items[i]
      const record: LibraryArchiveItem = new LibraryArchiveItem()
      record.sourceId = i + 1
      record.item = sourceItem.item
      record.tags = sourceItem.tags
      record.notes = sourceItem.notes
      for (let j: number = 0; j < sourceItem.collectionKeys.length; j++) {
        const collectionId: number = collectionKeyToId.get(sourceItem.collectionKeys[j]) ?? 0
        if (collectionId > 0) record.collectionIds.push(collectionId)
      }
      for (let j: number = 0; j < sourceItem.attachments.length; j++) {
        const sourceAttachment: ZoteroRdfAttachment = sourceItem.attachments[j]
        const attachment: LibraryArchiveAttachment = new LibraryArchiveAttachment()
        attachment.attachment = sourceAttachment.attachment
        attachment.relativePath = sourceAttachment.relativePath
        record.attachments.push(attachment)
      }
      archive.items.push(record)
    }
    return archive
  }

  private static buildEndnoteArchive(source: EndnoteXmlLibrary): LibraryArchive {
    const archive: LibraryArchive = new LibraryArchive()
    archive.exportedAt = Date.now()
    let collectionId: number = 0
    if (source.libraryName.trim().length > 0) {
      const collection: Collection = new Collection()
      collection.id = 1
      collection.name = source.libraryName.trim()
      collection.sortOrder = 0
      collection.dateAdded = Date.now()
      archive.collections.push(collection)
      collectionId = collection.id
    }
    // EndNote X9 groups arrive as named flat categories; each record carries
    // the group names it belongs to (X9 database import only).
    const groupArchiveIdByName: Map<string, number> = new Map<string, number>()
    let nextGroupId: number = collectionId > 0 ? 2 : 1
    for (let i: number = 0; i < source.collections.length; i++) {
      const groupName: string = source.collections[i].name.trim()
      if (groupName.length === 0) continue
      const groupCollection: Collection = new Collection()
      groupCollection.id = nextGroupId
      groupCollection.name = groupName
      groupCollection.sortOrder = archive.collections.length
      groupCollection.dateAdded = Date.now()
      archive.collections.push(groupCollection)
      groupArchiveIdByName.set(groupName, nextGroupId)
      nextGroupId++
    }
    for (let i: number = 0; i < source.items.length; i++) {
      const sourceItem: EndnoteXmlItem = source.items[i]
      const record: LibraryArchiveItem = new LibraryArchiveItem()
      record.sourceId = i + 1
      record.item = sourceItem.item
      record.tags = sourceItem.tags
      record.notes = sourceItem.notes
      let grouped: boolean = false
      for (let j: number = 0; j < sourceItem.collectionNames.length; j++) {
        const mapped: number = groupArchiveIdByName.get(sourceItem.collectionNames[j]) ?? 0
        if (mapped > 0) {
          record.collectionIds.push(mapped)
          grouped = true
        }
      }
      // Grouped records live in their EndNote groups; everything else keeps
      // the library-name category so ungrouped entries stay discoverable.
      if (!grouped && collectionId > 0) record.collectionIds.push(collectionId)
      for (let j: number = 0; j < sourceItem.attachments.length; j++) {
        const sourceAttachment: EndnoteXmlAttachment = sourceItem.attachments[j]
        const attachment: LibraryArchiveAttachment = new LibraryArchiveAttachment()
        attachment.attachment = sourceAttachment.attachment
        attachment.relativePath = sourceAttachment.relativePath
        record.attachments.push(attachment)
      }
      archive.items.push(record)
    }
    return archive
  }

  private static async findLegacyAttachment(directoryPath: string, attachment: Attachment | null): Promise<string> {
    if (attachment !== null && (attachment.fileName ?? '').length > 0) {
      const preferred: string = directoryPath + '/' + attachment.fileName
      if (await LibraryTransferService.fileExists(preferred)) return preferred
    }
    let names: Array<string> = []
    try {
      names = await fs.listFile(directoryPath)
    } catch (e) {
      return ''
    }
    for (let i: number = 0; i < names.length; i++) {
      const path: string = names[i].startsWith(directoryPath) ? names[i] : directoryPath + '/' + names[i]
      let isDir: boolean = true
      try {
        isDir = (await fs.stat(path)).isDirectory()
      } catch (e) {
        continue
      }
      if (!isDir && LibraryTransferService.fileName(path).toLowerCase().endsWith('.pdf')) {
        return path
      }
    }
    return ''
  }

  private static async findZoteroRdfPath(rootPath: string): Promise<string> {
    if (!await LibraryTransferService.fileExists(rootPath)) return ''
    let names: Array<string> = []
    try {
      names = await fs.listFile(rootPath)
    } catch (e) {
      return ''
    }
    const matches: Array<string> = []
    for (let i: number = 0; i < names.length; i++) {
      const path: string = names[i].startsWith(rootPath) ? names[i] : rootPath + '/' + names[i]
      let isDir: boolean = true
      try {
        isDir = (await fs.stat(path)).isDirectory()
      } catch (e) {
        continue
      }
      if (!isDir && path.toLowerCase().endsWith('.rdf')) matches.push(path)
    }
    if (matches.length === 1) return matches[0]
    if (matches.length > 1) {
      const folderName: string = LibraryTransferService.fileName(rootPath).toLowerCase()
      for (let i: number = 0; i < matches.length; i++) {
        const fileName: string = LibraryTransferService.fileName(matches[i]).toLowerCase()
        if (fileName === folderName + '.rdf' || fileName === 'library.rdf') return matches[i]
      }
    }
    return ''
  }

  private static async findEndnoteXmlPath(rootPath: string): Promise<string> {
    if (!await LibraryTransferService.fileExists(rootPath)) return ''
    let names: Array<string> = []
    try {
      names = await fs.listFile(rootPath)
    } catch (e) {
      return ''
    }
    const matches: Array<string> = []
    for (let i: number = 0; i < names.length; i++) {
      const path: string = names[i].startsWith(rootPath) ? names[i] : rootPath + '/' + names[i]
      try {
        const pathStat: fs.Stat = await fs.stat(path)
        if (!pathStat.isDirectory() && path.toLowerCase().endsWith('.xml')) {
          if (pathStat.size <= 0 || pathStat.size > MAX_METADATA_IMPORT_BYTES) continue
          let file: fs.File | null = null
          try {
            file = await fs.open(path, fs.OpenMode.READ_ONLY)
            const previewBuffer: ArrayBuffer = new ArrayBuffer(Math.min(pathStat.size, 64 * 1024))
            const count: number = await fs.read(file.fd, previewBuffer)
            const previewBytes: Uint8Array = new Uint8Array(previewBuffer, 0, count)
            let preview: string = ''
            for (let j: number = 0; j < previewBytes.length; j++) {
              // Removing UTF-16 NUL bytes also makes the probe work for
              // EndNote's "Unicode XML" export without reading the whole file.
              if (previewBytes[j] !== 0) preview += String.fromCharCode(previewBytes[j])
            }
            if (EndnoteXmlParser.looksLikeEndnoteXml(preview)) matches.push(path)
          } finally {
            if (file !== null) await fs.close(file.fd)
          }
        }
      } catch (e) {
        continue
      }
    }
    if (matches.length === 1) return matches[0]
    if (matches.length > 1) {
      const folderName: string = LibraryTransferService.fileName(rootPath).toLowerCase()
        .replace(new RegExp('\\.data$'), '')
      for (let i: number = 0; i < matches.length; i++) {
        const fileName: string = LibraryTransferService.fileName(matches[i]).toLowerCase()
        if (fileName === folderName + '.xml' || fileName === 'endnote.xml' || fileName === 'library.xml') {
          return matches[i]
        }
      }
    }
    return ''
  }

  private static legacyCollectionPath(rootPath: string, itemDirectory: string): string {
    let relative: string = LibraryTransferService.relativePath(rootPath, itemDirectory)
    const lastSlash: number = relative.lastIndexOf('/')
    relative = lastSlash >= 0 ? relative.substring(0, lastSlash) : ''
    if (relative === 'Storage' || relative.startsWith('Storage/')) return ''
    if (relative === 'Collections') return ''
    if (relative.startsWith('Collections/')) relative = relative.substring('Collections/'.length)
    return relative
  }

  private static itemIdentity(item: LiteratureItem): string {
    const doi: string = LibraryTransferService.normalizeDoi(item.doi ?? '')
    if (doi.length > 0) return 'doi:' + doi
    const title: string = LibraryTransferService.normalizeText(item.title ?? '')
    const author: string = LibraryTransferService.normalizeText(item.author ?? '').split(',')[0]
    const year: number = item.year ?? 0
    return 'meta:' + title + '|' + year.toString() + '|' + author
  }

  /**
   * Public identity key for cloud item addressing. Mirrors itemIdentity so a
   * cloud meta file stays addressable across devices regardless of numeric IDs.
   */
  static publicItemIdentity(item: LiteratureItem): string {
    return LibraryTransferService.itemIdentity(item)
  }

  private static parseSingleItemRecord(itemArchiveJson: string): JsonlArchiveRecord | null {
    const lines: Array<string> = itemArchiveJson.split('\n')
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim()
      if (line.length === 0) continue
      try {
        const record: JsonlArchiveRecord = JSON.parse(line) as JsonlArchiveRecord
        if (record.recordType === 'item' && record.item !== null) return record
      } catch (_parseError) {
      }
    }
    return null
  }

  /** Read the addressing fields from a one-item JSONL metadata document. */
  static describeSingleItemArchive(itemArchiveJson: string): SingleItemArchiveDescriptor | null {
    const record: JsonlArchiveRecord | null =
      LibraryTransferService.parseSingleItemRecord(itemArchiveJson)
    if (record === null || record.item === null) return null
    const archiveItem: LibraryArchiveItem = record.item
    const descriptor: SingleItemArchiveDescriptor = new SingleItemArchiveDescriptor()
    descriptor.doi = archiveItem.item.doi
    descriptor.link = archiveItem.item.link
    descriptor.title = archiveItem.item.title
    descriptor.dateModified = archiveItem.item.dateModified
    if (archiveItem.attachments.length > 0) {
      descriptor.attachmentRelativePath = archiveItem.attachments[0].relativePath
      descriptor.attachmentId = archiveItem.attachments[0].attachment.id
      descriptor.attachmentSha256 = archiveItem.attachments[0].sha256 ?? ''
    }
    return descriptor
  }

  /**
   * Build the complete JSONL payload (header + item + end lines) for a single
   * library item — exactly the format importLibraryFile accepts. Attachments
   * are described at their archive-relative paths so a caller can assemble a
   * one-item archive with downloaded PDFs before importing.
   */
  static async buildSingleItemArchiveJson(itemId: number,
    context: common.UIAbilityContext, attachmentId: string = ''): Promise<string> {
    const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(itemId)
    if (item === null) {
      return ''
    }
    const record: LibraryArchiveItem = new LibraryArchiveItem()
    record.sourceId = item.id
    record.item = item
    record.collectionIds = await DBHelper.queryCollectionIdsByArticleId(item.id)
    record.tags = await DBHelper.queryTagsByArticleId(item.id)
    record.notes = await DBHelper.queryNotesByArticleId(item.id)
    record.annotationsJson = await DBHelper.queryPdfAnnotationsJson(item.id)
    const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(item.id)
    for (let j: number = 0; j < attachments.length; j++) {
      const attachment: Attachment = attachments[j]
      if (attachmentId.length > 0 && attachment.id !== attachmentId) continue
      const archiveAttachment: LibraryArchiveAttachment = new LibraryArchiveAttachment()
      archiveAttachment.attachment = attachment
      archiveAttachment.relativePath = 'files/' +
        LibraryTransferService.safeSegment(attachment.id, 'attachment') + '/' +
        LibraryTransferService.safeSegment(attachment.fileName, 'original.pdf')
      const sourcePath: string = StorageService.resolveAttachmentPath(attachment, context)
      if (sourcePath.length > 0 && await LibraryTransferService.fileExists(sourcePath)) {
        archiveAttachment.sha256 = await StorageService.sha256File(sourcePath)
      }
      record.attachments.push(archiveAttachment)
    }
    const headerRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
    headerRecord.recordType = 'header'
    headerRecord.kind = ARCHIVE_KIND
    headerRecord.schemaVersion = ARCHIVE_SCHEMA_VERSION
    headerRecord.exportedAt = Date.now()
    const itemRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
    itemRecord.recordType = 'item'
    itemRecord.item = record
    const endRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
    endRecord.recordType = 'end'
    endRecord.itemCount = 1
    endRecord.attachmentCount = record.attachments.length
    return JSON.stringify(headerRecord) + '\n' + JSON.stringify(itemRecord) + '\n' +
      JSON.stringify(endRecord) + '\n'
  }

  /**
   * Import a one-item archive assembled from downloaded pieces: the item's
   * JSONL payload plus its PDF placed at the archive-relative path. Reuses the
   * full proven import pipeline (identity merge, relations, attachments).
   */
  static async importItemArchiveFromPdf(
    itemArchiveJson: string,
    pdfSourcePath: string,
    context: common.UIAbilityContext
  ): Promise<LibraryTransferResult> {
    const result: LibraryTransferResult = new LibraryTransferResult()
    const stagingRoot: string = context.cacheDir + '/citeora-item-' + Date.now().toString()
    const unpackedRoot: string = stagingRoot + '/unpacked'
    const packagePath: string = stagingRoot + '/library.zip'
    try {
      await LibraryTransferService.ensureDirectory(stagingRoot)
      await LibraryTransferService.ensureDirectory(unpackedRoot)
      const parsed: JsonlArchiveRecord | null =
        LibraryTransferService.parseSingleItemRecord(itemArchiveJson)
      if (parsed === null || parsed.item === null) {
        result.message = ServiceMsg.format('lt_not_library_package')
        return result
      }
      const archiveItem: LibraryArchiveItem = parsed.item
      let relativePath: string = ''
      if (archiveItem.attachments.length > 0) {
        relativePath = archiveItem.attachments[0].relativePath
      }
      if (relativePath.length === 0) {
        result.message = ServiceMsg.format('lt_not_library_package')
        return result
      }
      const pdfTarget: string = unpackedRoot + '/' + relativePath
      await LibraryTransferService.ensureDirectory(
        pdfTarget.substring(0, pdfTarget.lastIndexOf('/')))
      await LibraryTransferService.copyFileContents(pdfSourcePath, pdfTarget)
      const dataFile: fs.File = await fs.open(unpackedRoot + '/' + ARCHIVE_DATA_FILE,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      await fs.write(dataFile.fd, itemArchiveJson)
      await fs.close(dataFile)
      const options: zlib.Options = {
        level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION
      }
      await zlib.compressFile(unpackedRoot, packagePath, options)
      return await LibraryTransferService.importLibraryFile(packagePath, context)
    } catch (e) {
      result.message = ServiceMsg.format('lt_import_failed') + (e as Error).message
      hilog.error(DOMAIN, TAG, `importItemArchiveFromPdf failed: ${(e as Error).message}`)
      return result
    } finally {
      await LibraryTransferService.removeCreatedTree(stagingRoot)
    }
  }

  /**
   * Cloud variant of the one-item import: metadata only, WITHOUT the PDF.
   * Used by the visible-tree scan so a full library sync stays in the
   * kilobyte range; the PDF downloads on demand when the user opens the item
   * (fetchItemByCloud). The staged JSONL carries no attachment rows.
   */
  static async importItemArchiveMetadataOnly(
    itemArchiveJson: string,
    context: common.UIAbilityContext
  ): Promise<LibraryTransferResult> {
    const result: LibraryTransferResult = new LibraryTransferResult()
    const stagingRoot: string = context.cacheDir + '/citeora-item-' + Date.now().toString()
    const unpackedRoot: string = stagingRoot + '/unpacked'
    const packagePath: string = stagingRoot + '/library.zip'
    try {
      await LibraryTransferService.ensureDirectory(stagingRoot)
      await LibraryTransferService.ensureDirectory(unpackedRoot)
      const parsed: JsonlArchiveRecord | null =
        LibraryTransferService.parseSingleItemRecord(itemArchiveJson)
      if (parsed === null || parsed.item === null) {
        result.message = ServiceMsg.format('lt_not_library_package')
        return result
      }
      parsed.item.attachments = []
      const dataFile: fs.File = await fs.open(unpackedRoot + '/' + ARCHIVE_DATA_FILE,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      const headerRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
      headerRecord.recordType = 'header'
      headerRecord.kind = ARCHIVE_KIND
      headerRecord.schemaVersion = ARCHIVE_SCHEMA_VERSION
      headerRecord.exportedAt = Date.now()
      const endRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
      endRecord.recordType = 'end'
      endRecord.itemCount = 1
      endRecord.attachmentCount = 0
      const payload: string = JSON.stringify(headerRecord) + '\n' +
        JSON.stringify(parsed) + '\n' + JSON.stringify(endRecord) + '\n'
      await fs.write(dataFile.fd, payload)
      await fs.close(dataFile)
      const options: zlib.Options = {
        level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION
      }
      await zlib.compressFile(unpackedRoot, packagePath, options)
      return await LibraryTransferService.importLibraryFile(packagePath, context)
    } catch (e) {
      result.message = ServiceMsg.format('lt_import_failed') + (e as Error).message
      hilog.error(DOMAIN, TAG, `importItemArchiveMetadataOnly failed: ${(e as Error).message}`)
      return result
    } finally {
      await LibraryTransferService.removeCreatedTree(stagingRoot)
    }
  }

  /**
   * Zotero exporters can format creator/date fields slightly differently.
   * Use a conservative fallback after the strict identity key: a unique title
   * with no conflicting year, or a unique title/year/first-author candidate.
   */
  private static findExistingItemId(source: LiteratureItem, items: Array<LiteratureItem>): number {
    const sourceDoi: string = LibraryTransferService.normalizeDoi(source.doi ?? '')
    if (sourceDoi.length > 0) {
      for (let i: number = 0; i < items.length; i++) {
        if (LibraryTransferService.normalizeDoi(items[i].doi ?? '') === sourceDoi) return items[i].id
      }
      // The same Zotero item may be exported once without a DOI and later with
      // one. Merge only when there is exactly one DOI-less title candidate and
      // the publication years do not conflict.
      const sourceTitleWithDoi: string = LibraryTransferService.normalizeText(source.title ?? '')
      const doiLessMatches: Array<LiteratureItem> = []
      const sourceAuthorWithDoi: string = LibraryTransferService.firstAuthor(source.author ?? '')
      if (sourceTitleWithDoi.length > 0) {
        for (let i: number = 0; i < items.length; i++) {
          const titleMatches: boolean =
            LibraryTransferService.normalizeText(items[i].title ?? '') === sourceTitleWithDoi
          const hasNoDoi: boolean = LibraryTransferService.normalizeDoi(items[i].doi ?? '').length === 0
          const yearMatches: boolean = source.year <= 0 || items[i].year <= 0 || items[i].year === source.year
          const existingAuthor: string = LibraryTransferService.firstAuthor(items[i].author ?? '')
          const authorMatches: boolean = sourceAuthorWithDoi.length > 0 && existingAuthor.length > 0 &&
            existingAuthor === sourceAuthorWithDoi
          if (titleMatches && hasNoDoi && yearMatches && authorMatches) doiLessMatches.push(items[i])
        }
      }
      return doiLessMatches.length === 1 ? doiLessMatches[0].id : 0
    }
    const sourceTitle: string = LibraryTransferService.normalizeText(source.title ?? '')
    if (sourceTitle.length === 0) return 0
    const titleMatches: Array<LiteratureItem> = []
    for (let i: number = 0; i < items.length; i++) {
      if (LibraryTransferService.normalizeText(items[i].title ?? '') === sourceTitle) titleMatches.push(items[i])
    }
    if (titleMatches.length === 1) {
      const existingYear: number = titleMatches[0].year ?? 0
      const sourceYear: number = source.year ?? 0
      const sourceAuthor: string = LibraryTransferService.firstAuthor(source.author ?? '')
      const existingAuthor: string = LibraryTransferService.firstAuthor(titleMatches[0].author ?? '')
      const yearsCompatible: boolean = existingYear <= 0 || sourceYear <= 0 || existingYear === sourceYear
      const authorsMatch: boolean = sourceAuthor.length > 0 && existingAuthor.length > 0 &&
        sourceAuthor === existingAuthor
      return yearsCompatible && authorsMatch ? titleMatches[0].id : 0
    }
    const sourceYear: number = source.year ?? 0
    const sourceAuthor: string = LibraryTransferService.firstAuthor(source.author ?? '')
    const narrowed: Array<LiteratureItem> = []
    for (let i: number = 0; i < titleMatches.length; i++) {
      const yearMatches: boolean = sourceYear <= 0 || titleMatches[i].year <= 0 || titleMatches[i].year === sourceYear
      const authorMatches: boolean = sourceAuthor.length === 0 ||
        LibraryTransferService.firstAuthor(titleMatches[i].author ?? '') === sourceAuthor
      if (yearMatches && authorMatches) narrowed.push(titleMatches[i])
    }
    return narrowed.length === 1 ? narrowed[0].id : 0
  }

  private static normalizeDoi(value: string): string {
    return value.trim().toLowerCase().replace(/^https?:\/\/(dx\.)?doi\.org\//, '')
  }

  private static firstAuthor(value: string): string {
    return LibraryTransferService.normalizeText(value).split(',')[0].trim()
  }

  private static normalizeImportedItem(source: LiteratureItem): LiteratureItem {
    const item: LiteratureItem = new LiteratureItem()
    const sourceType: string = source.itemType ?? 'journalArticle'
    item.itemType = sourceType === 'bookChapter' ? 'bookSection' : sourceType
    item.title = source.title ?? ''
    item.author = source.author ?? ''
    item.year = source.year ?? 0
    item.publication = source.publication ?? ''
    item.doi = source.doi ?? ''
    item.keywords = source.keywords ?? ''
    item.summary = source.summary ?? ''
    item.volume = source.volume ?? ''
    item.issue = source.issue ?? ''
    item.pages = source.pages ?? ''
    item.publisher = source.publisher ?? ''
    item.conference = source.conference ?? ''
    item.link = source.link ?? ''
    item.readStatus = source.readStatus ?? item.readStatus
    item.isStarred = source.isStarred ?? false
    item.dateAdded = source.dateAdded ?? 0
    item.dateModified = source.dateModified ?? 0
    item.filePath = ''
    item.fileType = source.fileType ?? 'pdf'
    return item
  }

  private static normalizeText(value: string): string {
    return value.trim().toLowerCase().replace(/\s+/g, ' ')
  }

  private static findCollectionId(collections: Array<Collection>, name: string, parentId: number): number {
    const normalized: string = LibraryTransferService.normalizeText(name)
    for (let i: number = 0; i < collections.length; i++) {
      if (collections[i].parentId === parentId &&
        LibraryTransferService.normalizeText(collections[i].name) === normalized) return collections[i].id
    }
    return 0
  }

  private static hasNote(notes: Array<Note>, content: string): boolean {
    const normalized: string = content.trim()
    for (let i: number = 0; i < notes.length; i++) {
      if (notes[i].content.trim() === normalized) return true
    }
    return false
  }

  private static async uniqueArchivePath(selectedPath: string): Promise<string> {
    const date: Date = new Date()
    const stamp: string = date.getFullYear().toString() +
      LibraryTransferService.twoDigits(date.getMonth() + 1) +
      LibraryTransferService.twoDigits(date.getDate()) + '-' +
      LibraryTransferService.twoDigits(date.getHours()) +
      LibraryTransferService.twoDigits(date.getMinutes()) +
      LibraryTransferService.twoDigits(date.getSeconds())
    let path: string = selectedPath + '/Citeora-Library-' + stamp
    let suffix: number = 1
    while (await LibraryTransferService.fileExists(path)) {
      path = selectedPath + '/Citeora-Library-' + stamp + '-' + suffix.toString()
      suffix++
    }
    return path
  }

  private static twoDigits(value: number): string {
    return value.toString().padStart(2, '0')
  }

  /** Locate the logical archive root regardless of whether ZIP kept its top folder. */
  private static async findArchivePackageRoot(unpackedRoot: string): Promise<string> {
    const pendingPaths: Array<string> = [unpackedRoot]
    const pendingDepths: Array<number> = [0]
    while (pendingPaths.length > 0) {
      const currentPath: string = pendingPaths.shift() ?? ''
      const currentDepth: number = pendingDepths.shift() ?? 0
      if (currentPath.length === 0) continue
      if (await LibraryTransferService.fileExists(currentPath + '/' + ARCHIVE_DATA_FILE) ||
        await LibraryTransferService.fileExists(currentPath + '/' + LEGACY_ARCHIVE_DATA_FILE)) {
        return currentPath
      }
      if (currentDepth >= 3) continue
      let names: Array<string> = []
      try {
        names = await fs.listFile(currentPath)
      } catch (_e) {
        continue
      }
      for (let i: number = 0; i < names.length; i++) {
        const childPath: string = currentPath + '/' + names[i]
        try {
          if ((await fs.stat(childPath)).isDirectory()) {
            pendingPaths.push(childPath)
            pendingDepths.push(currentDepth + 1)
          }
        } catch (_e) {
        }
      }
    }
    return ''
  }

  /** Stream-copy files so picker provider URIs work on phones. */
  private static async copyFileContents(source: string, destination: string): Promise<void> {
    let sourceFile: fs.File | null = null
    let destinationFile: fs.File | null = null
    let copyStage: string = 'open source'
    try {
      sourceFile = await fs.open(source, fs.OpenMode.READ_ONLY)
      copyStage = 'open destination'
      const destinationMode: number = destination.startsWith('file://') ? fs.OpenMode.READ_WRITE :
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC
      destinationFile = await fs.open(destination, destinationMode)
      copyStage = 'copy contents'
      const buffer: ArrayBuffer = new ArrayBuffer(1024 * 1024)
      while (true) {
        const readCount: number = await fs.read(sourceFile.fd, buffer)
        if (readCount <= 0) break
        const writeBuffer: ArrayBuffer = readCount === buffer.byteLength ? buffer : buffer.slice(0, readCount)
        const writeCount: number = await fs.write(destinationFile.fd, writeBuffer)
        if (writeCount !== readCount) {
          throw new Error(ServiceMsg.format('lt_write_file_failed', [destination]))
        }
        await LibraryTransferService.yieldToUi()
      }
    } catch (e) {
      throw new Error(`${copyStage}: ${(e as Error).message}`)
    } finally {
      if (sourceFile !== null) {
        try {
          await fs.close(sourceFile.fd)
        } catch (_e) {
        }
      }
      if (destinationFile !== null) {
        try {
          await fs.close(destinationFile.fd)
        } catch (_e) {
        }
      }
    }
  }

  private static async ensureDirectory(path: string): Promise<void> {
    try {
      if (!await fs.access(path)) await fs.mkdir(path, true)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `ensureDirectory failed for ${path}: ${(e as Error).message}`)
    }
  }

  private static async removeCreatedTree(path: string): Promise<void> {
    const budget: CreatedTreeRemovalBudget = new CreatedTreeRemovalBudget()
    budget.rootPath = LibraryTransferService.normalizeCleanupPath(path)
    if (budget.rootPath.length < 2 || budget.rootPath === '/') {
      hilog.warn(DOMAIN, TAG, `Refused unsafe incomplete-export cleanup root: ${path}`)
      return
    }
    try {
      await LibraryTransferService.removeCreatedTreeAtDepth(budget.rootPath, 0, budget)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `Failed to clean incomplete export ${path}: ${(e as Error).message}`)
    }
  }

  private static async removeCreatedTreeAtDepth(
    path: string,
    depth: number,
    budget: CreatedTreeRemovalBudget
  ): Promise<void> {
    try {
      if (depth > 64) throw new Error(ServiceMsg.format('lt_cleanup_depth_exceeded'))
      const canonicalPath: string = LibraryTransferService.normalizeCleanupPath(path)
      if (!LibraryTransferService.isWithinCleanupRoot(budget.rootPath, canonicalPath)) {
        throw new Error(ServiceMsg.format('lt_cleanup_path_escape', [canonicalPath]))
      }
      if (!await fs.access(canonicalPath)) return
      const rootStat: fs.Stat = await fs.lstat(canonicalPath)
      if (rootStat.isSymbolicLink()) throw new Error(ServiceMsg.format('lt_cleanup_refuse_symlink', [canonicalPath]))
      if (!rootStat.isDirectory()) throw new Error(ServiceMsg.format('lt_cleanup_not_directory', [canonicalPath]))
      const names: Array<string> = await fs.listFile(canonicalPath)
      for (let i: number = 0; i < names.length; i++) {
        budget.entries++
        if (budget.entries > 100000) throw new Error(ServiceMsg.format('lt_cleanup_entries_exceeded'))
        const unresolvedChild: string = names[i].startsWith(canonicalPath) ?
          names[i] : canonicalPath + '/' + names[i]
        const child: string = LibraryTransferService.normalizeCleanupPath(unresolvedChild)
        if (!LibraryTransferService.isWithinCleanupRoot(budget.rootPath, child) || child === canonicalPath) {
          throw new Error(ServiceMsg.format('lt_cleanup_refuse_out_of_root', [unresolvedChild]))
        }
        const stat: fs.Stat = await fs.lstat(child)
        if (stat.isSymbolicLink()) throw new Error(ServiceMsg.format('lt_cleanup_refuse_symlink', [child]))
        if (stat.isDirectory()) {
          await LibraryTransferService.removeCreatedTreeAtDepth(child, depth + 1, budget)
        } else {
          await fs.unlink(child)
        }
      }
      await fs.rmdir(canonicalPath)
    } catch (e) {
      throw new Error(ServiceMsg.format('lt_cleanup_failed', [(e as Error).message]))
    }
  }

  private static normalizeCleanupPath(path: string): string {
    const normalized: string = path.replace(/\\/g, '/').replace(/\/+$/g, '')
    const absolute: boolean = normalized.startsWith('/')
    const segments: Array<string> = normalized.split('/')
    const clean: Array<string> = []
    for (let i: number = 0; i < segments.length; i++) {
      const segment: string = segments[i]
      if (segment.length === 0 || segment === '.') continue
      if (segment === '..') {
        if (clean.length === 0) return ''
        clean.pop()
      } else {
        clean.push(segment)
      }
    }
    return (absolute ? '/' : '') + clean.join('/')
  }

  private static isWithinCleanupRoot(root: string, candidate: string): boolean {
    return candidate === root || candidate.startsWith(root + '/')
  }

  private static async writeText(path: string, content: string): Promise<void> {
    try {
      if (await fs.access(path)) await fs.unlink(path)
      const file: fs.File = await fs.open(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE)
      try {
        await fs.write(file.fd, content)
      } finally {
        await fs.close(file)
      }
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `writeText failed for ${path}: ${message}`)
      throw new Error(ServiceMsg.format('lt_write_file_failed', [message]))
    }
  }

  private static async writeTextChunk(fd: number, content: string): Promise<void> {
    try {
      const encoder: util.TextEncoder = new util.TextEncoder()
      const bytes: Uint8Array = encoder.encodeInto(content)
      let writtenTotal: number = 0
      while (writtenTotal < bytes.byteLength) {
        const remaining: ArrayBuffer = bytes.buffer.slice(
          bytes.byteOffset + writtenTotal, bytes.byteOffset + bytes.byteLength)
        const written: number = await fs.write(fd, remaining)
        if (written <= 0) throw new Error('No bytes were written')
        writtenTotal += written
      }
    } catch (e) {
      throw new Error(ServiceMsg.format('lt_write_export_failed', [(e as Error).message]))
    }
  }

  private static async writeJsonlRecord(fd: number, record: JsonlArchiveRecord): Promise<void> {
    const line: string = JSON.stringify(record)
    if (line.length > MAX_JSONL_LINE_CHARS) {
      throw new Error(ServiceMsg.format('lt_jsonl_record_too_large_no_resume'))
    }
    await LibraryTransferService.writeTextChunk(fd, line + '\n')
  }

  private static async readMetadataText(
    path: string,
    label: string,
    maximumBytes: number = MAX_METADATA_IMPORT_BYTES
  ): Promise<string> {
    let file: fs.File | null = null
    try {
      const size: number = (await fs.stat(path)).size
      if (size <= 0) throw new Error(ServiceMsg.format('lt_file_empty', [label]))
      if (size > maximumBytes) {
        const maximumMb: number = Math.floor(maximumBytes / 1024 / 1024)
        throw new Error(ServiceMsg.format('lt_file_too_large', [label, String(maximumMb)]))
      }
      file = await fs.open(path, fs.OpenMode.READ_ONLY)
      const buffer: ArrayBuffer = new ArrayBuffer(size)
      let readTotal: number = 0
      while (readTotal < size) {
        const options: ReadOptions = {
          offset: readTotal,
          length: size - readTotal
        }
        const readCount: number = await fs.read(file.fd, buffer, options)
        if (readCount <= 0) break
        readTotal += readCount
      }
      if (readTotal !== size) throw new Error(ServiceMsg.format('lt_read_incomplete', [String(readTotal), String(size)]))
      const bytes: Uint8Array = new Uint8Array(buffer)
      return LibraryTransferService.decodeMetadataBytes(bytes)
    } catch (e) {
      throw new Error(ServiceMsg.format('lt_read_failed', [label, (e as Error).message]))
    } finally {
      if (file !== null) {
        try {
          await fs.close(file.fd)
        } catch (_closeError) {
        }
      }
    }
  }

  private static decodeMetadataBytes(bytes: Uint8Array): string {
    if (bytes.length >= 2 && bytes[0] === 0xFF && bytes[1] === 0xFE) {
      return LibraryTransferService.decodeUtf16(bytes, 2, true)
    }
    if (bytes.length >= 2 && bytes[0] === 0xFE && bytes[1] === 0xFF) {
      return LibraryTransferService.decodeUtf16(bytes, 2, false)
    }
    let offset: number = 0
    if (bytes.length >= 3 && bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF) {
      offset = 3
    }
    const utf8Bytes: Uint8Array = bytes.subarray(offset)
    const decoder: util.TextDecoder = util.TextDecoder.create('utf-8')
    return decoder.decodeToString(utf8Bytes)
  }

  private static decodeUtf16(bytes: Uint8Array, offset: number, littleEndian: boolean): string {
    const parts: Array<string> = []
    const chunkCodeUnits: number = 8192
    for (let chunkStart: number = offset; chunkStart + 1 < bytes.length;
      chunkStart += chunkCodeUnits * 2) {
      const chunkEnd: number = Math.min(bytes.length, chunkStart + chunkCodeUnits * 2)
      let part: string = ''
      for (let i: number = chunkStart; i + 1 < chunkEnd; i += 2) {
        const codeUnit: number = littleEndian ?
          bytes[i] | (bytes[i + 1] << 8) : (bytes[i] << 8) | bytes[i + 1]
        part += String.fromCharCode(codeUnit)
      }
      parts.push(part)
    }
    return parts.join('')
  }

  /** First candidate location that actually exists ('' when none do). The
   * docs-URI fallback lets a file-level picker grant still reach the export's
   * sibling files/ directory on phones. */
  private static async resolveFirstExisting(primary: string, secondary: string): Promise<string> {
    if (await LibraryTransferService.fileExists(primary)) return primary
    if (secondary.length > 0 && await LibraryTransferService.fileExists(secondary)) return secondary
    return ''
  }

  private static async fileExists(path: string): Promise<boolean> {
    try {
      return await fs.access(path)
    } catch (_e) {
      return false
    }
  }

  private static stripUriParameters(uri: string): string {
    let end: number = uri.length
    const query: number = uri.indexOf('?')
    if (query >= 0 && query < end) end = query
    const fragment: number = uri.indexOf('#')
    if (fragment >= 0 && fragment < end) end = fragment
    return uri.substring(0, end)
  }

  private static hasUriExtension(uri: string, extension: string): boolean {
    let normalized: string = LibraryTransferService.stripUriParameters(uri)
    try {
      normalized = decodeURIComponent(normalized)
    } catch (_e) {
    }
    return normalized.toLowerCase().endsWith(extension.toLowerCase())
  }

  private static uriToPath(uri: string): string {
    if (uri.startsWith('file://')) {
      try {
        return new fileUri.FileUri(uri).path
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `uriToPath failed: ${(e as Error).message}`)
        return uri
      }
    }
    return uri
  }

  static safeSegment(value: string, fallback: string): string {
    const safe: string = value.trim().replace(/[\\\/:*?"<>|]/g, '_')
    return safe.length > 0 && safe !== '.' && safe !== '..' ? safe : fallback
  }

  private static isSafeRelativePath(path: string): boolean {
    return path.length > 0 && !path.startsWith('/') && !path.startsWith('\\') &&
      path.indexOf('../') < 0 && path.indexOf('..\\') < 0 && path.indexOf(':') < 0
  }

  private static relativePath(rootPath: string, fullPath: string): string {
    const root: string = rootPath.replace(/\\/g, '/').replace(/\/$/, '')
    const full: string = fullPath.replace(/\\/g, '/')
    if (full.startsWith(root + '/')) return full.substring(root.length + 1)
    return ''
  }

  private static parentDirectory(path: string): string {
    const normalized: string = path.replace(/\\/g, '/')
    const slash: number = normalized.lastIndexOf('/')
    return slash > 0 ? normalized.substring(0, slash) : ''
  }

  private static fileName(path: string): string {
    const normalized: string = path.replace(/\\/g, '/')
    const slash: number = normalized.lastIndexOf('/')
    return slash >= 0 ? normalized.substring(slash + 1) : normalized
  }

  private static fileStem(fileName: string): string {
    const dot: number = fileName.lastIndexOf('.')
    return dot > 0 ? fileName.substring(0, dot) : fileName
  }
}
