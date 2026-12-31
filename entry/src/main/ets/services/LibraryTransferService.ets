import { common } from '@kit.AbilityKit'
import { window } from '@kit.ArkUI'
import { zlib } from '@kit.BasicServicesKit'
import { ServiceMsg } from '../utils/ServiceMsg'
import { AsyncHasher, Sha256Compat } from '../utils/Sha256Compat'
import { taskpool, util } from '@kit.ArkTS'
import { scanCloudPdf } from '../utils/CloudPdfWorker'
import { fileIo as fs, fileUri, ReadOptions } from '@kit.CoreFileKit'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { ArchiveFeedRevision, ArchiveNoteRevision, ArchiveNoteUpdate, ArchiveReadState, DBHelper, PdfAnnotationSnapshot } from '../model/DBHelper'
import { PdfVersionData } from '../model/DBHelper'
import { LiteratureItem } from '../model/LiteratureItem'
import { PdfReadingState } from '../model/PdfReadingState'
import { Attachment } from '../model/Attachment'
import { Collection } from '../model/Collection'
import { CloudOrganization, OrganizationConflict, OrganizationDecision, OrganizationRevision } from '../model/CloudOrganization'
import { RssFeed } from '../model/RssFeed'
import { Website } from '../model/Website'
import { Tag } from '../model/Tag'
import { Note } from '../model/Note'
import { DirectoryObserver, DirectoryProgress, ImportVerification, StorageService } from './StorageService'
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

/** Settings observes only its own invocation, never a concurrent background sync.
 * Steps are zero-based. Negative totals mean that the stream has no known length. */
export type LibraryTransferProgress = (step: number, items?: number, files?: number, total?: number,
  current?: string, bytes?: number, size?: number, directory?: DirectoryProgress, substep?: string) => void

export class LibraryTransferResult {
  preservedLegacyPdfs: number = 0
  organizationConflicts: OrganizationConflict[] = []
  organizationChanges: number = 0
  success: boolean = false
  imported: number = 0
  merged: number = 0
  attachments: number = 0
  failed: number = 0
  archivePath: string = ''
  /** SHA-256 of the metadata stream with only the export timestamp normalized. */
  contentSha: string = ''
  annotationRevisions: Map<number, number> = new Map<number, number>()
  // Counts from the exact snapshot that was written, not later live queries.
  cloudItemCount: number = 0
  // Local rows actually inserted by a committed cloud catalog merge. Legacy
  // records may require a ZIP lookup even when they lack an active digest.
  cloudNewIds: number[] = []
  cloudPdfIds: number[] = []
  cloudOriginalOffers: Map<number, string> = new Map<number, string>()
  // In-memory evidence from this export only. Never serialized to JSONL.
  cloudOriginals: Map<number, string> = new Map<number, string>()
  cloudOriginalOwners: Map<number, string> = new Map<number, string>()
  cloudPendingOriginals: Map<number, string> = new Map<number, string>()
  cloudPrimaryHashes: Map<string, string> = new Map<string, string>()
  cloudCollectionCount: number = 0
  cloudTagCount: number = 0
  cloudMarkCount: number = 0
  message: string = ''
  pdfAttachmentReferences: number = 0
  zipIdentityMismatch: boolean = false
  // Existing local PDFs independently matched against a complete item ZIP.
  // Only an upload receipt can commit these, never an ordinary import.
  matchedBackupPins: Map<Attachment, string> = new Map<Attachment, string>()
  matchedBackupSizes: Map<Attachment, number> = new Map<Attachment, number>()
  missingAttachments: number = 0
  missingLinkedAttachments: number = 0
  missingStoredAttachments: number = 0
  missingExternalAttachments: number = 0
  missingOtherAttachments: number = 0
}

export class BackupRestoreTask {
  digest: string = ''
  fileName: string = ''
  started: number = 0
  policy: string = 'add'
}

export class UnlinkedBackupPdf {
  keepProgress: boolean = false
  key: string = ''
  owner: number = 0
  title: string = ''
  doi: string = ''
  annotations: number = 0
  page: number = 0
  file: Attachment | null = null
  digest: string = ''
}

export class LibraryBackupPreview {
  collections: number = 0
  issues: string[] = []
  unlinked: number = 0
  newItems: number = 0
  matched: number = 0
  changed: number = 0
  uncertain: number = 0
  valid: boolean = false
  legacy: boolean = false
  message: string = ''
  items: number = 0
  primary: number = 0
  history: number = 0
  attachments: number = 0
  annotations: number = 0
  notes: number = 0
  reading: number = 0
  size: number = 0
  exportedAt: number = 0
  sha256: string = ''
  missing: number = 0
}

export class SingleItemArchiveDescriptor {
  isPrimary?: boolean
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

interface PdfRepair {
  external: boolean
  row: Attachment
  recordedSize: number
  path: string
  backup: string
  digest: string
  size: number
  originalSize: number
  originalDigest: string
}

interface PrimaryPromotion {
  row: Attachment
  digest: string
  eventId: number
}

class LibraryArchiveAttachment {
  preservedLegacyPdf?: boolean
  attachment: Attachment = new Attachment()
  relativePath: string = ''
  sha256: string = ''
}

// A preservation object has no literature metadata, annotations, local pins
// or revision history. It can supply only bytes named in the main archive.
interface PreservedPdfFile {
  id: string
  fileName: string
  fileSize: number
  isPrimary: boolean
  sha256: string
}

interface PreservedPdfArchive {
  kind: string
  itemKey: string
  digest: string
  files: PreservedPdfFile[]
}

interface PendingPreservedPdf extends PdfVersionData {
  preservedPdfProof?: string
  // Local queue hints only. Never send account scope or device-local state.
  remotePrimaryFor?: string
}

interface LegacyProofTag {
  id: number
  name: string
}

class LibraryArchiveItem {
  preservedPdfProof?: string
  supplementDigests?: string[]
  unavailableFiles?: string[]
  unlinkedReaders?: PdfVersionData[]
  pdfVersions?: PdfVersionData[]
  activeDigest?: string
  membershipHistory?: OrganizationRevision[]
  tagHistory?: OrganizationRevision[]
  sourceId: number = 0
  item: LiteratureItem = new LiteratureItem()
  collectionIds: Array<number> = []
  tags: Array<Tag> = []
  notes: Array<Note> = []
  noteRevisions?: ArchiveNoteRevision[]
  attachments: Array<LibraryArchiveAttachment> = []
  annotationsJson: string = '[]'
  annotationsModifiedTime: number = 0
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

type LegacyTypeDecision = (title: string, local: string, incoming: string) => Promise<boolean>
type LegacyOwnerDecision = (citation: string, candidates: string[]) => Promise<boolean>

class ImportSessionState {
  progress?: LibraryTransferProgress
  cloudInserts: Map<number, boolean> = new Map<number, boolean>()
  cloudOriginalOffers: Map<number, string> = new Map<number, string>()
  legacyPackage: boolean = false
  preservedCopies: Map<Attachment, string> = new Map<Attachment, string>()
  restoreSiblings: Set<string> = new Set<string>()
  assignedOwners: Set<number> = new Set<number>()
  restorePolicy: string = ''
  restoreDigest: string = ''
  restoreRows: Map<string, string> = new Map<string, string>()
  pdfBaselines: Map<string, string> = new Map<string, string>()
  primaryIds: Map<number, string> = new Map<number, string>()
  primaryDigests: Map<number, string> = new Map<number, string>()
  mergeProofs?: CloudMergeProofs
  legacyCloud: boolean = false
  organization?: CloudOrganization
  decideType?: LegacyTypeDecision
  uncertainParent: number = 0
  archiveLinks: Map<number, string> = new Map<number, string>()
  archiveReplays: Map<string, string> = new Map<string, string>()
  legacyOwners: Map<string, Set<number>> = new Map<string, Set<number>>()
  legacyDigests: Map<LibraryArchiveAttachment, string> = new Map<LibraryArchiveAttachment, string>()
  verifiedLegacyParents: Set<number> = new Set<number>()
  insertedNoteOwners: Set<number> = new Set<number>()
  noteBaselines: Map<number, string> = new Map<number, string>()
  noteUpdates: Map<number, ArchiveNoteUpdate> = new Map<number, ArchiveNoteUpdate>()
  projectedNotes: boolean = false
  noteRevisions: Map<number, ArchiveNoteRevision[]> = new Map<number, ArchiveNoteRevision[]>()
  createdCollectionIds: Array<number> = []
  createdItems: Array<LiteratureItem> = []
  createdWrites: Map<number, LiteratureItem> = new Map<number, LiteratureItem>()
  createdAttachments: Array<Attachment> = []
  createdDigests: Map<string, string> = new Map<string, string>()
  incompleteFileCleanup: boolean = false
  promotedAttachments: PrimaryPromotion[] = []
  matchedPrimaries: Map<Attachment, string> = new Map<Attachment, string>()
  repairedAttachments: PdfRepair[] = []
  publishedRepairs: Map<string, string> = new Map<string, string>()
  publishedAttachmentChanges: boolean = false
  createdNotes: Map<number, Note[]> = new Map<number, Note[]>()
  mergedItemIds: Set<number> = new Set<number>()
  mergedSnapshots: Array<MergedItemSnapshot> = []
}

class MergedItemSnapshot {
  itemId: number = 0
  itemBefore: LiteratureItem | null = null
  itemAfter: LiteratureItem | null = null
  readingBefore: PdfReadingState | null = null
  readingAfter: PdfReadingState | null = null
  addedCollectionIds: Array<number> = []
  addedTagIds: Array<number> = []
  createdNotes: Note[] = []
  createdEvents: number[] = []
  annotationsBefore: PdfAnnotationSnapshot | null = null
  annotationsAfter: PdfAnnotationSnapshot | null = null
}

class AttachmentImportOutcome {
  matchedBackupPins: Map<Attachment, string> = new Map<Attachment, string>()
  matchedBackupSizes: Map<Attachment, number> = new Map<Attachment, number>()
  imported: number = 0
  failed: number = 0
}

// Source row numbers identify siblings within one archive, never a row on
// this device. Keep only lightweight evidence until the second JSONL pass.
class CloudSiblingEvidence {
  sources: Set<number> = new Set<number>()
  origins: Set<string> = new Set<string>()
  dates: Set<number> = new Set<number>()
  sharedDates: Set<number> = new Set<number>()
  digests: Set<string> = new Set<string>()
  sharedDigests: Set<string> = new Set<string>()
  anonymous: boolean = false

  add(source: number, origin: string, date: number, digest: string): void {
    if (Number.isSafeInteger(source) && source > 0) {
      if (this.sources.has(source)) throw new Error('Duplicate source row in cloud archive')
      this.sources.add(source)
    }
    if (DBHelper.validItemOrigin(origin)) {
      if (this.origins.has(origin)) throw new Error('Duplicate owner in cloud archive')
      this.origins.add(origin)
    } else this.anonymous = true
    if (this.dates.has(date)) this.sharedDates.add(date)
    this.dates.add(date)
    if (this.digests.has(digest)) this.sharedDigests.add(digest)
    this.digests.add(digest)
  }
}

class CloudSiblingGroup {
  source: number = 0
  origin: string = ''
  date: number = 0
  digest: string = ''
  local: number[] = []
  duplicates?: CloudSiblingEvidence
}

class CloudSiblingMatch {
  id: number = 0
  origin: string = ''
  receipt: string = ''
}

class ImportExecutionState {
  cloudGroups: Map<string, CloudSiblingGroup> = new Map<string, CloudSiblingGroup>()
  cloudClaims: Set<number> = new Set<number>()
  cloudDigests: Map<number, string> = new Map<number, string>()
  origins: Map<number, string> = new Map<number, string>()
  aliases: Map<number, string[]> = new Map<number, string[]>()
  liveOrigins: Map<string, string> = new Map<string, string>()
  liveBindings: Set<string> = new Set<string>()
  incomingDeletes: Set<string> = new Set<string>()
  sharedCitations: Set<string> = new Set<string>()
  scopedCitations: Set<string> = new Set<string>()
  splitItems: Set<string> = new Set<string>()
  reservedOwners: Set<number> = new Set<number>()
  // Keep the per-origin log separate from the unambiguous citation fallback.
  deletions: Map<string, LibraryTombstoneEntry> = new Map<string, LibraryTombstoneEntry>()
  originDeletes: Map<string, LibraryTombstoneEntry> = new Map<string, LibraryTombstoneEntry>()
  feedRevisions: ArchiveFeedRevision[] = []
  feeds: Array<RssFeed> = []
  websites: Array<Website> = []
  readStates: Array<ArchiveReadState> = []
  result: LibraryTransferResult = new LibraryTransferResult()
  session: ImportSessionState = new ImportSessionState()
  collectionMap: Map<number, number> = new Map<number, number>()
  itemKeyToId: Map<string, number> = new Map<string, number>()
  distinctLinks: Set<string> = new Set<string>()
  disputedRelays: Map<string, number> = new Map<string, number>()
  decideOwner?: LegacyOwnerDecision
  importedAttachmentIds: Set<string> = new Set<string>()
  /** Deletions carried by the archive, identity → newest tombstone. */
  tombstones: Map<string, LibraryTombstoneEntry> = new Map<string, LibraryTombstoneEntry>()
  detachedKeys: Set<string> = new Set<string>()
  remoteDeletes: Map<string, string> = new Map<string, string>()
  revivedEvents: Map<number, number> = new Map<number, number>()
  processed: number = 0
}

class JsonlArchiveRecord implements ArchiveReadState {
  pdfVersionFormat?: number
  missingPdfCount?: number
  organizationVersion?: number
  retiredCollections?: OrganizationRevision[]
  placement?: OrganizationRevision
  artifactHashes?: string[]
  artifactExtraHashes?: string[]
  artifactDerivedHashes?: string[]
  artifactPublicHashes?: string[]
  artifactPriorPublic?: string[]
  artifactFirstRevision?: string
  artifactInitial?: string
  artifactFirstInferred?: boolean
  artifactContested?: boolean
  artifactRelayDispute?: string
  explicitRelayDisputes?: boolean
  artifactDisputeConfirmed?: boolean
  artifactScoped?: boolean
  artifactCollision?: boolean
  restoredCreation?: number
  restoredRevision?: number
  // Parent fields at the first undated restore, before any user edits.
  restoreBase?: string
  legacyRevision?: string
  origin?: string
  aliases?: string[]
  feedRevisions?: ArchiveFeedRevision[]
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
  addedAt?: Array<number>
  removedAt?: Array<number>
  tombstones: Array<LibraryTombstoneEntry> = []
}

/** One deletion intent carried by the archive: the item identified by
 * doi/link/title was trashed on the sending device at deletedAt. */
class LibraryTombstoneEntry {
  origin?: string
  aliases?: string[]
  originOnly?: boolean
  priorBases?: string[]
  citation: string = ''
  key: string = ''
  doi: string = ''
  link: string = ''
  title: string = ''
  author: string = ''
  year: number = 0
  deletedAt: number = 0
}

class JsonlImportState {
  execution: ImportExecutionState = new ImportExecutionState()
  collections: Array<Collection> = []
  headerSeen: boolean = false
  endSeen: boolean = false
  declaredItemCount: number = -1
  declaredAttachmentCount: number = -1
  referencedAttachmentCount: number = 0
}

class CreatedTreeRemovalBudget {
  rootPath: string = ''
  entries: number = 0
}

interface CloudPdfProof {
  stamp: string
  digest: string
}

interface MergedPrimaryProof extends CloudPdfProof {
  key: string
}

interface CloudMergeProofs {
  store: Object
  scope: string
  dirtyIds: Set<number>
  previous?: Map<string, CloudPdfProof>
  matched: Map<number, MergedPrimaryProof>
}

interface CloudExportProofs {
  scope: string
  store: Object
  previous?: Map<string, CloudPdfProof>
  dirtyIds?: Set<number>
  verified: Map<string, CloudPdfProof>
}

/**
 * Logical library transfer. Source folders are read-only: files are copied to
 * Citeora's private canonical storage before the external category view is rebuilt.
 */
export class LibraryTransferService {
  // Keep just the last completed catalog per open database. These local
  // byte checks are never upload receipts or proof of a remote file.
  private static readonly catalogProofs: WeakMap<Object, Map<string, CloudPdfProof>> =
    new WeakMap<Object, Map<string, CloudPdfProof>>()

  private static async yieldToUi(): Promise<void> {
    await new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, 0)
    })
  }

  private static async legacyBackupPath(row: Attachment, context: common.UIAbilityContext): Promise<string> {
    // Called only for a validated Storage/<hex>/<file>.pdf without an
    // attachment row. Never resolve arbitrary paths from article metadata.
    const owner: Attachment | null = await DBHelper.queryAttachmentById(row.id)
    if (owner && owner.itemId !== row.itemId) return ''
    const incoming: string = StorageService.resolveIncomingFilePath(row.relativePath, context)
    if (!StorageService.isExternalStorage()) return incoming
    // A partial staging copy must not hide an intact pre-migration PDF.
    // Keep ownership checks for the candidate that is actually exported.
    let staged: boolean = false
    if (incoming) {
      try {
        staged = await LibraryTransferService.checkedFileSize(incoming) > 100
      } catch (_unavailable) {
        // Fall through to the separately owned pre-migration path.
      }
    }
    if (staged) {
      if (!await LibraryTransferService.ownsLegacyBackup(incoming, row.itemId)) return ''
      // Staging has no trusted expected size. A partially written PDF can
      // exceed the minimum size while still lacking its closing structure.
      if (StorageService.hasPdfEnvelope(incoming)) return incoming
    }
    const path: string = StorageService.resolveLegacyFilePath(row.relativePath, context, '', true, row.itemId)
    if (!path || !path.endsWith('/' + row.relativePath)) return ''
    return await LibraryTransferService.ownsLegacyBackup(path, row.itemId) ? path : ''
  }

  private static async ownsLegacyBackup(path: string, itemId: number): Promise<boolean> {
    const marker: string = path.substring(0, path.lastIndexOf('/')) + '/metadata.json'
    try {
      if (await fs.access(marker)) {
        const data: LegacyMetadataFile = JSON.parse(await fs.readText(marker)) as LegacyMetadataFile
        if (data.item?.id !== itemId) return false
      }
    } catch (_unreadableMarker) {
      return false
    }
    return true
  }

  static async exportLibrary(
    selectedFolderUri: string,
    context: common.UIAbilityContext,
    sinceMs: number = 0,
    includeAttachments: boolean = true,
    deferredPins?: Map<Attachment, string>,
    deferredSizes?: Map<Attachment, number>,
    mode?: LibraryTransferProgress | boolean,
    report?: LibraryTransferProgress,
    proofs?: CloudExportProofs
  ): Promise<LibraryTransferResult> {
    const cloud = mode === true
    const progress = typeof mode === 'function' ? mode : report
    // A title names the row in progress. Count only rows already processed.
    const cloudProgress = cloud && !includeAttachments && progress ?
      (substep: string, done: number, total: number, title: string = ''): void => {
        progress?.(1, done, 0, total, title, undefined, undefined, undefined, substep)
      } : undefined
    const pins: Map<Attachment, string> = deferredPins ?? new Map<Attachment, string>()
    const sizes: Map<Attachment, number> = deferredSizes ?? new Map<Attachment, number>()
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
      const contentHasher: AsyncHasher | null = includeAttachments ? null : Sha256Compat.createHasher()
      const itemDigests: string[] = []
      cloudProgress?.('catalog', 0, -1)
      const collections: Array<Collection> = await DBHelper.queryAllCollections()
      const organization: CloudOrganization | undefined = cloud && !includeAttachments ?
        new CloudOrganization(await DBHelper.organizationHistory(), 'ask', (): string => util.generateRandomUUID(true)) :
        undefined
      const placement = organization?.exportCollections(collections)
      const trashedItems: Array<LiteratureItem> = await DBHelper.queryTrashedLiteratureItems()
      const doiSiblings = organization ? await LibraryTransferService.localDoiSiblings(undefined, trashedItems) : new Set<number>()
      const doiOwners = new Set<string>()
      if (organization) {
        organization.prior.forEach((value: string, key: string): void => {
          if (key.startsWith('org.doi.')) doiOwners.add(value)
        })
      }
      const collectionKeys: Map<number, string> = contentHasher ?
        await LibraryTransferService.digestCollections(collections, itemDigests) : new Map<number, string>()
      const dataPath: string = archivePath + '/' + ARCHIVE_DATA_FILE
      archiveFile = await fs.open(dataPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
      const headerRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
      headerRecord.recordType = 'header'
      headerRecord.kind = ARCHIVE_KIND
      if (includeAttachments) headerRecord.pdfVersionFormat = 1
      headerRecord.schemaVersion = ARCHIVE_SCHEMA_VERSION
      headerRecord.exportedAt = exportedAt
      headerRecord.explicitRelayDisputes = true
      if (organization) {
        headerRecord.organizationVersion = 1
        const retired = organization.deletionHistory()
        if (retired.length) {
          headerRecord.retiredCollections = retired
          itemDigests.push(await Sha256Compat.hashString(JSON.stringify(retired)))
        }
      }
      // Read the registrations and their revision history together. A manager
      // transaction may be replacing URLs or rolling back a mixed save.
      let feedHistory: ArchiveFeedRevision[] = []
      const feeds = await DBHelper.readCommittedImport<RssFeed[]>(async (): Promise<RssFeed[]> => {
        feedHistory = await DBHelper.queryRetiredFeeds()
        return DBHelper.queryAllFeeds()
      })
      // Manual restores need the generation of each included subscription,
      // but must never unsubscribe other feeds from the destination library.
      if (includeAttachments) {
        const urls: Set<string> = new Set<string>(feeds.map((feed: RssFeed): string => feed.url))
        headerRecord.feedRevisions = feedHistory.filter((revision: ArchiveFeedRevision): boolean =>
          revision.active && urls.has(revision.url))
      } else {
        headerRecord.feedRevisions = feedHistory
      }
      await LibraryTransferService.writeJsonlRecord(archiveFile.fd, headerRecord, contentHasher)
      // Tombstones: the trash is the deletion log in metadata-only sync.
      // Recording trashed items in the archive makes receiving devices move
      // the same items into their own trash instead of resurrecting them on
      // their next push, and keeps the cloud snapshot free of deleted items.
      const aliases: Map<number, string[]> = await DBHelper.itemSyncAliases()
      const collisions: Set<number> = await DBHelper.artifactCollisions()
      const publicOwners: Map<string, number> = new Map<string, number>()
      const newSparse: Set<number> = new Set<number>()
      const detached: string[] = await DBHelper.queryRemoteDeletes()
      if (trashedItems.length > 0 || detached.length > 0) {
        const tombstoneRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        tombstoneRecord.recordType = 'tombstone'
        // Readers already merge consecutive deletion records. Bound each
        // line independently of the number of permanently deleted articles.
        const envelope: number = JSON.stringify(tombstoneRecord).length
        let chars: number = envelope
        const total: number = detached.length + trashedItems.length
        for (let i: number = 0; i < total; i++) {
          let entry: LibraryTombstoneEntry
          if (i < detached.length) {
            entry = JSON.parse(detached[i]) as LibraryTombstoneEntry
          } else {
            const trashed: LiteratureItem = trashedItems[i - detached.length]
            entry = new LibraryTombstoneEntry()
            entry.key = LibraryTransferService.itemIdentity(trashed)
            entry.doi = trashed.doi ?? ''
            entry.link = trashed.link ?? ''
            entry.title = trashed.title ?? ''
            entry.author = trashed.author ?? ''
            entry.year = trashed.year ?? 0
            if (entry.doi.trim() && organization) {
              const owner = await LibraryTransferService.exportDoiOwner(trashed, organization,
                doiSiblings.has(trashed.id), doiOwners, doiSiblings.has(trashed.id) ?
                  await LibraryTransferService.cloudPrimary(trashed.id, context) : '')
              if (owner) entry.origin = owner
            }
            if (!entry.doi.trim()) entry.citation = LibraryTransferService.citationSignature(trashed)
            if (!entry.doi.trim() && entry.title.trim()) {
              const origin: string = await DBHelper.ensureItemSyncKey(trashed.id)
              if (origin) {
                entry.origin = origin
                entry.aliases = aliases.get(trashed.id)
                const bases: string[] | undefined = await DBHelper.retainedDeletionBases(trashed)
                if (bases) {
                  entry.originOnly = true
                  if (bases.length) entry.priorBases = bases
                }
              }
            }
            entry.deletedAt = trashed.deletedAt
          }
          const length: number = JSON.stringify(entry).length
          if (tombstoneRecord.tombstones.length > 0 && chars + length + 1 > 1024 * 1024) {
            await LibraryTransferService.writeJsonlRecord(archiveFile.fd, tombstoneRecord, contentHasher)
            tombstoneRecord.tombstones = []
            chars = envelope
          }
          chars += length + 1
          tombstoneRecord.tombstones.push(entry)
        }
        hilog.info(DOMAIN, TAG, `archive carries ${total} tombstone(s)`)
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, tombstoneRecord, contentHasher)
      }
      for (let i: number = 0; i < collections.length; i++) {
        const collectionRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        collectionRecord.recordType = 'collection'
        collectionRecord.collection = collections[i]
        if (placement) {
          collectionRecord.placement = placement.get(collections[i].id)
          itemDigests.push(await Sha256Compat.hashString(JSON.stringify(collectionRecord.placement)))
        }
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, collectionRecord, null)
      }
      // Subscriptions and websites ride along in full on every archive — the
      // lists are small and URL-keyed upsert makes replay idempotent.
      if (!includeAttachments) {
        feeds.sort((a: RssFeed, b: RssFeed): number => a.url === b.url ? 0 : (a.url < b.url ? -1 : 1))
      }
      for (let i: number = 0; i < feeds.length; i++) {
        const feedRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        feedRecord.recordType = 'feed'
        // Explicit field copy instead of the live object: the consecutive-304
        // streak (notModifiedStreak) is this device's private network state
        // and must never travel via the archive. The copy leaves it at the
        // model default 0; the receiving side preserves its own counter.
        const exportFeed: RssFeed = new RssFeed()
        // The cloud merge is URL-keyed. Local IDs, HTTP validators and
        // refresh times must not change the logical cloud content hash.
        exportFeed.id = includeAttachments ? feeds[i].id : 0
        exportFeed.url = feeds[i].url
        exportFeed.title = feeds[i].title
        exportFeed.description = feeds[i].description
        exportFeed.link = feeds[i].link
        exportFeed.lastSyncTime = includeAttachments ? feeds[i].lastSyncTime : 0
        exportFeed.autoRefreshInterval = feeds[i].autoRefreshInterval
        exportFeed.unreadRetentionDays = feeds[i].unreadRetentionDays
        exportFeed.readRetentionDays = feeds[i].readRetentionDays
        exportFeed.refreshIntervalMinutes = feeds[i].refreshIntervalMinutes
        exportFeed.settingsAt = feeds[i].settingsAt ?? 0
        exportFeed.etag = includeAttachments ? feeds[i].etag : ''
        exportFeed.lastModified = includeAttachments ? feeds[i].lastModified : ''
        feedRecord.feed = exportFeed
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, feedRecord, contentHasher)
      }
      // Read-state deltas are emitted after the item records: on replay the
      // articles must exist before their read state can be applied.
      const websites: Array<Website> = await DBHelper.queryAllWebsites()
      for (let i: number = 0; i < websites.length; i++) {
        const websiteRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        websiteRecord.recordType = 'website'
        websiteRecord.website = websites[i]
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, websiteRecord, null)
        if (contentHasher) itemDigests.push(await LibraryTransferService.websiteDigest(websites[i]))
      }
      let itemCount: number = 0
      const exportedTags: Set<string> = new Set<string>()
      const pageSize: number = 200
      let beforeDateAdded: number = 0
      let beforeId: number = 0
      // Incremental mode (sinceMs > 0) exports only entries modified after the
      // watermark in one batch; full mode keeps the keyset pagination.
      let items: Array<LiteratureItem> = sinceMs > 0 ?
        await DBHelper.queryLiteratureItemsModifiedSince(sinceMs) :
        await DBHelper.queryLiteratureItemsKeysetPage(beforeDateAdded, beforeId, pageSize)
      let planned: number = -1
      if (cloudProgress) {
        try {
          const count = sinceMs > 0 ? items.length : await DBHelper.queryLocalArticleCount()
          if (Number.isSafeInteger(count) && count >= 0) planned = count
        } catch (_countUnavailable) {
          // A progress estimate must never prevent a paginated export.
        }
      } else progress?.(1, 0, 0)
      while (items.length > 0) {
        // The library can change while the cursor advances. Drop the count
        // if a page disproves it. Only the emitted rows determine the archive.
        const throughPage = itemCount + items.length
        if (planned < throughPage || (items.length < pageSize && planned !== throughPage)) planned = -1
        for (let i: number = 0; i < items.length; i++) {
        const item: LiteratureItem = items[i]
        cloudProgress?.('records', itemCount, planned, item.title)
        const record: LibraryArchiveItem = new LibraryArchiveItem()
        record.sourceId = item.id
        // Paths, legacy file types and primary availability describe local
        // files. A peer that has not downloaded the PDF must hash identically.
        record.item = includeAttachments ? item : item.clone()
        if (!includeAttachments) {
          record.item.filePath = ''
          record.item.fileType = 'pdf'
          record.item.hasPrimaryAttachment = false
        }
        record.collectionIds = await DBHelper.queryCollectionIdsByArticleId(item.id)
        record.tags = await DBHelper.queryTagsByArticleId(item.id)
        if (organization) {
          record.tagHistory = organization.exportTagHistory(item.id, record.tags)
          record.membershipHistory = organization.exportLinks(item.id, record.collectionIds,
            record.tags.map((tag: Tag): string => tag.name))
        }
        record.notes = await DBHelper.queryNotesByArticleId(item.id)
        if (!includeAttachments) record.noteRevisions = await DBHelper.queryNoteRevisions(item.id)
        const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(item.id)
        const initialPrimary = attachments.find((file: Attachment): boolean => file.isPrimary)
        if (initialPrimary) cloudProgress?.('versions', itemCount, planned, item.title)
        await LibraryTransferService.exportAnnotations(record, item.id)
        if (!includeAttachments && record.annotationsModifiedTime > 0) {
          result.annotationRevisions.set(item.id, record.annotationsModifiedTime)
        }
        record.readingState = await DBHelper.queryPdfReadingState(item.id)

        // Cloud sync archives carry metadata only (Zotero-style): the PDFs
        // live once in the per-item cloud artifacts and download on demand,
        // so syncing a library costs kilobytes instead of megabytes. Manual
        // backups include the files.
        if (includeAttachments) {
          // Older recovery records may only have a managed incoming path,
          // without an attachment row. Never follow arbitrary absolute paths.
          const fragment: boolean = item.fileType === 'pdf-fragment' || item.fileType === 'pdf-fragment-known'
          const legacy: RegExpMatchArray | null = attachments.length === 0 && !fragment ?
            (item.filePath ?? '').match(/^Storage\/([0-9a-f]{8})\/([^\\/]+\.pdf)$/i) : null
          if (legacy && LibraryTransferService.isSafeRelativePath(item.filePath)) {
            const recovered: Attachment = new Attachment()
            recovered.id = legacy[1]
            recovered.itemId = item.id
            recovered.fileName = legacy[2]
            recovered.relativePath = item.filePath
            recovered.isPrimary = true
            recovered.mimeType = 'application/pdf'
            attachments.push(recovered)
          } else if (attachments.length === 0 && item.filePath &&
            (fragment || item.title.startsWith('待恢复 - '))) {
            result.failed++
          }
          for (let j: number = 0; j < attachments.length; j++) {
            const attachment: Attachment = attachments[j]
            const sourcePath: string = legacy ? await LibraryTransferService.legacyBackupPath(attachment, context) :
              StorageService.resolveAttachmentPath(attachment, context)
            if (sourcePath.length === 0 || !await LibraryTransferService.fileExists(sourcePath)) {
              result.failed++
              continue
            }
            const safeId: string = legacy ? 'legacy-' + item.id : LibraryTransferService.safeSegment(attachment.id, 'attachment')
            const safeName: string = LibraryTransferService.safeSegment(attachment.fileName, 'original.pdf')
            const relativePath: string = 'files/' + safeId + '/' + safeName
            const targetPath: string = archivePath + '/' + relativePath
            await LibraryTransferService.ensureDirectory(filesRoot + '/' + safeId)
            await fs.copyFile(sourcePath, targetPath)
            // A manual backup must be readable by importAttachments. Omit a
            // truncated placeholder just like a missing file and report it.
            const copiedSize: number = (await fs.stat(targetPath)).size
            if (legacy) attachment.fileSize = copiedSize
            if (copiedSize <= 100 || (legacy && !StorageService.hasPdfEnvelope(targetPath)) ||
              (copiedSize < attachment.fileSize && !StorageService.hasPdfEnvelope(targetPath)) ||
              !await StorageService.filesMatchBySha256(sourcePath, targetPath)) {
              await fs.unlink(targetPath)
              result.failed++
              continue
            }
            const archiveAttachment: LibraryArchiveAttachment = new LibraryArchiveAttachment()
            archiveAttachment.attachment = attachment
            if (!legacy && copiedSize !== attachment.fileSize && attachment.fileSize > 0) {
              archiveAttachment.attachment = attachment.clone()
              archiveAttachment.attachment.fileSize = copiedSize
            }
            archiveAttachment.relativePath = relativePath
            archiveAttachment.sha256 = await StorageService.sha256File(targetPath)
            if (attachment.isPrimary && !await StorageService.verifyPdfRevision(
              attachment, targetPath, copiedSize, archiveAttachment.sha256, legacy ? undefined : pins, 'backup')) {
              if (cloud || !includeAttachments || legacy || !await StorageService.isPreservedLegacyPdfCopy?.(
                attachment, targetPath, copiedSize, archiveAttachment.sha256)) {
                await fs.unlink(targetPath)
                result.failed++
                continue
              }
              archiveAttachment.preservedLegacyPdf = true
            }
            const updatePin: boolean = attachment.isPrimary && !!attachment.promotionDigest &&
              attachment.promotionDigest !== archiveAttachment.sha256
            const resized: boolean = !legacy && attachment.fileSize > 0 && copiedSize !== attachment.fileSize
            if (updatePin || resized || pins.has(attachment)) {
              // An external editor may have rewritten this PDF. Only advance
              // the pin from a verified local copy, never from an import.
              if ((await fs.stat(targetPath)).size !== copiedSize ||
                await StorageService.sha256File(sourcePath, true) !== archiveAttachment.sha256) {
                pins.delete(attachment)
                await fs.unlink(targetPath)
                result.failed++
                continue
              }
              if (resized) sizes.set(attachment, copiedSize)
              if (updatePin) {
                if (!pins.has(attachment)) pins.set(attachment, archiveAttachment.sha256)
                archiveAttachment.attachment = attachment.clone()
                archiveAttachment.attachment.fileSize = copiedSize
                archiveAttachment.attachment.promotionDigest = archiveAttachment.sha256
              }
            }
            record.attachments.push(archiveAttachment)
            result.attachments++
          }
        }
        const beforeExport = cloud && !includeAttachments && !proofs && initialPrimary?.promotionDigest ?
          LibraryTransferService.cloudFileStamp(initialPrimary,
            StorageService.resolveAttachmentPath(initialPrimary, context, true)) : ''
        if (includeAttachments || cloud) {
          await LibraryTransferService.exportVersions(record, item.id, attachments, context, includeAttachments,
            initialPrimary?.id ?? '', includeAttachments, cloud && !includeAttachments ? proofs : undefined)
        }
        if (cloud && !includeAttachments && initialPrimary && record.activeDigest) {
          if (record.preservedPdfProof) {
            result.cloudOriginals.set(item.id, record.preservedPdfProof)
            result.cloudOriginalOwners.set(item.id, LibraryTransferService.publicItemIdentity(item))
          }
          if (initialPrimary.promotionDigest === record.activeDigest) {
            if (proofs) {
              const checked = proofs.verified.get(proofs.scope + item.id + ':' + initialPrimary.id)
              if (checked && checked.digest === record.activeDigest) result.cloudPrimaryHashes.set(checked.stamp, checked.digest)
            } else {
              const path = StorageService.resolveAttachmentPath(initialPrimary, context, true)
              const stamp = LibraryTransferService.cloudFileStamp(initialPrimary, path)
              if (stamp && stamp === beforeExport) result.cloudPrimaryHashes.set(stamp, record.activeDigest)
            }
          }
        } else if (cloud && !includeAttachments && record.preservedPdfProof && !initialPrimary) {
          result.cloudPendingOriginals.set(item.id, item.title)
        }
        const itemRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        itemRecord.recordType = 'item'
        itemRecord.item = record
        // Keep provenance outside the logical item and its content digest.
        if (item.doi?.trim()) {
          await LibraryTransferService.exportDoiClock(itemRecord, item, organization, doiSiblings.has(item.id), doiOwners)
        } else if (item.title?.trim()) {
          const address: string = LibraryTransferService.publicItemIdentity(item)
          const digest: string = (item.year || item.author?.trim()) && !collisions.has(item.id) ?
            await Sha256Compat.hashString(address) : ''
          const origin: string = await DBHelper.ensureItemSyncKey(item.id, digest)
          if (origin) {
            itemRecord.origin = origin
            await LibraryTransferService.exportRestoreClocks(itemRecord, item, origin)
            itemRecord.aliases = aliases.get(item.id)
            if (digest) {
              if (await LibraryTransferService.registerArtifact(item, digest, origin, itemRecord)) {
                await DBHelper.rememberArtifactCollision(item.id, item.id)
                collisions.add(item.id)
              }
            }
            const previous: number = publicOwners.get(address) ?? 0
            if (previous && previous !== item.id) {
              if (!collisions.has(item.id) || !collisions.has(previous)) {
                await DBHelper.rememberArtifactCollision(item.id, previous, newSparse.has(previous))
                collisions.add(item.id)
                collisions.add(previous)
              }
            } else publicOwners.set(address, item.id)
            if (await DBHelper.hasArtifactScope(item.id)) itemRecord.artifactScoped = true
            if (collisions.has(item.id)) itemRecord.artifactCollision = true
            if (!item.author?.trim() && !item.year) {
              if (await DBHelper.rememberSparseStart(item.id, address)) newSparse.add(item.id)
              const hashes: string[] = []
              const current: string = await Sha256Compat.hashString(address)
              const prior: string[] = await DBHelper.priorSparseAddresses(item.id)
              const priorAddresses: string[] = prior.filter((key: string): boolean =>
                !key.startsWith('alias256:') && key !== address && key !== 'sha256:' + current)
              if (priorAddresses.length > 32) priorAddresses.splice(1, priorAddresses.length - 32)
              const relayed: string[] = prior.filter((key: string): boolean => key.startsWith('alias256:'))
                .map((key: string): string => key.substring(9))
              const variants: string[] = []
              const primary: string[] = LibraryTransferService.sparseArtifactKeys(priorAddresses, origin)
              const candidates: string[] = itemRecord.aliases?.length ?
                LibraryTransferService.sparseArtifactKeys(priorAddresses, origin, itemRecord.aliases) : primary
              const secondary: string[] = []
              for (let i: number = 0; i < candidates.length; i++) {
                const candidate: string = candidates[i]
                const hash: string = candidate.startsWith('sha256:') ? candidate.substring(7) : await Sha256Compat.hashString(candidate)
                if (hash === current || hashes.includes(hash)) continue
                if (i < priorAddresses.length) hashes.push(hash)
                else if (i < primary.length) variants.push(hash)
                else secondary.push(hash)
                if (i + 1 >= priorAddresses.length + 32) break
              }
              if (hashes.length > 32) hashes.splice(1, hashes.length - 32)
              // A receiver may already have hints for retired UUIDs. Do
              // not let those evict the active addresses it can regenerate.
              const derived: string[] = Array.from(new Set<string>(relayed.concat(variants)))
                .filter((hash: string): boolean => hash !== current && !hashes.includes(hash))
              if (derived.length > 32) derived.splice(1, derived.length - 32)
              for (const hash of secondary) {
                if (derived.length >= 32) break
                if (!derived.includes(hash) && !hashes.includes(hash)) derived.push(hash)
              }
              if (derived.length) itemRecord.artifactDerivedHashes = derived
              // Older readers have only two 16-entry lists. For a scoped
              // work its origin-specific ZIPs take priority in those lists.
              const scoped: boolean = !!itemRecord.artifactScoped || !!itemRecord.artifactCollision
              let classic: string[] = scoped ? derived.concat(hashes) : hashes.concat(derived)
              if (scoped) {
                const old: string[] = (await DBHelper.archiveHint('priorPublic:' + item.id)).split('\n')
                const published: string[] = hashes.filter((hash: string): boolean => old.includes(hash))
                if (published.length) {
                  itemRecord.artifactPriorPublic = published
                  // Public revisions observed before the switch have no
                  // scoped ZIP. Prefer those real paths and recent scoped
                  // revisions over hypothetical addresses for old edits.
                  classic = published.concat(derived.slice(Math.max(0, derived.length + published.length - 32)),
                    hashes.filter((hash: string): boolean => !published.includes(hash)))
                }
              }
              if (scoped && hashes.length + derived.length > 32) itemRecord.artifactPublicHashes = hashes
              // Never publish the old summaries themselves.
              // Older readers reject the whole list if it exceeds 16.
              if (classic.length) itemRecord.artifactHashes = classic.slice(0, 16)
              if (classic.length > 16) itemRecord.artifactExtraHashes = classic.slice(16, 32)
            }
          }
        }
        LibraryTransferService.portableRestoreClock(itemRecord)
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, itemRecord, null)
        if (cloud && !includeAttachments) {
          for (const tag of record.tags) exportedTags.add(tag.name)
          // exportVersions moves the primary annotations into its digest
          // record. Count that stream only once, including history versions.
          result.cloudMarkCount += LibraryTransferService.cloudMarkCount(record)
        }
        if (contentHasher) itemDigests.push(await LibraryTransferService.scopedItemDigest(record, collectionKeys,
          itemRecord.restoredRevision, itemRecord.origin))
        itemCount++
        if (!cloudProgress) progress?.(1, itemCount, result.attachments, -1, item.title)
        if (itemCount % 20 === 0) await LibraryTransferService.yieldToUi()
        }
        const lastItem: LiteratureItem = items[items.length - 1]
        if (lastItem.id <= 0 || lastItem.id === beforeId) throw new Error('Invalid export cursor')
        beforeDateAdded = lastItem.dateAdded
        beforeId = lastItem.id
        items = sinceMs > 0 ? [] :
          await DBHelper.queryLiteratureItemsKeysetPage(beforeDateAdded, beforeId, pageSize)
      }
      // Keep explicit unread changes in full snapshots as well as deltas.
      for (let i: number = 0; i < feeds.length; i++) {
        cloudProgress?.('feeds', i, feeds.length, feeds[i].title)
        const readRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
        readRecord.recordType = 'readstate'
        readRecord.feedUrl = feeds[i].url
        await DBHelper.readCommittedImport<void>(() => DBHelper.exportReadState(feeds[i].id, readRecord, sinceMs))
        if (readRecord.addedKeys.length === 0 && readRecord.removedKeys.length === 0) continue
        await LibraryTransferService.writeJsonlRecord(archiveFile.fd, readRecord, contentHasher)
      }
      const endRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
      endRecord.recordType = 'end'
      if (cloudProgress) cloudProgress('finalize', itemCount, itemCount)
      else progress?.(1, itemCount, result.attachments, itemCount)
      endRecord.itemCount = itemCount
      if (cloud) {
        result.cloudItemCount = itemCount
        result.cloudCollectionCount = collections.length
        result.cloudTagCount = exportedTags.size
      }
      endRecord.attachmentCount = result.attachments
      if (includeAttachments) endRecord.missingPdfCount = result.failed
      await LibraryTransferService.writeJsonlRecord(archiveFile.fd, endRecord, contentHasher)
      if (contentHasher !== null) result.contentSha = await LibraryTransferService.finishContentHash(contentHasher, itemDigests)
      await fs.close(archiveFile)
      archiveFile = null

      const header: LibraryArchiveHeader = new LibraryArchiveHeader()
      header.exportedAt = exportedAt
      header.itemCount = itemCount
      header.attachmentCount = result.attachments
      await LibraryTransferService.writeText(archivePath + '/' + ARCHIVE_MANIFEST_FILE,
        JSON.stringify(header, null, 2))
      if (!deferredPins && (pins.size > 0 || sizes.size > 0)) await DBHelper.refreshBackupDigests(pins, sizes)
      if (organization) await DBHelper.rememberOrganization(organization)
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

  static async exportAutoLibraryFile(destinationFileUri: string, context: common.UIAbilityContext,
    report: LibraryTransferProgress, dirtyIds: Set<number>): Promise<LibraryTransferResult> {
    // Every catalog still carries all metadata, version history and reader
    // state. Only the verification of unchanged local bytes is incremental.
    return LibraryTransferService.exportLibraryFile(destinationFileUri, context, 0, false, true, report, dirtyIds)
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
    includeAttachments: boolean = true,
    mode?: LibraryTransferProgress | boolean,
    report?: LibraryTransferProgress,
    dirtyIds?: Set<number>
  ): Promise<LibraryTransferResult> {
    const cloud = mode === true
    const progress = typeof mode === 'function' ? mode : report
    const result: LibraryTransferResult = new LibraryTransferResult()
    const stagingRoot: string = context.cacheDir + '/citeora-export-' + Date.now().toString()
    // zlib's file API requires a conventional .zip path even though the
    // user-visible package keeps Citeora's .citeora extension.
    const packagePath: string = stagingRoot + '/library.zip'
    let operationStage: string = 'prepare'
    try {
      await LibraryTransferService.ensureDirectory(stagingRoot)
      operationStage = 'build archive'
      const pins: Map<Attachment, string> = new Map<Attachment, string>()
      const sizes: Map<Attachment, number> = new Map<Attachment, number>()
      const store = cloud && !includeAttachments && sinceMs === 0 ? DBHelper.store : null
      const scope = store ? PreferencesUtil.cloudTargetPrefix() : ''
      // A manual cloud export refreshes the evidence without consuming it.
      const proofs: CloudExportProofs | undefined = store && scope ? {
        scope: scope, store: store, dirtyIds: dirtyIds, verified: new Map<string, CloudPdfProof>(),
        previous: dirtyIds ? LibraryTransferService.catalogProofs.get(store) : undefined
      } : undefined
      if (store) LibraryTransferService.catalogProofs.delete(store)
      const staged: LibraryTransferResult = proofs ?
        await LibraryTransferService.exportLibrary(stagingRoot, context, sinceMs, includeAttachments,
          pins, sizes, cloud, progress, proofs) :
        await LibraryTransferService.exportLibrary(stagingRoot, context, sinceMs, includeAttachments,
          pins, sizes, cloud, progress)
      if (!staged.success || staged.archivePath.length === 0) return staged

      const options: zlib.Options = {
        level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION
      }
      operationStage = 'compress archive'
      progress?.(2)
      await zlib.compressFile(staged.archivePath, packagePath, options)

      // Keep the picker URI intact. fileIo understands file://docs/... URIs,
      // while converting them to FileUri.path drops the provider authority and
      // produces a non-existent /storage/Users/... path on phones.
      const destinationPath: string = destinationFileUri
      operationStage = 'copy to picker destination'
      progress?.(3)
      await LibraryTransferService.copyFileContents(packagePath, destinationPath, progress, 3)
      operationStage = 'verify destination'
      progress?.(4)
      if (!await StorageService.filesMatchBySha256(packagePath, destinationPath, false, cloud)) {
        throw new Error(ServiceMsg.format('ss_target_file_sha_mismatch'))
      }
      // A failed compression or picker write must leave the previous pins intact.
      if (pins.size > 0 || sizes.size > 0) await DBHelper.refreshBackupDigests(pins, sizes)
      if (proofs && store) {
        if (store !== DBHelper.store || scope !== PreferencesUtil.cloudTargetPrefix()) throw new Error('Cloud target changed')
        LibraryTransferService.catalogProofs.set(store, proofs.verified)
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

  static async unfinishedRestores(): Promise<BackupRestoreTask[]> {
    const rows = await DBHelper.legacyReceiptValues('backupTask:')
    const tasks: BackupRestoreTask[] = []
    for (const digest of rows.keys()) {
      const task = JSON.parse(rows.get(digest) ?? '') as BackupRestoreTask
      if (task.digest === digest && /^[a-f0-9]{64}$/.test(digest)) tasks.push(task)
    }
    return tasks.sort((left: BackupRestoreTask, right: BackupRestoreTask): number => right.started - left.started)
  }

  static async unlinkedPdfs(): Promise<UnlinkedBackupPdf[]> {
    const rows = await DBHelper.legacyReceiptValues('unlinkedPdf:')
    const list: UnlinkedBackupPdf[] = []
    for (const suffix of rows.keys()) {
      const owner = Number(suffix.split(':')[0])
      const item = await DBHelper.queryActiveLiteratureItemById(owner)
      if (!item) continue
      const data = JSON.parse(rows.get(suffix) ?? '') as PdfVersionData
      const record = new UnlinkedBackupPdf()
      record.owner = owner
      record.key = 'unlinkedPdf:' + suffix
      record.title = item.title
      record.doi = item.doi
      record.page = data.reading?.currentPage ?? 0
      record.annotations = data.marks ? (JSON.parse(data.marks.annotationsJson) as Object[]).length : 0
      list.push(record)
    }
    return list
  }

  static async reviewUnlinked(record: UnlinkedBackupPdf, context: common.UIAbilityContext): Promise<UnlinkedBackupPdf> {
    const item = await DBHelper.queryActiveLiteratureItemById(record.owner)
    const file = await DBHelper.queryPrimaryAttachment(record.owner)
    if (!item || item.title !== record.title || item.doi !== record.doi) throw new Error('文献已变化，请重新核对')
    if (!file) throw new Error('请先在文献详情中关联原始 PDF，再返回这里核对')
    const path = await StorageService.resolveReaderAttachmentPath(file, context, new Set<string>(), '')
    if (!path || !StorageService.hasPdfEnvelope(path)) throw new Error('主 PDF 不可读，请检查本机附件')
    const digest = await StorageService.sha256File(path, true)
    if (!digest || (file.promotionDigest && file.promotionDigest !== digest)) throw new Error('主 PDF 已变化，请重新核对')
    const reviewed = new UnlinkedBackupPdf()
    reviewed.owner = record.owner
    reviewed.key = record.key
    reviewed.title = record.title
    reviewed.doi = record.doi
    reviewed.annotations = record.annotations
    reviewed.page = record.page
    const stored = await DBHelper.archiveHint(record.key)
    if (!stored) throw new Error('待关联记录已变化，请刷新列表')
    const data = JSON.parse(stored) as PdfVersionData
    reviewed.keepProgress = !!data.marks && !!data.reading && !!await DBHelper.queryPdfReadingState(record.owner)
    reviewed.file = file
    reviewed.digest = digest
    return reviewed
  }

  static async associateUnlinked(record: UnlinkedBackupPdf, context: common.UIAbilityContext): Promise<void> {
    const file = record.file
    const raw = await DBHelper.archiveHint(record.key)
    if (!file || !record.digest || !raw ||
      record.key !== 'unlinkedPdf:' + record.owner + ':' + await Sha256Compat.hashString(raw)) {
      throw new Error('待关联记录已变化，请刷新列表')
    }
    await DBHelper.bindUnlinkedPdf(record.owner, record.key, raw, record.title, record.doi, file, record.digest,
      async (): Promise<boolean> => {
        const path = await StorageService.resolveReaderAttachmentPath(file, context, new Set<string>(), '')
        return !!path && await StorageService.sha256File(path, true) === record.digest
      }, record.keepProgress)
  }

  // ZIP checks and byte comparisons need a fresh digest, not a PDF revision
  // index. Keep the full scanner on the primary source used by verifyPdfRevision.
  private static async archiveDigest(path: string,
    onProgress?: (bytes: number, size: number) => void): Promise<string> {
    return StorageService.sha256File(path, true, '', false, false, { digestOnly: true }, onProgress)
  }

  private static async packageHash(path: string, progress?: LibraryTransferProgress): Promise<string> {
    progress?.(1)
    return await LibraryTransferService.archiveDigest(path,
      (bytes: number, size: number): void => progress?.(1, undefined, undefined, undefined, undefined, bytes, size))
  }

  /** Validate without writes and bind the preview to the exact compressed package. */
  static async previewLibraryFile(sourceFileUri: string, context: common.UIAbilityContext,
    progress?: LibraryTransferProgress): Promise<LibraryBackupPreview> {
    const preview = new LibraryBackupPreview()
    const staging = context.cacheDir + '/citeora-review-' + Date.now() + '-' + util.generateRandomUUID(true)
    const archive = staging + '/library.zip'
    try {
      await LibraryTransferService.ensureDirectory(staging + '/unpacked')
      await LibraryTransferService.copyFileContents(sourceFileUri, archive, progress, 0)
      preview.size = (await fs.stat(archive)).size
      preview.sha256 = await LibraryTransferService.packageHash(archive, progress)
      progress?.(1)
      await zlib.decompressFile(archive, staging + '/unpacked')
      const root = await LibraryTransferService.findArchivePackageRoot(staging + '/unpacked')
      if (!root) throw new Error(ServiceMsg.format('lt_not_library_package'))
      await LibraryTransferService.inspectBackup(root, preview, progress, context)
      progress?.(3, preview.items, preview.attachments, preview.items)
      preview.valid = true
      preview.message = preview.missing > 0 ? '备份时有 ' + preview.missing + ' 份附件不可用' :
        (preview.legacy ? '旧版备份可能未保存历史版本的批注和阅读进度' : '已核对清单和附件内容')
    } catch (e) {
      preview.message = (e as Error).message
    } finally {
      await LibraryTransferService.removeCreatedTree(staging)
    }
    return preview
  }

  private static async inspectBackup(root: string, preview: LibraryBackupPreview, progress?: LibraryTransferProgress,
    context?: common.UIAbilityContext): Promise<void> {
    const session = new ImportSessionState()
    session.restoreDigest = preview.sha256
    const sources = new Map<string, number>()
    let total = 0
    const count = (row: LibraryArchiveItem): void => {
      if (++total > MAX_IMPORT_ITEMS) throw new Error('文献条目无效')
      LibraryTransferService.indexRestoreRow(session, sources, row)
    }
    const inspect = async (row: LibraryArchiveItem): Promise<void> => {
      await LibraryTransferService.inspectBackupItem(root, preview, row, session, context)
      progress?.(2, preview.items, preview.attachments, total, row.item.title)
      if (preview.items % 20 === 0) await LibraryTransferService.yieldToUi()
    }
    const path = root + '/' + ARCHIVE_DATA_FILE
    if (!await LibraryTransferService.fileExists(path)) {
      const legacy: LibraryArchive = JSON.parse(await LibraryTransferService.readMetadataText(
        root + '/' + LEGACY_ARCHIVE_DATA_FILE, ServiceMsg.format('lt_v1_package_label'),
        MAX_LEGACY_ARCHIVE_BYTES)) as LibraryArchive
      if (legacy.kind !== ARCHIVE_KIND || legacy.schemaVersion !== LEGACY_ARCHIVE_SCHEMA_VERSION ||
        !Array.isArray(legacy.items) || !Array.isArray(legacy.collections)) throw new Error('备份格式不受支持')
      preview.legacy = true
      preview.collections = legacy.collections.length
      preview.exportedAt = legacy.exportedAt ?? 0
      legacy.items.forEach(count)
      progress?.(2, 0, 0, total)
      for (const row of legacy.items) await inspect(row)
      return
    }
    // Older streams put zeroes in the header. Count rows before hashing the
    // files, retaining just the keys needed to distinguish duplicate sources.
    await LibraryTransferService.readJsonlRecords(path, async (line: string): Promise<void> => {
      const record = JSON.parse(line) as JsonlArchiveRecord
      if (record.recordType === 'item' && record.item) count(record.item)
    })
    sources.clear()
    progress?.(2, 0, 0, total)
    let started = false
    let finished = false
    // Earlier full packages reported missing files only in the final record.
    // Keep only titles until that trailer confirms an incomplete archive.
    const unidentified: string[] = []
    await LibraryTransferService.readJsonlRecords(path, async (line: string, index: number): Promise<void> => {
      const part = JSON.parse(line) as JsonlArchiveRecord
      if (finished) throw new Error('备份结束标记之后存在多余内容')
      if (part.recordType === 'header') {
        if (started || part.kind !== ARCHIVE_KIND || part.schemaVersion !== ARCHIVE_SCHEMA_VERSION ||
          (part.pdfVersionFormat !== undefined && part.pdfVersionFormat !== 1)) throw new Error('备份格式不受支持')
        preview.exportedAt = part.exportedAt ?? 0
        preview.legacy = part.pdfVersionFormat === undefined
        started = true
      } else if (!started) {
        throw new Error('缺少备份头信息')
      } else if (part.recordType === 'collection') {
        if (!part.collection) throw new Error('分类记录不完整 · ' + index)
        preview.collections = (preview.collections ?? 0) + 1
      } else if (part.recordType === 'item') {
        if (!part.item) throw new Error('文献记录不完整 · ' + index)
        if (LibraryTransferService.unidentifiedReader(part.item)) unidentified.push(part.item.item?.title ?? '')
        await inspect(part.item)
      } else if (part.recordType === 'end') {
        if (preview.items !== part.itemCount || preview.attachments !== part.attachmentCount) {
          throw new Error('备份清单与实际条目数不符')
        }
        preview.missing = part.missingPdfCount ?? 0
        if (!Number.isSafeInteger(preview.missing) || preview.missing < 0) throw new Error('备份附件数量无效')
        finished = true
      } else if (!['tombstone', 'feed', 'website', 'readstate'].includes(part.recordType)) {
        throw new Error('无法识别备份记录 · ' + index)
      }
    })
    if (!finished) throw new Error('备份不完整，缺少结束标记')
    if (preview.missing && unidentified.length) {
      preview.unlinked = (preview.unlinked ?? 0) + unidentified.length
      for (const title of unidentified) {
        preview.issues?.push(title + ' · ' + (PreferencesUtil.isAppLanguageZh() ? '待关联阅读记录' : 'Unlinked reading data'))
      }
    }
    const manifestPath = root + '/' + ARCHIVE_MANIFEST_FILE
    if (await LibraryTransferService.fileExists(manifestPath)) {
      const manifest = JSON.parse(await LibraryTransferService.readMetadataText(manifestPath, 'manifest.json',
        MAX_LEGACY_ARCHIVE_BYTES)) as LibraryArchiveHeader
      if (manifest.kind !== ARCHIVE_KIND || manifest.schemaVersion !== ARCHIVE_SCHEMA_VERSION ||
        manifest.itemCount !== preview.items || manifest.attachmentCount !== preview.attachments ||
        manifest.exportedAt !== preview.exportedAt) throw new Error('备份清单与内容不一致')
    } else if (!preview.legacy) throw new Error('备份缺少清单')
  }

  private static async inspectBackupItem(root: string, preview: LibraryBackupPreview, row: LibraryArchiveItem,
    session?: ImportSessionState, context?: common.UIAbilityContext): Promise<void> {
    preview.items++
    if (!row.item || preview.items > MAX_IMPORT_ITEMS) throw new Error('文献条目无效')
    // Read-only estimates. The importer re-resolves identity against the
    // current library before every write, including ambiguous legacy records.
    try {
      const candidate = LibraryTransferService.normalizeImportedItem(row.item)
      let id: number = 0
      if (session && context && session.restoreSiblings.has(LibraryTransferService.importIdentity(candidate))) {
        await LibraryTransferService.prepareLegacyDigests(row, session, root)
        id = await LibraryTransferService.restoreOwner(session, row, candidate, preview.items - 1, context)
        if (id > 0) session.assignedOwners.add(id)
      } else {
        id = await DBHelper.findLiteratureItemIdByIdentity(candidate, true)
      }
      if (id <= 0) preview.newItems++
      else {
        const existing = await DBHelper.queryLiteratureItemById(id)
        if (!existing || existing.deletedAt) preview.uncertain++
        else if (LibraryTransferService.parentFields(existing) === LibraryTransferService.parentFields(candidate) &&
          existing.bibKey === candidate.bibKey) preview.matched++
        else preview.changed++
      }
    } catch (_ambiguous) {
      preview.uncertain++
    }
    preview.notes += row.notes?.length ?? 0
    let primary = ''
    const legacyPrimary = preview.legacy ? LibraryTransferService.archivePrimary(row) : undefined
    const files = new Set<string>()
    for (const file of row.attachments ?? []) {
      if (!file.attachment || !LibraryTransferService.isSafeRelativePath(file.relativePath)) {
        throw new Error('附件路径无效')
      }
      const source = root + '/' + file.relativePath
      const size = await LibraryTransferService.checkedFileSize(source)
      if (size <= 100 || (file.attachment.fileSize > 0 && size !== file.attachment.fileSize)) {
        throw new Error('附件不完整 · ' + file.attachment.fileName)
      }
      const digest: string = await LibraryTransferService.archiveDigest(source)
      if ((file.sha256 || !preview.legacy) && digest !== file.sha256) {
        throw new Error('附件校验失败 · ' + file.attachment.fileName)
      }
      if (file.attachment.isPrimary === true || file === legacyPrimary) {
        if (primary) throw new Error('主附件重复')
        primary = digest
        preview.primary++
      }
      files.add(digest)
      preview.attachments++
    }
    if (row.activeDigest && primary && primary !== row.activeDigest) throw new Error('主附件版本不匹配')
    const missing = row.unavailableFiles ?? []
    if (!Array.isArray(missing)) throw new Error('缺失附件记录无效')
    for (const name of missing) {
      if (typeof name !== 'string') throw new Error('缺失附件记录无效')
      preview.issues?.push(row.item.title + ' · ' + name)
    }
    for (const data of LibraryTransferService.unlinkedReaders(row)) {
      preview.unlinked = (preview.unlinked ?? 0) + 1
      if (data.marks) preview.annotations += (JSON.parse(data.marks.annotationsJson) as Object[]).length
      if (data.reading) preview.reading++
      preview.issues?.push(row.item.title + ' · ' + (PreferencesUtil.isAppLanguageZh() ? '待关联阅读记录' : 'Unlinked reading data'))
    }
    if (row.annotationsJson) {
      const raw = LibraryTransferService.normalizedAnnotations(row.annotationsJson)
      if (raw === null) throw new Error('批注记录无效')
      preview.annotations += (JSON.parse(raw) as Object[]).length
    }
    if (row.readingState) preview.reading++
    for (const data of LibraryTransferService.checkedVersions(row)) {
      if (data.digest !== primary && files.has(data.digest ?? '')) preview.history++
      if (data.marks) preview.annotations += (JSON.parse(data.marks.annotationsJson) as Object[]).length
      if (data.reading) preview.reading++
    }
  }

  /** Restore a single .citeora/ZIP package selected with the phone file picker. */
  static async importLibraryFile(
    sourceFileUri: string,
    context: common.UIAbilityContext,
    computeContentSha: boolean = false,
    expectedItemKey: string = '',
    target?: LiteratureItem,
    localBackup: boolean = false,
    decideType?: LegacyTypeDecision,
    decideOwner?: LegacyOwnerDecision,
    mode?: LibraryTransferProgress | OrganizationDecision[],
    report?: LibraryTransferProgress,
    expectedSha: string = '',
    requiredPdf: string = '',
    restorePolicy: string = '',
    autoMerge: boolean = false,
    autoDirtyIds?: Set<number>
  ): Promise<LibraryTransferResult> {
    const choices: OrganizationDecision[] | undefined = Array.isArray(mode) ? mode : undefined
    const progress = typeof mode === 'function' ? mode : report
    const result: LibraryTransferResult = new LibraryTransferResult()
    const stagingRoot: string = context.cacheDir + '/citeora-import-' + Date.now().toString()
    const packagePath: string = stagingRoot + '/library.zip'
    const unpackedRoot: string = stagingRoot + '/unpacked'
    try {
      await LibraryTransferService.ensureDirectory(stagingRoot)
      await LibraryTransferService.ensureDirectory(unpackedRoot)
      const sourcePath: string = sourceFileUri
      await LibraryTransferService.copyFileContents(sourcePath, packagePath, progress, 0)
      if (expectedSha && (await LibraryTransferService.packageHash(packagePath, progress)) !== expectedSha) {
        throw new Error('备份文件已变化，请重新预览')
      }
      progress?.(1)
      await zlib.decompressFile(packagePath, unpackedRoot)
      const archiveRoot: string = await LibraryTransferService.findArchivePackageRoot(unpackedRoot)
      if (archiveRoot.length === 0) {
        result.message = ServiceMsg.format('lt_not_library_package')
        return result
      }
      if (expectedItemKey.length > 0) {
        const item: LibraryArchiveItem | null =
          await LibraryTransferService.readItemPackage(archiveRoot, expectedItemKey, result, target, context)
        if (item === null) {
          result.message = ServiceMsg.format('lt_not_library_package')
          return result
        }
        if (target !== undefined) {
          if (requiredPdf && !item.attachments.some((a: LibraryArchiveAttachment): boolean =>
            a.sha256 === requiredPdf)) throw new Error('云端 PDF 已变化，请重新同步')
          if (requiredPdf && !item.pdfVersions?.length) {
            item.pdfVersions = [{ archive: false, digest: requiredPdf, cloud: true, marks: null, reading: null }]
            item.activeDigest = requiredPdf
          }
          return await LibraryTransferService.mergeZipAttachments(item, target, archiveRoot, context)
        }
      }
      const restoreDigest = localBackup ? expectedSha : ''
      let policy = localBackup ? restorePolicy : ''
      if (policy === 'resume') {
        const saved = restoreDigest ? await DBHelper.archiveHint('backupTask:' + restoreDigest) : ''
        if (!saved) throw new Error('未找到该备份的未完成任务，请重新预览')
        const previous = JSON.parse(saved) as BackupRestoreTask
        if (previous.digest !== restoreDigest) throw new Error('所选备份与未完成任务不匹配')
        // A continuation never reapplies a deletion or overwrites a newer edit.
        policy = previous.policy === 'add' ? 'add' : 'fill'
      }
      if (restoreDigest) {
        const task = new BackupRestoreTask()
        task.digest = restoreDigest
        task.policy = policy
        task.started = Date.now()
        task.fileName = sourceFileUri.substring(sourceFileUri.lastIndexOf('/') + 1).split('?')[0].slice(0, 256)
        await DBHelper.beginBackupRestore(restoreDigest, JSON.stringify(task))
      }
      const automatic = autoMerge && choices && !localBackup && !target && !expectedItemKey &&
        !requiredPdf && !expectedSha && !policy
      return await LibraryTransferService.importLibrary(archiveRoot, context, computeContentSha, localBackup,
        decideType, decideOwner, progress, choices, policy, restoreDigest,
        automatic ? autoDirtyIds ?? new Set<number>() : undefined)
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
    context: common.UIAbilityContext,
    computeContentSha: boolean = false,
    localBackup: boolean = false,
    decideType?: LegacyTypeDecision,
    decideOwner?: LegacyOwnerDecision,
    progress?: LibraryTransferProgress,
    choices?: OrganizationDecision[],
    restorePolicy: string = '',
    restoreDigest: string = '',
    autoDirtyIds?: Set<number>
  ): Promise<LibraryTransferResult> {
    const rootPath: string = LibraryTransferService.uriToPath(selectedFolderUri)
    const dataPath: string = rootPath + '/' + ARCHIVE_DATA_FILE
    const legacyDataPath: string = rootPath + '/' + LEGACY_ARCHIVE_DATA_FILE
    const result: LibraryTransferResult = new LibraryTransferResult()
    try {
      if (await LibraryTransferService.fileExists(dataPath)) {
        return await LibraryTransferService.importJsonlArchive(dataPath, rootPath, context, computeContentSha,
          localBackup, decideType, decideOwner, progress, choices, restorePolicy, restoreDigest, autoDirtyIds)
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
      if (localBackup) {
        archive.items.forEach((entry: LibraryArchiveItem): void => LibraryTransferService.recoverBackupBounds(entry))
      }
      const restored: LibraryTransferResult = await LibraryTransferService.importArchiveData(
        archive, rootPath, context, '', true, localBackup ? decideType : undefined, progress, restorePolicy, restoreDigest,
        !!choices && !localBackup)
      if (restored.success && restored.failed > 0) {
        restored.success = false
        restored.message = ServiceMsg.format('lt_import_partial', [String(restored.failed)])
      }
      return restored
    } catch (e) {
      result.message = ServiceMsg.format('lt_import_failed') + (e as Error).message
      hilog.error(DOMAIN, TAG, `importLibrary failed: ${(e as Error).message}`)
      return result
    }
  }

  static async importZoteroRdfFolder(
    selectedFolderUri: string,
    context: common.UIAbilityContext,
    pickerFileSelected: boolean = false,
    progress?: LibraryTransferProgress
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
      progress?.(1)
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
        archive, rootPath, context, altRoot, false, undefined, progress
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
    pickerFileSelected: boolean = false,
    progress?: LibraryTransferProgress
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
            progress?.(1)
            const source: EndnoteXmlLibrary = await EndnoteEnlReader.readLibrary(
              context, mydPath, mydPdfRoot, dataName)
            return await LibraryTransferService.finishEndnoteImport(
              source, mydPdfRoot, context, mydPath, result, progress)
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
            progress?.(1)
            const source: EndnoteXmlLibrary = await EndnoteEnlReader.readLibrary(
              context, sdbDataPath, sdbPdfRoot, sdbName)
            return await LibraryTransferService.finishEndnoteImport(
              source, sdbPdfRoot, context, sdbDataPath, result, progress)
          }
          result.message = '未找到 EndNote 库文件（支持 .xml / .enl / .enlx 或 .Data 数据目录）'
          return result
        }
      }
      if (enlPath.length > 0) {
        progress?.(1)
        const source: EndnoteXmlLibrary = await EndnoteEnlReader.readLibrary(
          context, enlPath, rootPath,
          LibraryTransferService.fileStem(LibraryTransferService.fileName(enlPath)))
        return await LibraryTransferService.finishEndnoteImport(
          source, rootPath, context, enlPath, result, progress)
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
            progress?.(1)
            const source: EndnoteXmlLibrary = await EndnoteEnlReader.readLibrary(
              context, sdbPath, workDir,
              LibraryTransferService.fileStem(LibraryTransferService.fileName(enlxPath)))
            return await LibraryTransferService.finishEndnoteImport(
              source, workDir, context, enlxPath, result, progress)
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
          progress?.(1)
          const source21: EndnoteXmlLibrary = await EndnoteEnlReader.readLibrary(
            context, dbPath21, workDir, name21)
          return await LibraryTransferService.finishEndnoteImport(
            source21, workDir, context, enlxPath, result, progress)
        } finally {
          await LibraryTransferService.removeCreatedTree(workDir)
        }
      }
      progress?.(1)
      const parser: EndnoteXmlParser = new EndnoteXmlParser()
      const source: EndnoteXmlLibrary = parser.parse(
        await LibraryTransferService.readMetadataText(xmlPath, 'EndNote XML', MAX_XML_IMPORT_BYTES), rootPath)
      return await LibraryTransferService.finishEndnoteImport(source, rootPath, context, xmlPath, result, progress)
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
    result: LibraryTransferResult, progress?: LibraryTransferProgress): Promise<LibraryTransferResult> {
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
      archive, rootPath, context, '', false, undefined, progress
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

  /** A completed record includes its attachment pass. */
  private static reportItemProgress(doneItems: number): void {
    const totalItems: number = LibraryTransferService.progressTotalItems
    const totalAttachments: number = LibraryTransferService.progressTotalAttachments
    const doneAttachments: number = LibraryTransferService.progressDoneAttachments
    let percent: number = 0
    if (totalItems > 0) {
      percent = Math.floor(doneItems * 100 / totalItems)
      if (percent < 0) percent = 0
      if (percent > 99) percent = 99
    }
    LibraryTransferService.reportImportProgress(ServiceMsg.format('lt_progress_importing', [
      doneItems.toString(), totalItems.toString(),
      doneAttachments.toString(), totalAttachments.toString()
    ]), percent)
  }

  private static async prepareImport(context: common.UIAbilityContext): Promise<void> {
    await DBHelper.prepareImport()
    await StorageService.resumeImportFiles(context)
  }

  private static cloudPdfReference(record: LibraryArchiveItem): boolean {
    return !!record.activeDigest || !!record.preservedPdfProof || record.item.hasPrimaryAttachment === true ||
      !!record.item.filePath?.trim() || !!record.attachments?.length ||
      !!record.pdfVersions?.some((version: PdfVersionData): boolean => version.cloud === true)
  }

  private static committedCloudRows(result: LibraryTransferResult, session: ImportSessionState): void {
    if (!result.success || result.failed > 0) return
    // createdItems also contains local conflict copies. They have no cloud
    // owner and must never be probed for an incoming attachment.
    result.cloudNewIds = Array.from(session.cloudInserts.keys())
    result.cloudOriginalOffers = session.cloudOriginalOffers
    result.cloudPdfIds = result.cloudNewIds.filter((id: number): boolean => session.cloudInserts.get(id) === true)
  }

  private static async importArchiveData(
    archive: LibraryArchive,
    archiveRoot: string,
    context: common.UIAbilityContext,
    altRoot: string = '',
    nativeBackup: boolean = false,
    decideType?: LegacyTypeDecision,
    progress?: LibraryTransferProgress,
    restorePolicy: string = '',
    restoreDigest: string = '',
    cloudCatalog: boolean = false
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
    session.restorePolicy = restorePolicy
    session.progress = progress
    session.legacyPackage = nativeBackup && !!restoreDigest
    session.decideType = decideType
    try {
    await LibraryTransferService.restoreJournal(session, restoreDigest)
    await LibraryTransferService.prepareImport(context)
    hilog.info(DOMAIN, TAG, `importArchiveData: ${archive.items.length} items, ${archive.collections.length} collections`)
    const collectionMap: Map<number, number> = await LibraryTransferService.importCollections(
      archive.collections, session.createdCollectionIds)
    hilog.info(DOMAIN, TAG, `importArchiveData: collections imported, map size=${collectionMap.size}`)
    // Import progress: totals for the shared dialog indicator.
    progress?.(2, 0, 0, archive.items.length)
    LibraryTransferService.progressTotalItems = archive.items.length
    let progressAttachmentTotal: number = 0
    const sources = new Map<string, number>()
    const links: Map<string, string> = new Map<string, string>()
    const distinctLinks: Set<string> = new Set<string>()
    for (let a: number = 0; a < archive.items.length; a++) {
      const probe: LibraryArchiveItem = archive.items[a]
      LibraryTransferService.indexRestoreRow(session, sources, probe)
      if (probe.item) LibraryTransferService.indexArchiveLink(probe.item, links, distinctLinks)
      progressAttachmentTotal += probe.attachments !== undefined ? probe.attachments.length : 0
    }
    sources.clear()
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
        if (nativeBackup) throw new Error(ServiceMsg.format('lt_line_invalid_item', [String(i + 1)]))
        result.failed++
        continue
      }
      const importedItem: LiteratureItem = LibraryTransferService.normalizeImportedItem(record.item)
      const identity: string = importedItem.doi ? LibraryTransferService.importIdentity(importedItem) :
        LibraryTransferService.legacyRecordKey(record)
      // Recheck each weak record, even when the previous match was a DOI
      // owner and therefore did not create an ordinary legacy receipt.
      const legacy: boolean = nativeBackup && !importedItem.doi
      const separate = session.restoreSiblings.has(LibraryTransferService.importIdentity(importedItem))
      if (legacy || separate || (nativeBackup && LibraryTransferService.legacyReader(record))) {
        await LibraryTransferService.prepareLegacyDigests(record, session, archiveRoot, altRoot)
      }
      const pending: Set<number> | undefined = legacy ? session.legacyOwners.get(identity) : undefined
      let targetItemId: number = separate ?
        await LibraryTransferService.restoreOwner(session, record, importedItem, i, context) :
        (legacy ? 0 : (itemKeyToId.get(identity) ?? 0))
      let protectedChat: boolean = false
      if (targetItemId <= 0 && !separate) {
        targetItemId = await DBHelper.findLiteratureItemIdByIdentity(importedItem, true, false,
          distinctLinks.has(LibraryTransferService.archiveLinkGroup(importedItem)),
          distinctLinks.has(LibraryTransferService.archiveLinkGroup(importedItem, true)), distinctLinks,
          (row: LiteratureItem): Promise<void> => LibraryTransferService.separateArchiveLink(session, row),
          (): void => { protectedChat = true }, LibraryTransferService.legacyMatcher(record, session, context),
          importedItem.doi ? LibraryTransferService.legacySourceKey(record.item) : identity,
          nativeBackup && !importedItem.doi ? LibraryTransferService.legacyOwner(record, session, context) : undefined,
          pending)
        if (targetItemId <= 0 && !importedItem.doi && (protectedChat || session.uncertainParent > 0)) {
          targetItemId = await LibraryTransferService.resolveLegacyType(session, importedItem, record)
        }
        if (!legacy && targetItemId > 0) itemKeyToId.set(identity, targetItemId)
      }
      const resumed = await LibraryTransferService.resumeRow(session, i, importedItem, targetItemId)
      if (resumed) targetItemId = resumed
      if (separate && targetItemId > 0) LibraryTransferService.assignRestoreOwner(session, i, targetItemId)
      const isNew: boolean = targetItemId <= 0
      if (!isNew && restorePolicy === 'add' && !resumed) {
        progress?.(2, i + 1, result.attachments, archive.items.length, record.item.title)
        if ((i + 1) % 20 === 0) await LibraryTransferService.yieldToUi()
        continue
      }
      let mergeSnapshot: MergedItemSnapshot | null = null
      if (isNew) {
        targetItemId = await LibraryTransferService.insertForImport(importedItem, session, i)
        hilog.info(DOMAIN, TAG, `importArchiveData: inserted item id=${targetItemId}, title=${importedItem.title.substring(0, 30)}`)
        if (targetItemId <= 0) {
          if (nativeBackup) throw new Error(ServiceMsg.format('lt_import_incomplete_check'))
          result.failed++
          continue
        }
        importedItem.id = targetItemId
        if (separate) LibraryTransferService.assignRestoreOwner(session, i, targetItemId)
        if (!legacy) itemKeyToId.set(identity, targetItemId)
        result.imported++
        if (cloudCatalog) session.cloudInserts.set(targetItemId, LibraryTransferService.cloudPdfReference(record))
      } else {
        // Merge: only fill empty fields from imported data, skip if nothing to fill
        const existing: LiteratureItem | null = await DBHelper.queryLiteratureItemById(targetItemId)
        if (existing !== null) {
          if (restorePolicy && existing.deletedAt > 0) continue
          mergeSnapshot = await LibraryTransferService.captureMergedItemSnapshot(existing, session)
          LibraryTransferService.rememberArchiveLink(session, existing, importedItem)
          session.mergedSnapshots.push(mergeSnapshot)
          const fieldsToSet: Array<string> = []
          const values: Array<string | number> = []
          LibraryTransferService.collectMergeFields(existing, importedItem, fieldsToSet, values, nativeBackup)
          if (fieldsToSet.length > 0) {
            hilog.info(DOMAIN, TAG, `merge id=${targetItemId}: fields=[${fieldsToSet.join(',')}] author="${importedItem.author.substring(0, 40)}"`)
            mergeSnapshot.itemAfter = await DBHelper.mergeEmptyFields(existing, fieldsToSet, values, mergeSnapshot.createdEvents)
          } else if (importedItem.author.length > 0 || importedItem.title.length > 0) {
            hilog.info(DOMAIN, TAG, `merge id=${targetItemId}: no empty fields to fill (existing author="${existing.author.substring(0, 30)}", imported author="${importedItem.author.substring(0, 30)}")`)
          }
        }
        LibraryTransferService.trackCreatedWrite(session, mergeSnapshot)
        session.mergedItemIds.add(targetItemId)
        result.merged++
      }

      try {
        await LibraryTransferService.importItemRelations(record, targetItemId, collectionMap, mergeSnapshot, session)
        if (nativeBackup) await LibraryTransferService.selectReader(record, targetItemId, session, context)
        await LibraryTransferService.importReadingData(record, targetItemId, mergeSnapshot,
          session.primaryIds.get(targetItemId), !!restorePolicy)
        await LibraryTransferService.importAnnotations(record, targetItemId, mergeSnapshot, session)
        // V1 treated a sole attachment without a role as the primary. Use
        // that rule for repair as well, but never promote an explicit supplement.
        if (nativeBackup && record.attachments?.length === 1 && record.attachments[0].attachment &&
          record.attachments[0].attachment.isPrimary === undefined) {
          const sole: LibraryArchiveAttachment = record.attachments[0]
          const locals: Attachment[] = isNew ? [] : await DBHelper.queryAttachmentsByItemId(targetItemId)
          const extra: Attachment | undefined = locals.find((a: Attachment): boolean =>
            !a.isPrimary && a.id === sole.attachment.id && a.fileName === sole.attachment.fileName)
          sole.attachment.isPrimary = true
          if (extra && LibraryTransferService.isSafeRelativePath(sole.relativePath)) {
            const path: string = StorageService.resolveAttachmentPath(extra, context, true)
            const source: string = await LibraryTransferService.resolveFirstExisting(
              archiveRoot + '/' + sole.relativePath, altRoot ? altRoot + '/' + sole.relativePath : '')
            if (path && source && await StorageService.sha256File(path, true) ===
              await StorageService.sha256File(source, true)) sole.attachment.isPrimary = false
          }
        }
        if (nativeBackup && !isNew && record.attachments?.some((entry: LibraryArchiveAttachment): boolean =>
          entry.attachment?.isPrimary === true)) {
          const target: LiteratureItem | null = await DBHelper.queryLiteratureItemById(targetItemId)
          if (!target) throw new Error(ServiceMsg.format('lt_existing_item_missing', [String(targetItemId)]))
          result.attachments += await LibraryTransferService.repairMissingZipFiles(
            record, target, archiveRoot, context, session.repairedAttachments, true, true)
        }
        const attachmentOutcome: AttachmentImportOutcome = await LibraryTransferService.importAttachments(
          record, targetItemId, archiveRoot, context, importedAttachmentIds,
          session, altRoot, nativeBackup, isNew || !!resumed
        )
        if (nativeBackup && attachmentOutcome.failed > 0) {
          throw new Error(ServiceMsg.format('lt_bad_attachments', [String(attachmentOutcome.failed)]))
        }
        if (nativeBackup) await LibraryTransferService.stagePdfVersions(record, targetItemId,
          session, context, false, mergeSnapshot)
        result.attachments += attachmentOutcome.imported
        result.failed += attachmentOutcome.failed
        if (protectedChat || (nativeBackup && !importedItem.doi &&
          (isNew || await LibraryTransferService.sameLegacyParent(record.item, mergeSnapshot, session)))) {
          await LibraryTransferService.rememberLegacySource(record, targetItemId, session, isNew)
        } else if (nativeBackup && !importedItem.doi && !attachmentOutcome.failed && mergeSnapshot?.itemBefore?.doi) {
          await LibraryTransferService.rememberLegacyDoi(record, mergeSnapshot.itemBefore, session)
        }
        LibraryTransferService.progressDoneAttachments +=
          record.attachments !== undefined ? record.attachments.length : 0
        LibraryTransferService.reportItemProgress(i + 1)
      } catch (e) {
        hilog.error(DOMAIN, TAG,
          `Import item ${record.sourceId ?? 0} failed: ${(e as Error).message}`)
        // A native restore is atomic. Keep its ownership snapshots intact
        // so session rollback can verify and remove files before their rows.
        if (nativeBackup || session.incompleteFileCleanup) throw e as Error
        if (isNew) {
          result.failed++
          // Claim the original row before removing files. A concurrent edit
          // means ownership has changed; retain it and report incomplete rollback.
          const expected: LiteratureItem = session.createdItems[session.createdItems.length - 1]
          if (!await DBHelper.permanentlyDeleteLiteratureItem(targetItemId, undefined, expected)) {
            throw new Error(ServiceMsg.format('lt_item_import_no_rollback', [String(targetItemId)]))
          }
          session.createdItems.pop()
          session.createdWrites.delete(targetItemId)
          itemKeyToId.delete(identity)
          if (!await StorageService.deleteItemFiles(targetItemId, context)) {
            throw new Error(ServiceMsg.format('lt_item_import_no_rollback', [String(targetItemId)]))
          }
          result.imported--
        } else {
          // A failed merge must abort the session so every earlier merge can be
          // restored together; continuing would report a partially-mutated item.
          throw new Error(ServiceMsg.format('lt_merge_import_failed', [String(targetItemId), (e as Error).message]))
        }
      }
      progress?.(2, i + 1, result.attachments, archive.items.length, record.item.title)
      if ((i + 1) % 20 === 0) await LibraryTransferService.yieldToUi()
    }

    progress?.(3, archive.items.length, result.attachments, archive.items.length)
    hilog.info(DOMAIN, TAG, `[IMPORT-DEBUG] Before sync: imported=${result.imported}, merged=${result.merged}, attachments=${result.attachments}, failed=${result.failed}`)
    LibraryTransferService.reportImportProgress(ServiceMsg.format('lt_progress_syncing'), 99, true)
    const structureSynced: boolean = await LibraryTransferService.publishImportStructure(session, context)
    hilog.info(DOMAIN, TAG, `[IMPORT-DEBUG] syncLibraryStructure result: ${structureSynced}`)
    const externalFinalized: boolean = structureSynced ?
      await LibraryTransferService.finalizeImportedExternalAttachments(importedAttachmentIds, context,
        LibraryTransferService.directoryObserver(session)) : false
    hilog.info(DOMAIN, TAG, `[IMPORT-DEBUG] finalizeImportedExternalAttachments result: ${externalFinalized}`)
    // An additive manual retry may legitimately skip every pre-existing row.
    // Still commit its journal only after storage verification succeeds.
    result.success = (result.imported + result.merged > 0 || (!!session.restoreDigest && result.failed === 0)) &&
      structureSynced && externalFinalized
    if (!structureSynced) result.failed++
    else if (!externalFinalized) result.failed++
    if (!structureSynced || !externalFinalized) {
      hilog.warn(DOMAIN, TAG, `[IMPORT-DEBUG] Import verification FAILED: structureSynced=${structureSynced}, externalFinalized=${externalFinalized}, isExternal=${StorageService.isExternalStorage()}, storageAvailable=${StorageService.isExternalStorageAvailable()}`)
      const rolledBack: boolean = await LibraryTransferService.rollbackImportSession(session, context, result)
      hilog.info(DOMAIN, TAG, `[IMPORT-DEBUG] Rollback result: ${rolledBack}`)
      if (!rolledBack) {
        result.message = ServiceMsg.format('lt_import_undone_no_rollback')
      } else if (!structureSynced && StorageService.isExternalStorage() && !StorageService.isExternalStorageAvailable()) {
        result.message = ServiceMsg.format('lt_import_undone_permission')
      } else if (!structureSynced) {
        result.message = ServiceMsg.format('lt_import_undone_rollback')
      } else {
        result.message = ServiceMsg.format('lt_import_undone_pdf')
      }
      return result
    }
    if (result.success && (session.restoreDigest || session.projectedNotes || session.matchedPrimaries.size > 0 ||
      session.archiveLinks.size > 0 || session.archiveReplays.size > 0)) {
      await LibraryTransferService.verifyMatchedPrimaries(session, context)
      await DBHelper.commitArchiveSubscriptions([], [], [], session.noteRevisions, [], new Map<string, string>(),
        new Map<number, number>(), session.noteUpdates, session.noteBaselines, session.matchedPrimaries,
        session.archiveLinks, session.archiveReplays, undefined, undefined, undefined, session.pdfBaselines,
        !!session.restorePolicy, session.restoreDigest)
    }
    result.message = result.success ?
      ServiceMsg.format('lt_import_done', [String(result.imported), String(result.merged), String(result.attachments)]) :
      (structureSynced ? ServiceMsg.format('lt_import_incomplete_pdf') :
        ServiceMsg.format('lt_import_incomplete_check'))
    if (result.success) {
      result.preservedLegacyPdfs = session.preservedCopies.size
      result.message += await LibraryTransferService.finishRepairs(session.repairedAttachments, true, context)
      if (cloudCatalog) LibraryTransferService.committedCloudRows(result, session)
    }
    return result
    } catch (e) {
      result.success = false
      result.failed++
      hilog.error(DOMAIN, TAG, `Import session failed: ${(e as Error).message}`)
      const rolledBack: boolean = await LibraryTransferService.rollbackImportSession(session, context, result)
      if (rolledBack) {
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
    context: common.UIAbilityContext,
    computeContentSha: boolean = false,
    localBackup: boolean = false,
    decideType?: LegacyTypeDecision,
    decideOwner?: LegacyOwnerDecision,
    progress?: LibraryTransferProgress,
    choices?: OrganizationDecision[],
    restorePolicy: string = '',
    restoreDigest: string = '',
    autoDirtyIds?: Set<number>
  ): Promise<LibraryTransferResult> {
    const state: JsonlImportState = new JsonlImportState()
    state.execution.session.restorePolicy = restorePolicy
    state.execution.session.progress = progress
    progress?.(2, 0, 0)
    if (localBackup) state.execution.decideOwner = decideOwner
    if (localBackup) state.execution.session.decideType = decideType
    try {
      await LibraryTransferService.restoreJournal(state.execution.session, restoreDigest)
      await LibraryTransferService.prepareImport(context)
      const store = DBHelper.store
      if (autoDirtyIds && choices && store && !localBackup && !restoreDigest && !restorePolicy) {
        const scope = PreferencesUtil.cloudTargetPrefix()
        if (scope) state.execution.session.mergeProofs = {
          store: store, scope: scope, dirtyIds: autoDirtyIds,
          previous: LibraryTransferService.catalogProofs.get(store), matched: new Map<number, MergedPrimaryProof>()
        }
      }
      const storedKeys: string[] = []
      const detached: string[] = await DBHelper.queryRemoteDeletes(storedKeys)
      for (let i: number = 0; i < detached.length; i++) {
        const entry: LibraryTombstoneEntry = JSON.parse(detached[i]) as LibraryTombstoneEntry
        const key: string = LibraryTransferService.collectDeletion(state.execution, entry)
        if (!key) continue
        state.execution.detachedKeys.add(key)
        // Move old citation-indexed clocks in the final import transaction.
        if (storedKeys[i] && storedKeys[i] !== key) {
          const remove: LibraryTombstoneEntry = new LibraryTombstoneEntry()
          remove.deletedAt = -entry.deletedAt
          state.execution.remoteDeletes.set(storedKeys[i], JSON.stringify(remove))
        }
      }
      const hasher: AsyncHasher | null = computeContentSha ? Sha256Compat.createHasher() : null
      const itemDigests: string[] = []
      let collectionKeys: Map<number, string> = new Map<number, string>()
      let exportedAt: number = 0
      let explicitRelayDisputes: boolean = false
      let incompleteBackup = false
      const sources = new Map<string, number>()
      let total = 0
      // Identify siblings before the first merge. Keep only the keys, never
      // the archive's PDF data, annotations or full records in memory.
      const links: Map<string, string> = new Map<string, string>()
      await LibraryTransferService.readJsonlRecords(dataPath,
        async (line: string, lineNumber: number): Promise<void> => {
          let record: JsonlArchiveRecord
          try {
            record = JSON.parse(line) as JsonlArchiveRecord
          } catch (e) {
            throw new Error(ServiceMsg.format('lt_line_invalid_json', [String(lineNumber), (e as Error).message]))
          }
          if (record.recordType === 'end' && localBackup) incompleteBackup = (record.missingPdfCount ?? 0) > 0
          if (record.recordType === 'tombstone') {
            if (restorePolicy) return
            for (const entry of record.tombstones) {
              const deleted: string = LibraryTransferService.collectDeletion(state.execution, entry)
              if (deleted) state.execution.incomingDeletes.add(deleted)
            }
          } else if (record.recordType === 'item' && record.item?.item) {
            if (++total > MAX_IMPORT_ITEMS) {
              throw new Error(ServiceMsg.format('lt_package_too_many_records', [String(MAX_IMPORT_ITEMS)]))
            }
            LibraryTransferService.indexRestoreRow(state.execution.session, sources, record.item)
            if (choices && !localBackup) LibraryTransferService.indexCloudSibling(state.execution, record)
            LibraryTransferService.indexArchiveLink(record.item.item, links, state.execution.distinctLinks)
            const work: LiteratureItem = record.item.item
            if (!work.doi?.trim() && record.origin && DBHelper.validItemOrigin(record.origin)) {
              for (const binding of LibraryTransferService.originKeys(record.origin, record.aliases)) {
                state.execution.liveBindings.add(binding)
              }
              const identity: string = LibraryTransferService.importIdentity(work)
              const previous: string = state.execution.liveOrigins.get(identity) ?? ''
              if (previous && previous !== record.origin) state.execution.splitItems.add(identity)
              state.execution.liveOrigins.set(identity, record.origin)
              const key: string = LibraryTransferService.metadataIdentity(work.title ?? '', work.year ?? 0,
                work.author ?? '', work.link ?? '')
              const citation: string = (key || 'sparse:' + LibraryTransferService.archiveLinkGroup(work, true)) +
                LibraryTransferService.citationSignature(work)
              const prior: string | undefined = state.execution.liveOrigins.get(citation)
              if (prior && prior !== record.origin) state.execution.sharedCitations.add(citation)
              state.execution.liveOrigins.set(citation, record.origin)
            }
          }
        })
      sources.clear()
      links.clear()
      if (state.execution.cloudGroups.size) await LibraryTransferService.localDoiSiblings(state.execution.cloudGroups)
      progress?.(2, 0, 0, total)
      await LibraryTransferService.prepareDeletions(state.execution)
      state.execution.liveOrigins.clear()
      state.execution.liveBindings.clear()
      await LibraryTransferService.readJsonlRecords(dataPath,
        async (line: string, lineNumber: number): Promise<void> => {
          let record: JsonlArchiveRecord
          try {
            record = JSON.parse(line) as JsonlArchiveRecord
          } catch (e) {
            throw new Error(ServiceMsg.format('lt_line_invalid_json', [String(lineNumber), (e as Error).message]))
          }
          const legacyClock: boolean = record.recordType === 'item' && !!record.item?.item &&
            LibraryTransferService.recoverLegacyClocks(record, record.item.item, exportedAt)
          if (hasher !== null && record.recordType === 'item' && record.item?.item) {
            if (state.execution.processed === 0) {
              collectionKeys = await LibraryTransferService.digestCollections(state.collections, itemDigests)
            }
            itemDigests.push(await LibraryTransferService.scopedItemDigest(record.item, collectionKeys,
              record.item.item.doi?.trim() || DBHelper.validItemOrigin(record.origin ?? '') ?
                record.restoredRevision : undefined, record.origin))
          } else if (hasher !== null && record.recordType === 'website' && record.website) {
            itemDigests.push(await LibraryTransferService.websiteDigest(record.website))
          } else if (hasher !== null && record.recordType !== 'collection') {
            const encoder: util.TextEncoder = new util.TextEncoder()
            const normalized: string = record.recordType === 'header' ?
              LibraryTransferService.normalizedHeader(line) : line
            await hasher.update(encoder.encodeInto(normalized + '\n'))
          }
          if (record.recordType === 'header') {
            if (state.headerSeen || record.kind !== ARCHIVE_KIND ||
              record.schemaVersion !== ARCHIVE_SCHEMA_VERSION) {
              throw new Error(ServiceMsg.format('lt_jsonl_header_invalid'))
            }
            if (record.feedRevisions !== undefined) {
              if (!Array.isArray(record.feedRevisions)) throw new Error('Invalid feed history')
              if (!restorePolicy) state.execution.feedRevisions = record.feedRevisions
            }
            exportedAt = record.exportedAt > 0 ? record.exportedAt : 0
            state.execution.session.legacyPackage = localBackup && !!restoreDigest && record.pdfVersionFormat === undefined
            state.execution.session.legacyCloud = !!choices && !localBackup && record.organizationVersion === undefined
            if (choices && !localBackup && record.organizationVersion !== undefined) {
              if (record.organizationVersion !== 1) throw new Error('此云端分类版本需要更新 Citeora')
              state.execution.session.organization = new CloudOrganization(await DBHelper.organizationHistory(),
                PreferencesUtil.getCloudConflictStrategy(), (): string => util.generateRandomUUID(true), choices,
                PreferencesUtil.isAppLanguageZh())
              if (record.retiredCollections !== undefined) {
                state.execution.session.organization.receiveDeletions(record.retiredCollections)
                if (hasher) itemDigests.push(await Sha256Compat.hashString(JSON.stringify(record.retiredCollections)))
              }
            }
            explicitRelayDisputes = record.explicitRelayDisputes === true
            state.headerSeen = true
            return
          }
          if (!state.headerSeen) throw new Error(ServiceMsg.format('lt_jsonl_header_missing'))
          // Stage subscription data until the entire archive and external
          // attachments have passed validation. Commit it in one transaction.
          if (record.recordType === 'feed') {
            if (record.feed !== null) state.execution.feeds.push(record.feed)
            return
          }
          if (record.recordType === 'readstate') {
            state.execution.readStates.push(record)
            return
          }
          if (record.recordType === 'website') {
            if (record.website !== null) state.execution.websites.push(record.website)
            return
          }
          if (record.recordType === 'tombstone') {
            // Already indexed with the live records, regardless of line order.
            return
          }
          if (record.recordType === 'collection') {
            if (state.execution.processed > 0 || record.collection === null) {
              throw new Error(ServiceMsg.format('lt_line_invalid_collection', [String(lineNumber)]))
            }
            state.collections.push(record.collection)
            if (state.execution.session.organization) {
              if (!record.placement) throw new Error('Missing cloud collection placement')
              state.execution.session.organization.receive(record.collection.id, record.placement)
              if (hasher) itemDigests.push(await Sha256Compat.hashString(JSON.stringify(record.placement)))
            }
            return
          }
          if (record.recordType === 'item') {
            if (state.endSeen || !record.item || !record.item.item) {
              throw new Error(ServiceMsg.format('lt_line_invalid_item', [String(lineNumber)]))
            }
            if (state.execution.processed === 0) {
              state.execution.collectionMap = await LibraryTransferService.importCollections(
                state.collections, state.execution.session.createdCollectionIds, state.execution.session.organization)
            }
            if (state.execution.processed >= MAX_IMPORT_ITEMS) {
              throw new Error(ServiceMsg.format('lt_package_too_many_records', [String(MAX_IMPORT_ITEMS)]))
            }
            state.referencedAttachmentCount += (record.item.attachments ?? []).length
            if (localBackup) LibraryTransferService.recoverBackupBounds(record.item)
            if (incompleteBackup && LibraryTransferService.unidentifiedReader(record.item)) {
              LibraryTransferService.unlinkedReaders(record.item, true)
            }
            await LibraryTransferService.importOneArchiveItem(
              record.item, archiveRoot, context, state.execution, record.origin ?? '', record.aliases,
              LibraryTransferService.archiveHashes(record), record.artifactScoped === true, record.artifactCollision === true,
              record.artifactPriorPublic, record.artifactFirstRevision, record.artifactFirstInferred === true,
              record.artifactContested === true, record.artifactDisputeConfirmed === true,
              record.restoredCreation, record.restoredRevision, record.artifactInitial, legacyClock, record.restoreBase,
              record.artifactRelayDispute ?? (record.artifactContested === true && !record.artifactInitial ?
                (record.restoredRevision === undefined ? 'reported' : (explicitRelayDisputes ? 'inferred' : 'relayed')) :
                'inferred'))
            state.execution.processed++
            progress?.(2, state.execution.processed, state.execution.result.attachments, total, record.item.item?.title)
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
        if (hasher !== null) await LibraryTransferService.digestCollections(state.collections, itemDigests)
        state.execution.collectionMap = await LibraryTransferService.importCollections(
          state.collections, state.execution.session.createdCollectionIds, state.execution.session.organization)
      }
      if (state.declaredItemCount !== state.execution.processed) {
        throw new Error(ServiceMsg.format('lt_count_mismatch', [String(state.execution.processed), String(state.declaredItemCount)]))
      }
      // Count references, not inserted rows: deduplication can legitimately
      // produce zero new files for an intact backup.
      if (state.declaredAttachmentCount !== state.referencedAttachmentCount) {
        throw new Error(ServiceMsg.format('lt_attachment_count_mismatch',
          [String(state.referencedAttachmentCount), String(state.declaredAttachmentCount)]))
      }
      if (hasher !== null) state.execution.result.contentSha =
        await LibraryTransferService.finishContentHash(hasher, itemDigests)
      progress?.(3, state.execution.processed, state.execution.result.attachments, state.declaredItemCount)
      if (!restorePolicy) await LibraryTransferService.applyTombstones(state.execution)
      const completed = await LibraryTransferService.finalizeImportExecution(state.execution, context)
      const proofs = state.execution.session.mergeProofs
      if (completed.success && proofs && proofs.matched.size && proofs.store === DBHelper.store &&
        LibraryTransferService.catalogProofs.get(proofs.store) === proofs.previous) {
        const confirmed = proofs.previous ?? new Map<string, CloudPdfProof>()
        for (const row of proofs.matched.values()) confirmed.set(row.key, row)
        LibraryTransferService.catalogProofs.set(proofs.store, confirmed)
      }
      if (choices && !localBackup) LibraryTransferService.committedCloudRows(completed, state.execution.session)
      return completed
    } catch (e) {
      const result: LibraryTransferResult = state.execution.result
      result.failed++
      const rolledBack: boolean = await LibraryTransferService.rollbackImportSession(
        state.execution.session, context, result)
      if (rolledBack) {
        result.message = ServiceMsg.format('lt_import_failed_rolled_back', [(e as Error).message])
      } else {
        result.message = ServiceMsg.format('lt_import_failed_partial_rollback', [(e as Error).message])
      }
      return result
    }
  }

  private static metadataIdentity(title: string, year: number, author: string, link: string): string {
    const name: string = LibraryTransferService.normalizeText(title)
    const authors: string = LibraryTransferService.normalizeText(author)
    if (name.length === 0 || (authors.length === 0 && year <= 0)) return ''
    // Keep all creators. The historical cloud key uses only the prefix
    // before the first comma and can identify multiple different articles.
    const parts: string[] = [name, year.toString(), authors, link.trim()]
    return 'full:' + JSON.stringify(parts)
  }

  private static deletionIdentity(entry: LibraryTombstoneEntry): string {
    const doi: string = LibraryTransferService.normalizeDoi(entry.doi ?? '')
    if (doi.length > 0) return LibraryTransferService.originAddress('doi:' + doi, entry.origin ?? '')
    const link: string = (entry.link ?? '').trim()
    if (entry.year !== undefined && entry.author !== undefined) {
      const key: string = LibraryTransferService.metadataIdentity(
        entry.title ?? '', entry.year, entry.author, link)
      if (key.length > 0) return key + (entry.citation ?? '')
    }
    // Legacy first-author keys and shared publication URLs cannot prove
    // which coauthors were deleted. Only a DOI or full metadata can.
    return ''
  }

  // A URL-free deletion refers to the unlinked work only. Extending an
  // exact deletion with another identity's clock made the decision depend
  // on whether a second URL happened to arrive in the same archive.
  private static matchTombstone(item: LiteratureItem,
    entries: Map<string, LibraryTombstoneEntry>, owner: string = ''): LibraryTombstoneEntry | undefined {
    const doi: string = LibraryTransferService.normalizeDoi(item.doi ?? '')
    if (doi.length > 0) return entries.get(LibraryTransferService.originAddress('doi:' + doi, owner))
    const key: string = LibraryTransferService.metadataIdentity(item.title, item.year, item.author, item.link ?? '')
    if (!key) return undefined
    // Older deletion markers carry no issue evidence. Do not silently
    // extend their clock to a sibling with a different citation.
    const marker: LibraryTombstoneEntry | undefined = entries.get(key + LibraryTransferService.citationSignature(item))
    return marker?.originOnly ? undefined : marker
  }

  private static originKeys(origin: string, aliases?: string[]): string[] {
    if (!DBHelper.validItemOrigin(origin)) return []
    const keys: string[] = [origin]
    if (Array.isArray(aliases) && aliases.length <= 64) {
      for (const key of aliases) {
        if (DBHelper.validItemOrigin(key) && !keys.includes(key)) keys.push(key)
      }
    }
    return keys
  }

  private static async originOwner(keys: string[], staged?: Map<string, number>): Promise<number> {
    let owner: number = 0
    for (const key of keys) {
      const id: number = await DBHelper.itemBySyncOrigin(key)
      const pending: number = staged?.get(key) ?? 0
      if (pending < 0 || (id && pending && id !== pending)) return -1
      const candidate: number = id || pending
      if (candidate > 0 && owner && candidate !== owner) return -1
      if (candidate > 0) owner = candidate
    }
    return owner
  }

  private static deletionKey(entry: LibraryTombstoneEntry): string {
    if (!entry.doi?.trim() && entry.title?.trim() && DBHelper.validItemOrigin(entry.origin ?? '')) {
      return 'origin:' + entry.origin
    }
    return LibraryTransferService.deletionIdentity(entry)
  }

  private static collectDeletion(execution: ImportExecutionState, entry: LibraryTombstoneEntry): string {
    if (!Number.isSafeInteger(entry.deletedAt) || entry.deletedAt <= 0) return ''
    const key: string = LibraryTransferService.deletionKey(entry)
    if (!key) return ''
    const prior: LibraryTombstoneEntry | undefined = execution.deletions.get(key)
    const winner: LibraryTombstoneEntry = prior && prior.deletedAt > entry.deletedAt ? prior : entry
    // The newest clock wins, but either snapshot can prove that this
    // deletion belongs only to a particular origin and its aliases.
    if (prior && key.startsWith('origin:')) {
      const other: LibraryTombstoneEntry = winner === entry ? prior : entry
      // The surviving citation can already belong to a different work
      // locally when the receiver saw the edited page range first.
      LibraryTransferService.retainDeletionBases(winner, other)
      const peers: string[] = LibraryTransferService.originKeys(winner.origin ?? '', winner.aliases)
      for (const alias of LibraryTransferService.originKeys(other.origin ?? '', other.aliases)) {
        if (peers.length < 65 && !peers.includes(alias)) peers.push(alias)
      }
      if (peers.length > 1) winner.aliases = peers.slice(1)
    }
    execution.deletions.set(key, winner)
    return key
  }

  // Independent replicas can promote different aliases of the same work
  // to primary UUID. Merge the clocks before indexing their citations so
  // an older page range cannot suppress its current, unrelated occupant.
  private static async mergeDeletionAliases(execution: ImportExecutionState): Promise<void> {
    const indexed: Map<string, LibraryTombstoneEntry> = new Map<string, LibraryTombstoneEntry>()
    for (const entry of Array.from(execution.deletions.values())) {
      if (entry.doi?.trim()) continue
      let winner: LibraryTombstoneEntry = entry
      let bindings: string[] = LibraryTransferService.originKeys(entry.origin ?? '', entry.aliases)
      for (const binding of bindings) {
        const prior: LibraryTombstoneEntry | undefined = indexed.get(binding)
        if (!prior || prior === winner) continue
        const priorKeys: string[] = LibraryTransferService.originKeys(prior.origin ?? '', prior.aliases)
        const merged: string[] = Array.from(new Set<string>(bindings.concat(priorKeys)))
        if (merged.length > 65 || await LibraryTransferService.originOwner(merged) < 0) continue
        const usePrior: boolean = prior.deletedAt > winner.deletedAt ||
          (prior.deletedAt === winner.deletedAt && (prior.origin ?? '') < (winner.origin ?? ''))
        const retired: LibraryTombstoneEntry = usePrior ? winner : prior
        if (usePrior) winner = prior
        bindings = merged
        winner.aliases = merged.filter((key: string): boolean => key !== winner.origin)
        LibraryTransferService.retainDeletionBases(winner, retired)
        const oldKey: string = LibraryTransferService.deletionKey(retired)
        execution.deletions.delete(oldKey)
        if (execution.incomingDeletes.has(oldKey)) execution.incomingDeletes.add(LibraryTransferService.deletionKey(winner))
        if (execution.detachedKeys.has(oldKey)) {
          const removal: LibraryTombstoneEntry = new LibraryTombstoneEntry()
          removal.deletedAt = -retired.deletedAt
          execution.remoteDeletes.set(oldKey, JSON.stringify(removal))
        }
      }
      for (const binding of bindings) indexed.set(binding, winner)
    }
  }

  private static async prepareDeletions(execution: ImportExecutionState): Promise<void> {
    await LibraryTransferService.mergeDeletionAliases(execution)
    const ambiguous: Set<string> = new Set<string>()
    for (const marker of execution.deletions.values()) {
      const citation: string = LibraryTransferService.deletionIdentity(marker)
      const keys: string[] = LibraryTransferService.originKeys(marker.origin ?? '', marker.aliases)
      if (!marker.doi?.trim() && keys.length) {
        LibraryTransferService.indexOriginDeletion(execution, marker)
        const address: string = citation || 'sparse:' + JSON.stringify([
          LibraryTransferService.normalizeText(marker.title ?? ''), String(marker.year ?? 0),
          LibraryTransferService.normalizeText(marker.author ?? ''), (marker.link ?? '').trim()]) + (marker.citation ?? '')
        const sibling: string = execution.liveOrigins.get(address) ?? ''
        // A delayed export with a different UUID is not evidence that a
        // detached deletion and a live sibling coexisted on the sender.
        // An older device can have both the original work (now on a
        // different page) and a new work at its former citation.
        const ownerPresent: boolean = keys.some((key: string): boolean => execution.liveBindings.has(key))
        if (!citation || execution.sharedCitations.has(address) ||
          ((execution.incomingDeletes.has(LibraryTransferService.deletionKey(marker)) || ownerPresent) &&
            sibling && !keys.includes(sibling))) {
          marker.originOnly = true
        }
        if (marker.originOnly) {
          execution.scopedCitations.add(address)
          const owner: number = await LibraryTransferService.originOwner(keys)
          if (owner > 0) execution.reservedOwners.add(owner)
        }
      }
      if (!citation || ambiguous.has(citation)) continue
      if (execution.tombstones.has(citation)) {
        // A shared description cannot choose between distinct deletion clocks.
        ambiguous.add(citation)
        execution.tombstones.delete(citation)
      } else execution.tombstones.set(citation, marker)
    }
  }

  private static indexOriginDeletion(execution: ImportExecutionState, marker: LibraryTombstoneEntry): void {
    if (marker.doi?.trim()) return
    for (const origin of LibraryTransferService.originKeys(marker.origin ?? '', marker.aliases)) {
      const previous: LibraryTombstoneEntry | undefined = execution.originDeletes.get(origin)
      if (!previous || previous.deletedAt < marker.deletedAt) execution.originDeletes.set(origin, marker)
    }
  }

  // Keep the bases that actually carried a delete, even after merging
  // alias clocks. Never use these hints for an unbound citation lookup.
  private static deletionBaseHash(item: LiteratureItem | LibraryTombstoneEntry): string {
    return Sha256Compat.hashSmallStringSync(JSON.stringify([LibraryTransferService.normalizeText(item.title ?? ''),
      String(item.year ?? 0), LibraryTransferService.normalizeText(item.author ?? ''), (item.link ?? '').trim()]))
  }

  private static retainDeletionBases(winner: LibraryTombstoneEntry, other: LibraryTombstoneEntry): void {
    const changed: boolean = !LibraryTransferService.sameOriginBase(winner, other)
    if (changed || other.originOnly || (other.citation ?? '') !== (winner.citation ?? '')) winner.originOnly = true
    if (!changed && !other.priorBases) return
    const hashes: Set<string> = new Set<string>()
    if (changed) hashes.add(LibraryTransferService.deletionBaseHash(other))
    for (const list of [winner.priorBases, other.priorBases]) {
      if (!Array.isArray(list) || list.length > 64) continue
      for (const hash of list) {
        if (typeof hash === 'string' && /^[a-f0-9]{64}$/.test(hash)) hashes.add(hash)
      }
    }
    hashes.delete(LibraryTransferService.deletionBaseHash(winner))
    winner.priorBases = Array.from(hashes).slice(0, 64)
  }

  private static matchesBoundDeletion(item: LiteratureItem, marker: LibraryTombstoneEntry): boolean {
    if (LibraryTransferService.sameOriginBase(item, marker)) return true
    return !!item.title?.trim() && !item.doi?.trim() && !marker.doi?.trim() && marker.originOnly === true &&
      Array.isArray(marker.priorBases) && marker.priorBases.length <= 64 &&
      marker.priorBases.includes(LibraryTransferService.deletionBaseHash(item))
  }

  // Only an origin already bound by a successful archive import can
  // bridge a change of issue fields. Never extend a title-only deletion.
  private static sameOriginBase(item: LiteratureItem | LibraryTombstoneEntry, marker: LibraryTombstoneEntry): boolean {
    if (item.doi?.trim() || marker.doi?.trim()) return false
    return !!item.title?.trim() && LibraryTransferService.normalizeText(item.title) ===
      LibraryTransferService.normalizeText(marker.title ?? '') && (item.year ?? 0) === (marker.year ?? 0) &&
      LibraryTransferService.normalizeText(item.author ?? '') === LibraryTransferService.normalizeText(marker.author ?? '') &&
      (item.link ?? '').trim() === (marker.link ?? '').trim()
  }

  private static async applyTombstones(execution: ImportExecutionState): Promise<void> {
    if (execution.deletions.size === 0) return
    const plan = execution.session.organization
    const localMarker = (item: LiteratureItem): LibraryTombstoneEntry | undefined => {
      const key = 'org.doi.' + item.id
      const owner = plan?.updates.get(key) ?? plan?.prior.get(key) ?? execution.session.archiveReplays.get(key)
      return LibraryTransferService.matchTombstone(item, execution.tombstones, owner)
    }
    // Limit memory to the matches plus a single page. A duplicate key
    // (e.g. a conflict copy) must never select an arbitrary victim.
    const matches: Map<string, number> = new Map<string, number>()
    let beforeDate: number = 0
    let beforeId: number = 0
    while (true) {
      const page: Array<LiteratureItem> =
        await DBHelper.queryLiteratureItemsKeysetPage(beforeDate, beforeId, 200)
      for (let i: number = 0; i < page.length; i++) {
        const entry: LibraryTombstoneEntry | undefined =
          localMarker(page[i])
        if (entry === undefined) continue
        const key: string = LibraryTransferService.deletionKey(entry)
        matches.set(key, matches.has(key) ? 0 : page[i].id)
      }
      if (page.length < 200) break
      const last: LiteratureItem = page[page.length - 1]
      if (last.id <= 0 || last.id === beforeId) return
      beforeDate = last.dateAdded
      beforeId = last.id
    }
    // A deletion also advances the clock of a previously trashed row. A
    // device missing the article entirely must still relay that clock.
    const trash: LiteratureItem[] = await DBHelper.queryTrashedLiteratureItems()
    for (let i: number = 0; i < trash.length; i++) {
      const marker: LibraryTombstoneEntry | undefined =
        localMarker(trash[i])
      if (!marker) continue
      const key: string = LibraryTransferService.deletionKey(marker)
      if (!matches.has(key)) matches.set(key, trash[i].id)
    }
    // A restoration may be the first time this device sees the row.
    // Its binding and retirement of the old clock commit together later.
    const staged: Map<string, number> = new Map<string, number>()
    for (const id of execution.origins.keys()) {
      const bindings: string[] = LibraryTransferService.originKeys(
        execution.origins.get(id) ?? '', execution.aliases.get(id))
      for (const binding of bindings) {
        staged.set(binding, staged.has(binding) && staged.get(binding) !== id ? -1 : id)
      }
    }
    const keys: Array<string> = Array.from(execution.deletions.keys())
    for (let i: number = 0; i < keys.length; i++) {
      const marker: LibraryTombstoneEntry | undefined = execution.deletions.get(keys[i])
      if (!marker) continue
      const origins: string[] = LibraryTransferService.originKeys(marker.origin ?? '', marker.aliases)
      const owner: number = marker.origin && execution.originDeletes.get(marker.origin) === marker ?
        await LibraryTransferService.originOwner(origins, staged) : 0
      if (owner < 0) continue
      const localId: number = owner || (matches.get(keys[i]) ?? 0)
      const byOrigin: boolean = owner > 0 && matches.get(keys[i]) !== owner
      if (!owner && localId > 0 && !marker.doi?.trim() && await DBHelper.hasArticleChat(localId)) {
        // A purged sibling's clock can outlive its binding. A citation
        // match cannot authorize moving an independent chat to trash.
        if (origins.length) {
          marker.originOnly = true
          execution.remoteDeletes.set(keys[i], JSON.stringify(marker))
        }
        continue
      }
      if (!matches.has(keys[i]) && !owner) {
        execution.remoteDeletes.set(keys[i], JSON.stringify(marker))
        continue
      }
      if (localId <= 0) continue
      const row: LiteratureItem | null = await DBHelper.queryLiteratureItemById(localId)
      if (row === null) continue
      if (byOrigin && !LibraryTransferService.matchesBoundDeletion(row, marker)) {
        if (row.doi?.trim() || !row.title?.trim() || marker.doi?.trim() || !marker.title?.trim()) continue
        // Two separate messages can carry the same UUID at different
        // citations. Keep the unmatched clock detached until a second
        // deletion proves the local base. Never trash a live row on that
        // first message alone.
        marker.originOnly = true
        if (!row.deletedAt) {
          execution.remoteDeletes.set(keys[i], JSON.stringify(marker))
          continue
        }
      }
      const entry: LibraryTombstoneEntry | undefined = byOrigin ? marker :
        localMarker(row)
      if (entry === undefined || LibraryTransferService.deletionKey(entry) !== keys[i]) continue
      if (origins.length && !row.doi?.trim() && !execution.origins.has(row.id)) {
        // Relay the sender's previous bindings even when the local citation
        // differs and only the delete clock is applied to this row.
        execution.origins.set(row.id, origins[0])
        if (origins.length > 1) execution.aliases.set(row.id, origins.slice(1))
      }
      if (execution.detachedKeys.has(keys[i])) {
        const remove: LibraryTombstoneEntry = new LibraryTombstoneEntry()
        remove.deletedAt = -entry.deletedAt
        execution.remoteDeletes.set(keys[i], JSON.stringify(remove))
      }
      // Pagination needs a local insertion time even for an undated
      // snapshot. That time is not an edit that can veto a deletion.
      let revision: number = row.dateModified
      if (!row.deletedAt && (origins.length || row.doi) && revision >= entry.deletedAt) {
        const key: string = 'syntheticRevision:' + row.id
        const hint: string = execution.session.archiveReplays.get(key) ?? await DBHelper.archiveHint(key)
        if (row.doi ? hint === LibraryTransferService.doiStamp(row) :
          origins.some((origin: string): boolean => hint === origin + '\n' + revision) ||
          hint === LibraryTransferService.anonymousStamp(row)) revision = 0
      }
      // Replacing a detached marker with a real trash row must preserve
      // every proven base, including the winner if the local base differs.
      const retained: string[] | undefined = origins.length && row.deletedAt > 0 ?
        await DBHelper.retainedDeletionBases(row) : undefined
      if (retained || (byOrigin && entry.originOnly && (row.deletedAt > 0 || revision < entry.deletedAt))) {
        const bases: Set<string> = new Set<string>([LibraryTransferService.deletionBaseHash(entry)])
        if (Array.isArray(entry.priorBases) && entry.priorBases.length <= 64) {
          for (const hash of entry.priorBases) {
            if (typeof hash === 'string' && /^[a-f0-9]{64}$/.test(hash)) bases.add(hash)
          }
        }
        if (retained) for (const hash of retained) bases.add(hash)
        bases.delete(LibraryTransferService.deletionBaseHash(row))
        execution.session.archiveReplays.set('deleteBases:' + row.id,
          [String(Math.max(row.deletedAt, entry.deletedAt))].concat(Array.from(bases).slice(0, 64)).join('\n'))
      }
      // Match the import direction: an active edit wins a millisecond tie.
      if (row.deletedAt >= entry.deletedAt || (row.deletedAt === 0 && revision >= entry.deletedAt)) continue
      const snapshot: MergedItemSnapshot = await LibraryTransferService.captureMergedItemSnapshot(row, execution.session)
      execution.session.mergedSnapshots.push(snapshot)
      const after: LiteratureItem = await DBHelper.trashLiteratureItemPreservingModified(row, entry.deletedAt)
      if (after.deletedAt === row.deletedAt) continue
      snapshot.itemAfter = after
      LibraryTransferService.trackCreatedWrite(execution.session, snapshot)
      execution.result.merged++
    }
  }

  // Only compare fields that travel between devices. IDs, file paths and
  // timestamps differ even for two identical copies of the same article.
  private static parentFields(item: LiteratureItem, title: string = item.title): string {
    const fields = [title, item.author, item.year.toString(), item.publication, item.doi,
      item.keywords, item.summary, item.itemType, item.volume, item.issue, item.pages, item.publisher,
      item.conference, item.link, item.isStarred ? '1' : '0']
    // Preserve pre-upgrade hashes for records without extended metadata.
    if (item.place || item.edition || item.accessDate) fields.push(item.place ?? '', item.edition ?? '', item.accessDate ?? '')
    return JSON.stringify(fields)
  }

  private static nextConflictTime(revision: number): number {
    if (!Number.isSafeInteger(revision + 1)) throw new Error('Invalid conflict revision')
    return revision + 1
  }

  // Pre-marker clients replace zero with the receiving device's clock.
  // Transmit the actual creation time as a stable lower bound instead.
  // Modern readers still recover the missing revision from the marker.
  private static portableRestoreClock(record: JsonlArchiveRecord): void {
    const source: LiteratureItem | undefined = record.item?.item
    if (!source || !record.item || !(source.dateAdded > 0) || source.dateAdded === record.restoredCreation ||
      source.dateModified !== record.restoredRevision || source.dateModified === source.dateAdded) return
    const portable: LiteratureItem = source.clone()
    portable.dateModified = portable.dateAdded
    if (record.artifactFirstRevision && !record.artifactFirstInferred && !record.artifactContested) {
      const original: LiteratureItem = source.clone()
      original.dateModified = 0
      if (LibraryTransferService.artifactRevision(original) === record.artifactFirstRevision) {
        record.artifactFirstRevision = LibraryTransferService.artifactRevision(portable)
      }
    }
    record.item.item = portable
    record.restoredRevision = portable.dateModified
  }

  private static anonymousStamp(item: LiteratureItem): string {
    return 'anonymous:' + LibraryTransferService.artifactRevision(item)
  }

  // An old first-revision receipt covers the description and clocks but
  // neither flag. A favorite or read item can itself be the original copy.
  private static recoverLegacyClocks(record: JsonlArchiveRecord, source: LiteratureItem, exportedAt: number): boolean {
    const first: string = record.artifactFirstRevision ?? ''
    if (record.restoredRevision !== undefined || record.restoredCreation !== undefined) return false
    if (source.dateModified > 0 && !source.doi?.trim() && record.legacyRevision &&
      record.legacyRevision === LibraryTransferService.anonymousStamp(source)) return true
    // Export and edit can occur in the same millisecond. Pre-marker DOI
    // records contain no receipt that can disprove an authored revision.
    if (source.doi?.trim()) return false
    if (!source.title?.trim() ||
      record.artifactFirstInferred || record.artifactContested || record.artifactDisputeConfirmed ||
      record.artifactCollision || !/^[a-f0-9]{64}$/.test(first) ||
      LibraryTransferService.artifactRevision(source) === first) return false
    const candidate: LiteratureItem = LibraryTransferService.normalizeImportedItem(source)
    candidate.dateAdded = 0
    if (LibraryTransferService.artifactRevision(candidate) === first) {
      record.restoredCreation = source.dateAdded
      return false
    }
    candidate.dateModified = 0
    if (LibraryTransferService.artifactRevision(candidate) === first) {
      record.restoredCreation = source.dateAdded
      // Both dates were absent. The old importer assigned them in one
      // operation; a later change of just one clock is a real edit.
      if (source.dateModified > 0 && source.dateModified === source.dateAdded) {
        record.restoredRevision = source.dateModified
      }
      return false
    }
    candidate.dateAdded = source.dateAdded
    if (!(source.dateModified > 0) || LibraryTransferService.artifactRevision(candidate) !== first) return false
    // Preserve the timestamp for comparisons between two pre-marker copies.
    // An edit beyond the writer's wall clock can come from its monotone
    // edit counter, but not from a restore that just copied Date.now().
    // Equal timestamps do not prove a restore. In a deletion conflict
    // keep the newer revision unless the archive proves it was synthetic.
    return !exportedAt || source.dateModified <= exportedAt
  }

  // Keep the receiver's local clocks for pagination and backup compatibility,
  // but do not publish them as evidence of an authored edit or creation.
  private static doiStamp(item: LiteratureItem): string {
    return 'doi:' + LibraryTransferService.normalizeDoi(item.doi) + '\n' + item.dateModified
  }

  private static async scopedItemDigest(record: LibraryArchiveItem, keys: Map<number, string>,
    revision?: number, origin?: string): Promise<string> {
    const digest = await LibraryTransferService.logicalItemDigest(record, keys, revision)
    // Publish newly assigned DOI owners even when the old archive already
    // has exactly the same contents. Bind ownership to this row, not its order.
    return record.item.doi?.trim() && origin && DBHelper.validItemOrigin(origin) ?
      Sha256Compat.hashString('doi-owner:' + origin + ':' + digest) : digest
  }

  private static indexCloudSibling(execution: ImportExecutionState, line: JsonlArchiveRecord): void {
    const record = line.item
    if (!record) return
    const key = LibraryTransferService.importIdentity(record.item)
    const group = execution.cloudGroups.get(key)
    if (!group) {
      const first = new CloudSiblingGroup()
      first.source = record.sourceId
      first.origin = line.origin ?? ''
      first.date = record.item.dateAdded
      first.digest = record.activeDigest ?? ''
      execution.cloudGroups.set(key, first)
      return
    }
    if (!group.duplicates) {
      group.duplicates = new CloudSiblingEvidence()
      group.duplicates.add(group.source, group.origin, group.date, group.digest)
    }
    group.duplicates.add(record.sourceId, line.origin ?? '', record.item.dateAdded, record.activeDigest ?? '')
  }

  // Discover duplicates across page boundaries before publishing even the
  // first member. Index row numbers only, never attachments or full papers.
  private static async localDoiSiblings(groups?: Map<string, CloudSiblingGroup>,
    trash?: LiteratureItem[]): Promise<Set<number>> {
    const first = new Map<string, number>()
    const duplicates = new Set<number>()
    const remember = (key: string, itemId: number): void => {
      const previous = first.get(key)
      if (previous) {
        duplicates.add(previous)
        duplicates.add(itemId)
      } else first.set(key, itemId)
    }
    let date = 0
    let id = 0
    while (true) {
      const page = await DBHelper.queryLiteratureItemsKeysetPage(date, id, 500)
      for (const item of page) {
        if (!item.doi?.trim() && !groups) continue
        const key = LibraryTransferService.importIdentity(item)
        if (groups) {
          const group = groups.get(key)
          if (group && (item.doi?.trim() || group.duplicates)) group.local.push(item.id)
        } else remember(key, item.id)
      }
      if (page.length < 500) break
      const last = page[page.length - 1]
      if (last.id <= 0 || last.id === id) throw new Error('Invalid cloud identity cursor')
      date = last.dateAdded
      id = last.id
    }
    // A newer edit can revive its own trashed owner. Do not accidentally
    // assign it to the surviving DOI sibling or insert a second copy.
    for (const row of trash ?? await DBHelper.queryTrashedLiteratureItems()) {
      if (!row.doi?.trim()) continue
      const key = LibraryTransferService.importIdentity(row)
      if (groups) {
        const group = groups.get(key)
        if (group && (group.duplicates || group.origin || group.local.length)) group.local.push(row.id)
      } else remember(key, row.id)
    }
    return duplicates
  }

  private static async cloudPrimary(id: number, context: common.UIAbilityContext): Promise<string> {
    const files = await DBHelper.queryAttachmentsByItemId(id)
    const primary = files.find((file: Attachment): boolean => file.isPrimary)
    if (primary) return LibraryTransferService.readerDigest(primary, context)
    // No bytes installed yet. This receipt was bound to the metadata owner
    // in the same transaction as its pending versioned reading state.
    return DBHelper.archiveHint('org.doiPdf.' + id)
  }

  // Two devices upgrading the same pre-UUID snapshot must assign the same
  // owner before either one has published. A row number by itself is never
  // evidence across databases. Include both the creation data and the PDF
  // revision, or the exact replay receipt for otherwise indistinct siblings.
  private static async initialDoiOwner(item: LiteratureItem, digest: string, receipt: string = ''): Promise<string> {
    if (!receipt && !digest && !(item.dateAdded > 0)) return util.generateRandomUUID(true)
    const evidence = JSON.stringify(['citeora-doi-owner-v1', LibraryTransferService.importIdentity(item),
      String(item.dateAdded ?? 0), digest, LibraryTransferService.normalizeText(item.title ?? ''),
      LibraryTransferService.normalizeText(item.author ?? ''), String(item.year ?? 0),
      LibraryTransferService.citationSignature(item), receipt])
    const hash = await Sha256Compat.hashString(evidence)
    return hash.substring(0, 8) + '-' + hash.substring(8, 12) + '-8' + hash.substring(13, 16) +
      '-a' + hash.substring(17, 20) + '-' + hash.substring(20, 32)
  }

  private static async exportDoiOwner(item: LiteratureItem, organization: CloudOrganization, duplicate: boolean,
    reserved: Set<string>, digest: string): Promise<string> {
    const key = 'org.doi.' + item.id
    const previous = organization.prior.get(key)
    if (previous || !duplicate) return previous ?? ''
    let owner = await LibraryTransferService.initialDoiOwner(item, digest)
    if (reserved.has(owner)) owner = util.generateRandomUUID(true)
    reserved.add(owner)
    organization.updates.set(key, owner)
    return owner
  }

  private static async matchCloudSibling(execution: ImportExecutionState, record: LibraryArchiveItem,
    origin: string, context: common.UIAbilityContext): Promise<CloudSiblingMatch | undefined> {
    const item = record.item
    const identity = LibraryTransferService.importIdentity(item)
    const group = execution.cloudGroups.get(identity)
    if (!group) return undefined
    const doi = identity.startsWith('doi:')
    const plan = execution.session.organization
    if (doi) {
      if (!group.duplicates && group.local.length < 2 && !origin &&
        !plan?.prior.has('org.doi.' + group.local[0])) return undefined
    } else if (!group.duplicates?.anonymous) return undefined
    const match = new CloudSiblingMatch()
    if (origin && !DBHelper.validItemOrigin(origin)) throw new Error('Invalid cloud record owner')
    match.origin = origin
    const digest = record.activeDigest ?? ''
    const created = item.dateAdded ?? 0
    if (!origin) {
      // The source number is meaningful only with corroborating details
      // from this exact legacy record. It is never a local foreign key.
      if (!Number.isSafeInteger(record.sourceId) || record.sourceId <= 0) {
        throw new Error('Missing source number for duplicate cloud record')
      }
      match.receipt = 'org.legacyOwner.' + await Sha256Compat.hashString(JSON.stringify(
        [identity, String(record.sourceId), String(created), digest, LibraryTransferService.normalizeText(item.title ?? '')]))
      match.origin = await DBHelper.archiveHint(match.receipt)
    }
    const hashes: number[] = []
    const dates: number[] = []
    const owners = new Map<number, string>()
    for (const id of group.local) {
      const bound = doi ? await DBHelper.archiveHint('org.doi.' + id) : await DBHelper.itemSyncOrigin(id)
      owners.set(id, bound)
      if (bound && match.origin === bound) {
        if (match.id || execution.cloudClaims.has(id)) throw new Error('Ambiguous cloud record owner')
        match.id = id
      }
    }
    if (match.id) return match
    for (const id of group.local) {
      const bound = owners.get(id)
      if (bound && (match.origin || group.duplicates?.origins.has(bound))) continue
      const candidate = await DBHelper.queryLiteratureItemById(id)
      if (!candidate || (!doi && candidate.deletedAt) || LibraryTransferService.importIdentity(candidate) !== identity) continue
      let local = execution.cloudDigests.get(id)
      if (digest && local === undefined) {
        local = await LibraryTransferService.cloudPrimary(id, context)
        execution.cloudDigests.set(id, local)
      }
      if (digest && local && digest !== local) continue
      if (digest && digest === local && !group.duplicates?.sharedDigests.has(digest)) hashes.push(id)
      if (created > 0 && created === candidate.dateAdded && !group.duplicates?.sharedDates.has(created) &&
        LibraryTransferService.normalizeText(item.title ?? '') === LibraryTransferService.normalizeText(candidate.title) &&
        LibraryTransferService.normalizeText(item.author ?? '') === LibraryTransferService.normalizeText(candidate.author) &&
        item.year === candidate.year && LibraryTransferService.citationSignature(item) ===
          LibraryTransferService.citationSignature(candidate)) dates.push(id)
    }
    const byDate = dates.length === 1 ? dates[0] : 0
    if (hashes.length === 1) match.id = hashes[0]
    else if (byDate && (!hashes.length || hashes.includes(byDate))) match.id = byDate
    if (execution.cloudClaims.has(match.id)) match.id = 0
    if (!match.origin) match.origin = owners.get(match.id) ?? ''
    if (!match.origin && doi) {
      const distinct = (created > 0 && !group.duplicates?.sharedDates.has(created)) ||
        (!!digest && !group.duplicates?.sharedDigests.has(digest))
      match.origin = await LibraryTransferService.initialDoiOwner(item, digest, distinct ? '' : match.receipt)
      // Never reuse a reserved address after a failed proof, even when a
      // local PDF has changed since that owner was first assigned.
      if (Array.from(owners.values()).includes(match.origin) || group.duplicates?.origins.has(match.origin)) {
        match.origin = util.generateRandomUUID(true)
      }
    }
    if (!match.origin) match.origin = util.generateRandomUUID(true)
    return match
  }

  private static bindCloudSibling(execution: ImportExecutionState, match: CloudSiblingMatch,
    record: LibraryArchiveItem, id: number): void {
    const plan = execution.session.organization
    const updates = plan ? plan.updates : execution.session.archiveReplays
    const remember = (key: string, value: string): void => {
      if (value && plan?.prior.get(key) !== value) updates.set(key, value)
    }
    if (record.item.doi?.trim()) {
      remember('org.doi.' + id, match.origin)
      if (record.activeDigest) remember('org.doiPdf.' + id, record.activeDigest)
    } else {
      execution.origins.set(id, match.origin)
      execution.session.archiveReplays.set('artifactScope:' + id, '1')
    }
    if (match.receipt) remember(match.receipt, match.origin)
  }

  private static async exportDoiClock(record: JsonlArchiveRecord, item: LiteratureItem,
    organization?: CloudOrganization, duplicate: boolean = false, reserved: Set<string> = new Set<string>()): Promise<void> {
    const owner = organization ? await LibraryTransferService.exportDoiOwner(item, organization, duplicate, reserved,
      record.item?.activeDigest ?? '') : await DBHelper.archiveHint('org.doi.' + item.id)
    if (owner) {
      if (!DBHelper.validItemOrigin(owner)) throw new Error('Invalid DOI archive owner')
      record.origin = owner
    }
    await LibraryTransferService.exportRestoreBase(record, item)
    const hint: string = await DBHelper.archiveHint('syntheticRevision:' + item.id)
    const stamp: string = LibraryTransferService.doiStamp(item)
    // Forward uncertainty until this particular revision is actually edited.
    if (hint === 'legacy:' + stamp) return
    record.restoredRevision = item.dateModified > 0 && hint === stamp ? item.dateModified : 0
  }

  private static async exportRestoreClocks(record: JsonlArchiveRecord, item: LiteratureItem, origin: string): Promise<void> {
    await LibraryTransferService.exportRestoreBase(record, item)
    // Zero explicitly distinguishes an authored edit from an old exporter
    // that did not have these fields (e.g. a star-only change).
    const hint: string = await DBHelper.archiveHint('syntheticRevision:' + item.id)
    const stamp: string = origin + '\n' + item.dateModified
    if (hint === 'legacy:' + stamp || hint === 'legacy:' + LibraryTransferService.anonymousStamp(item)) {
      record.legacyRevision = LibraryTransferService.anonymousStamp(item)
      return
    }
    record.restoredRevision = item.dateModified > 0 &&
      (hint === stamp || hint === LibraryTransferService.anonymousStamp(item)) ? item.dateModified : 0
    if (item.dateAdded > 0 && await DBHelper.archiveHint('undatedOrigin:' + item.id) === origin) {
      record.restoredCreation = item.dateAdded
    }
  }

  private static async exportRestoreBase(record: JsonlArchiveRecord, item: LiteratureItem): Promise<void> {
    const base: string = await DBHelper.archiveHint('restoreBase:' + item.id)
    if (/^[a-f0-9]{64}$/.test(base)) record.restoreBase = base
  }

  private static async importOneArchiveItem(
    record: LibraryArchiveItem,
    archiveRoot: string,
    context: common.UIAbilityContext,
    execution: ImportExecutionState,
    origin: string,
    aliases?: string[],
    artifactHashes?: string[],
    artifactScoped: boolean = false,
    artifactCollision: boolean = false,
    artifactPriorPublic?: string[],
    artifactFirstRevision?: string,
    artifactFirstInferred: boolean = false,
    artifactContested: boolean = false,
    artifactDisputeConfirmed: boolean = false,
    restoredCreation?: number,
    restoredRevision?: number,
    artifactInitial?: string,
    legacyClock: boolean = false,
    restoreBase?: string,
    relayDispute: string = ''
  ): Promise<void> {
    if (!record.item) {
      execution.result.failed++
      return
    }
    const importedItem: LiteratureItem = LibraryTransferService.normalizeImportedItem(record.item)
    const identity: string = LibraryTransferService.importIdentity(importedItem)
    // A definite deletion also avoids ambiguous database lookups when
    // multiple linked items share the title of a deleted unlinked item.
    const legacyDoi = !origin && !!importedItem.doi
    const resolved = legacyDoi ? await LibraryTransferService.matchCloudSibling(execution, record, origin, context) : undefined
    let exact: LibraryTombstoneEntry | undefined =
      LibraryTransferService.matchTombstone(importedItem, execution.tombstones, resolved?.origin || origin)
    const keys: string[] = LibraryTransferService.originKeys(origin, aliases)
    const datedByReceiver: boolean = keys.length > 0 && !importedItem.doi && !!importedItem.title.trim()
    const undated: boolean = !importedItem.dateAdded ||
      (datedByReceiver && restoredCreation === importedItem.dateAdded)
    if ((datedByReceiver || importedItem.doi || (!origin && artifactFirstRevision)) &&
      restoredRevision === importedItem.dateModified) importedItem.dateModified = 0
    const syntheticClock: boolean = !(importedItem.dateModified > 0)
    // The old first receipt excludes favorite and reading state. Preserve
    // a separate parent snapshot (no reading progress, IDs or clocks) so a
    // later edit can be distinguished from an old device's restored copy.
    const base: string = syntheticClock ? await Sha256Compat.hashString(
      LibraryTransferService.parentFields(importedItem)) :
      (typeof restoreBase === 'string' && /^[a-f0-9]{64}$/.test(restoreBase) ? restoreBase : '')
    for (const key of keys) {
      const related: LibraryTombstoneEntry | undefined = execution.originDeletes.get(key)
      if (related && (!exact || related.deletedAt > exact.deletedAt) &&
        LibraryTransferService.matchesBoundDeletion(importedItem, related)) exact = related
    }
    // A legacy receipt omits both flags. It cannot disprove a newer
    // star/read edit. Only a proven restore above has a zero revision.
    const deletionRevision: number = importedItem.dateModified
    const oldDoi: boolean = !!importedItem.doi && restoredRevision === undefined &&
      record.sourceId === record.item.id && record.sourceId > 0 && !syntheticClock
    if (exact && exact.deletedAt > deletionRevision &&
      LibraryTransferService.readerRevision(record) < exact.deletedAt) {
      // Older clients may already have resurrected an alias of this work.
      // Reconnect only with explicit shared lineage, never by title alone.
      if (exact.origin && keys.length && keys.some((key: string): boolean => execution.originDeletes.get(key) === exact)) {
        const peers: string[] = LibraryTransferService.originKeys(exact.origin, exact.aliases)
        for (const key of keys) {
          if (peers.length < 65 && !peers.includes(key)) peers.push(key)
        }
        if (peers.length > 1 && await LibraryTransferService.originOwner(peers) > 0) exact.aliases = peers.slice(1)
      }
      return
    }
    const sibling = legacyDoi ? resolved : await LibraryTransferService.matchCloudSibling(execution, record, origin, context)
    const split: boolean = keys.length > 0 && execution.splitItems.has(identity)
    // Sharing a citation is not enough to share a cache entry. Run the
    // ordinary database checks for each distinct anonymous revision.
    const cacheKey: string = split ? 'origin:' + origin : (origin || importedItem.doi ?
      identity : LibraryTransferService.legacyRecordKey(record))
    const legacy: boolean = !origin && !importedItem.doi
    const separate = (!origin || !!importedItem.doi) && execution.session.restoreSiblings.has(identity)
    if (legacy || separate || LibraryTransferService.legacyReader(record)) {
      await LibraryTransferService.prepareLegacyDigests(record, execution.session, archiveRoot)
    }
    const pendingLegacy: Set<number> | undefined = legacy ? execution.session.legacyOwners.get(cacheKey) : undefined
    let targetItemId: number = sibling ? sibling.id : separate ?
      await LibraryTransferService.restoreOwner(execution.session, record, importedItem, execution.processed, context) :
      (legacy ? 0 : (execution.itemKeyToId.get(cacheKey) ?? 0))
    // A previous import can prove this is an edit even when the new
    // page range would otherwise select a different local sibling.
    if (!sibling && keys.length && !importedItem.doi) {
      const id: number = await LibraryTransferService.originOwner(keys)
      if (id < 0) keys.length = 0
      const owner: LiteratureItem | null = id > 0 ? await DBHelper.queryLiteratureItemById(id) : null
      // A full backup can precede or follow a title correction. Only a
      // directly registered UUID with an otherwise identical citation
      // may follow that correction. Anonymous ZIPs use a separate check.
      if (owner && !owner.doi?.trim() && owner.title?.trim() && importedItem.title?.trim() &&
        (LibraryTransferService.archiveLinkGroup(owner, true) === LibraryTransferService.archiveLinkGroup(importedItem, true) ||
          (owner.itemType === importedItem.itemType &&
            owner.year === importedItem.year && owner.link.trim() === importedItem.link.trim() &&
            LibraryTransferService.normalizeText(owner.author) === LibraryTransferService.normalizeText(importedItem.author) &&
            LibraryTransferService.citationSignature(owner) === LibraryTransferService.citationSignature(importedItem) &&
            await DBHelper.itemSyncOrigin(owner.id) === origin &&
            // Independent receivers assign different local creation times
            // to the same undated archive. Never use a timestamp as a UUID.
            (undated || importedItem.dateAdded === owner.dateAdded ||
              await DBHelper.archiveHint('undatedOrigin:' + owner.id) === origin)))) {
        targetItemId = owner.id
      }
    }
    if (!sibling && targetItemId <= 0 && split && keys.length) {
      // Reuse an independent, empty copy at most once. Never move a
      // sibling's notes, files or existing bindings to another origin.
      for (const peer of await DBHelper.citationPeers(importedItem)) {
        if (peer.deletedAt || peer.filePath || peer.hasPrimaryAttachment || execution.origins.has(peer.id) ||
          execution.reservedOwners.has(peer.id) || LibraryTransferService.importIdentity(peer) !== identity ||
          peer.summary !== importedItem.summary || peer.itemType !== importedItem.itemType ||
          peer.keywords !== importedItem.keywords || peer.readStatus !== importedItem.readStatus ||
          !!peer.isStarred !== !!importedItem.isStarred || await DBHelper.hasLocalItemHistory(peer.id)) continue
        if ((await DBHelper.queryAttachmentsByItemId(peer.id)).length || (await DBHelper.queryNotesByArticleId(peer.id)).length ||
          (await DBHelper.queryCollectionIdsByArticleId(peer.id)).length || (await DBHelper.queryTagsByArticleId(peer.id)).length ||
          await DBHelper.queryPdfAnnotationSnapshot(peer.id) || await DBHelper.queryPdfReadingState(peer.id)) continue
        targetItemId = peer.id
        execution.itemKeyToId.set(cacheKey, peer.id)
        break
      }
    }
    let protectedChat: boolean = false
    if (!sibling && targetItemId <= 0 && !split && !separate) {
      targetItemId = await DBHelper.findLiteratureItemIdByIdentity(importedItem, true, false,
        execution.distinctLinks.has(LibraryTransferService.archiveLinkGroup(importedItem)),
        execution.distinctLinks.has(LibraryTransferService.archiveLinkGroup(importedItem, true)),
        execution.distinctLinks, (row: LiteratureItem): Promise<void> =>
          LibraryTransferService.separateArchiveLink(execution.session, row),
        origin ? undefined : (): void => { protectedChat = true },
        LibraryTransferService.legacyMatcher(record, execution.session, context),
        origin ? '' : (importedItem.doi ? LibraryTransferService.legacySourceKey(record.item) : cacheKey),
        origin || importedItem.doi ? undefined : LibraryTransferService.legacyOwner(record, execution.session, context),
        pendingLegacy)
      if (targetItemId <= 0 && !origin && !importedItem.doi && (protectedChat || execution.session.uncertainParent > 0) &&
        !execution.reservedOwners.has(execution.session.uncertainParent)) {
        targetItemId = await LibraryTransferService.resolveLegacyType(execution.session, importedItem, record)
      }
      // An explicit binding was tried above. Do not attach a new
      // remote origin to an independent local conversation by title.
      if (targetItemId > 0 && !importedItem.doi && (execution.reservedOwners.has(targetItemId) ||
        await DBHelper.hasArticleChat(targetItemId))) {
        targetItemId = 0
      }
      if (!legacy && targetItemId > 0) execution.itemKeyToId.set(cacheKey, targetItemId)
    }
    const resumed = await LibraryTransferService.resumeRow(execution.session, execution.processed, importedItem, targetItemId)
    if (resumed) targetItemId = resumed
    if (separate && targetItemId > 0) {
      LibraryTransferService.assignRestoreOwner(execution.session, execution.processed, targetItemId)
    }
    const isNew: boolean = targetItemId <= 0
    if (!isNew && execution.session.restorePolicy === 'add' && !resumed) return
    let mergeSnapshot: MergedItemSnapshot | null = null
    if (isNew) {
      targetItemId = await LibraryTransferService.insertForImport(importedItem, execution.session, execution.processed)
      if (targetItemId <= 0) throw new Error(ServiceMsg.format('lt_cannot_create_item'))
      if (separate) LibraryTransferService.assignRestoreOwner(execution.session, execution.processed, targetItemId)
      if (!legacy) execution.itemKeyToId.set(cacheKey, targetItemId)
      execution.result.imported++
      if (execution.session.organization || execution.session.legacyCloud) {
        execution.session.cloudInserts.set(targetItemId, LibraryTransferService.cloudPdfReference(record))
      }
      await LibraryTransferService.selectReader(record, targetItemId, execution.session, context)
      await LibraryTransferService.importAnnotations(record, targetItemId, null, execution.session)
    } else if (execution.session.restorePolicy) {
      const existing = await DBHelper.queryLiteratureItemById(targetItemId)
      if (!existing) throw new Error(ServiceMsg.format('lt_existing_item_missing', [String(targetItemId)]))
      if (existing.deletedAt > 0) return
      mergeSnapshot = await LibraryTransferService.captureMergedItemSnapshot(existing, execution.session)
      execution.session.mergedSnapshots.push(mergeSnapshot)
      const fields: string[] = []
      const values: Array<string | number> = []
      LibraryTransferService.collectMergeFields(existing, importedItem, fields, values, true)
      if (fields.length > 0) {
        mergeSnapshot.itemAfter = await DBHelper.mergeEmptyFields(existing, fields, values, mergeSnapshot.createdEvents)
      }
      await LibraryTransferService.selectReader(record, targetItemId, execution.session, context)
      await LibraryTransferService.importAnnotations(record, targetItemId, mergeSnapshot, execution.session)
      LibraryTransferService.trackCreatedWrite(execution.session, mergeSnapshot)
      execution.session.mergedItemIds.add(targetItemId)
      execution.result.merged++
    } else {
      const existing: LiteratureItem | null = await DBHelper.queryLiteratureItemById(targetItemId)
      if (existing === null) throw new Error(ServiceMsg.format('lt_existing_item_missing', [String(targetItemId)]))
      // Missing keys in older archives are not an instruction to regenerate
      // or unlock the receiver's citations, even under "cloud wins".
      if (!importedItem.bibKey) {
        importedItem.bibKey = existing.bibKey
        importedItem.bibKeyLocked = existing.bibKeyLocked
      }
      // A deletion imported from a different replica can be newer than the
      // retained parent clock. Check both clocks before importing any children.
      const revive: boolean = existing.deletedAt > 0 && (deletionRevision >= existing.deletedAt ||
        LibraryTransferService.readerRevision(record) >= existing.deletedAt)
      if (existing.deletedAt > 0 && !revive) return
      if (revive) {
        const boundary: number = await DBHelper.pendingRestoreBoundary(targetItemId)
        if (boundary > 0) execution.revivedEvents.set(targetItemId, boundary)
      }
      const afterId: number = execution.revivedEvents.get(targetItemId) ?? 0
      mergeSnapshot = await LibraryTransferService.captureMergedItemSnapshot(existing, execution.session)
      if (keys.length && !existing.author?.trim() && !existing.year && !existing.doi?.trim() &&
        identity !== LibraryTransferService.importIdentity(existing)) {
        const slot: string = 'sparseAddress:' + targetItemId
        const pending: string | undefined = execution.session.archiveReplays.get(slot)
        const prior: string[] = pending ? pending.split('\n') : await DBHelper.priorSparseAddresses(targetItemId)
        const address: string = LibraryTransferService.publicItemIdentity(existing)
        // Preserve the first address and the most recent lookup hints.
        // Each candidate still requires an independent ownership check.
        const digest: string = 'sha256:' + await Sha256Compat.hashString(address)
        const history: string[] = prior.filter((key: string): boolean => key !== address && key !== digest)
        if (prior[0] === address || prior[0] === digest) history.unshift(address)
        else history.push(address)
        execution.session.archiveReplays.set(slot, LibraryTransferService.sparseHistory(history))
      }
      LibraryTransferService.rememberArchiveLink(execution.session, existing, importedItem)
      // An older exporter can omit identifiers and bibliographic fields.
      // A URL match alone does not establish that the user deleted them.
      const weakLink: boolean = !importedItem.doi
      const historicalLink: boolean = weakLink && !!existing.doi && !!importedItem.link.trim() &&
        existing.link.trim() !== importedItem.link.trim()
      if (weakLink) {
        LibraryTransferService.retainBibliography(existing, importedItem, record.item)
        // A missing address or a replay of a retired URL cannot move the
        // confirmed parent back, even under the cloud-wins strategy.
        if (existing.link.trim()) importedItem.link = existing.link
      }
      execution.session.mergedSnapshots.push(mergeSnapshot)
      const unpushedLocalEdits: boolean = !revive && !execution.session.createdWrites.has(targetItemId) &&
        await DBHelper.hasPendingCloudSyncEventForItem(targetItemId, '', true, afterId)
      const strategy: string = PreferencesUtil.getCloudConflictStrategy()
      // The receiver's insertion clock cannot outrank an authored rename.
      // For a genuine tie, compare titles by code unit so receivers converge
      // without changing the revision on every round trip.
      const directRevision: boolean = keys.length > 0 && weakLink && !existing.doi && !unpushedLocalEdits &&
        (existing.deletedAt === 0 || revive) && !syntheticClock &&
        (legacyClock || !!base || importedItem.dateModified <= existing.dateModified) &&
        await DBHelper.itemSyncOrigin(targetItemId) === origin
      const directDoi: boolean = !weakLink && !!existing.doi && identity === LibraryTransferService.importIdentity(existing)
      const stamp: string = directDoi ? LibraryTransferService.doiStamp(existing) : origin + '\n' + existing.dateModified
      const clockKey: string = 'syntheticRevision:' + targetItemId
      const prior: string = directRevision || ((directDoi || !existing.doi) && !syntheticClock && !unpushedLocalEdits &&
        (oldDoi || importedItem.dateModified <= existing.dateModified)) ?
        (execution.session.archiveReplays.get(clockKey) ?? await DBHelper.archiveHint(clockKey)) : ''
      // The receiver's pagination time also survives a DOI promotion or
      // adoption of a UUID by a formerly anonymous item.
      const restoredParent: boolean = !!prior && !existing.doi &&
        (prior === LibraryTransferService.anonymousStamp(existing) ||
          ((!weakLink || (restoredRevision === 0 && LibraryTransferService.onlyClearsDescription(existing, importedItem))) &&
            prior === await DBHelper.itemSyncOrigin(targetItemId) + '\n' + existing.dateModified))
      const priorLegacy: boolean = (!directDoi && prior === 'legacy:' + stamp) ||
        (!!prior && !existing.doi && prior === 'legacy:' + LibraryTransferService.anonymousStamp(existing)) ||
        (!!prior && (!weakLink || !!base) && !existing.doi &&
        prior === 'legacy:' + await DBHelper.itemSyncOrigin(targetItemId) + '\n' + existing.dateModified)
      const readingEdit: boolean = (directRevision || (directDoi && !unpushedLocalEdits)) &&
        importedItem.readStatus > existing.readStatus
      // Reading progress is monotone, but does not date a favorite edit.
      // A blank description alone also cannot prove an intentional clear.
      // Override chronological order only for a matching pre-edit snapshot.
      const compareBase: boolean = (directDoi || directRevision || (weakLink && !existing.doi && legacyClock)) &&
        !syntheticClock && !unpushedLocalEdits &&
        (oldDoi || legacyClock || prior === 'legacy:' + stamp)
      const baseKey: string = 'restoreBase:' + targetItemId
      const localBase: string = compareBase && (oldDoi || legacyClock) ?
        (execution.session.archiveReplays.get(baseKey) ?? await DBHelper.archiveHint(baseKey)) : ''
      const incomingChange: boolean = compareBase && !!base && prior === 'legacy:' + stamp &&
        base === await Sha256Compat.hashString(LibraryTransferService.parentFields(existing)) &&
        LibraryTransferService.parentFields(existing) !== LibraryTransferService.parentFields(importedItem)
      const localChange: boolean = !!localBase &&
        localBase === await Sha256Compat.hashString(LibraryTransferService.parentFields(importedItem)) &&
        LibraryTransferService.parentFields(existing) !== LibraryTransferService.parentFields(importedItem)
      const preferRevision: boolean = prior === stamp || restoredParent || (priorLegacy && !legacyClock) ||
        incomingChange
      const keepRevision: boolean = !revive && !preferRevision && (
        (legacyClock && !priorLegacy && (directRevision || !!existing.doi || !origin)) ||
        localChange)
      const preferTitle: boolean = directRevision && strategy !== 'local' &&
        importedItem.dateModified === existing.dateModified && importedItem.title < existing.title &&
        LibraryTransferService.parentFields(importedItem, existing.title) === LibraryTransferService.parentFields(existing)
      // The key is mutable metadata. Keep it out of identity and legacy
      // restoration fingerprints. For equal revisions of the same parent,
      // prefer a pinned key, then compare by code unit for convergence.
      const keyChanged: boolean = !!importedItem.bibKey && (existing.bibKey !== importedItem.bibKey ||
        existing.bibKeyLocked !== importedItem.bibKeyLocked)
      const preferKey: boolean = keyChanged && !historicalLink && !unpushedLocalEdits &&
        (directDoi || directRevision) && strategy !== 'local' &&
        importedItem.dateModified === existing.dateModified && existing.dateModified > 0 &&
        LibraryTransferService.parentFields(importedItem) === LibraryTransferService.parentFields(existing) &&
        (!existing.bibKey || (existing.bibKeyLocked !== importedItem.bibKeyLocked ?
          importedItem.bibKeyLocked : importedItem.bibKey < existing.bibKey))
      const newerParent: boolean = !keepRevision &&
        (revive || preferRevision || preferTitle || preferKey || importedItem.dateModified > existing.dateModified) &&
        importedItem.dateModified >= existing.deletedAt
      const tie: boolean = !keepRevision && !incomingChange && !historicalLink &&
        existing.deletedAt === 0 && existing.dateModified > 0 &&
        importedItem.dateModified === existing.dateModified &&
        (unpushedLocalEdits || (!weakLink && importedItem.doi.length > 0)) &&
        ((unpushedLocalEdits && keyChanged) ||
          LibraryTransferService.parentFields(importedItem) !== LibraryTransferService.parentFields(existing))
      // Decide which version keeps the original ID before changing its title
      // or other fields. The conflict copy must contain a single side's data.
      // The old pending events belong to the pre-deletion revision and
      // cannot compete against an edit that has already won resurrection.
      await LibraryTransferService.selectReader(record, targetItemId, execution.session, context)
      const keepLocal: boolean = await LibraryTransferService.importAnnotations(record, targetItemId,
        mergeSnapshot, execution.session, ((newerParent && unpushedLocalEdits) || tie) && strategy === 'ask',
        revive ? 'cloud' : strategy, afterId)
      if (strategy === 'local' && (newerParent || tie) && (unpushedLocalEdits || keepLocal || tie) && !revive) {
        // The chosen parent must survive a round trip after pending events
        // are acknowledged. Do not mint another revision on replay.
        if (mergeSnapshot.itemAfter === null && existing.deletedAt === 0) {
          const winner: LiteratureItem = existing.clone()
          winner.dateModified = LibraryTransferService.nextConflictTime(importedItem.dateModified)
          mergeSnapshot.itemAfter = await DBHelper.updateLiteratureItemPreservingModified(existing, winner)
        }
        // The parent decision must not suppress independent notes,
        // collection links, reading progress or attachment validation.
        hilog.info(DOMAIN, TAG, `conflict (local wins): kept local item=${targetItemId}`)
      } else if (revive && !newerParent) {
        // An edit made after the deletion revives the record, but not an
        // older remote title. Preserve the local parent and its own clock.
        const active: LiteratureItem = existing.clone()
        active.deletedAt = 0
        mergeSnapshot.itemAfter = await DBHelper.updateLiteratureItemPreservingModified(existing, active)
      } else if (keepLocal) {
        hilog.info(DOMAIN, TAG, `annotation conflict: kept local item=${targetItemId}`)
      } else if (newerParent || tie) {
        if (tie) importedItem.dateModified = LibraryTransferService.nextConflictTime(existing.dateModified)
        // Last-writer-wins: the archived copy carries newer edits, so its full
        // field set replaces the local one (ID and relations stay untouched).
        // Reading progress is deliberately one-way (Unread→Reading→Read): a
        // cloud copy that predates a local "mark as read" must never drag the
        // item back to unread after a sync.
        if ((importedItem.readStatus ?? 0) < (existing.readStatus ?? 0)) {
          importedItem.readStatus = existing.readStatus
        }
        mergeSnapshot.itemAfter = await DBHelper.updateLiteratureItemPreservingModified(existing, importedItem)
        if (legacyClock || preferRevision) {
          execution.session.archiveReplays.set('syntheticRevision:' + targetItemId,
            legacyClock ? 'legacy:' + origin + '\n' + importedItem.dateModified : '')
        }
      } else if (!historicalLink && unpushedLocalEdits && strategy === 'cloud' &&
        importedItem.dateModified !== existing.dateModified) {
        // "Cloud wins": the archived copy replaces the local one even when the
        // local revision claims to be newer (no conflict copy is kept).
        // Reading progress stays one-way here as well.
        if ((importedItem.readStatus ?? 0) < (existing.readStatus ?? 0)) {
          importedItem.readStatus = existing.readStatus
        }
        mergeSnapshot.itemAfter = await DBHelper.updateLiteratureItemPreservingModified(existing, importedItem)
      } else {
        // Local copy is newer (or equally old): keep it, only let the archive
        // fill fields that are still empty locally.
        const fields: Array<string> = []
        const values: Array<string | number> = []
        // An older snapshot of this exact UUID or DOI cannot tell an
        // intentionally cleared value from a field that was never filled.
        // Keep the current fields and revision, still merge independent children.
        const staleSnapshot: boolean = existing.dateModified > importedItem.dateModified &&
          (directDoi ||
            (keys.length > 0 && weakLink && !existing.doi && await DBHelper.itemSyncOrigin(targetItemId) === origin))
        if (!keepRevision && !staleSnapshot) LibraryTransferService.collectMergeFields(existing, importedItem, fields, values)
        if (fields.length > 0) {
          // Persist progress in the same guarded update as equal-clock field fills.
          if (readingEdit && !existing.deletedAt) {
            fields.push('readStatus')
            values.push(importedItem.readStatus)
          }
          mergeSnapshot.itemAfter = await DBHelper.mergeEmptyFields(existing, fields, values, mergeSnapshot.createdEvents)
        } else if (readingEdit && !existing.deletedAt &&
          mergeSnapshot.itemAfter === null) {
          const progress: LiteratureItem = existing.clone()
          progress.readStatus = importedItem.readStatus
          mergeSnapshot.itemAfter = await DBHelper.updateLiteratureItemPreservingModified(existing, progress)
        }
      }
      // Confirm the address that actually won the merge. An older archive
      // or a local-wins conflict cannot move the DOI to another URL.
      if (!weakLink && importedItem.doi && mergeSnapshot.itemAfter !== null &&
        mergeSnapshot.itemAfter.link.trim() === importedItem.link.trim()) {
        LibraryTransferService.rememberArchiveLink(execution.session, mergeSnapshot.itemAfter, importedItem)
      }
      LibraryTransferService.trackCreatedWrite(execution.session, mergeSnapshot)
      execution.session.mergedItemIds.add(targetItemId)
      execution.result.merged++
    }
    if (sibling) LibraryTransferService.bindCloudSibling(execution, sibling, record, targetItemId)
    if (execution.cloudGroups.size) execution.cloudClaims.add(targetItemId)
    await LibraryTransferService.importItemRelations(
      record, targetItemId, execution.collectionMap, mergeSnapshot, execution.session)
    await LibraryTransferService.importReadingData(record, targetItemId, mergeSnapshot,
      execution.session.primaryIds.get(targetItemId), !!execution.session.restorePolicy)
    // Full .citeora backups need the same repair path as a cloud item ZIP.
    // Preserve displaced bytes until the entire JSONL transaction succeeds.
    if (!isNew && record.attachments?.some((entry: LibraryArchiveAttachment): boolean =>
      entry.attachment?.isPrimary === true && !!entry.sha256)) {
      const target: LiteratureItem | null = await DBHelper.queryLiteratureItemById(targetItemId)
      if (!target) throw new Error(ServiceMsg.format('lt_existing_item_missing', [String(targetItemId)]))
      execution.result.attachments += await LibraryTransferService.repairMissingZipFiles(
        record, target, archiveRoot, context, execution.session.repairedAttachments, true)
    }
    const attachmentOutcome: AttachmentImportOutcome = await LibraryTransferService.importAttachments(
      record, targetItemId, archiveRoot, context, execution.importedAttachmentIds,
      execution.session, '', true, isNew || !!resumed)
    execution.result.attachments += attachmentOutcome.imported
    if (attachmentOutcome.failed > 0) {
      // A Citeora backup is expected to be self-contained. Do not report a
      // successful restore after losing a file or accepting corrupt bytes.
      throw new Error(ServiceMsg.format('lt_bad_attachments', [String(attachmentOutcome.failed)]))
    }
    await LibraryTransferService.stagePdfVersions(record, targetItemId, execution.session,
      context, !!execution.session.organization || execution.session.legacyCloud, mergeSnapshot)
    // Keep an exact receipt even when no conversation required a split.
    // A later type or abstract edit must not orphan the original backup.
    if (!origin && (protectedChat || (!importedItem.doi &&
      (isNew || await LibraryTransferService.sameLegacyParent(record.item, mergeSnapshot, execution.session))))) {
      await LibraryTransferService.rememberLegacySource(record, targetItemId, execution.session,
        isNew || mergeSnapshot?.itemAfter?.dateModified === record.item.dateModified)
    } else if (!origin && !record.item.doi?.trim() && mergeSnapshot?.itemBefore?.doi) {
      await LibraryTransferService.rememberLegacyDoi(record, mergeSnapshot.itemBefore, execution.session)
    }
    if (base && (isNew || mergeSnapshot?.itemAfter?.dateModified === importedItem.dateModified)) {
      execution.session.archiveReplays.set('restoreBase:' + targetItemId, base)
    }
    if (oldDoi && (isNew || mergeSnapshot?.itemAfter?.dateModified === importedItem.dateModified)) {
      execution.session.archiveReplays.set('syntheticRevision:' + targetItemId, 'legacy:' + LibraryTransferService.doiStamp(importedItem))
    }
    if (isNew && importedItem.doi && syntheticClock) {
      execution.session.archiveReplays.set('syntheticRevision:' + targetItemId, LibraryTransferService.doiStamp(importedItem))
    } else if (isNew && !origin && (syntheticClock || legacyClock) && artifactFirstRevision) {
      execution.session.archiveReplays.set('syntheticRevision:' + targetItemId,
        (legacyClock ? 'legacy:' : '') + LibraryTransferService.anonymousStamp(importedItem))
    }
    if (!importedItem.doi && importedItem.title?.trim() && keys.length) {
      execution.origins.set(targetItemId, origin)
      if (isNew && undated) {
        execution.session.archiveReplays.set('undatedOrigin:' + targetItemId, origin)
      }
      if (isNew && (syntheticClock || legacyClock)) {
        execution.session.archiveReplays.set('syntheticRevision:' + targetItemId,
          (legacyClock ? 'legacy:' : '') + origin + '\n' + importedItem.dateModified)
      }
      const citation: string = (LibraryTransferService.metadataIdentity(importedItem.title, importedItem.year,
        importedItem.author, importedItem.link) || 'sparse:' + LibraryTransferService.archiveLinkGroup(importedItem, true)) +
        LibraryTransferService.citationSignature(importedItem)
      if (artifactScoped || execution.scopedCitations.has(citation)) {
        execution.session.archiveReplays.set('artifactScope:' + targetItemId, '1')
      }
      if (artifactCollision || split) execution.session.archiveReplays.set('artifactCollision:' + targetItemId, '1')
      if (importedItem.author?.trim() || importedItem.year) {
        const digest: string = await Sha256Compat.hashString(LibraryTransferService.publicItemIdentity(importedItem))
        const ownerKey: string = 'artifactOwner:' + digest
        if (!execution.session.archiveReplays.has(ownerKey)) {
          execution.session.archiveReplays.set(ownerKey, origin)
          // A unique observation by an older client can prove an earlier
          // revision only. A competing claim must outlive a peer rename.
          let receipt: string = 'blocked'
          if (!artifactCollision && !split && !artifactDisputeConfirmed) {
            if (typeof artifactFirstRevision === 'string' && /^[a-f0-9]{64}$/.test(artifactFirstRevision)) {
              if (!artifactContested) {
                receipt = artifactFirstInferred ? artifactFirstRevision : 'verified:' + artifactFirstRevision
              } else if (artifactFirstInferred) {
                receipt = 'earlier:' + artifactFirstRevision
              }
            } else if (artifactFirstRevision === undefined &&
              !execution.distinctLinks.has(LibraryTransferService.citationCohort(record.item)) &&
              !await LibraryTransferService.hasContendingCitation(record.item, targetItemId)) {
              // Some old relays assigned a creation date at restore, then
              // marked a missing creation time as a dispute. Preserve the
              // restriction without turning it into a verified revision.
              // Some relays omitted the dispute marker when the other
              // work already had a creation date. Check both shapes.
              if (artifactContested || (restoredRevision === undefined && restoredCreation === undefined &&
                record.item.dateModified > 0 && record.item.dateAdded > record.item.dateModified)) {
                if (record.item.dateModified > 0 && record.item.dateAdded > record.item.dateModified) {
                  receipt = 'contested'
                  execution.disputedRelays.set('artifactFirst:' + digest, targetItemId)
                  // A publisher's explicit dispute survives split imports. A
                  // missing creation date alone is not a competing claim.
                  const evidence: string = !artifactContested && restoredRevision === undefined ? 'undated' : relayDispute
                  if (evidence === 'reported' || evidence === 'relayed' || evidence === 'undated') {
                    const disputeKey: string = 'relayDispute:' + digest
                    const saved: string = await DBHelper.archiveHint(disputeKey)
                    if (evidence === 'reported' || !saved || (evidence === 'relayed' && saved === 'undated:' + origin)) {
                      execution.session.archiveReplays.set(disputeKey, evidence + ':' + origin)
                    }
                  }
                }
              } else {
                receipt = record.item.dateAdded > 0 ? LibraryTransferService.artifactRevision(record.item) : 'unverified'
              }
            }
          }
          execution.session.archiveReplays.set('artifactFirst:' + digest, receipt)
          // A first address attests the citation, not the current summary.
          // Preserve it across description-only edits without minting one.
          if (artifactInitial === digest && receipt.startsWith('verified:')) {
            execution.session.archiveReplays.set('artifactInitial:' + origin, digest)
          }
        }
      }
      if (!importedItem.author?.trim() && !importedItem.year && (isNew || Array.isArray(artifactHashes))) {
        if ((artifactScoped || artifactCollision) && Array.isArray(artifactPriorPublic) && artifactPriorPublic.length <= 32) {
          const observed: string[] = artifactPriorPublic.filter((hash: string): boolean =>
            typeof hash === 'string' && !!artifactHashes?.includes('sha256:' + hash))
          if (observed.length) execution.session.archiveReplays.set('priorPublic:' + targetItemId, observed.join('\n'))
        }
        const slot: string = 'sparseAddress:' + targetItemId
        const pending: string | undefined = execution.session.archiveReplays.get(slot)
        const hints: string[] = pending ? pending.split('\n') : (isNew ? [] : await DBHelper.priorSparseAddresses(targetItemId))
        if (Array.isArray(artifactHashes)) {
          const known: Set<string> = new Set<string>()
          for (const hint of hints) {
            if (!hint.startsWith('alias256:')) known.add(hint.startsWith('sha256:') ? hint.substring(7) : await Sha256Compat.hashString(hint))
          }
          const incomingVariants: string[] = artifactHashes.filter((hint: string): boolean => hint.startsWith('alias256:'))
          if (incomingVariants.length && importedItem.dateModified >= (mergeSnapshot?.itemBefore?.dateModified ?? 0)) {
            // Prioritize the latest sender's active UUID history. Keep
            // additional old variants only in the remaining slots.
            const retained: string[] = hints.filter((hint: string): boolean =>
              hint.startsWith('alias256:') && !incomingVariants.includes(hint))
            for (let i: number = hints.length - 1; i >= 0; i--) {
              if (hints[i].startsWith('alias256:')) hints.splice(i, 1)
            }
            hints.push(...incomingVariants.concat(retained).slice(0, 32))
          }
          for (const hint of artifactHashes) {
            const hash: string = hint.substring(hint.indexOf(':') + 1)
            if (known.has(hash) || hints.includes(hint)) continue
            hints.push(hint)
            known.add(hash)
          }
        }
        if (isNew) hints.push(LibraryTransferService.publicItemIdentity(importedItem))
        if (hints.length) execution.session.archiveReplays.set(slot, LibraryTransferService.sparseHistory(hints))
      }
      if (keys.length > 1) execution.aliases.set(targetItemId, keys.slice(1))
    }
  }

  private static onlyClearsDescription(before: LiteratureItem, after: LiteratureItem): boolean {
    if (before.summary === after.summary && before.keywords === after.keywords) return false
    if ((after.summary && after.summary !== before.summary) || (after.keywords && after.keywords !== before.keywords)) return false
    const cleared: LiteratureItem = before.clone()
    cleared.summary = after.summary
    cleared.keywords = after.keywords
    return LibraryTransferService.parentFields(cleared) === LibraryTransferService.parentFields(after)
  }

  private static retainBibliography(local: LiteratureItem, incoming: LiteratureItem, source: LiteratureItem): void {
    incoming.doi = local.doi
    // Distinguish an omitted field from an explicit change such as un-starring.
    if (!(source.itemType ?? '').trim()) incoming.itemType = local.itemType
    incoming.isStarred = source.isStarred ?? local.isStarred
    // Two DOI-less versions of the same record may explicitly clear a
    // field. A missing property, or a whitespace placeholder, is different.
    const complete: boolean = !local.doi && !!source.itemType && typeof source.isStarred === 'boolean'
    const omitted = (value: string): boolean => value === undefined || value === null ||
      ((!complete || value !== '') && !String(value).trim())
    if (omitted(source.title)) incoming.title = local.title
    if (omitted(source.author)) incoming.author = local.author
    if (!incoming.year && (!complete || source.year !== 0)) incoming.year = local.year
    if (omitted(source.publication)) incoming.publication = local.publication
    if (omitted(source.summary)) incoming.summary = local.summary
    if (omitted(source.keywords)) incoming.keywords = local.keywords
    if (omitted(source.volume)) incoming.volume = local.volume
    if (omitted(source.issue)) incoming.issue = local.issue
    if (omitted(source.pages)) incoming.pages = local.pages
    if (omitted(source.publisher)) incoming.publisher = local.publisher
    if (omitted(source.conference)) incoming.conference = local.conference
    if (omitted(source.place)) incoming.place = local.place
    if (omitted(source.edition)) incoming.edition = local.edition
    if (omitted(source.accessDate)) incoming.accessDate = local.accessDate
  }

  private static collectMergeFields(
    existing: LiteratureItem,
    imported: LiteratureItem,
    fields: Array<string>,
    values: Array<string | number>,
    nativeBackup: boolean = true
  ): void {
    LibraryTransferService.addMergeField(existing.author, imported.author, 'author', fields, values)
    LibraryTransferService.addMergeField(existing.title, imported.title, 'title', fields, values)
    LibraryTransferService.addMergeNumberField(existing.year, imported.year, 'year', fields, values)
    LibraryTransferService.addMergeField(existing.publication, imported.publication,
      'publication', fields, values)
    LibraryTransferService.addMergeField(existing.volume, imported.volume, 'volume', fields, values)
    LibraryTransferService.addMergeField(existing.issue, imported.issue, 'issue', fields, values)
    LibraryTransferService.addMergeField(existing.pages, imported.pages, 'pages', fields, values)
    LibraryTransferService.addMergeField(existing.publisher, imported.publisher,
      'publisher', fields, values)
    LibraryTransferService.addMergeField(existing.conference, imported.conference,
      'conference', fields, values)
    LibraryTransferService.addMergeField(existing.place ?? '', imported.place ?? '', 'place', fields, values)
    LibraryTransferService.addMergeField(existing.edition ?? '', imported.edition ?? '', 'edition', fields, values)
    LibraryTransferService.addMergeField(existing.accessDate ?? '', imported.accessDate ?? '', 'accessDate', fields, values)
    LibraryTransferService.addMergeField(existing.doi, imported.doi, 'doi', fields, values)
    // A native snapshot can predate a deliberate clear even after a DOI
    // promotion or migration that dropped the item's original UUID.
    if (!nativeBackup || existing.dateModified <= imported.dateModified) {
      LibraryTransferService.addMergeField(existing.summary, imported.summary, 'summary', fields, values)
      LibraryTransferService.addMergeField(existing.keywords, imported.keywords, 'keywords', fields, values)
    }
    LibraryTransferService.addMergeField(existing.link, imported.link, 'link', fields, values)
  }

  private static directoryObserver(session: ImportSessionState): DirectoryObserver | undefined {
    const report = session.progress
    if (!report) return undefined
    return (event: DirectoryProgress): void => {
      try {
        report(3, undefined, undefined, undefined, undefined, undefined, undefined, event)
      } catch (_ui) {
        // A view may have closed between the copy and its acknowledgement.
      }
    }
  }

  private static async publishImportStructure(session: ImportSessionState,
    context: common.UIAbilityContext): Promise<boolean> {
    const observe = LibraryTransferService.directoryObserver(session)
    session.publishedAttachmentChanges = session.promotedAttachments.length > 0 ||
      session.repairedAttachments.length > 0 || !!session.organization?.links.length ||
      !!session.organization?.moved.size || !!session.organization?.deleted.size
    const publications: Map<string, string> | undefined = session.repairedAttachments.length ?
      session.publishedRepairs : undefined
    if (session.noteRevisions.size === 0 && session.noteUpdates.size === 0 && session.insertedNoteOwners.size === 0) {
      return StorageService.syncLibraryStructure(context, undefined, publications, 0, '', session.organization, observe)
    }
    // The database commits only after storage verification. Publish the
    // same post-commit note set without prematurely deleting local rows.
    session.projectedNotes = true
    const owners: Set<number> = new Set<number>(Array.from(session.noteRevisions.keys()))
    session.insertedNoteOwners.forEach((id: number): void => { owners.add(id) })
    session.noteUpdates.forEach((entry: ArchiveNoteUpdate): void => {
      owners.add(entry.original.articleId)
    })
    return StorageService.syncLibraryStructure(context, (itemId: number, rows: Note[]): Note[] => {
      if (owners.has(itemId)) session.noteBaselines.set(itemId, DBHelper.noteSetDigest(rows))
      const retired: ArchiveNoteRevision[] = session.noteRevisions.get(itemId) ?? []
      return rows.map((row: Note): Note => {
        const next: Note | undefined = session.noteUpdates.get(row.id)?.updated
        return next && next.articleId === itemId && next.content === row.content &&
          next.dateModified > row.dateModified ? next : row
      }).filter((row: Note): boolean => retired.length === 0 ||
        !DBHelper.isRetiredNote(row.content, row.dateModified, retired))
    }, publications, 0, '', session.organization, observe)
  }

  private static async checkedFileSize(path: string): Promise<number> {
    try {
      return (await fs.stat(path)).size
    } catch (_unavailable) {
      throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
    }
  }

  private static async verifyMatchedPrimaries(session: ImportSessionState,
    context: common.UIAbilityContext): Promise<void> {
    // External publication can reconcile a stale database size. Recheck
    // ownership and the actual bytes before adopting that new baseline.
    const observe = LibraryTransferService.directoryObserver(session)
    const total: number = session.matchedPrimaries.size
    let completed: number = 0
    for (const row of Array.from(session.matchedPrimaries.keys())) {
      observe?.({ phase: 'primary', completed: completed, total: total, name: row.fileName })
      const current: Attachment | null = await DBHelper.queryAttachmentById(row.id)
      if (!current || !current.isPrimary || current.itemId !== row.itemId ||
        current.fileName !== row.fileName || current.createdTime !== row.createdTime ||
        current.relativePath !== row.relativePath || current.promotionDigest !== row.promotionDigest) {
        throw new Error('Attachment changed during import')
      }
      const path: string = StorageService.resolveAttachmentPath(current, context)
      if (!path || (current.fileSize !== row.fileSize &&
        await LibraryTransferService.checkedFileSize(path) !== current.fileSize) ||
        await LibraryTransferService.archiveDigest(path) !== session.matchedPrimaries.get(row)) {
        throw new Error('Attachment changed during import')
      }
      row.fileSize = current.fileSize
      completed++
      observe?.({ phase: 'primary', completed: completed, total: total, name: row.fileName })
    }
    observe?.({ phase: 'commit', completed: 0, total: -1, name: '' })
  }

  private static async finalizeImportExecution(
    execution: ImportExecutionState,
    context: common.UIAbilityContext
  ): Promise<LibraryTransferResult> {
    const result: LibraryTransferResult = execution.result
    // A competing record may occur later in the stream. Resolve disputed
    // legacy addresses only after all parent rows are visible, before commit.
    for (const key of Array.from(execution.disputedRelays.keys())) {
      if (execution.session.archiveReplays.get(key) !== 'contested') continue
      const id: number = execution.disputedRelays.get(key) ?? 0
      const row: LiteratureItem | null = await DBHelper.queryLiteratureItemById(id)
      const candidates: string[] = []
      if (!row || await LibraryTransferService.hasRelayPeer(row, id, execution.session.archiveReplays, candidates)) {
        execution.session.archiveReplays.set(key, 'blocked')
      } else if (candidates.length) {
        // Prior exporters could infer a dispute solely from an assigned
        // creation clock. Never infer ownership from a description match.
        // Confirmation is local and only attests the exact undated revision.
        const address: string = await Sha256Compat.hashString(LibraryTransferService.publicItemIdentity(row))
        if (row.deletedAt || key !== 'artifactFirst:' + address) {
          execution.session.archiveReplays.set(key, 'blocked')
          continue
        }
        const original: LiteratureItem = row.clone()
        original.dateAdded = 0
        const receipt: string = 'verified:' + LibraryTransferService.artifactRevision(original)
        const ownerKey: string = 'artifactOwner:' + address
        const owner: string = execution.session.archiveReplays.get(ownerKey) ?? ''
        if (owner && await DBHelper.archiveHint(ownerKey) === owner && await DBHelper.archiveHint(key) === receipt) {
          execution.session.archiveReplays.set(key, receipt)
          continue
        }
        if (!execution.decideOwner ||
          !await execution.decideOwner(LibraryTransferService.ownerLabel(row), candidates)) {
          execution.session.archiveReplays.set(key, 'blocked')
          continue
        }
        const current: LiteratureItem | null = await DBHelper.queryLiteratureItemById(id)
        if (!current || current.deletedAt || current.dateModified !== row.dateModified ||
          current.dateAdded !== row.dateAdded ||
          LibraryTransferService.parentFields(current) !== LibraryTransferService.parentFields(row)) {
          throw new Error('Article changed during attachment review')
        }
        execution.session.archiveReplays.set(key, receipt)
      }
    }
    if (execution.session.organization) await DBHelper.reconcileOrganizationLabels(execution.session.organization)
    const structureSynced: boolean = await LibraryTransferService.publishImportStructure(execution.session, context)
    const externalFinalized: boolean = structureSynced ?
      await LibraryTransferService.finalizeImportedExternalAttachments(
        execution.importedAttachmentIds, context, LibraryTransferService.directoryObserver(execution.session)) : false
    if (!structureSynced || !externalFinalized) {
      result.failed++
      const rolledBack: boolean = await LibraryTransferService.rollbackImportSession(execution.session, context, result)
      if (rolledBack) {
        result.message = ServiceMsg.format('lt_import_undone_rollback')
      } else {
        result.message = ServiceMsg.format('lt_import_undone_no_rollback')
      }
      return result
    }
    result.message = ServiceMsg.format('lt_import_done',
      [String(result.imported), String(result.merged), String(result.attachments)])
    if (execution.session.restoreDigest || execution.session.organization || execution.feeds.length > 0 ||
      execution.websites.length > 0 || execution.readStates.length > 0 ||
      execution.session.noteRevisions.size > 0 || execution.feedRevisions.length > 0 ||
      execution.remoteDeletes.size > 0 || execution.revivedEvents.size > 0 || execution.session.noteUpdates.size > 0 ||
      execution.session.noteBaselines.size > 0 || execution.session.matchedPrimaries.size > 0 ||
      execution.session.pdfBaselines.size > 0 ||
      execution.session.archiveLinks.size > 0 || execution.session.archiveReplays.size > 0 || execution.origins.size > 0) {
      await LibraryTransferService.verifyMatchedPrimaries(execution.session, context)
      if (execution.session.mergeProofs) await LibraryTransferService.verifyMergeProofs(execution.session.mergeProofs, context)
      await DBHelper.commitArchiveSubscriptions(execution.feeds, execution.websites, execution.readStates,
        execution.session.noteRevisions, execution.feedRevisions, execution.remoteDeletes, execution.revivedEvents,
        execution.session.noteUpdates, execution.session.noteBaselines, execution.session.matchedPrimaries,
        execution.session.archiveLinks, execution.session.archiveReplays, execution.origins, execution.aliases,
        execution.session.organization, execution.session.pdfBaselines, !!execution.session.restorePolicy,
        execution.session.restoreDigest)
      if (execution.session.organization) {
        result.organizationConflicts = execution.session.organization.conflicts
        const folders = new Set<number>(execution.session.createdCollectionIds)
        for (const id of execution.session.organization.moved.keys()) folders.add(id)
        result.organizationChanges = folders.size + execution.session.organization.links.length +
          execution.session.organization.deleted.size
      }
    }
    result.message += await LibraryTransferService.finishRepairs(execution.session.repairedAttachments, true, context)
    result.preservedLegacyPdfs = execution.session.preservedCopies.size
    result.success = true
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
    context: common.UIAbilityContext,
    result?: LibraryTransferResult
  ): Promise<boolean> {
    const ownedFiles: Map<number, Array<Attachment>> = new Map<number, Array<Attachment>>()
    try {
      session.progress?.(4)
    } catch (_closedView) {
      // An observer must never interrupt cleanup.
    }
    const importedPrimary: Set<number> = new Set<number>()
    const retainedMerges: Set<number> = new Set<number>()
    const retainedItems: Set<number> = new Set<number>()
    const retainedFiles: Map<string, number> = new Map<string, number>()
    let success: boolean = true
    try {
      await LibraryTransferService.finishRepairs(session.repairedAttachments, false, context, session.publishedRepairs)
    } catch (_repairFailure) {
      success = false
    }
    for (let i: number = session.promotedAttachments.length - 1; i >= 0; i--) {
      const promotion: PrimaryPromotion = session.promotedAttachments[i]
      const row: Attachment = promotion.row
      try {
        await DBHelper.setImportedPrimary(row, false, promotion.digest, promotion.eventId)
        importedPrimary.add(row.itemId)
      } catch (e) {
        success = false
        hilog.warn(DOMAIN, TAG, 'Could not undo primary promotion: ' + (e as Error).message)
      }
    }
    for (let i: number = session.createdAttachments.length - 1; i >= 0; i--) {
      const attachment: Attachment = session.createdAttachments[i]
      if (session.createdWrites.has(attachment.itemId)) {
        const files: Array<Attachment> = ownedFiles.get(attachment.itemId) ?? []
        files.push(attachment)
        ownedFiles.set(attachment.itemId, files)
        continue
      }
      const held: Map<string, string> = new Map<string, string>()
      const release: (() => void) | undefined = StorageService.reserveImportDirectory?.(attachment.id)
      let removed: boolean | undefined = false
      try {
        // A failed row delete must leave a usable file on the original article.
        if (await StorageService.deleteAttachmentFiles(attachment, context, session.createdDigests.get(attachment.id), held)) {
          removed = undefined
          await DBHelper.deleteAttachment(attachment.id, false, attachment)
          removed = true
        }
      } catch (e) {
        if (removed === undefined) {
          try {
            removed = await DBHelper.readCommittedImport<boolean>(async (): Promise<boolean> =>
              await DBHelper.queryAttachmentById(attachment.id, true) === null)
          } catch (_offline) {
            // Let the durable journal reconcile the outcome on recovery.
          }
        }
        hilog.warn(DOMAIN, TAG, `Imported attachment rollback interrupted: ${(e as Error).message}`)
      } finally {
        if (!removed) {
          success = false
          retainedFiles.set(attachment.id, attachment.itemId)
          retainedMerges.add(attachment.itemId)
        } else if (attachment.isPrimary) importedPrimary.add(attachment.itemId)
        try {
          if (held.size && !await StorageService.finishHeldFiles(held, removed, context)) session.incompleteFileCleanup = true
        } finally {
          release?.()
        }
      }
    }
    LibraryTransferService.combineReadingRollbacks(session.mergedSnapshots)
    for (let i: number = session.mergedSnapshots.length - 1; i >= 0; i--) {
      const snapshot: MergedItemSnapshot = session.mergedSnapshots[i]
      // Deleting a new row also deletes its dependent records.
      if (session.createdWrites.has(snapshot.itemId)) continue
      if (importedPrimary.has(snapshot.itemId)) {
        if (snapshot.itemBefore !== null) snapshot.itemBefore.hasPrimaryAttachment = false
        if (snapshot.itemAfter !== null) snapshot.itemAfter.hasPrimaryAttachment = false
      }
      if (!await LibraryTransferService.restoreMergedItemSnapshot(snapshot)) {
        success = false
        retainedMerges.add(snapshot.itemId)
      }
    }
    for (let i: number = session.createdItems.length - 1; i >= 0; i--) {
      const original: LiteratureItem = session.createdItems[i]
      const expected: LiteratureItem = (session.createdWrites.get(original.id) ?? original).clone()
      const files: Array<Attachment> = ownedFiles.get(original.id) ?? []
      const held: Map<string, string> = new Map<string, string>()
      const releases: Array<() => void> = []
      let removed: boolean | undefined = false
      let prepared: boolean = false
      if (files.some((file: Attachment): boolean => file.isPrimary)) expected.hasPrimaryAttachment = true
      try {
        // A concurrent edit must protect both the new row and its PDFs. The
        // database verifies the exact row before invoking this under its lock.
        removed = await DBHelper.permanentlyDeleteLiteratureItem(expected.id, undefined, expected,
          async (): Promise<boolean> => {
            const notes: Note[] = await DBHelper.queryNotesByArticleId(expected.id)
            const owned: Note[] = session.createdNotes.get(expected.id) ?? []
            if (notes.length !== owned.length || notes.some((note: Note): boolean =>
              !owned.some((saved: Note): boolean => saved.id === note.id && saved.articleId === note.articleId &&
                saved.type === note.type && saved.content === note.content && saved.dateAdded === note.dateAdded &&
                saved.dateModified === note.dateModified))) return false
            const actual: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(expected.id)
            if (actual.length !== files.length) return false
            for (let j: number = 0; j < files.length; j++) {
              if (!actual.some((row: Attachment): boolean =>
                LibraryTransferService.sameImportFile(row, files[j]))) return false
            }
            for (let j: number = 0; j < files.length; j++) {
              const release: (() => void) | undefined = StorageService.reserveImportDirectory?.(files[j].id)
              if (release) releases.push(release)
              if (!await StorageService.deleteAttachmentFiles(files[j], context,
                session.createdDigests.get(files[j].id), held)) return false
            }
            prepared = true
            return true
          })
        if (!removed) success = false
      } catch (e) {
        if (prepared) {
          try {
            // A lost commit acknowledgement must not resurrect a removed PDF.
            removed = await DBHelper.readCommittedImport<boolean>(async (): Promise<boolean> =>
              (await DBHelper.queryAttachmentsByItemId(expected.id, true)).length === 0 &&
              await DBHelper.queryLiteratureItemById(expected.id, true) === null)
          } catch (_offline) {
            removed = undefined
          }
        }
        if (!removed) success = false
        hilog.warn(DOMAIN, TAG, `Imported item rollback interrupted: ${(e as Error).message}`)
      } finally {
        if (!removed) {
          retainedItems.add(original.id)
          for (const file of files) retainedFiles.set(file.id, original.id)
        }
        try {
          if (held.size && !await StorageService.finishHeldFiles(held, removed, context)) session.incompleteFileCleanup = true
        } finally {
          for (const release of releases) release()
        }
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
    // A refused cleanup of an unpublished file does not leave a database
    // record. Report the surviving file separately from committed counts.
    for (const row of session.preservedCopies.keys()) {
      if (!retainedFiles.has(row.id)) await LibraryTransferService.forgetPreservedCopy(session, row)
    }
    if (result) {
      // The ownership guard rejects both an edit and a concurrent delete.
      // Recount only the disputed rows and keep uncertain writes visible.
      for (const ids of [retainedItems, retainedMerges]) {
        for (const id of Array.from(ids)) {
          try {
            if (!await DBHelper.queryLiteratureItemById(id, true)) ids.delete(id)
          } catch (_offline) {
            // The rollback warning must still reach the caller.
          }
        }
      }
      for (const id of Array.from(retainedFiles.keys())) {
        try {
          const current: Attachment | null = await DBHelper.queryAttachmentById(id, true)
          if (!current || current.itemId !== retainedFiles.get(id)) retainedFiles.delete(id)
        } catch (_offline) {
          // A failed read cannot confirm attachment removal.
        }
      }
      result.imported = retainedItems.size
      result.merged = Math.min(result.merged, retainedMerges.size)
      result.attachments = retainedFiles.size
    }
    if (session.projectedNotes || session.publishedAttachmentChanges) {
      try {
        if (!await StorageService.syncLibraryStructure(context)) success = false
      } catch (_restoreMirror) {
        success = false
      }
    }
    return success && !session.incompleteFileCleanup
  }

  // A later record in this same archive may legitimately revise a newly inserted row.
  // Advance its rollback guard only from writes that the database actually accepted.
  private static trackCreatedWrite(session: ImportSessionState, snapshot: MergedItemSnapshot | null): void {
    if (snapshot !== null && snapshot.itemAfter !== null && session.createdWrites.has(snapshot.itemId)) {
      session.createdWrites.set(snapshot.itemId, snapshot.itemAfter)
    }
  }

  private static async captureMergedItemSnapshot(existing: LiteratureItem,
    session: ImportSessionState): Promise<MergedItemSnapshot> {
    const last: LiteratureItem | undefined = session.createdWrites.get(existing.id)
    if (last !== undefined) {
      const current: LiteratureItem = existing.clone()
      current.hasPrimaryAttachment = last.hasPrimaryAttachment
      if (JSON.stringify(current) !== JSON.stringify(last)) {
        throw new Error(ServiceMsg.format('lt_concurrent_item', [existing.title]))
      }
    }
    const itemId: number = existing.id
    const snapshot: MergedItemSnapshot = new MergedItemSnapshot()
    snapshot.itemId = itemId
    snapshot.itemBefore = existing
    return snapshot
  }

  private static addMergeField(
    existingValue: string,
    importedValue: string,
    fieldName: string,
    fieldsToSet: Array<string>,
    values: Array<string | number>
  ): void {
    if (existingValue.length > 0 || importedValue.length === 0) return
    fieldsToSet.push(fieldName)
    values.push(importedValue)
  }

  private static addMergeNumberField(
    existingValue: number,
    importedValue: number,
    fieldName: string,
    fieldsToSet: Array<string>,
    values: Array<string | number>
  ): void {
    if (existingValue !== 0 || importedValue <= 0) return
    fieldsToSet.push(fieldName)
    values.push(importedValue)
  }

  // REPLACE allocates a new local row ID. Undo a chain of our own writes
  // once, and never cross a reader edit (even one at the same timestamp).
  private static combineReadingRollbacks(snapshots: MergedItemSnapshot[]): void {
    const previous = new Map<number, MergedItemSnapshot>()
    for (const snapshot of snapshots) {
      if (!snapshot.readingAfter) continue
      const prior = previous.get(snapshot.itemId)
      if (prior && JSON.stringify(prior.readingAfter) === JSON.stringify(snapshot.readingBefore)) {
        snapshot.readingBefore = prior.readingBefore
        prior.readingAfter = null
      }
      previous.set(snapshot.itemId, snapshot)
    }
  }

  private static async restoreMergedItemSnapshot(snapshot: MergedItemSnapshot): Promise<boolean> {
    let success: boolean = true
    try {
      for (let i: number = 0; i < snapshot.addedCollectionIds.length; i++) {
        await DBHelper.removeArticleFromCollection(snapshot.itemId, snapshot.addedCollectionIds[i], false)
      }
      for (let i: number = 0; i < snapshot.addedTagIds.length; i++) {
        await DBHelper.removeArticleTag(snapshot.itemId, snapshot.addedTagIds[i], false)
      }
      for (let i: number = snapshot.createdNotes.length - 1; i >= 0; i--) {
        if (!await DBHelper.deleteUnchangedImportedNote(snapshot.createdNotes[i])) success = false
      }
      if (snapshot.annotationsAfter !== null) {
        await DBHelper.replacePdfAnnotationSnapshot(snapshot.itemId, snapshot.annotationsAfter,
          snapshot.annotationsBefore)
      }
      if (snapshot.readingAfter !== null) {
        await DBHelper.replaceImportedReadingState(snapshot.itemId, snapshot.readingAfter, snapshot.readingBefore)
      }
    } catch (e) {
      success = false
      hilog.error(DOMAIN, TAG,
        `Failed to restore merged item ${snapshot.itemId}: ${(e as Error).message}`)
    }
    // Never roll back a row which this import did not change. For a real
    // write DBHelper compares the post-image under the writer lock.
    try {
      if (snapshot.itemBefore !== null && snapshot.itemAfter !== null) {
        await DBHelper.restoreLiteratureItemSnapshot(snapshot.itemBefore, snapshot.itemAfter,
          snapshot.createdEvents[0] ?? 0)
      }
    } catch (e) {
      success = false
      hilog.error(DOMAIN, TAG, `Failed to restore item fields ${snapshot.itemId}: ${(e as Error).message}`)
    }
    return success
  }

  private static indexRestoreRow(session: ImportSessionState, sources: Map<string, number>,
    record: LibraryArchiveItem): void {
    if (!session.restoreDigest || !record?.item || !Number.isSafeInteger(record.sourceId) || record.sourceId <= 0) return
    const identity = LibraryTransferService.importIdentity(LibraryTransferService.normalizeImportedItem(record.item))
    const first = sources.get(identity)
    if (first === undefined) sources.set(identity, record.sourceId)
    else if (first !== record.sourceId) session.restoreSiblings.add(identity)
  }

  // A source ID belongs to the sending database, never to the receiver.
  // Scope receipts to the approved package and commit them with its journal.
  private static assignRestoreOwner(session: ImportSessionState, index: number, id: number): void {
    if (session.assignedOwners.has(id)) throw new Error('备份中的文献归属冲突')
    session.assignedOwners.add(id)
    session.archiveReplays.set('backupOwner:' + session.restoreDigest + ':' + index, String(id))
  }

  private static async restoreOwner(session: ImportSessionState, record: LibraryArchiveItem, item: LiteratureItem,
    index: number, context: common.UIAbilityContext): Promise<number> {
    // A provisional row may not have its attachment yet. resumeRow still
    // checks the live identity and rejects a deleted or changed parent.
    const pending = Number(session.restoreRows.get(String(index)) ?? 0)
    if (pending && await DBHelper.queryLiteratureItemById(pending)) return pending
    const previous = Number(await DBHelper.archiveHint('backupOwner:' + session.restoreDigest + ':' + index))
    const primary = LibraryTransferService.archivePrimary(record)
    const digest = primary ? LibraryTransferService.legacyDigest(primary, session) : ''
    const identity = LibraryTransferService.importIdentity(item)
    let matching = 0
    for (const candidate of await DBHelper.getRestoreCandidates(item)) {
      if (session.assignedOwners.has(candidate.id) ||
        LibraryTransferService.importIdentity(candidate) !== identity) continue
      if (previous === candidate.id) return candidate.id
      if (!item.doi && await DBHelper.hasArticleChat(candidate.id)) continue
      const files = await DBHelper.queryAttachmentsByItemId(candidate.id)
      const local = files.find((file: Attachment): boolean => file.isPrimary)
      if (primary && local && digest && await LibraryTransferService.readerDigest(local, context) === digest) {
        if (local.id === primary.attachment.id) return candidate.id
        if (!matching) matching = candidate.id
      } else if (!primary && !local && !files.length && !record.attachments?.length &&
        LibraryTransferService.parentFields(candidate) === LibraryTransferService.parentFields(item) && !matching) {
        matching = candidate.id
      }
    }
    return matching
  }

  private static async restoreJournal(session: ImportSessionState, digest: string): Promise<void> {
    if (!digest) return
    if (!/^[a-f0-9]{64}$/.test(digest)) throw new Error('备份摘要无效')
    session.restoreDigest = digest
    session.restoreRows = await DBHelper.legacyReceiptValues('backupRow:' + digest + ':')
  }

  private static async resumeRow(session: ImportSessionState, index: number,
    incoming: LiteratureItem, matched: number): Promise<number> {
    const registered = Number(session.restoreRows.get(String(index)) ?? 0)
    if (!registered) return 0
    const item = await DBHelper.queryLiteratureItemById(registered)
    // A normal rollback may already have removed this provisional row.
    if (!item) return 0
    if (item.deletedAt || (matched > 0 && matched !== registered) ||
      LibraryTransferService.importIdentity(item) !== LibraryTransferService.importIdentity(incoming)) {
      throw new Error('未完成的文献已变更，请先核对本机记录，或移除该任务后重新预览')
    }
    return registered
  }

  private static async insertForImport(item: LiteratureItem, session: ImportSessionState,
    index: number = -1): Promise<number> {
    // Freeze exactly what insertLiteratureItem writes before yielding to another
    // writer. Reading the row back after insertion could capture a user's edit.
    const now: number = Date.now()
    if (item.dateAdded <= 0) item.dateAdded = now
    if (item.dateModified <= 0) item.dateModified = now
    item.deletedAt = 0
    const expected: LiteratureItem = item.clone()
    const id: number = session.restoreDigest && index >= 0 ?
      await DBHelper.insertLiteratureItem(item, undefined, 'backupRow:' + session.restoreDigest + ':' + index) :
      await DBHelper.insertLocalArticle(item)
    if (id > 0) {
      expected.id = id
      // Insertion reserves the key in the writer transaction. A local
      // collision may have assigned a suffix that rollback must match.
      expected.bibKey = item.bibKey
      expected.bibKeyLocked = item.bibKeyLocked
      // The first import of a DOI with its own URL is already a confirmation.
      LibraryTransferService.rememberArchiveLink(session, expected, expected)
      session.createdItems.push(expected)
      session.createdWrites.set(id, expected)
    }
    return id
  }

  private static async finalizeImportedExternalAttachments(
    importedAttachmentIds: Set<string>,
    context: common.UIAbilityContext,
    observe?: DirectoryObserver
  ): Promise<boolean> {
    if (!StorageService.isExternalStorage() || importedAttachmentIds.size === 0) return true
    const ids: Array<string> = Array.from(importedAttachmentIds.values())
    const verified: Array<Attachment> = []
    for (let i: number = 0; i < ids.length; i++) {
      const attachment: Attachment | null = await DBHelper.queryAttachmentById(ids[i])
      if (attachment === null) continue
      observe?.({ phase: 'external', completed: verified.length, total: ids.length, name: attachment.fileName })
      const externalPath: string = StorageService.resolveExternalAttachmentPath(attachment)
      if (externalPath.length === 0) {
        hilog.error(DOMAIN, TAG, `External publication missing for attachment ${attachment.id}`)
        return false
      }
      try {
        const externalSize: number = (await fs.stat(externalPath)).size
        if (externalSize <= 100 || (attachment.fileSize > 0 && externalSize !== attachment.fileSize)) {
          hilog.error(DOMAIN, TAG, `External publication size mismatch for attachment ${attachment.id}`)
          return false
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG,
          `External publication verification failed for ${attachment.id}: ${(e as Error).message}`)
        return false
      }
      verified.push(attachment)
      observe?.({ phase: 'external', completed: verified.length, total: ids.length, name: attachment.fileName })
    }
    for (let i: number = 0; i < verified.length; i++) {
      observe?.({ phase: 'finalize', completed: i, total: verified.length, name: verified[i].fileName })
      if (!await StorageService.removePrivateAttachmentCopy(verified[i], context)) return false
      observe?.({ phase: 'finalize', completed: i + 1, total: verified.length, name: verified[i].fileName })
    }
    return true
  }

  private static async importCollections(
    collections: Array<Collection>,
    createdCollectionIds: Array<number>,
    organization?: CloudOrganization
  ): Promise<Map<number, number>> {
    const mapping: Map<number, number> = new Map<number, number>()
    // Match each occurrence once, in the same sibling order used for hashing.
    const existing: Collection[] = (await DBHelper.queryAllCollections()).slice()
      .sort(LibraryTransferService.compareCollectionOrder)
    if (organization) {
      await organization.prepareDeletions(collections, existing, (id: number) => DBHelper.collectionDeletionPreview(id))
    }
    const pending: Collection[] = collections.slice().sort(LibraryTransferService.compareCollectionOrder).reverse()
    const used: Set<number> = new Set<number>()
    let guard: number = 0
    while (pending.length > 0 && guard < collections.length + 2) {
      guard++
      let progressed: boolean = false
      const readyParents: Set<number> = new Set<number>(Array.from(mapping.keys()))
      for (let i: number = pending.length - 1; i >= 0; i--) {
        const source: Collection = pending[i]
        if (source.parentId > 0 && !readyParents.has(source.parentId)) continue
        if (organization?.skipRemote(source.id)) {
          if (mapping.has(source.id)) throw new Error('Duplicate cloud collection')
          mapping.set(source.id, -source.id)
          pending.splice(i, 1)
          progressed = true
          continue
        }
        const targetParentId: number = source.parentId > 0 ? (mapping.get(source.parentId) ?? 0) : 0
        const sourceName: string = source.name ?? '未命名分类'
        let targetId: number = LibraryTransferService.findCollectionId(existing, sourceName, targetParentId, used)
        if (organization) {
          targetId = organization.match(source, targetId, existing)
          if (used.has(targetId) || mapping.has(source.id)) throw new Error('Duplicate cloud collection')
        }
        if (targetId <= 0) {
          targetId = await DBHelper.insertCollection(sourceName, targetParentId,
            LibraryTransferService.appendCollectionOrder(existing, sourceName, targetParentId, source.sortOrder ?? 0),
            source.dateAdded ?? 0)
          createdCollectionIds.push(targetId)
        }
        used.add(targetId)
        mapping.set(source.id, targetId)
        pending.splice(i, 1)
        progressed = true
      }
      if (!progressed) break
    }
    if (organization) {
      if (pending.length) throw new Error('Invalid cloud collection hierarchy')
      organization.receiveCollections(collections, await DBHelper.queryAllCollections(), mapping)
      return mapping
    }
    for (let i: number = pending.length - 1; i >= 0; i--) {
      const source: Collection = pending[i]
      const sourceName: string = source.name ?? '未命名分类'
      let targetId: number = LibraryTransferService.findCollectionId(existing, sourceName, 0, used)
      if (targetId <= 0) {
        targetId = await DBHelper.insertCollection(
          sourceName, 0, LibraryTransferService.appendCollectionOrder(existing, sourceName, 0, source.sortOrder ?? 0),
          source.dateAdded ?? 0
        )
        createdCollectionIds.push(targetId)
      }
      used.add(targetId)
      mapping.set(source.id, targetId)
    }
    return mapping
  }

  private static async importItemRelations(
    record: LibraryArchiveItem,
    itemId: number,
    collectionMap: Map<number, number>,
    mergeSnapshot: MergedItemSnapshot | null,
    session: ImportSessionState
  ): Promise<void> {
    // Cloud changes are projected into external storage and committed together
    // with their revisions. Plain backups remain additive. A pre-upgrade
    // cloud archive has no evidence that a removed link was added again.
    const known = new Set<string>()
    if (session.legacyCloud) {
      const raw = await DBHelper.archiveHint('org.i.' + itemId)
      if (raw) {
        const prior = JSON.parse(raw) as OrganizationRevision[]
        for (const revision of prior) known.add(revision.key)
      }
    }
    if (session.organization) {
      if (!record.membershipHistory) throw new Error('Missing cloud membership history')
      const localTags = await DBHelper.queryTagsByArticleId(itemId)
      session.organization.receiveLinks(itemId, record.item.title, await DBHelper.queryCollectionIdsByArticleId(itemId),
        localTags.map((tag: Tag) => tag.name), record.collectionIds ?? [],
        (record.tags ?? []).map((tag: Tag) => tag.name), record.membershipHistory, localTags, record.tagHistory)
    }
    const collectionIds: Array<number> = session.organization ? [] : (record.collectionIds ?? [])
    for (let i: number = 0; i < collectionIds.length; i++) {
      const mappedId: number = collectionMap.get(collectionIds[i]) ?? 0
      if (mappedId > 0 && known.size) {
        const prior = await DBHelper.archiveHint('org.c.' + mappedId)
        if (prior && known.has('c:' + (JSON.parse(prior) as OrganizationRevision).key)) continue
      }
      if (mappedId > 0 && await DBHelper.addArticleToCollection(itemId, mappedId, false)) {
        mergeSnapshot?.addedCollectionIds.push(mappedId)
      }
    }

    const tags: Array<Tag> = session.organization ? [] : (record.tags ?? [])
    for (let i: number = 0; i < tags.length; i++) {
      const name: string = (tags[i].name ?? '').trim()
      if (name.length === 0 || known.has('t:' + name)) continue
      let tag: Tag | null = await DBHelper.queryTagByName(name)
      if (tag === null) {
        const tagId: number = await DBHelper.insertTag(name)
        tag = new Tag()
        tag.id = tagId
        tag.name = name
      }
      if (tag.id > 0 && await DBHelper.addArticleTag(itemId, tag.id, false)) {
        mergeSnapshot?.addedTagIds.push(tag.id)
      }
    }

    const existingNotes: Array<Note> = await DBHelper.queryNotesByArticleId(itemId)
    const notes: Array<Note> = record.notes ?? []
    if (record.noteRevisions !== undefined) {
      if (!Array.isArray(record.noteRevisions)) throw new Error('Invalid note history')
      if (!session.restorePolicy && record.noteRevisions.length > 0) {
        const staged: ArchiveNoteRevision[] = session.noteRevisions.get(itemId) ?? []
        session.noteRevisions.set(itemId, staged.concat(record.noteRevisions))
      }
    }
    const stagedRevisions: ArchiveNoteRevision[] = session.noteRevisions.get(itemId) ?? []
    const retired: ArchiveNoteRevision[] = notes.length > 0 ?
      (await DBHelper.queryNoteRevisions(itemId)).concat(stagedRevisions) : []
    for (let i: number = 0; i < notes.length; i++) {
      const content: string = notes[i].content ?? ''
      if (content.trim().length === 0) continue
      const incomingTime: number = notes[i].dateModified ?? 0
      if (!Number.isSafeInteger(incomingTime) || incomingTime < 0) throw new Error('Invalid note timestamp')
      if (retired.length > 0 && DBHelper.isRetiredNote(content, incomingTime, retired)) continue
      const same: Note | undefined = existingNotes.find((row: Note): boolean =>
        LibraryTransferService.hasNote([row], content))
      if (same) {
        // A later deletion through the old timestamp must not erase this
        // independent, newer copy. Advance its clock in the final transaction.
        const staged: ArchiveNoteUpdate | undefined = session.noteUpdates.get(same.id)
        const current: Note = staged?.updated ?? same
        if (!session.restorePolicy && incomingTime > current.dateModified) {
          const updated: Note = current.clone()
          updated.dateModified = incomingTime
          session.noteUpdates.set(updated.id, { original: staged?.original ?? same, updated: updated })
        }
        continue
      }
      const note: Note = new Note()
      note.articleId = itemId
      note.content = content
      const now: number = Date.now()
      note.dateAdded = notes[i].dateAdded > 0 ? notes[i].dateAdded : now
      note.dateModified = notes[i].dateModified > 0 ? notes[i].dateModified : now
      note.id = await DBHelper.insertNote(itemId, content, note.dateAdded, note.dateModified, 'item', false)
      if (note.id <= 0) throw new Error('Failed to import note')
      session.insertedNoteOwners.add(itemId)
      existingNotes.push(note)
      if (session.createdWrites.has(itemId)) {
        const owned: Note[] = session.createdNotes.get(itemId) ?? []
        owned.push(note)
        session.createdNotes.set(itemId, owned)
      } else {
        mergeSnapshot?.createdNotes.push(note)
      }
    }
  }

  // Only a backup picked through the local restore UI can use legacy bounds.
  // The repaired copy still passes the normal full-payload validation below.
  private static recoverBackupBounds(record: LibraryArchiveItem): void {
    if (typeof record.annotationsJson === 'string') {
      record.annotationsJson = PdfAnnotationSnapshot.recoverLocalBounds(record.annotationsJson)
    }
  }

  private static normalizedAnnotations(raw: string): string | null {
    try {
      let parsed: Object = JSON.parse(raw) as Object
      // Older ArkWeb versions returned a JSON string containing the array.
      if (typeof parsed === 'string') parsed = JSON.parse(parsed) as Object
      return PdfAnnotationSnapshot.validPayload(parsed) ? JSON.stringify(parsed) : null
    } catch (_invalid) {
      return null
    }
  }

  private static localAnnotationPayload(raw: string): string {
    const recovered: string = PdfAnnotationSnapshot.recoverLocalBounds(raw)
    // Keep malformed local data in backups without treating it as a clear.
    return LibraryTransferService.normalizedAnnotations(recovered) ?? recovered
  }

  private static cloudMarkCount(record: LibraryArchiveItem): number {
    const streams: string[] = [record.annotationsJson ?? '[]']
    for (const version of record.pdfVersions ?? []) {
      if (version.marks) streams.push(version.marks.annotationsJson)
    }
    let count: number = 0
    for (const raw of streams) {
      if (!raw || raw === '[]') continue
      const marks = LibraryTransferService.normalizedAnnotations(raw)
      if (marks === null) throw new Error('Invalid annotation snapshot')
      count += (JSON.parse(marks) as Object[]).length
    }
    return count
  }

  private static async exportAnnotations(record: LibraryArchiveItem, itemId: number): Promise<void> {
    const snapshot: PdfAnnotationSnapshot | null = await DBHelper.queryPdfAnnotationSnapshot(itemId)
    if (snapshot !== null) {
      record.annotationsJson = LibraryTransferService.localAnnotationPayload(snapshot.annotationsJson)
      record.annotationsModifiedTime = snapshot.modifiedTime
    }
  }

  private static validatePdfReader(data: PdfVersionData): void {
    if (data.marks) {
      const raw = LibraryTransferService.normalizedAnnotations(data.marks.annotationsJson)
      if (raw === null || !Number.isSafeInteger(data.marks.modifiedTime) || data.marks.modifiedTime < 0) {
        throw new Error('PDF 历史批注无效')
      }
      data.marks.annotationsJson = raw
    }
    if (data.reading) {
      const page = data.reading.currentPage ?? 0
      const total = data.reading.totalPages ?? 0
      if (!Number.isSafeInteger(page) || page < 0 || !Number.isSafeInteger(total) || total < 0 ||
        (total > 0 && page > total) || !Number.isSafeInteger(data.reading.lastReadTime) ||
        data.reading.lastReadTime < 0) throw new Error('PDF 阅读位置无效')
    }
  }

  private static unidentifiedReader(record: LibraryArchiveItem): boolean {
    return !record.activeDigest && !record.pdfVersions?.length && !record.unavailableFiles?.length &&
      !LibraryTransferService.archivePrimary(record) && !!(record.readingState || record.annotationsModifiedTime ||
      (record.annotationsJson && record.annotationsJson !== '[]'))
  }

  // Older partial backups could carry an unidentified primary next to
  // hash-bound history. Keep it separate even when no local PDF exists.
  private static unlinkedReaders(record: LibraryArchiveItem, missing: boolean = false): PdfVersionData[] {
    const records = record.unlinkedReaders ?? []
    if (!Array.isArray(records) || records.length > MAX_IMPORT_ITEMS) throw new Error('待关联阅读记录无效')
    if (!record.activeDigest && !LibraryTransferService.archivePrimary(record) &&
      (missing || record.pdfVersions?.length || record.unavailableFiles?.length)) {
      const marks = LibraryTransferService.incomingAnnotations(record, 0)
      if (!marks && (record.annotationsModifiedTime || (record.annotationsJson && record.annotationsJson !== '[]'))) {
        throw new Error('待关联批注格式无效')
      }
      if (marks || record.readingState) {
        records.push({ archive: false, marks: marks, reading: record.readingState ?? null })
        record.annotationsJson = '[]'
        record.annotationsModifiedTime = 0
        record.readingState = null
        record.unlinkedReaders = records
      }
    }
    for (const data of records) {
      if (!data || data.digest || (!data.marks && !data.reading)) throw new Error('待关联阅读记录缺少内容')
      LibraryTransferService.validatePdfReader(data)
    }
    return records
  }

  private static checkedVersions(record: LibraryArchiveItem): PdfVersionData[] {
    const versions = record.pdfVersions ?? []
    if (!Array.isArray(versions) || versions.length > MAX_IMPORT_ITEMS) throw new Error('PDF 版本列表无效')
    const seen = new Set<string>()
    for (const data of versions) {
      const digest = data?.digest ?? ''
      if (!/^[a-f0-9]{64}$/.test(digest) || seen.has(digest) || typeof data.archive !== 'boolean') {
        throw new Error('PDF 版本标识无效')
      }
      seen.add(digest)
      LibraryTransferService.validatePdfReader(data)
    }
    if (record.activeDigest && !seen.has(record.activeDigest)) throw new Error('缺少主附件阅读记录')
    return versions
  }

  private static readerRevision(record: LibraryArchiveItem): number {
    let latest = LibraryTransferService.incomingAnnotations(record, 0)?.modifiedTime ?? 0
    for (const version of LibraryTransferService.checkedVersions(record)) {
      latest = Math.max(latest, version.marks?.modifiedTime ?? 0)
    }
    return latest
  }

  private static mergePdfState(previous: PdfVersionData | undefined, incoming: PdfVersionData,
    fillOnly: boolean = false): PdfVersionData {
    const marks = previous?.marks
    const next = incoming.marks
    const reading = previous?.reading
    // A digest identifies content across installations; never compare clocks
    // for two different PDF files, even when their parent DOI is identical.
    const prefer = !marks || (!fillOnly && !!next && next.modifiedTime > marks.modifiedTime)
    const later = !reading || (!fillOnly && !!incoming.reading && incoming.reading.lastReadTime > reading.lastReadTime)
    const result: PdfVersionData = { archive: previous?.archive ?? incoming.archive,
      cloud: previous ? !!previous.cloud : !!incoming.cloud, digest: incoming.digest,
      marks: prefer ? next ?? null : marks ?? null, reading: later ? incoming.reading ?? null : reading ?? null }
    return result
  }

  static cloudFileStamp(file: Attachment, path: string): string {
    try {
      const stat = fs.statSync(path)
      if (!stat.ino || !stat.ctimeNs || !stat.mtimeNs || stat.size !== file.fileSize || stat.size <= 100) return ''
      return JSON.stringify([file.itemId, file.id, file.createdTime, file.fileName, file.isPrimary, file.promotionDigest, path,
        String(stat.ino), stat.size, stat.mtime,
        String(stat.mtimeNs), stat.ctime, String(stat.ctimeNs)])
    } catch (_unavailable) {
      return ''
    }
  }

  // Only an automatic metadata merge may reuse a pinned primary. A changed
  // active version, a pending local edit, a backup or a ZIP still reads bytes.
  private static async mergeReaderDigest(file: Attachment, owner: number, record: LibraryArchiveItem,
    session: ImportSessionState, context: common.UIAbilityContext): Promise<string> {
    const proofs = session.mergeProofs
    const pin = file.promotionDigest ?? ''
    if (!proofs || !session.organization || !file.isPrimary || owner !== file.itemId ||
      proofs.dirtyIds.has(owner) || record.attachments?.length || record.preservedPdfProof ||
      !pin || pin !== record.activeDigest || !/^[a-f0-9]{64}$/.test(pin)) {
      return LibraryTransferService.readerDigest(file, context)
    }
    const key = proofs.scope + owner + ':' + file.id
    const previous = proofs.matched.get(owner) ?? proofs.previous?.get(key)
    const path = StorageService.resolveAttachmentPath(file, context, true)
    const stamp = path ? LibraryTransferService.cloudFileStamp(file, path) : ''
    if (!stamp || (previous && (previous.stamp !== stamp || previous.digest !== pin))) {
      return LibraryTransferService.readerDigest(file, context)
    }
    if (proofs.store !== DBHelper.store || proofs.scope !== PreferencesUtil.cloudTargetPrefix()) {
      throw new Error('Cloud target changed')
    }
    if (!previous) {
      // A pin alone never proves the file. On a cold start check the bytes
      // once, and only bind that result to a stable pre/post stat snapshot.
      const actual = await LibraryTransferService.archiveDigest(path)
      if (stamp !== LibraryTransferService.cloudFileStamp(file, path)) throw new Error('PDF 版本已变化，请重新同步')
      if (actual !== pin) return actual
    }
    proofs.matched.set(owner, { key: key, stamp: stamp, digest: pin })
    return pin
  }

  private static async verifyMergeProofs(proofs: CloudMergeProofs, context: common.UIAbilityContext): Promise<void> {
    // Re-check database ownership and physical identity after directory
    // publication, immediately before committing version queues and clocks.
    const owners = Array.from(proofs.matched.keys())
    const primaries: Attachment[] = []
    for (let i = 0; i < owners.length; i += 200) {
      const ids = owners.slice(i, i + 200)
      const rows = await DBHelper.queryAttachmentsByItemIds(ids)
      for (const id of ids) {
        const primary = (rows.get(id) ?? []).filter((row: Attachment): boolean => row.isPrimary)
        if (primary.length !== 1 || primary[0].itemId !== id) throw new Error('PDF 版本已变化，请重新同步')
        primaries.push(primary[0])
      }
    }
    if (proofs.store !== DBHelper.store || proofs.scope !== PreferencesUtil.cloudTargetPrefix()) {
      throw new Error('Cloud target changed')
    }
    // A later DB page can yield while an earlier page's PDF is replaced.
    // Check the physical stamps together after the last asynchronous read.
    for (let i = 0; i < owners.length; i++) {
      const file = primaries[i]
      const checked = proofs.matched.get(owners[i])
      const path = StorageService.resolveAttachmentPath(file, context, true)
      if (!checked || !path || file.promotionDigest !== checked.digest ||
        LibraryTransferService.cloudFileStamp(file, path) !== checked.stamp) {
        throw new Error('PDF 版本已变化，请重新同步')
      }
    }
  }

  private static async readerDigest(file: Attachment, context: common.UIAbilityContext,
    proofs?: CloudExportProofs): Promise<string> {
    const path: string = StorageService.resolveAttachmentPath(file, context, true)
    const stamp = proofs && path ? LibraryTransferService.cloudFileStamp(file, path) : ''
    if (path && await LibraryTransferService.fileExists(path) &&
      (stamp || await LibraryTransferService.checkedFileSize(path) > 100)) {
      if (!proofs) return await LibraryTransferService.archiveDigest(path)
      if (proofs.store !== DBHelper.store || proofs.scope !== PreferencesUtil.cloudTargetPrefix()) {
        throw new Error('Cloud target changed')
      }
      const pin = file.promotionDigest ?? ''
      const key = proofs.scope + file.itemId + ':' + file.id
      const previous = proofs.previous?.get(key)
      const known = !!stamp && !!previous && previous.stamp === stamp && /^[a-f0-9]{64}$/.test(pin) &&
        previous.digest === pin && !proofs.dirtyIds?.has(file.itemId)
      const digest = known ? pin : await LibraryTransferService.archiveDigest(path)
      if ((pin && digest !== pin) || (previous && previous.digest !== digest)) proofs.dirtyIds?.add(file.itemId)
      // Provisional until exportVersions re-reads the attachment rows and
      // checks each stamp again after the final asynchronous operation.
      if (stamp) proofs.verified.set(key, { stamp: stamp, digest: digest })
      return digest
    }
    // A pin can preserve the reference in the catalog while the separately
    // scheduled ZIP repair recovers a missing or truncated local file.
    proofs?.dirtyIds?.add(file.itemId)
    return file.promotionDigest ?? ''
  }

  private static async exportVersions(record: LibraryArchiveItem, owner: number, files: Attachment[],
    context: common.UIAbilityContext, bundled: boolean, initialPrimary: string, manual: boolean = false,
    proofs?: CloudExportProofs): Promise<void> {
    if (manual) {
      const included = new Set<string>(record.attachments.map((a: LibraryArchiveAttachment): string => a.attachment.id))
      const missing = files.filter((row: Attachment): boolean => !included.has(row.id))
      if (missing.length) record.unavailableFiles = missing.map((row: Attachment): string => row.fileName || row.id)
      const queued = await DBHelper.legacyReceiptValues('unlinkedPdf:' + owner + ':')
      if (queued.size) {
        const data: PdfVersionData[] = []
        for (const raw of queued.values()) data.push(JSON.parse(raw) as PdfVersionData)
        record.unlinkedReaders = data
      }
    }
    const old: Map<string, string> = await DBHelper.legacyReceiptValues('pdfVersion:' + owner + ':')
    const versions: Map<string, PdfVersionData> = new Map<string, PdfVersionData>()
    const members = new Set<string>()
    let offer: PendingPreservedPdf | undefined = undefined
    for (const file of files) {
      const raw: string = old.get(file.id) ?? ''
      if (!file.isPrimary && !raw) {
        // Supplements may have no reader history. Publish a portable hint
        // so that a newly added file changes the catalog on the receiver.
        // The ZIP importer independently verifies the actual bytes.
        if (!bundled) {
          const member = file.promotionDigest || await LibraryTransferService.readerDigest(file, context, proofs)
          if (/^[a-f0-9]{64}$/.test(member)) members.add(member)
        }
        if (proofs?.dirtyIds && !proofs.dirtyIds.has(owner)) {
          const path = StorageService.resolveAttachmentPath(file, context, true)
          if (!path || !await LibraryTransferService.fileExists(path)) proofs.dirtyIds.add(owner)
        }
        continue
      }
      const stored: PendingPreservedPdf | null = raw ? JSON.parse(raw) as PendingPreservedPdf : null
      const archived = record.attachments.find((a: LibraryArchiveAttachment): boolean => a.attachment.id === file.id)
      const historyDigest = stored?.digest || (!file.isPrimary ? file.promotionDigest : '')
      const digest: string = archived?.sha256 || (bundled ? '' : await LibraryTransferService.readerDigest(file, context,
        file.itemId === owner ? proofs : undefined)) ||
        historyDigest || file.promotionDigest || ''
      if (!digest) {
        // Missing bytes carry no proof of identity. Do not advertise their
        // old page offsets as belonging to a peer's currently open file.
        if (!bundled && file.isPrimary && (record.annotationsModifiedTime || record.readingState)) {
          throw new Error('无法确认主 PDF 版本，请先恢复缺失的附件')
        }
        if (manual && !file.isPrimary && stored && (stored.marks || stored.reading)) {
          if (stored.marks) stored.marks.annotationsJson = LibraryTransferService.localAnnotationPayload(stored.marks.annotationsJson)
          record.unlinkedReaders = (record.unlinkedReaders ?? []).concat([stored])
        }
        continue
      }
      if (historyDigest && historyDigest !== digest) throw new Error('历史 PDF 文件已变化')
      if (!bundled && !file.isPrimary && !stored?.archive) members.add(digest)
      if (!bundled && stored?.cloud && stored.remotePrimaryFor !== undefined &&
        stored.cloudTarget === (PreferencesUtil.cloudTargetPrefix?.() ?? '')) offer = stored
      const data: PdfVersionData = { archive: stored?.archive ?? false, digest: digest,
        marks: stored?.marks ?? null, reading: stored?.reading ?? null }
      if (file.isPrimary) {
        record.activeDigest = digest
        if (!bundled && !file.promotionDigest) {
          const copy = await LibraryTransferService.preservedPdfManifest(files, context, '', digest)
          if (copy) record.preservedPdfProof = await LibraryTransferService.preservedPdfProof(copy)
        }
        data.marks = LibraryTransferService.incomingAnnotations(record, owner)
        if (!data.marks && (record.annotationsJson !== '[]' || record.annotationsModifiedTime !== 0)) {
          throw new Error('主附件批注无效，未覆盖备份')
        }
        data.reading = record.readingState
        // Older peers must see an absent edit, not an article-wide clear.
        record.annotationsJson = '[]'
        record.annotationsModifiedTime = 0
        record.readingState = null
      } else if (data.marks) {
        data.marks.annotationsJson = LibraryTransferService.localAnnotationPayload(data.marks.annotationsJson)
      }
      if (bundled && stored?.cloud) data.cloud = true
      versions.set(digest, LibraryTransferService.mergePdfState(versions.get(digest), data))
    }
    for (const key of old.keys()) {
      if (!key.startsWith('pending:')) continue
      const data = JSON.parse(old.get(key) ?? '') as PendingPreservedPdf
      const hash = data.digest ?? ''
      // Never relay a local deletion marker. A reader history can still
      // travel independently of the removed bytes.
      if (data.removedSupplement && !data.marks && !data.reading) continue
      const sameTarget = !data.cloudTarget || data.cloudTarget === (PreferencesUtil.cloudTargetPrefix?.() ?? '')
      if (!bundled && sameTarget && data.cloud) {
        if (data.remotePrimaryFor !== undefined) offer = data
        if (data.supplement) members.add(hash)
      }
      // Another device may relay the library before fetching its files.
      // Only an explicitly queued cloud copy can pass on this designation.
      if (!bundled && sameTarget && !files.length && LibraryTransferService.isPendingPreservedPdf(data)) {
        record.activeDigest = hash
        record.preservedPdfProof = data.preservedPdfProof
      }
      versions.set(hash, LibraryTransferService.mergePdfState(versions.get(hash), data))
    }
    // A device can receive the catalog before the new bytes. Keep the peer's
    // selection while our original primary is unchanged. A deliberate local
    // replacement supersedes this hint. Reading histories stay per digest.
    if (offer?.digest && offer.remotePrimaryFor === (record.activeDigest ?? '') && !record.preservedPdfProof) {
      record.activeDigest = offer.digest
    }
    if (!bundled && !record.preservedPdfProof) {
      if (record.activeDigest) members.delete(record.activeDigest)
      if (members.size) record.supplementDigests = Array.from(members).sort()
    }
    if (versions.size > 0) {
      record.pdfVersions = Array.from(versions.values()).sort((a: PdfVersionData, b: PdfVersionData): number =>
        (a.digest ?? '') < (b.digest ?? '') ? -1 : 1)
      LibraryTransferService.checkedVersions(record)
    }
    if (manual) LibraryTransferService.unlinkedReaders(record)
    const latest = await DBHelper.queryAttachmentsByItemId(owner)
    const current = latest.find((file: Attachment): boolean => file.isPrimary)
    if ((current?.id ?? '') !== initialPrimary) throw new Error('主附件已变化，请重新导出')
    if (proofs) {
      for (const file of files) {
        const checked = proofs.verified.get(proofs.scope + owner + ':' + file.id)
        if (!checked) continue
        const row = file.isPrimary ? current : latest.find((entry: Attachment): boolean => entry.id === file.id)
        const path = row ? StorageService.resolveAttachmentPath(row, context, true) : ''
        if (!row || !path || LibraryTransferService.cloudFileStamp(row, path) !== checked.stamp) {
          proofs.dirtyIds?.add(owner)
          throw new Error('PDF 版本已变化，请重新同步')
        }
      }
    }
  }

  private static archivePrimary(record: LibraryArchiveItem): LibraryArchiveAttachment | undefined {
    // Older archives used the first unmarked file unless explicitly flagged.
    // Mirror importAttachments without promoting an explicit supplement.
    return record.attachments?.find((a: LibraryArchiveAttachment): boolean => a.attachment?.isPrimary === true) ??
      record.attachments?.find((a: LibraryArchiveAttachment): boolean => a.attachment?.isPrimary === undefined)
  }

  private static legacyReader(record: LibraryArchiveItem): boolean {
    return !record.pdfVersions && !!(record.readingState || record.annotationsModifiedTime ||
      (record.annotationsJson && record.annotationsJson !== '[]'))
  }

  /** Select the reader state before comparing annotation clocks. Versioned
   * snapshots for files not yet downloaded stay distinct until byte validation. */
  private static async selectReader(record: LibraryArchiveItem, owner: number, session: ImportSessionState,
    context: common.UIAbilityContext): Promise<void> {
    session.primaryIds.delete(owner)
    session.primaryDigests.delete(owner)
    for (const data of LibraryTransferService.unlinkedReaders(record)) {
      if (data.reading) {
        data.reading.articleId = 0
        data.reading.id = 0
      }
      const raw = JSON.stringify(data)
      const key = 'unlinkedPdf:' + owner + ':' + await Sha256Compat.hashString(raw)
      session.archiveReplays.set(key, raw)
    }
    const primary = LibraryTransferService.archivePrimary(record)
    const legacy = LibraryTransferService.legacyReader(record)
    const source = primary ? LibraryTransferService.legacyDigest(primary, session) : ''
    if (legacy && source) {
      record.activeDigest = source
      const data: PdfVersionData = { archive: false, digest: record.activeDigest,
        marks: LibraryTransferService.incomingAnnotations(record, owner), reading: record.readingState ?? null }
      record.pdfVersions = [data]
    }
    if (!record.pdfVersions && !record.activeDigest && !legacy) return
    const files = await DBHelper.queryAttachmentsByItemId(owner)
    const current = files.find((file: Attachment): boolean => file.isPrimary)
    if (legacy && !record.pdfVersions && !current) return
    const versions = LibraryTransferService.checkedVersions(record)
    const localDigest: string = current ?
      await LibraryTransferService.mergeReaderDigest(current, owner, record, session, context) : source
    let active = versions.find((version: PdfVersionData): boolean => version.digest === localDigest)
    if (localDigest) {
      session.primaryDigests.set(owner, localDigest)
      const waiting = await DBHelper.archiveHint('pdfVersion:' + owner + ':pending:' + localDigest)
      if (waiting) {
        const queued = JSON.parse(waiting) as PdfVersionData
        active = active ? LibraryTransferService.mergePdfState(queued, active, !!session.restorePolicy) : queued
      }
    }
    record.annotationsJson = active?.marks?.annotationsJson ?? '[]'
    record.annotationsModifiedTime = active?.marks?.modifiedTime ?? 0
    record.readingState = active?.reading ?? null
    session.primaryIds.set(owner, current?.id ?? '')
  }

  private static rememberPdfBaseline(session: ImportSessionState, key: string, raw: string): void {
    // The ZIP may have made an install decision before staging reader history.
    // Do not replace that first snapshot with a concurrent deletion or restore.
    const earlier = session.pdfBaselines.get(key)
    if (earlier !== undefined && earlier !== raw) throw new Error('PDF 历史版本已变化，请重新同步')
    session.pdfBaselines.set(key, raw)
  }

  private static async stagePdfVersions(record: LibraryArchiveItem, owner: number,
    session: ImportSessionState, context: common.UIAbilityContext, cloud: boolean,
    snapshot: MergedItemSnapshot | null, download: boolean = false): Promise<void> {
    const proof = cloud && !download ? record.preservedPdfProof : ''
    if (proof && (record.attachments?.length || !record.activeDigest ||
      !/^[a-f0-9]{64}:[a-f0-9]{64}$/.test(proof) || !proof.startsWith(record.activeDigest + ':'))) {
      throw new Error('Invalid preserved PDF reference')
    }
    const catalog = cloud && !download && !record.attachments?.length
    if (proof && catalog) session.cloudOriginalOffers.set(owner, proof)
    const members = new Set<string>()
    if (catalog && record.supplementDigests !== undefined) {
      const declared = record.supplementDigests
      if (!Array.isArray(declared) || declared.length > MAX_IMPORT_ITEMS) throw new Error('PDF 附件列表无效')
      for (const digest of declared) {
        if (typeof digest !== 'string' || !/^[a-f0-9]{64}$/.test(digest) || digest === record.activeDigest ||
          members.has(digest)) throw new Error('PDF 附件版本无效')
        members.add(digest)
      }
    }
    if (!record.pdfVersions?.length && !members.size) return
    const prefix = 'pdfVersion:' + owner + ':'
    const existing = await DBHelper.legacyReceiptValues(prefix)
    const versions: Map<string, PdfVersionData> = new Map<string, PdfVersionData>()
    for (const key of existing.keys()) {
      if (!key.startsWith('pending:')) continue
      const data = JSON.parse(existing.get(key) ?? '') as PdfVersionData
      versions.set(data.digest ?? '', data)
    }
    for (const data of LibraryTransferService.checkedVersions(record)) {
      const digest = data.digest ?? ''
      data.cloud = cloud ? digest === record.activeDigest : !!data.cloud
      versions.set(digest, LibraryTransferService.mergePdfState(versions.get(digest), data, !!session.restorePolicy))
    }
    for (const digest of members) {
      if (!versions.has(digest)) versions.set(digest, { digest: digest, archive: false, marks: null, reading: null })
    }
    if (!versions.size) return
    const files = await DBHelper.queryAttachmentsByItemId(owner)
    const byHash = new Map<string, Attachment>()
    const expected = session.primaryDigests.get(owner)
    // A catalog containing only the already selected version cannot bind
    // reader state to a supplement. Still recheck the primary itself below.
    const primaryOnly = cloud && !download && !record.attachments?.length && !!expected &&
      versions.size === 1 && versions.has(expected)
    for (const file of files) {
      if (primaryOnly && !file.isPrimary) continue
      const digest = session.createdDigests.get(file.id) ??
        await LibraryTransferService.mergeReaderDigest(file, owner, record, session, context)
      if (digest && (!byHash.has(digest) || file.isPrimary)) byHash.set(digest, file)
    }
    if (expected && !byHash.get(expected)?.isPrimary) throw new Error('PDF 版本已变化，请重新同步')
    for (const digest of versions.keys()) {
      const data = versions.get(digest)
      if (!data) continue
      const file = byHash.get(digest)
      const pending = 'pending:' + digest
      if (file && existing.has(pending) && !(file.isPrimary && !!session.restorePolicy)) {
        LibraryTransferService.rememberPdfBaseline(session, prefix + pending, existing.get(pending) ?? '')
        session.archiveReplays.set(prefix + pending, '')
      }
      if (file?.isPrimary) {
        if (download || (!expected && existing.has(pending))) {
          const active = new LibraryArchiveItem()
          active.item = record.item
          active.annotationsJson = data.marks?.annotationsJson ?? '[]'
          active.annotationsModifiedTime = data.marks?.modifiedTime ?? 0
          active.readingState = data.reading
          session.primaryIds.set(owner, file.id)
          await LibraryTransferService.importAnnotations(active, owner, snapshot, session)
          await LibraryTransferService.importReadingData(active, owner, snapshot, file.id, !!session.restorePolicy)
        }
        continue
      }
      const key: string = file ? file.id : pending
      const raw = existing.get(key) ?? ''
      const last = session.archiveReplays.get(prefix + key) ?? raw
      const prior: PendingPreservedPdf | undefined = last ? JSON.parse(last) as PendingPreservedPdf : undefined
      const expectedHistory = prior?.digest || (prior && file ? file.promotionDigest : '')
      if (expectedHistory && expectedHistory !== digest) throw new Error('PDF 历史附件已变化')
      const value = LibraryTransferService.mergePdfState(prior, data, !!session.restorePolicy) as PendingPreservedPdf
      // A peer without local files can relay pending history without choosing
      // a primary. Only an explicit active version supersedes a known proof.
      if (!file && prior?.removedSupplement === true && prior.digest === digest && prior.cloud === false &&
        !prior.preservedPdfProof &&
        !(catalog && digest === record.activeDigest)) {
        // A stale catalog must not enqueue a non-primary file that this
        // owner removed. Merge newer reader history even on this branch.
        value.cloud = false
        value.removedSupplement = true
      } else if (catalog && (record.activeDigest || members.size)) {
        // Retire obsolete download requests, never their marks or reading
        // position. In particular an older pending digest is not a match for
        // the next active version just because it was inserted first.
        const active = digest === record.activeDigest
        if (!file) value.cloud = active || members.has(digest)
        if (active || (!file && members.has(digest))) {
          value.cloudTarget = PreferencesUtil.cloudTargetPrefix?.() ?? ''
          if (active) {
            value.remotePrimaryFor = expected ?? ''
            if (!prior) value.cloud = true
          } else value.supplement = true
        }
        if (proof && active && !files.length) {
          value.cloud = true
          // A preserved original can only be relayed with its full proof.
          // If the proof goes missing, never advertise a normal ZIP in its place.
          value.remotePrimaryFor = undefined
          value.preservedPdfProof = proof
        }
      } else {
        const queued = existing.get(pending)
        const binding: PendingPreservedPdf | undefined = queued ? JSON.parse(queued) as PendingPreservedPdf : prior
        if (binding?.cloudTarget !== undefined) value.cloudTarget = binding.cloudTarget
        if (binding?.remotePrimaryFor !== undefined) value.remotePrimaryFor = binding.remotePrimaryFor
        if (!file && binding?.supplement) value.supplement = true
        if (!file && binding?.preservedPdfProof) value.preservedPdfProof = binding.preservedPdfProof
      }
      if (value.reading) value.reading.articleId = owner
      const next = JSON.stringify(value)
      if (last !== next) {
        LibraryTransferService.rememberPdfBaseline(session, prefix + key, raw)
        session.archiveReplays.set(prefix + key, next)
      }
    }
  }

  private static async importReadingData(
    record: LibraryArchiveItem,
    itemId: number,
    mergeSnapshot: MergedItemSnapshot | null, primaryId?: string, fillOnly: boolean = false
  ): Promise<void> {
    // Reading progress travels with the archive; last-writer-wins by
    // lastReadTime so an older device cannot drag the position backwards.
    const readingState: PdfReadingState | null = record.readingState
    if (readingState !== null && readingState !== undefined) {
      const existingState: PdfReadingState | null = await DBHelper.queryPdfReadingState(itemId)
      if (existingState === null || (!fillOnly && readingState.lastReadTime > existingState.lastReadTime)) {
        readingState.articleId = itemId
        const remember = (written: PdfReadingState): void => {
          if (!mergeSnapshot) return
          if (!mergeSnapshot.readingAfter || JSON.stringify(mergeSnapshot.readingAfter) !== JSON.stringify(existingState)) {
            mergeSnapshot.readingBefore = existingState
          }
          mergeSnapshot.readingAfter = written
        }
        const after = await DBHelper.replaceImportedReadingState(itemId, existingState, readingState, primaryId,
          mergeSnapshot ? remember : undefined)
        if (!after && primaryId !== undefined) throw new Error('阅读位置已变化，请重试')
        if (after) remember(after)
      }
    }
  }

  private static incomingAnnotations(record: LibraryArchiveItem, itemId: number): PdfAnnotationSnapshot | null {
    if (record.annotationsJson === undefined || record.annotationsJson === null) return null
    const annotations: string | null = LibraryTransferService.normalizedAnnotations(record.annotationsJson)
    if (annotations === null) {
      hilog.warn(DOMAIN, TAG, `Ignored invalid annotation data for item ${itemId}`)
      return null
    }
    const revision: number = record.annotationsModifiedTime ?? 0
    if (!Number.isSafeInteger(revision) || revision < 0) return null
    // Empty legacy defaults do not prove an intentional deletion. Legacy
    // non-empty payloads can seed an untouched reader but never replace edits.
    if (revision === 0 && annotations === '[]') return null
    const next: PdfAnnotationSnapshot = new PdfAnnotationSnapshot()
    next.annotationsJson = annotations
    next.modifiedTime = revision
    return next
  }

  private static async preserveConflictCopy(existing: LiteratureItem, annotations: PdfAnnotationSnapshot | null,
    session: ImportSessionState): Promise<void> {
    const copy: LiteratureItem = existing.clone()
    copy.id = 0
    copy.hasPrimaryAttachment = false
    copy.filePath = ''
    // DOI is a primary identity on import and in cloud storage. Keep it as
    // provenance only. A stable suffix also avoids duplicating a replay.
    const suffix: string = await Sha256Compat.hashString(JSON.stringify(copy) + JSON.stringify(annotations))
    copy.title = (copy.title || copy.doi) + ' (Conflict copy ' + suffix.substring(0, 12) + ')'
    if (copy.doi.length > 0) {
      copy.summary = (copy.summary.length > 0 ? copy.summary + '\n' : '') + 'DOI: ' + copy.doi
      copy.doi = ''
    }
    const priorId: number = await DBHelper.findLiteratureItemIdByIdentity(copy, true)
    if (priorId > 0 && (await DBHelper.queryLiteratureItemById(priorId))?.title === copy.title) return
    const copyId: number = await LibraryTransferService.insertForImport(copy, session)
    if (copyId <= 0) throw new Error(ServiceMsg.format('lt_cannot_create_item'))
    if (annotations !== null && !await DBHelper.replacePdfAnnotationSnapshot(copyId, null, annotations)) {
      throw new Error('Concurrent conflict copy edit')
    }
  }

  /** True when a local annotation conflict keeps the local parent as well. */
  private static async importAnnotations(record: LibraryArchiveItem, itemId: number,
    mergeSnapshot: MergedItemSnapshot | null, session: ImportSessionState, needsConflictCopy: boolean = false,
    strategy: string = PreferencesUtil.getCloudConflictStrategy(), afterId: number = 0): Promise<boolean> {
    const next = LibraryTransferService.incomingAnnotations(record, itemId)
    if (next === null && !needsConflictCopy) return false
    let current: PdfAnnotationSnapshot | null = await DBHelper.queryPdfAnnotationSnapshot(itemId)
    if (current && !!session.restorePolicy) return false
    // Compare the same representation we export. Keep the original snapshot
    // for the guarded database write and for rollback.
    const different: boolean = next !== null && current !== null && next.annotationsJson !== current.annotationsJson &&
      PdfAnnotationSnapshot.annotationKey(next.annotationsJson) !==
        PdfAnnotationSnapshot.annotationKey(LibraryTransferService.localAnnotationPayload(current.annotationsJson))
    // Resolve a cloud-preferred tie once, above both old clocks, so a
    // later replay of the rejected bytes cannot reverse the decision.
    if (strategy === 'cloud' && next !== null && current !== null && next.modifiedTime > 0 &&
      next.modifiedTime === current.modifiedTime && different) {
      next.modifiedTime = LibraryTransferService.nextConflictTime(next.modifiedTime)
    }
    const newer: boolean = next !== null && (current === null || next.modifiedTime > current.modifiedTime)
    // Different devices can assign the same millisecond to distinct edits.
    // A positive tie must not drop a pending local conflict without a copy.
    const competing: boolean = next !== null && current !== null && strategy !== 'cloud' &&
      next.modifiedTime > 0 && next.modifiedTime >= current.modifiedTime && different
    // In a crossed edit the remote title is newer, but its annotation
    // is older. Copy the remote pair rather than pairing both titles with
    // the same local annotation. An annotation alone never blocks a title.
    const crossed: boolean = needsConflictCopy && current !== null && next !== null &&
      current.modifiedTime > next.modifiedTime && different
    const pending: boolean = crossed ||
      (competing && await DBHelper.hasPendingCloudSyncEventForItem(itemId, 'annotation', false, afterId))
    // Pre-upgrade metadata events can include annotations. Keep a copy of
    // their contents without suppressing a genuine remote update or clear.
    const legacy: boolean = newer && competing && !pending &&
      await DBHelper.hasPendingCloudSyncEventForItem(itemId, 'metadata', false, afterId)
    if (pending && current !== null && next !== null && mergeSnapshot !== null && mergeSnapshot.itemBefore !== null) {
      const incoming: LiteratureItem = LibraryTransferService.normalizeImportedItem(record.item)
      if (strategy === 'ask') await LibraryTransferService.preserveConflictCopy(incoming, next, session)
      // The local original and the remote conflict copy are a new resolution.
      // Publish the original above both old revisions, or the other device
      // will put its own version back on the original after acknowledging it.
      if (!crossed) {
        const retained: PdfAnnotationSnapshot = new PdfAnnotationSnapshot()
        retained.annotationsJson = current.annotationsJson
        retained.modifiedTime = LibraryTransferService.nextConflictTime(next.modifiedTime)
        if (!await DBHelper.replacePdfAnnotationSnapshot(itemId, current, retained, session.primaryIds.get(itemId))) {
          throw new Error('Concurrent PDF annotation edit')
        }
        mergeSnapshot.annotationsBefore = current
        mergeSnapshot.annotationsAfter = retained
      }
      const before: LiteratureItem = mergeSnapshot.itemBefore
      if (before.deletedAt === 0 && incoming.dateModified >= before.dateModified) {
        const resolved: LiteratureItem = before.clone()
        resolved.dateModified = LibraryTransferService.nextConflictTime(incoming.dateModified)
        mergeSnapshot.itemAfter = await DBHelper.updateLiteratureItemPreservingModified(before, resolved)
      }
      return true
    }
    if (mergeSnapshot !== null && mergeSnapshot.itemBefore !== null && (needsConflictCopy || legacy)) {
      await LibraryTransferService.preserveConflictCopy(mergeSnapshot.itemBefore, current, session)
    }
    if (!newer || next === null) return false
    let replaced: boolean = await DBHelper.replacePdfAnnotationSnapshot(itemId, current, next, session.primaryIds.get(itemId))
    if (!replaced && current !== null && current.annotationsJson.trim().startsWith('"')) {
      // The reader may have unwrapped a legacy string between the read and
      // the conditional write. Retry only that exact representation change.
      const fresh = await DBHelper.queryPdfAnnotationSnapshot(itemId)
      if (fresh !== null && fresh.modifiedTime === current.modifiedTime &&
        JSON.parse(current.annotationsJson) === fresh.annotationsJson) {
        current = fresh
        replaced = await DBHelper.replacePdfAnnotationSnapshot(itemId, current, next, session.primaryIds.get(itemId))
      }
    }
    if (!replaced) throw new Error('Concurrent PDF annotation edit')
    if (mergeSnapshot !== null) {
      mergeSnapshot.annotationsBefore = current
      mergeSnapshot.annotationsAfter = next
    }
    return false
  }

  private static sameImportFile(current: Attachment, file: Attachment): boolean {
    return current.id === file.id && current.itemId === file.itemId && current.createdTime === file.createdTime &&
      current.fileName === file.fileName && current.relativePath === file.relativePath &&
      current.fileSize === file.fileSize && current.isPrimary === file.isPrimary &&
      current.promotionDigest === file.promotionDigest
  }

  private static async registerImportFile(file: Attachment, digest: string, context: common.UIAbilityContext,
    session: ImportSessionState, isolated: boolean = false): Promise<void> {
    try {
      await DBHelper.insertAttachment(file, false, undefined, undefined, undefined, false,
        async (): Promise<boolean> => {
          // Supplements do not update the parent row. Verify it still exists
          // under the same writer lock, then re-read even same-size copies.
          const owner = await DBHelper.queryLiteratureItemById(file.itemId, true)
          if (!owner) return false
          if (isolated && (owner.deletedAt || owner.filePath || await DBHelper.queryPdfAnnotationSnapshot(file.itemId) ||
            await DBHelper.queryPdfReadingState(file.itemId))) return false
          const path: string = StorageService.resolveIncomingFilePath(file.relativePath, context, true, true)
          if (!path || await LibraryTransferService.checkedFileSize(path) !== file.fileSize) return false
          const verification: ImportVerification = { expected: digest }
          if (await StorageService.sha256File(path, true, '', false, true, verification) !== digest) return false
          // The external name may have changed while a worker read the old handle.
          return StorageService.resolveIncomingFilePath(file.relativePath, context, true, true) === path &&
            (!verification.confirm || verification.confirm())
        })
    } catch (error) {
      // The write may have committed despite losing its acknowledgement.
      // Never discard bytes owned by a live or unverifiable registration.
      let current: Attachment | null = null
      try {
        current = await DBHelper.readCommittedImport<Attachment | null>(async (): Promise<Attachment | null> =>
          DBHelper.queryAttachmentById(file.id, true))
      } catch (_offline) {
        session.incompleteFileCleanup = true
        throw error as Error
      }
      if (!current) throw error as Error
      if (!LibraryTransferService.sameImportFile(current, file)) {
        session.incompleteFileCleanup = true
        throw error as Error
      }
    }
  }

  private static async forgetPreservedCopy(session: ImportSessionState, row: Attachment): Promise<void> {
    const digest = session.preservedCopies.get(row)
    if (!digest) return
    try {
      await StorageService.forgetLegacyPdfCopy(row, digest)
      session.preservedCopies.delete(row)
    } catch (_cleanup) {
      session.incompleteFileCleanup = true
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
    session: ImportSessionState,
    altRoot: string = '',
    nativeBackup: boolean = false,
    newOwner: boolean = false,
    preservedDigest: string = '',
    cloudZip: boolean = false
  ): Promise<AttachmentImportOutcome> {
    const outcome: AttachmentImportOutcome = new AttachmentImportOutcome()
    const existing: Array<Attachment> = await DBHelper.readCommittedImport<Array<Attachment>>(
      async (): Promise<Array<Attachment>> => DBHelper.queryAttachmentsByItemId(itemId, true))
    if (preservedDigest && existing.length) throw new Error('Preserved PDF target is occupied')
    const attachments: Array<LibraryArchiveAttachment> = (record.attachments ?? []).slice()
    if (attachments.length === 0) return outcome
    // A publisher may list supplements first. Preserve an explicit primary
    // even if the same bytes also occur later under a different filename.
    const preferred: number = attachments.findIndex((entry: LibraryArchiveAttachment): boolean =>
      entry.attachment?.isPrimary === true)
    if (preferred > 0) attachments.unshift(attachments.splice(preferred, 1)[0])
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
      const inferred: string = session.legacyDigests.get(source) ?? ''
      const expected: string = (source.sha256 ?? '').trim().toLowerCase()
      const required: string = inferred || (nativeBackup || preservedDigest ? expected : '')
      if (!source.attachment || !LibraryTransferService.isSafeRelativePath(source.relativePath)) {
        if (inferred) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
        outcome.failed++
        continue
      }
      const sourcePath: string = await LibraryTransferService.resolveFirstExisting(
        archiveRoot + '/' + source.relativePath,
        altRoot.length > 0 ? altRoot + '/' + source.relativePath : '')
      if (sourcePath.length === 0) {
        if (inferred) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
        outcome.failed++
        continue
      }
      let sourceSha256: string = ''
      let sourceSize: number = 0
      try {
        sourceSize = (await fs.stat(sourcePath)).size
        if (sourceSize <= 100 || sourceSize < source.attachment.fileSize) throw new Error('Incomplete PDF')
        sourceSha256 = required && (hasPrimary || source.attachment.isPrimary === false) ?
          await LibraryTransferService.archiveDigest(sourcePath) : await StorageService.sha256File(sourcePath, !!required)
      } catch (_hashError) {
        if (inferred) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
        outcome.failed++
        continue
      }
      // The inferred bytes may have selected this parent. A stale selection
      // must roll back the merge even in a V1 archive without a declared SHA.
      if (inferred && sourceSha256 !== inferred) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
      // Older archives and bibliographic importers may not have a digest.
      // For signed-off bytes, validate before either deduplication or copying.
      if (expected.length > 0 && expected !== sourceSha256) {
        outcome.failed++
        continue
      }
      if (cloudZip && source.attachment.isPrimary === false && typeof DBHelper.archiveHint === 'function') {
        // An upload reconciliation may merge the old ZIP independently of
        // the catalog. Validate the bytes before applying the local choice.
        const key = 'pdfVersion:' + itemId + ':pending:' + sourceSha256
        const raw = await DBHelper.archiveHint(key)
        const prior = raw ? JSON.parse(raw) as PendingPreservedPdf : undefined
        LibraryTransferService.rememberPdfBaseline(session, key, raw)
        if (prior?.removedSupplement === true && prior.digest === sourceSha256 &&
          prior.cloud === false && !prior.preservedPdfProof) continue
      }
      // A full, preview-bound restore can preserve exact legacy bytes. It
      // cannot use them as proof for replacing or repairing an existing PDF.
      const isolatedPrimary = !!preservedDigest && preservedDigest === expected &&
        source.attachment.isPrimary === true && source.preservedLegacyPdf === true
      const allowCopy = (isolatedPrimary || (nativeBackup && !!session.restoreDigest && (session.legacyPackage ||
        source.preservedLegacyPdf === true))) && expected === sourceSha256 && sourceSize === source.attachment.fileSize
      const matchingContentAttachmentId: string = preservedDigest ? '' :
        await LibraryTransferService.findMatchingAttachmentIdByContent(
          existing, sourceSha256, context, source.attachment, sourceSize)
      if (matchingContentAttachmentId.length > 0) {
        // Deduplication has no installation step to verify. Reopen after
        // resolving the local candidate before accepting the source binding.
        if (required && await LibraryTransferService.archiveDigest(sourcePath) !== required) {
          throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
        }
        // Byte deduplication must not discard the remote primary flag when
        // this device has only a supplement with the same content.
        if (!hasPrimary && source.attachment.isPrimary === true) {
          const match: Attachment | undefined = existing.find((row: Attachment): boolean =>
            row.id === matchingContentAttachmentId)
          if (!match) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
          const eventId: number = await DBHelper.setImportedPrimary(match, true, sourceSha256)
          session.promotedAttachments.push({ row: match, digest: sourceSha256, eventId: eventId })
          hasPrimary = true
        } else if (source.attachment.isPrimary) {
          // A deduplicated primary must receive the same protection as a
          // new import. Store only the hash of the verified matching bytes.
          const local: Attachment | undefined = existing.find((row: Attachment): boolean =>
            row.id === matchingContentAttachmentId)
          if (local?.isPrimary && !local.promotionDigest) {
            const localPath: string = StorageService.resolveAttachmentPath(local, context, true)
            if (!await StorageService.verifyPdfRevision(local, localPath, sourceSize, sourceSha256, undefined,
              source.attachment.promotionDigest ? 'pin' : '')) {
              if (!allowCopy || source.attachment.promotionDigest ||
                !await StorageService.isPreservedLegacyPdfCopy?.(local, localPath, sourceSize, sourceSha256)) {
                throw new Error('Unconfirmed PDF revision')
              }
            }
            if (source.attachment.promotionDigest) session.matchedPrimaries.set(local, sourceSha256)
          } else if (local?.isPrimary && local.promotionDigest && local.promotionDigest !== sourceSha256 &&
            expected === sourceSha256 && (sourceSize >= local.fileSize || StorageService.hasPdfEnvelope(sourcePath))) {
            const localPath: string = StorageService.resolveAttachmentPath(local, context, true)
            if (!await StorageService.verifyPdfRevision(local, localPath, sourceSize, sourceSha256,
              outcome.matchedBackupPins, 'backup')) {
              throw new Error('Unconfirmed PDF revision')
            }
            if (!outcome.matchedBackupPins.has(local)) outcome.matchedBackupPins.set(local, sourceSha256)
          }
        }
        const matched: Attachment | undefined = existing.find((row: Attachment): boolean =>
          row.id === matchingContentAttachmentId)
        if (matched && matched.fileSize > 0 && sourceSize !== matched.fileSize && expected === sourceSha256 &&
          (!matched.promotionDigest || matched.promotionDigest === sourceSha256 ||
            outcome.matchedBackupPins.has(matched)) &&
          (sourceSize > matched.fileSize || StorageService.hasPdfEnvelope(sourcePath))) {
          outcome.matchedBackupSizes.set(matched, sourceSize)
        }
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
      // A failed external registration may have left a copy in the selected
      // folder. Its owner is unknown. Preserve it and retry in a fresh ID.
      if (!/^[0-9a-fA-F]{8}$/.test(hexId) || await DBHelper.queryAttachmentById(hexId) !== null ||
        await DBHelper.migrationIdReserved(hexId) || (StorageService.isExternalStorage() &&
        StorageService.resolveIncomingFilePath('Storage/' + hexId + '/' + fileName, context, true).length > 0)) {
        hexId = await StorageService.generateHexId()
      }
      const release: (() => void) | undefined = StorageService.reserveImportDirectory?.(hexId)
      let journal: string = ''
      let keepJournal: boolean = true
      try {
        const marker: string | null = StorageService.beginImportFile(hexId, fileName, itemId, sourceSha256, context)
        if (marker === null) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
        journal = marker
        const imported: Attachment | null = await StorageService.saveFileToHexStorage(
          hexId, sourcePath, fileName, itemId, context, (): void => { session.incompleteFileCleanup = true }
        )
        if (imported === null) {
          keepJournal = session.incompleteFileCleanup
          if (inferred || session.incompleteFileCleanup) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
          outcome.failed++
          continue
        }
        const mimeType: string = source.attachment.mimeType ?? ''
        imported.mimeType = mimeType.length > 0 ? source.attachment.mimeType : imported.mimeType
        imported.createdTime = source.attachment.createdTime > 0 ? source.attachment.createdTime : Date.now()
        imported.isPrimary = !hasPrimary && source.attachment.isPrimary !== false
        // Remember the bytes, not just the collision suffix. IDs and file
        // names can both change on import. Never trust a remote local pin.
        if (imported.isPrimary && (imported.fileName !== source.attachment.fileName || source.attachment.promotionDigest)) {
          imported.promotionDigest = sourceSha256
        }
        if (imported.isPrimary) hasPrimary = true
        const stamp: string = StorageService.privateImportStamp(imported, context)
        try {
          if (required || imported.fileName !== fileName) {
            const installed: string = StorageService.resolveAttachmentPath(imported, context, true)
            if (!installed || await LibraryTransferService.archiveDigest(installed) !== (required || sourceSha256)) {
              throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
            }
          }
          if (imported.isPrimary) {
            // Keep the original boundaries while the verified archive is
            // still present, before the user's first external edit.
            if (preservedDigest || !await StorageService.verifyPdfRevision(imported, sourcePath, sourceSize, sourceSha256, undefined, 'new')) {
              if (!allowCopy || !newOwner || imported.promotionDigest ||
                !await StorageService.preserveLegacyPdfCopy?.(imported,
                  StorageService.resolveAttachmentPath(imported, context, true), sourceSize, sourceSha256)) {
                throw new Error('Unconfirmed PDF revision')
              }
              session.preservedCopies.set(imported, sourceSha256)
            }
          }
          await LibraryTransferService.registerImportFile(imported, sourceSha256, context, session, !!preservedDigest)
          keepJournal = false
          existing.push(imported)
          session.createdAttachments.push(imported)
          session.createdDigests.set(imported.id, sourceSha256)
          if (record.item && !record.item.doi?.trim() && source.attachment.id && source.attachment.id !== imported.id) {
            session.archiveReplays.set(LibraryTransferService.remappedFileKey(itemId, source.attachment.id, sourceSha256),
              imported.id)
          }
          importedAttachmentIds.add(imported.id)
          outcome.imported++
        } catch (e) {
          outcome.failed++
          if (session.createdDigests.has(imported.id)) throw e as Error
          // A newly copied file can change before it acquires a database row.
          // Never delete unverified bytes or claim a full rollback in that case.
          let removed: boolean = false
          try {
            if (!session.incompleteFileCleanup) {
              removed = await StorageService.deleteAttachmentFiles(imported, context, sourceSha256)
            }
          } finally {
            keepJournal = !removed
            if (removed) await LibraryTransferService.forgetPreservedCopy(session, imported)
            if (!removed) {
              session.incompleteFileCleanup = true
              keepJournal = !await StorageService.protectFailedImport(imported, context, sourceSha256, stamp, journal)
            }
          }
          if (inferred || !removed) throw e as Error
          hilog.error(DOMAIN, TAG,
            `Attachment import rolled back for ${hexId}: ${(e as Error).message}`)
        }
      } finally {
        try {
          StorageService.finishImportFile(journal, keepJournal)
        } finally {
          release?.()
        }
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
    sourceSha256: string,
    context: common.UIAbilityContext,
    source: Attachment,
    sourceSize: number
  ): Promise<string> {
    const supplement: boolean = source.isPrimary === false
    // Match the source role first. A known supplement can be verified
    // independently even while the primary is being edited or locked.
    const ordered: Attachment[] = attachments.slice().sort((a: Attachment, b: Attachment): number =>
      (supplement ? -1 : 1) * (Number(b.isPrimary) - Number(a.isPrimary)))
    let unreadable: Error | undefined = undefined
    for (let i: number = 0; i < ordered.length; i++) {
      let candidatePath: string = ''
      try {
        candidatePath = StorageService.resolveAttachmentPath(ordered[i], context, true)
        if (candidatePath.length === 0) continue
        const candidateSha256: string = await StorageService.sha256File(candidatePath, true)
        if (candidateSha256 === sourceSha256) return ordered[i].id
      } catch (candidateHashError) {
        // A transient read failure must not silently match a supplement
        // instead, or insert a second copy of this primary.
        if (ordered[i].isPrimary && !supplement) throw candidateHashError as Error
        const row: Attachment = ordered[i]
        // The last recorded size may predate an edit. Only a live stat
        // can rule out a match when the candidate could not be opened.
        let length: number = 0
        try {
          if (candidatePath) length = (await fs.stat(candidatePath)).size
        } catch (_denied) {
          length = 0
        }
        if (row.id === source.id || row.fileName === source.fileName || !(length > 0) ||
          length === sourceSize || row.promotionDigest === sourceSha256) unreadable = candidateHashError as Error
        hilog.warn(DOMAIN, TAG,
          `Existing attachment hash failed: ${(candidateHashError as Error).message}`)
      }
    }
    // A verified match above is safe even if another file was locked.
    // Without a match, defer any candidate that could be the same PDF.
    if (unreadable) throw unreadable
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

  // Keep archive matching and cloud addressing consistent across devices.
  // Keep the result of a successful group match for later incremental
  // replays. A DOI arriving under another URL invalidates that association.
  private static async separateArchiveLink(session: ImportSessionState, matched: LiteratureItem): Promise<void> {
    const row: LiteratureItem | null = await DBHelper.queryLiteratureItemById(matched.id)
    if (!row || row.deletedAt || row.doi !== matched.doi || row.link !== matched.link ||
      row.dateModified !== matched.dateModified) throw new Error('Article changed during archive lookup')
    const snapshot: MergedItemSnapshot = await LibraryTransferService.captureMergedItemSnapshot(row, session)
    session.mergedSnapshots.push(snapshot)
    const weak: LiteratureItem = row.clone()
    weak.doi = ''
    snapshot.itemAfter = await DBHelper.updateLiteratureItemPreservingModified(row, weak)
    session.archiveLinks.set(row.id, '')
  }

  private static rememberArchiveLink(session: ImportSessionState, existing: LiteratureItem, incoming: LiteratureItem): void {
    if (!existing.doi || !existing.link) return
    const link: string = existing.link.trim()
    if (!incoming.doi && link && incoming.link.trim() === link) {
      const weak: string = existing.doi + '\n' + link
      const replay: string = DBHelper.archiveReplayKey(incoming)
      if (replay) session.archiveReplays.set(replay, existing.id.toString() + '\n' + existing.doi)
      if (session.archiveLinks.get(existing.id) !== 'confirmed:' + weak) session.archiveLinks.set(existing.id, weak)
    } else if (incoming.doi && incoming.link && incoming.link.trim()) {
      // A direct DOI + link confirmation supersedes an earlier weak match.
      const state: string = incoming.link.trim() === link ? 'confirmed:' : 'claimed:'
      const pair: string = existing.doi + '\n' + link
      if (session.archiveLinks.get(existing.id) !== 'confirmed:' + pair) {
        session.archiveLinks.set(existing.id, state + pair)
      }
    }
  }

  private static legacySourceKey(item: LiteratureItem): string {
    return 'legacySource:' + Sha256Compat.hashSmallStringSync(
      LibraryTransferService.importIdentity(item) + '\n' + LibraryTransferService.legacyMarker(item))
  }

  // Two numbered parents can have identical metadata and clocks.
  private static legacyRecordKey(record: LibraryArchiveItem): string {
    const source: number = record.sourceId || record.item.id
    const key: string = LibraryTransferService.legacySourceKey(record.item)
    return Number.isSafeInteger(source) && source > 0 ? key + ':' + source : key
  }

  // Missing archive hashes can still be recovered from the current input.
  // Keep them separate from declared digests used by file repair and import.
  private static async prepareLegacyDigests(record: LibraryArchiveItem, session: ImportSessionState,
    root: string, altRoot: string = ''): Promise<void> {
    session.legacyDigests.clear()
    session.verifiedLegacyParents.clear()
    for (const entry of record.attachments ?? []) {
      if (!entry.attachment || entry.sha256?.trim() || !LibraryTransferService.isSafeRelativePath(entry.relativePath)) continue
      // Skipping an unavailable digest here can silently pick a new parent
      // before a later retry succeeds. Resolve the file before any merge.
      for (let attempt: number = 0; attempt < 2; attempt++) {
        try {
          const path: string = await LibraryTransferService.resolveFirstExisting(
            root + '/' + entry.relativePath, altRoot ? altRoot + '/' + entry.relativePath : '')
          if (!path) continue
          const size: number = (await fs.stat(path)).size
          if (size <= 100 || size < entry.attachment.fileSize) continue
          const digest: string = await LibraryTransferService.archiveDigest(path)
          if (!digest) continue
          session.legacyDigests.set(entry, digest)
          break
        } catch (_unavailable) {
          // A picker provider can report transient read errors.
        }
      }
      if (!session.legacyDigests.has(entry)) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
    }
  }

  private static legacyDigest(entry: LibraryArchiveAttachment, session: ImportSessionState): string {
    return (entry.sha256 ?? '').trim().toLowerCase() || session.legacyDigests.get(entry) || ''
  }

  // The citation clock is shared by some unrelated records. Bind a replay
  // to the original type, description and children, without storing note text.
  private static async legacyProof(record: LibraryArchiveItem, session: ImportSessionState,
    bare: boolean = false): Promise<string> {
    const files: string[] = []
    for (const entry of record.attachments ?? []) {
      const digest: string = LibraryTransferService.legacyDigest(entry, session)
      if (!digest || !entry.attachment) return ''
      // V1 fills in an omitted sole-primary flag during import.
      const role: boolean = record.attachments.length === 1 && entry.attachment.isPrimary === undefined ?
        true : entry.attachment.isPrimary
      files.push(JSON.stringify([entry.attachment.id, entry.attachment.fileName, role, digest]))
    }
    const notes: string[] = (record.notes ?? []).map((note: Note): string =>
      JSON.stringify([note.type, note.content, note.dateAdded, note.dateModified]))
    notes.sort()
    files.sort()
    // Object property order is not part of a tag's identity.
    const tags: LegacyProofTag[] = (record.tags ?? []).map((tag: Tag): LegacyProofTag =>
      ({ id: tag.id, name: tag.name }))
    const collections: number[] = (record.collectionIds ?? []).slice()
    tags.sort((a: LegacyProofTag, b: LegacyProofTag): number => {
      const left: string = JSON.stringify(a)
      const right: string = JSON.stringify(b)
      return left === right ? 0 : left < right ? -1 : 1
    })
    collections.sort((a: number, b: number): number => a - b)
    return Sha256Compat.hashString(JSON.stringify([bare ? LibraryTransferService.legacySourceKey(record.item) :
      LibraryTransferService.legacyRecordKey(record), notes, files, collections, tags, record.noteRevisions ?? [],
      record.annotationsJson ?? '[]', record.annotationsModifiedTime ?? 0, record.readingState ?? null]))
  }

  // Old exporters could rotate tied entries. Bound the number of copies
  // even when an archive contains thousands of notes or attachments.
  private static legacyOrders<T>(values: T[], orders: Set<string>): void {
    orders.add(JSON.stringify(values))
    if (values.length < 2) return
    orders.add(JSON.stringify(values.slice().reverse()))
    if (values.length >= 3 && values.length <= 4) {
      for (let i: number = 1; i < values.length; i++) {
        const rotated: T[] = values.slice(i).concat(values.slice(0, i))
        orders.add(JSON.stringify(rotated))
        orders.add(JSON.stringify(rotated.reverse()))
      }
    }
  }

  // Old receipts hashed the serialized order and literal digest case. Try
  // the exporter and insertion orders without relaxing the content check.
  // Never search factorially through permutations of user-controlled lists.
  private static async historicalLegacyReceipt(record: LibraryArchiveItem, session: ImportSessionState,
    prefix: string, canonical: string): Promise<string> {
    // Pending receipts already use the current canonical form.
    const receipts: Map<string, string> = await DBHelper.legacyReceiptValues(prefix)
    if (!receipts.size) return ''
    const notes: Note[] = record.notes ?? []
    const files: LibraryArchiveAttachment[] = record.attachments ?? []
    const tags: Tag[] = record.tags ?? []
    const serialized = (note: Note): string =>
      JSON.stringify([note.type, note.content, note.dateAdded, note.dateModified])
    const original: string[] = notes.map(serialized)
    // Deduplicate equivalent representations before hashing. Most archives
    // carry one note or one PDF, so there is only one possible order.
    const noteOrders: Set<string> = new Set<string>()
    LibraryTransferService.legacyOrders(original, noteOrders)
    if (notes.length > 1) {
      noteOrders.add(JSON.stringify(notes.slice().sort((a: Note, b: Note): number =>
        b.dateModified - a.dateModified).map(serialized)))
      noteOrders.add(JSON.stringify(original.slice().sort()))
    }
    const tagOrders: Set<string> = new Set<string>()
    LibraryTransferService.legacyOrders(tags, tagOrders)
    const normalized: LegacyProofTag[] = tags.map((tag: Tag): LegacyProofTag => ({ id: tag.id, name: tag.name }))
    LibraryTransferService.legacyOrders(normalized, tagOrders)
    // Both field insertion orders appeared in pre-canonical tag objects.
    LibraryTransferService.legacyOrders(tags.map((tag: Tag): LegacyProofTag =>
      ({ name: tag.name, id: tag.id })), tagOrders)
    if (tags.length > 1) {
      tagOrders.add(JSON.stringify(tags.slice().sort((a: Tag, b: Tag): number => a.id - b.id)))
      // The database exporter orders labels by name, independently of ID.
      normalized.sort((a: LegacyProofTag, b: LegacyProofTag): number =>
        a.name === b.name ? a.id - b.id : (a.name < b.name ? -1 : 1))
      tagOrders.add(JSON.stringify(normalized))
      tagOrders.add(JSON.stringify(normalized.slice().reverse()))
    }
    const fileOrders: Set<string> = new Set<string>()
    const addFiles = (digests: string[]): void => {
      const values: string[] = files.map((entry: LibraryArchiveAttachment, index: number): string => {
        const file: Attachment = entry.attachment
        return JSON.stringify([file.id, file.fileName, file.isPrimary, digests[index]])
      })
      LibraryTransferService.legacyOrders(values, fileOrders)
      if (files.length > 1) fileOrders.add(JSON.stringify(values.slice().sort()))
    }
    const lower: string[] = files.map((entry: LibraryArchiveAttachment): string =>
      LibraryTransferService.legacyDigest(entry, session))
    addFiles(files.map((entry: LibraryArchiveAttachment, i: number): string => entry.sha256 || lower[i]))
    if (files.length) {
      addFiles(lower)
      const upper: string[] = lower.map((value: string): string => value.toUpperCase())
      const pad = (value: string): string => ' ' + value + ' '
      const leading = (value: string): string => ' ' + value
      const trailing = (value: string): string => value + ' '
      for (const form of [upper, lower.map(pad), upper.map(pad), lower.map(leading), lower.map(trailing),
        upper.map(leading), upper.map(trailing)]) {
        addFiles(form)
        if (files.length < 2 || files.length > (form === upper ? 8 : 3)) continue
        for (let i: number = 0; i < files.length; i++) {
          const mixed: string[] = lower.slice()
          mixed[i] = form[i]
          addFiles(mixed)
          if (form === upper && files.length === 3) {
            const inverse: string[] = upper.slice()
            inverse[i] = lower[i]
            addFiles(inverse)
          }
        }
      }
    }
    const key: string = JSON.stringify(LibraryTransferService.legacyRecordKey(record))
    const collectionOrders: Set<string> = new Set<string>()
    LibraryTransferService.legacyOrders(record.collectionIds ?? [], collectionOrders)
    if (record.collectionIds?.length > 1) {
      collectionOrders.add(JSON.stringify(record.collectionIds.slice().sort((a: number, b: number): number => a - b)))
    }
    const tail: string = JSON.stringify([record.noteRevisions ?? [], record.annotationsJson ?? '[]',
      record.annotationsModifiedTime ?? 0, record.readingState ?? null]).slice(1)
    // Keep recovery work bounded even for an archive with a large annotation
    // history and no matching receipt. An uncertain parent stays separate.
    let remaining: number = 16 * 1024 * 1024
    // Try all note orders with the supplied digest spelling first. A long
    // note must not spend the budget on padded SHA variants before reversal.
    for (const fileOrder of fileOrders) {
      for (const collections of collectionOrders) {
        for (const tagOrder of tagOrders) {
          for (const noteOrder of noteOrders) {
            if (remaining <= 0) return ''
            const serialized: string = '[' + [key, noteOrder, fileOrder, collections, tagOrder, tail].join(',')
            remaining -= serialized.length
            const hash: string = await Sha256Compat.hashString(serialized)
            if (hash === canonical) continue
            const value: string = receipts.get(hash) ?? ''
            if (value) return value
          }
        }
      }
    }
    return ''
  }

  private static async rememberLegacyDoi(record: LibraryArchiveItem, row: LiteratureItem,
    session: ImportSessionState): Promise<void> {
    if (!row.link.trim() || row.link.trim() !== record.item.link?.trim()) return
    const replay: string = DBHelper.archiveReplayKey(LibraryTransferService.normalizeImportedItem(record.item))
    if (!replay) return
    session.archiveReplays.set('legacySeen:' + row.id + ':scope:' + Sha256Compat.hashSmallStringSync(replay), '1')
    const proof: string = await LibraryTransferService.legacyProof(record, session)
    if (proof) session.archiveReplays.set('legacySeen:' + row.id + ':doi:' + proof, row.doi)
  }

  // Notes have an independent modification clock. A matching creation
  // time and body survive clock-only edits. A changed body additionally
  // needs a verified primary, and cannot override a conflicting same clock.
  private static legacyNoteMatch(note: Note, notes: Note[], primary: boolean): boolean {
    // Missing dates are generated on import. Compare the exact text to
    // detect unrelated notes, without using it alone to claim an owner.
    if (!(note.dateAdded > 0)) return notes.some((local: Note): boolean => local.content === note.content)
    const created: Note[] = notes.filter((local: Note): boolean => local.dateAdded === note.dateAdded)
    if (!created.length) return false
    const exact: Note[] = created.filter((local: Note): boolean => local.dateModified === note.dateModified)
    if (exact.length) return exact.some((local: Note): boolean => local.content === note.content)
    return created.some((local: Note): boolean => local.content === note.content) ||
      (primary && note.dateModified > 0 && created.some((local: Note): boolean => local.dateModified > 0))
  }

  private static async legacyChildrenMatch(record: LibraryArchiveItem, id: number, session: ImportSessionState,
    context: common.UIAbilityContext, allowEdit: boolean = false, numbered: boolean = false): Promise<boolean> {
    if (!await LibraryTransferService.knownLegacyRelations(record, id)) return false
    if (!record.notes?.length) {
      // Only a previously bound source number may corroborate a record
      // carrying supplements alone. A shared file cannot select a parent.
      const supplements: boolean = numbered && !!record.attachments?.every(
        (entry: LibraryArchiveAttachment): boolean => entry.attachment?.isPrimary === false)
      return !!record.attachments?.length &&
        LibraryTransferService.knownLegacyAttachments(record, id, context, session, false, !supplements)
    }
    const primary: boolean = !!record.attachments?.some((entry: LibraryArchiveAttachment): boolean =>
      entry.attachment?.isPrimary !== false)
    const notes: Note[] = await DBHelper.queryNotesByArticleId(id)
    if (!record.notes.some((note: Note): boolean => note.dateAdded > 0 && !!note.content)) return false
    if (!record.notes.every((note: Note): boolean => (allowEdit || note.dateAdded > 0) && !!note.content &&
      (allowEdit ? LibraryTransferService.legacyNoteMatch(note, notes, primary) :
        notes.some((local: Note): boolean => local.content === note.content && local.dateAdded === note.dateAdded &&
          local.dateModified === note.dateModified)))) return false
    return !record.attachments?.length ||
      LibraryTransferService.knownLegacyAttachments(record, id, context, session, false, primary)
  }

  private static legacyOwner(record: LibraryArchiveItem, session: ImportSessionState, context: common.UIAbilityContext):
    (id: number, check: string) => Promise<boolean> {
    const source: number = record.sourceId || record.item.id
    let proof: string | undefined
    const historical: Map<string, string> = new Map<string, string>()
    const receiptValue = async (prefix: string): Promise<string> => {
      proof = proof ?? await LibraryTransferService.legacyProof(record, session)
      if (!proof) return ''
      const key: string = prefix + proof
      const value: string = session.archiveReplays.get(key) ?? await DBHelper.archiveHint(key)
      if (value) return value
      // Read older order-sensitive receipts as well. A successful replay
      // writes the canonical form at commit.
      if (!historical.has(prefix)) {
        historical.set(prefix, await LibraryTransferService.historicalLegacyReceipt(record, session, prefix, proof))
      }
      return historical.get(prefix) ?? ''
    }
    return async (id: number, check: string): Promise<boolean> => {
      if (check === 'proof') {
        const prefix: string = LibraryTransferService.legacySourceKey(record.item) + ':copy:'
        return await receiptValue(prefix) === String(id)
      }
      if (check === 'children') return LibraryTransferService.legacyChildrenMatch(record, id, session, context, true)
      const key: string = 'legacyRow:' + id
      const previous: string = session.archiveReplays.get(key) ?? await DBHelper.archiveHint(key)
      if (previous && source > 0 && previous !== String(source)) return false
      if (check === 'numbered') {
        return source > 0 && previous === String(source) &&
          LibraryTransferService.legacyChildrenMatch(record, id, session, context, true, true)
      }
      // A citation alone cannot distinguish two anonymous works either.
      // Check their children before claiming the first bare receipt.
      if (check === 'same' && (!source || !previous) && (record.notes?.length || record.attachments?.length)) {
        const marker: string = 'legacyCopy:' + id
        if ((session.archiveReplays.get(marker) ?? await DBHelper.archiveHint(marker)) ===
          LibraryTransferService.legacyMarker(record.item)) {
          // A verified anonymous input can outlive an edit to the local
          // PDF. Only this exact receipt can bypass the sibling checks.
          if (!source && !previous) {
            const prefix: string = LibraryTransferService.legacySourceKey(record.item) + ':copy:'
            if (await receiptValue(prefix) === String(id)) return true
          }
          const localFiles: Attachment[] = record.attachments?.length ? await DBHelper.queryAttachmentsByItemId(id) : []
          const primary: boolean = !!record.attachments?.some((entry: LibraryArchiveAttachment): boolean =>
            !!entry.attachment && entry.attachment.isPrimary !== false) &&
            localFiles.some((file: Attachment): boolean => file.isPrimary)
          const supplements: boolean = !record.notes?.length && localFiles.length > 0 &&
            !!record.attachments?.every((entry: LibraryArchiveAttachment): boolean => entry.attachment?.isPrimary === false)
          if ((primary || supplements) &&
            !await LibraryTransferService.knownLegacyAttachments(record, id, context, session, false, primary)) {
            return false
          }
          const populated = (note: Note): boolean => !!note.content?.trim()
          const incoming: Note[] = (record.notes ?? []).filter(populated)
          if (incoming.length) {
            const notes: Note[] = (await DBHelper.queryNotesByArticleId(id)).filter(populated)
            let unmatched: boolean = false
            for (const note of incoming) {
              if (LibraryTransferService.legacyNoteMatch(note, notes, primary)) continue
              unmatched = true
              if (notes.some((local: Note): boolean =>
                local.dateAdded === note.dateAdded && local.dateModified === note.dateModified)) return false
            }
            // A revision can add notes in either direction. A common note
            // cannot join two anonymous works with independent notes on both.
            if (unmatched && notes.some((local: Note): boolean =>
              !LibraryTransferService.legacyNoteMatch(local, incoming, primary))) return false
          }
          // Record this before copying any incoming children onto the owner.
          // A sibling may have overwritten the unnumbered parent receipt.
          if (primary && source > 0 && !previous) session.verifiedLegacyParents.add(id)
        }
      }
      if (check === 'same') return true
      // Only a known number on both sides proves a change of publication
      // type. An omitted type is a partial update, not a conflicting value.
      if (check === 'type' || check === 'doi') {
        if (check === 'type' && (!record.item.itemType?.trim() || (source > 0 && previous === String(source)))) return true
        // A prior accepted DOI match is valid only on its original owner
        // and for that same input, even if the local type has since changed.
        const row: LiteratureItem | null = await DBHelper.queryLiteratureItemById(id)
        if (!row?.doi || row.deletedAt) return false
        const doi: string = await receiptValue('legacySeen:' + id + ':doi:')
        if (doi) return doi === row.doi
        if (check === 'doi' || !proof) return false
        // Earlier versions stored only the URL, citation and revision clock.
        // Require independent children before upgrading that evidence. Never
        // downgrade an already scoped revision when the new proof differs.
        if (!record.notes?.length || (record.item.summary ?? '') !== (row.summary ?? '') ||
          (record.item.keywords ?? '') !== (row.keywords ?? '') ||
          !(record.item.dateAdded > 0 && record.item.dateAdded === row.dateAdded &&
          record.item.dateModified > 0 && record.item.dateModified < row.dateModified)) return false
        const replay: string = DBHelper.archiveReplayKey(LibraryTransferService.normalizeImportedItem(record.item))
        if (!replay || await DBHelper.archiveHint(replay) !== id + '\n' + row.doi) return false
        const scope: string = 'legacySeen:' + id + ':scope:' + Sha256Compat.hashSmallStringSync(replay)
        if (session.archiveReplays.has(scope) || await DBHelper.archiveHint(scope)) return false
        return LibraryTransferService.legacyChildrenMatch(record, id, session, context)
      }
      if (check === 'replay' && (!source || !previous)) {
        // The caller already proved this exact revision has one owner.
        // Restoring an old row number must not orphan the earlier URL-less
        // edition. Do not extend this exception to a new link candidate.
        const receipt: string = 'legacyCopy:' + id
        const original: string = session.archiveReplays.get(receipt) ?? await DBHelper.archiveHint(receipt)
        return !!original && original.split('\n')[0] === String(record.item.dateAdded ?? 0)
      }
      if (source > 0 || previous) {
        if (previous !== String(source)) return false
        if (record.item.dateAdded > 0) return true
        const receipt: string = 'legacyCopy:' + id
        const original: string = session.archiveReplays.get(receipt) ?? await DBHelper.archiveHint(receipt)
        return original.startsWith('0\n')
      }
      // An unnumbered revision needs the original import marker as well
      // as the complete citation and creation time checked by the caller.
      const marker: string = 'legacyCopy:' + id
      const copy: string = session.archiveReplays.get(marker) ?? await DBHelper.archiveHint(marker)
      // A receipt for an earlier record in this batch may not have
      // reached the database yet.
      const replay: string = LibraryTransferService.legacyRecordKey(record)
      const known: string = session.archiveReplays.get(replay) ?? await DBHelper.archiveHint(replay)
      return !!record.item.author?.trim() && !!record.item.year && record.item.dateAdded > 0 &&
        !!copy && copy.split('\n')[0] === String(record.item.dateAdded) &&
        (known === String(id) || Number(copy.split('\n')[1]) !== record.item.dateModified)
    }
  }

  private static legacyMarker(item: LiteratureItem): string {
    const description: string = JSON.stringify([item.itemType ?? 'journalArticle', item.summary ?? '', item.keywords ?? ''])
    return String(item.dateAdded ?? 0) + '\n' + String(item.dateModified ?? 0) + '\n' +
      Sha256Compat.hashSmallStringSync(description)
  }

  private static async rememberLegacySource(record: LibraryArchiveItem, id: number, session: ImportSessionState,
    current: boolean): Promise<void> {
    const key: string = LibraryTransferService.legacyRecordKey(record)
    const source: number = record.sourceId || record.item.id
    const numbered: boolean = Number.isSafeInteger(source) && source > 0
    const base: string = numbered ? LibraryTransferService.legacySourceKey(record.item) : key
    const owners: Set<number> = session.legacyOwners.get(base) ?? new Set<number>()
    owners.add(id)
    session.legacyOwners.set(base, owners)
    if (!numbered) {
      const proof: string = await LibraryTransferService.legacyProof(record, session)
      if (proof) session.archiveReplays.set(base + ':copy:' + proof, String(id))
    }
    // Older installs retained exact revisions but no source number. An
    // exact replay can restore that association without changing the owner.
    let recovered: boolean = false
    if (!current && numbered && !session.archiveReplays.has('legacyRow:' + id) &&
      !await DBHelper.archiveHint('legacyRow:' + id)) {
      recovered = session.verifiedLegacyParents.has(id) ||
        (session.archiveReplays.get(key) ?? await DBHelper.archiveHint(key)) === String(id) ||
        (session.archiveReplays.get(base) ?? await DBHelper.archiveHint(base)) === String(id)
      if (!recovered) {
        // The bare parent key is shared. Its exact earlier children can
        // still establish the source number after a sibling overwrote it.
        const proof: string = await LibraryTransferService.legacyProof(record, session, true)
        const receipt: string = base + ':copy:' + proof
        recovered = !!proof && (session.archiveReplays.get(receipt) ?? await DBHelper.archiveHint(receipt)) === String(id)
      }
    }
    session.archiveReplays.set(key, String(id))
    if (current) session.archiveReplays.set('legacyCopy:' + id, LibraryTransferService.legacyMarker(record.item))
    // Archive-local row numbers alone cannot establish ownership.
    if (numbered && (current || recovered)) session.archiveReplays.set('legacyRow:' + id, String(source))
  }

  // Remember each revision, without converting a weak URL match into
  // a permanent binding for an unrelated DOI or creation date.
  private static async sameLegacyParent(source: LiteratureItem, snapshot: MergedItemSnapshot | null,
    session: ImportSessionState): Promise<boolean> {
    const before: LiteratureItem | null = snapshot?.itemBefore ?? null
    if (!before || before.doi) return false
    const normalized: LiteratureItem = LibraryTransferService.normalizeImportedItem(source)
    if (LibraryTransferService.importIdentity(source) !== LibraryTransferService.importIdentity(before)) {
      // An accepted revision can fill missing fields in either order. The
      // resulting citation must retain every supplied value from both rows.
      const after: LiteratureItem = snapshot?.itemAfter ?? before
      if (after.doi || !after.title?.trim() || (!after.author?.trim() && !after.year) ||
        before.itemType !== normalized.itemType || after.itemType !== normalized.itemType ||
        (!normalized.link.trim() && (!before.title.trim() || !normalized.title.trim()))) return false
      const fields: string[] = LibraryTransferService.citationParts(after)
      for (const row of [before, normalized]) {
        if ((row.link.trim() && row.link.trim() !== after.link.trim()) || (row.year && row.year !== after.year) ||
          (row.title.trim() && LibraryTransferService.normalizeText(row.title) !== LibraryTransferService.normalizeText(after.title)) ||
          (row.author.trim() && LibraryTransferService.normalizeText(row.author) !== LibraryTransferService.normalizeText(after.author))) return false
        if (LibraryTransferService.citationParts(row).some((value: string, index: number): boolean =>
          !!value && fields[index] !== value)) return false
      }
      const receipt: string = 'legacyCopy:' + before.id
      if (!session.archiveReplays.has(receipt) && !await DBHelper.archiveHint(receipt)) return false
    }
    if (source.dateAdded > 0) return before.dateAdded === source.dateAdded
    // A restore assigns a local creation time to undated rows. Only the
    // original receipt can show that this owner came from an undated copy.
    const key: string = 'legacyCopy:' + before.id
    const previous: string = session.archiveReplays.get(key) ?? await DBHelper.archiveHint(key)
    return previous.startsWith('0\n') && before.itemType === normalized.itemType &&
      source.dateModified > 0
  }

  private static remappedFileKey(id: number, sourceId: string, digest: string): string {
    return 'legacyAttachment:' + id + ':' + Sha256Compat.hashSmallStringSync(JSON.stringify([sourceId, digest]))
  }

  private static async knownLegacyAttachments(record: LibraryArchiveItem, id: number,
    context: common.UIAbilityContext, session: ImportSessionState, sameSource: boolean,
    requirePrimary: boolean = false): Promise<boolean> {
    const files: Attachment[] = await DBHelper.queryAttachmentsByItemId(id)
    // Older backups may not mark a primary explicitly. Use the same
    // first eligible attachment as importAttachments, never a shared supplement.
    const primary: LibraryArchiveAttachment | undefined = record.attachments?.find(
      (entry: LibraryArchiveAttachment): boolean => entry.attachment?.isPrimary === true) ??
      record.attachments?.find((entry: LibraryArchiveAttachment): boolean => entry.attachment?.isPrimary !== false)
    if (requirePrimary && (!primary || files.filter((local: Attachment): boolean => local.isPrimary).length !== 1)) return false
    for (const entry of record.attachments ?? []) {
      if (!entry.attachment) return false
      const anchor: boolean = requirePrimary && entry === primary
      if (requirePrimary && !anchor && entry.attachment.isPrimary === true) return false
      const file: Attachment | undefined = files.find((local: Attachment): boolean => local.id === entry.attachment.id)
      const digest: string = LibraryTransferService.legacyDigest(entry, session)
      // Device-local IDs can rotate across any number of attachments.
      // A collision is not a match. Verify the uniquely named file in the
      // requested role, including its current bytes, on this parent only.
      if (requirePrimary && file && digest && entry.attachment.fileName &&
        (!!file.isPrimary !== anchor || file.fileName !== entry.attachment.fileName &&
          files.some((local: Attachment): boolean => !!local.isPrimary === anchor &&
            local.fileName === entry.attachment.fileName))) {
        const byName: Attachment[] = files.filter((local: Attachment): boolean =>
          !!local.isPrimary === anchor && local.fileName === entry.attachment.fileName &&
          (!local.promotionDigest || local.promotionDigest === digest))
        if (byName.length !== 1 || !await LibraryTransferService.findMatchingAttachmentIdByContent(
          byName, digest, context, entry.attachment, entry.attachment.fileSize)) return false
        continue
      }
      if ((!entry.attachment.id && !anchor) || !digest) {
        // Older supplements can omit either field. They cannot establish
        // ownership, but a separate verified primary can. The importer
        // computes their actual digest and assigns any missing ID.
        if (requirePrimary && !anchor && !file?.isPrimary) continue
        return false
      }
      if (!file) {
        // A collision during restore can allocate a new local ID. Reuse
        // only bytes verified on this parent, never the foreign ID owner.
        const key: string = LibraryTransferService.remappedFileKey(id, entry.attachment.id, digest)
        const mapped: string = entry.attachment.id ? session.archiveReplays.get(key) ?? await DBHelper.archiveHint(key) : ''
        // A newly added supplement has no receipt. Its bytes will still
        // be checked by the importer before any file is accepted.
        if (requirePrimary && !anchor && !mapped) continue
        // The pre-upgrade ID owner may since have been purged. In that case
        // require the original filename in addition to the parent and bytes.
        if (!mapped && !sameSource && !anchor) return false
        // The archive may have regenerated or omitted a device-local ID.
        // Require a unique primary with the same name and current bytes.
        const requireName: boolean = !mapped && (!sameSource || !entry.attachment.id ||
          !await DBHelper.queryAttachmentById(entry.attachment.id))
        const candidates: Attachment[] = files.filter((local: Attachment): boolean =>
          (!anchor || local.isPrimary) &&
          (!mapped || mapped === local.id) && (!requireName || (!!local.fileName && local.fileName === entry.attachment.fileName)) &&
          (!local.promotionDigest || local.promotionDigest === digest))
        if (!await LibraryTransferService.findMatchingAttachmentIdByContent(candidates, digest, context,
          entry.attachment, entry.attachment.fileSize)) return false
        continue
      }
      if (anchor && !file.isPrimary) return false
      if (file.promotionDigest && file.promotionDigest !== digest) return false
      // The pinned digest describes the bytes at promotion. The file may
      // have changed since then, even if its ID and size are unchanged.
      const path: string = StorageService.resolveAttachmentPath(file, context, true)
      if (!path || await StorageService.sha256File(path, true) !== digest) return false
    }
    return true
  }

  // Old receipts do not encode source row IDs. Ask only for a single
  // ambiguous candidate after the SQL cursor has closed. Background sync
  // cannot make that decision and keeps independent copies.
  private static async resolveLegacyType(session: ImportSessionState, item: LiteratureItem,
    record: LibraryArchiveItem): Promise<number> {
    const id: number = session.uncertainParent
    session.uncertainParent = 0
    if (id <= 0 || !session.decideType) return 0
    const row: LiteratureItem | null = await DBHelper.queryLiteratureItemById(id)
    if (!row || row.deletedAt || row.doi || await DBHelper.hasArticleChat(id) ||
      LibraryTransferService.importIdentity(row) !== LibraryTransferService.importIdentity(item)) return 0
    const label = (work: LiteratureItem): string =>
      (work.itemType + ' ' + (work.summary ?? '').trim()).substring(0, 100)
    const revision: string = LibraryTransferService.legacyMarker(row)
    if (!await session.decideType(item.title, label(row), label(item))) return 0
    const current: LiteratureItem | null = await DBHelper.queryLiteratureItemById(id)
    if (!current || current.deletedAt || current.doi || LibraryTransferService.legacyMarker(current) !== revision ||
      LibraryTransferService.importIdentity(current) !== LibraryTransferService.importIdentity(item) ||
      await DBHelper.hasArticleChat(id)) return 0
    const source: number = record.sourceId || record.item.id
    if (Number.isSafeInteger(source) && source > 0) session.archiveReplays.set('legacyRow:' + id, String(source))
    return id
  }

  // The caller already checked the complete citation and excluded chats.
  // A shared (or missing) creation time alone cannot identify a replay.
  private static legacyMatcher(record: LibraryArchiveItem, session: ImportSessionState, context: common.UIAbilityContext):
    (id: number, marker: string, modified: number, allowRevision: boolean, allowChildren: boolean,
      sameType: boolean) => Promise<boolean> {
    session.uncertainParent = 0
    return async (id: number, marker: string, modified: number, allowRevision: boolean,
      allowChildren: boolean, sameType: boolean): Promise<boolean> => {
      const source: LiteratureItem = record.item
      const sourceId: number = record.sourceId || source.id
      const key: string = 'legacyRow:' + id
      const previous: string = session.archiveReplays.get(key) ?? await DBHelper.archiveHint(key)
      const sameSource: boolean = sourceId > 0 && previous === String(sourceId)
      if (sourceId > 0 && previous && !sameSource) return false
      // The unmarked-copy fallback must not identify a different publication
      // by a shared note if this row already has a known archive parent.
      if (!marker) {
        const receipt: string = 'legacyCopy:' + id
        const stored: string = session.archiveReplays.get(receipt) ?? await DBHelper.archiveHint(receipt)
        if (stored && !sameType && !allowRevision) return false
        marker = stored
      }
      if (marker) {
        if (marker.split('\n')[0] !== String(source.dateAdded ?? 0)) return false
        const revision: string = LibraryTransferService.legacyMarker(source)
        if (marker === revision || await DBHelper.archiveHint(
          'legacySeen:' + id + ':' + Sha256Compat.hashSmallStringSync(revision)) === '1') return true
      }
      const unknownTypeChange: boolean = !sameType && !!marker && !sameSource
      if (unknownTypeChange && !record.notes?.length) return false
      // Revisions can arrive in either order. Only an untouched marked
      // parent supports this inference. An unseen older version carrying
      // children still needs independent evidence for every child.
      const noOtherRelations: boolean = !record.tags?.length && !record.collectionIds?.length && !record.noteRevisions?.length &&
        !record.readingState && !record.annotationsModifiedTime && (!record.annotationsJson || record.annotationsJson === '[]')
      const metadataOnly: boolean = noOtherRelations && !record.notes?.length && !record.attachments?.length
      const revisionMatch: boolean = allowRevision && source.dateAdded > 0 && modified > 0 && source.dateModified > 0 &&
        Number(marker.split('\n')[1]) === modified && source.dateModified !== modified
      // Do not turn a change of publication type into a permanent owner
      // binding merely because the metadata arrived before its children.
      if (revisionMatch && metadataOnly) return sameType
      const newer: boolean = revisionMatch && source.dateModified > modified
      if (newer && allowChildren && sameType) return true
      // The exact numbered source, untouched parent and verified files
      // identify the edition independently of its editable child records.
      if (sameType && sameSource && record.attachments?.length && allowRevision && marker) {
        const parts: string[] = marker.split('\n')
        let untouched: boolean = Number(parts[1]) === modified
        if (parts[1] === '0') {
          // A restore assigns a local modification clock when the archive
          // had none. Check the original description before using its PDF.
          const current: LiteratureItem | null = await DBHelper.queryLiteratureItemById(id)
          if (!current || current.deletedAt || current.doi) return false
          untouched = LibraryTransferService.legacyMarker(current).split('\n')[2] === parts[2]
        }
        if (untouched) {
          if (revisionMatch && await LibraryTransferService.knownLegacyAttachments(record, id, context, session, true)) return true
          // Tied or missing creation clocks and previously unseen supplements
          // require the actual primary bytes on this exact numbered owner.
          return LibraryTransferService.knownLegacyAttachments(record, id, context, session, true, true)
        }
        // A local edit rules out the shortcut, but an older backup can
        // still corroborate every relation, file and note below.
      }
      // Shared notes can corroborate an older backup, but do not grant
      // permission to replace a different or locally revised parent.
      if ((!newer && source.dateModified >= modified) || (!sameType && !allowChildren)) return false
      // An untouched marked revision and a common note can corroborate an
      // edit even when the PDF state advanced. Reading and annotation clocks
      // are merged independently. Unmarked copies still require exact data.
      const withPdfChanges: boolean = revisionMatch && sameType && !record.collectionIds?.length &&
        !record.noteRevisions?.length && !!record.notes?.length && !record.tags?.length
      if (!noOtherRelations && !withPdfChanges && !await LibraryTransferService.knownLegacyRelations(record, id)) return false
      if (record.attachments?.length &&
        !await LibraryTransferService.knownLegacyAttachments(record, id, context, session, sameSource)) return false
      // Older versions never wrote a marker. Confirm an existing child
      // independently instead of assigning the import by timestamp.
      if (record.notes?.length) {
        const notes: Note[] = await DBHelper.queryNotesByArticleId(id)
        const shared: (n: Note) => boolean = (n: Note): boolean => n.dateAdded > 0 && !!n.content &&
          notes.some((local: Note): boolean => local.content === n.content &&
            local.dateAdded === n.dateAdded && local.dateModified === n.dateModified)
        if (unknownTypeChange) {
          if (!revisionMatch) return false
          const matchingClocks: boolean = record.notes.every((n: Note): boolean => n.dateAdded > 0 &&
            notes.some((local: Note): boolean => local.dateAdded === n.dateAdded && local.dateModified === n.dateModified))
          if (!matchingClocks) return false
          if (!record.attachments?.length || !record.notes.every(shared)) {
            session.uncertainParent = session.uncertainParent === 0 ? id : -1
            return false
          }
        }
        // A newer keyword edit may carry new notes alongside an unchanged
        // one. A type edit needs a matching note clock and stable keywords.
        if (newer) {
          if (sameType) return record.notes.some(shared)
          return allowChildren && record.notes.some((n: Note): boolean => n.dateAdded > 0 &&
            notes.some((local: Note): boolean => local.dateAdded === n.dateAdded && local.dateModified === n.dateModified))
        }
        if (!record.notes.every(shared)) return false
      }
      return !!record.attachments?.length || !!record.notes?.length
    }
  }

  private static async knownLegacyRelations(record: LibraryArchiveItem, id: number): Promise<boolean> {
    if (record.tags?.length || record.collectionIds?.length || record.noteRevisions?.length) return false
    if (record.annotationsModifiedTime || (record.annotationsJson && record.annotationsJson !== '[]')) {
      const incoming: PdfAnnotationSnapshot | null = LibraryTransferService.incomingAnnotations(record, id)
      const local: PdfAnnotationSnapshot | null = await DBHelper.queryPdfAnnotationSnapshot(id)
      if (!incoming || !local || local.modifiedTime !== incoming.modifiedTime ||
        PdfAnnotationSnapshot.annotationKey(LibraryTransferService.localAnnotationPayload(local.annotationsJson)) !==
        PdfAnnotationSnapshot.annotationKey(incoming.annotationsJson)) return false
    }
    const state: PdfReadingState | null = record.readingState
    if (state) {
      const local: PdfReadingState | null = await DBHelper.queryPdfReadingState(id)
      if (!local || state.lastReadTime <= 0 || state.lastReadTime !== local.lastReadTime ||
        (state.currentPage ?? 0) !== (local.currentPage ?? 0) || (state.totalPages ?? 0) !== (local.totalPages ?? 0) ||
        (state.zoomScale || 1) !== (local.zoomScale || 1) || (state.viewMode || 'continuous') !== (local.viewMode || 'continuous') ||
        (state.fitMode || 'width') !== (local.fitMode || 'width')) return false
    }
    return true
  }

  private static archiveLinkGroup(item: LiteratureItem, withLink: boolean = false): string {
    const fields: string[] = [LibraryTransferService.normalizeText(item.title ?? ''), (item.year ?? 0).toString(),
      LibraryTransferService.normalizeText(item.author ?? '')]
    if (withLink) fields.push((item.link ?? '').trim())
    return JSON.stringify(fields)
  }

  private static citationCohort(item: LiteratureItem): string {
    return 'created:' + (item.dateAdded ?? 0) + ':' + LibraryTransferService.archiveLinkGroup(item, true)
  }

  private static ownerLabel(row: LiteratureItem): string {
    return [row.title?.slice(0, 100), row.author?.slice(0, 50), row.year ? String(row.year) : '',
      row.pages, row.doi || row.link].filter((value: string): boolean => !!value).join(' · ').slice(0, 240)
  }

  // A displaced owner can have a corrected author, year, URL or title.
  // A different article whose last revision predates this ZIP cannot
  // have relinquished its address afterwards. Restore times are synthetic.
  private static async hasRelayPeer(item: LiteratureItem, ownerId: number,
    pending?: Map<string, string>, review?: string[]): Promise<boolean> {
    const author: string = LibraryTransferService.normalizeText(item.author ?? '')
    const title: string = LibraryTransferService.normalizeText(item.title ?? '')
    const link: string = (item.link ?? '').trim()
    const address: string = await Sha256Compat.hashString(LibraryTransferService.publicItemIdentity(item))
    const disputeKey: string = 'relayDispute:' + address
    const dispute: string = pending?.get(disputeKey) ?? await DBHelper.archiveHint(disputeKey)
    const ownerKey: string = 'artifactOwner:' + address
    const owner: string = pending?.get(ownerKey) ?? await DBHelper.archiveHint(ownerKey)
    const reported: boolean = dispute === 'reported:' + owner
    const explicit: boolean = reported || dispute === 'relayed:' + owner
    const undated: boolean = dispute === 'undated:' + owner
    for (const peer of await DBHelper.citationPeers(item, false, true, explicit, undated)) {
      if (peer.id === ownerId || (peer.dateModified > 0 && peer.dateModified < item.dateModified)) continue
      // Old relays could rewrite every visible field, including the DOI.
      // Their first receipt may therefore describe only the new address.
      const sameAuthor: boolean = author === LibraryTransferService.normalizeText(peer.author ?? '')
      const sameYear: boolean = item.year === peer.year
      const sameLink: boolean = link === (peer.link ?? '').trim()
      const sameTitle: boolean = title === LibraryTransferService.normalizeText(peer.title ?? '')
      // Older relays stamped both undated works with the same restore
      // time. A receipt issued after a rename only proves the new address.
      const sharedRestore: boolean = item.dateAdded > item.dateModified && peer.dateAdded === item.dateAdded
      const sharedAuthor: boolean = sameAuthor && !!author
      const sharedYear: boolean = sameYear && !!item.year
      const unlinked: boolean = !link && sameLink
      // An old peer whose creation predates the package could have
      // relinquished its address even if the relay lost the dispute flag.
      const predates: boolean = undated && peer.dateAdded > 0 && peer.dateAdded <= item.dateModified
      if ((explicit || predates) && peer.dateModified > 0 && !await LibraryTransferService.hasInitialAddress(
        await Sha256Compat.hashString(LibraryTransferService.publicItemIdentity(peer)), pending)) {
        if (!review || reported || sameTitle || sharedAuthor || (sameLink && !!link)) return true
        review.push(LibraryTransferService.ownerLabel(peer))
        continue
      }
      // Publication year alone does not establish a competing claim.
      // A DOI, or an independently attested initial address, distinguishes
      // unrelated papers even when the publisher omitted pagination.
      if (sharedYear && !sharedAuthor && !sameTitle && !sameLink && !!author && peer.author?.trim()) {
        if (peer.doi?.trim()) continue
        const address: string = await Sha256Compat.hashString(LibraryTransferService.publicItemIdentity(peer))
        if (await LibraryTransferService.hasInitialAddress(address, pending)) continue
      }
      // Descriptions may be supplied independently on two works in the same
      // restore. Check their original addresses and publication locations.
      if (sharedRestore && (sameTitle || (sameLink && !!link) ||
        ((sharedAuthor || sharedYear) && (unlinked || !sharedAuthor || !sharedYear)))) return true
      if (sameTitle && (sameAuthor || sameYear || (sameLink && !!link))) return true
      if (sameLink && !!link && (sameAuthor || sameYear)) return true
      if (unlinked && (sameTitle || (sharedAuthor && sharedYear))) return true
      if (!sharedAuthor && !sharedYear && !sameTitle && !(sameLink && link)) {
        // With all citation anchors gone a missing receipt alone is not
        // evidence of a move. Keep a dispute when both keyword sets were
        // populated and diverged on an otherwise untraceable old relay.
        if (!item.keywords?.trim() || !peer.keywords?.trim() || item.keywords === peer.keywords) continue
        if (await LibraryTransferService.hasInitialAddress(
          await Sha256Compat.hashString(LibraryTransferService.publicItemIdentity(peer)), pending)) continue
        return true
      }
      if (!unlinked && sharedAuthor && sharedYear && (!link || !peer.link?.trim())) return true
      // A later restore time alone is not a dispute. Require a distinct
      // location AND a verified first address of the peer.
      if (!LibraryTransferService.separatePublication(item, peer)) return true
      const digest: string = await Sha256Compat.hashString(LibraryTransferService.publicItemIdentity(peer))
      const key: string = 'artifactFirst:' + digest
      const first: string = pending?.get(key) ?? await DBHelper.archiveHint(key)
      if (!first.startsWith('verified:')) return true
      // When both title and URL changed, the old exporter could attest
      // only to the new address. Separate insertion times (even far apart)
      // are not evidence that the peer never owned the disputed ZIP.
      if (!await LibraryTransferService.hasInitialAddress(digest, pending)) return true
    }
    return false
  }

  private static async hasInitialAddress(digest: string, pending?: Map<string, string>): Promise<boolean> {
    const ownerKey: string = 'artifactOwner:' + digest
    const owner: string = pending?.get(ownerKey) ?? await DBHelper.archiveHint(ownerKey)
    if (!owner) return false
    const key: string = 'artifactInitial:' + owner
    return (pending?.get(key) ?? await DBHelper.archiveHint(key)) === digest
  }

  private static separatePublication(a: LiteratureItem, b: LiteratureItem): boolean {
    const left: string[] = LibraryTransferService.citationParts(a)
    const right: string[] = LibraryTransferService.citationParts(b)
    if (!left.length || !right.length) return false
    for (const index of [0, 1, 2, 4, 5]) {
      if (left[index] && right[index] && left[index] !== right[index]) return true
    }
    // Keep overlapping and adjacent page numbers ambiguous, including
    // off-by-one corrections between printed and electronic pagination.
    const pages = (text: string): number[] => {
      const match: RegExpMatchArray | null = text.match(/^(\d+)(?:\s*[-–—]\s*(\d+))?$/)
      if (!match) return []
      const start: number = Number(match[1])
      const end: number = Number(match[2] ?? match[1])
      return start > 0 && start <= end && Number.isSafeInteger(end) ? [start, end] : []
    }
    const x: number[] = pages(left[3])
    const y: number[] = pages(right[3])
    return !!x.length && !!y.length && (x[1] + 1 < y[0] || y[1] + 1 < x[0])
  }

  private static indexArchiveLink(item: LiteratureItem, links: Map<string, string>, distinct: Set<string>): void {
    // Different URLs prevent a title-only merge. Only require the DOI to
    // match too when the archive itself has distinct works at the same URL.
    const group: string = LibraryTransferService.archiveLinkGroup(item)
    const address: string = LibraryTransferService.archiveLinkGroup(item, true)
    const doi: string = LibraryTransferService.normalizeDoi(item.doi ?? '')
    // Reserve strong identifiers before processing any weaker link match.
    if (doi) distinct.add('doi:' + doi)
    if (!doi && (item.author?.trim() || item.year)) {
      // Preflight both orders before treating a legacy record as unique.
      const cohort: string = LibraryTransferService.citationCohort(item)
      const signature: string = LibraryTransferService.citationSignature(item)
      if (links.has(cohort) && links.get(cohort) !== signature) distinct.add(cohort)
      else links.set(cohort, signature)
    }
    if (links.has(group) && links.get(group) !== address) distinct.add(group)
    else links.set(group, address)
    if (links.has(address) && links.get(address) !== doi) distinct.add(address)
    else links.set(address, doi)
  }

  private static citationParts(item: LiteratureItem): string[] {
    const parts: string[] = [item.publication, item.volume, item.issue, item.pages, item.publisher, item.conference]
      .map((field: string): string => LibraryTransferService.normalizeText(String(field ?? '')))
    return parts.some((field: string): boolean => !!field) ? parts : []
  }

  private static citationSignature(item: LiteratureItem): string {
    const parts: string[] = LibraryTransferService.citationParts(item)
    return parts.length ? JSON.stringify(parts) : ''
  }

  private static importIdentity(item: LiteratureItem): string {
    const doi: string = LibraryTransferService.normalizeDoi(item.doi ?? '')
    if (doi.length > 0) return 'doi:' + doi
    const fields: string[] = [LibraryTransferService.normalizeText(item.title ?? ''), (item.year ?? 0).toString(),
      LibraryTransferService.normalizeText(item.author ?? ''), (item.link ?? '').trim()]
    fields.push(...LibraryTransferService.citationParts(item))
    // A restore assigns a local modification time. It must not change the
    // address, or collapse previously distinct records on the next export.
    if (!item.author?.trim() && !item.year) {
      fields.push(item.itemType ?? 'journalArticle', LibraryTransferService.normalizeText(item.summary ?? ''))
    }
    return JSON.stringify(fields)
  }

  private static itemIdentity(item: LiteratureItem): string {
    const doi: string = LibraryTransferService.normalizeDoi(item.doi ?? '')
    if (doi.length > 0) return 'doi:' + doi
    const title: string = LibraryTransferService.normalizeText(item.title ?? '')
    const author: string = LibraryTransferService.normalizeText(item.author ?? '').split(',')[0]
    const year: number = item.year ?? 0
    return 'meta:' + title + '|' + year.toString() + '|' + author
  }

  // DOI addresses remain unchanged. New metadata keys include all authors
  // and the source URL. Old first-author-only addresses are read-only.
  static publicItemIdentity(item: LiteratureItem): string {
    const key: string = LibraryTransferService.importIdentity(item)
    return key.startsWith('doi:') ? key : 'meta2:' + key
  }

  private static originAddress(key: string, origin: string): string {
    if (key.startsWith('doi:') && origin) return 'doi2:' + JSON.stringify([key, origin])
    if (!origin || !key.startsWith('meta2:')) return key
    const fields: string[] = JSON.parse(key.substring(6)) as string[]
    fields.push('origin:' + origin)
    return 'meta2:' + JSON.stringify(fields)
  }

  static async boundArtifactAddress(item: LiteratureItem): Promise<string> {
    const origin: string = await DBHelper.itemSyncOrigin(item.id)
    return origin ? LibraryTransferService.originAddress(LibraryTransferService.publicItemIdentity(item), origin) : ''
  }

  static async reserveArtifactAddress(item: LiteratureItem): Promise<string> {
    if (!item.id || item.doi?.trim() || !item.title?.trim()) return ''
    const origin: string = await DBHelper.ensureItemSyncKey(item.id)
    if (!DBHelper.validItemOrigin(origin)) return ''
    await DBHelper.reserveArtifactScope(item.id)
    return LibraryTransferService.originAddress(LibraryTransferService.publicItemIdentity(item), origin)
  }

  private static sparseHistory(hints: string[]): string {
    // Derived addresses are hints, not revisions. Relaying the same hints
    // after each edit must never evict a real version of the work.
    const observed: string[] = hints.filter((hint: string): boolean => !hint.startsWith('alias256:'))
    const variants: string[] = hints.filter((hint: string): boolean => hint.startsWith('alias256:'))
    if (observed.length > 33) observed.splice(1, observed.length - 33)
    if (variants.length > 32) variants.splice(1, variants.length - 32)
    return observed.concat(variants).join('\n')
  }

  private static archiveHashes(record: JsonlArchiveRecord): string[] | undefined {
    const hints: string[] = []
    const variants: string[] = Array.isArray(record.artifactDerivedHashes) && record.artifactDerivedHashes.length <= 32 ?
      record.artifactDerivedHashes : []
    for (const batch of [record.artifactPublicHashes, record.artifactHashes, record.artifactExtraHashes, record.artifactDerivedHashes]) {
      const derived: boolean = batch === record.artifactDerivedHashes
      if (!Array.isArray(batch) || batch.length > (derived || batch === record.artifactPublicHashes ? 32 : 16)) continue
      for (const hash of batch) {
        if (typeof hash !== 'string' || !/^[0-9a-f]{64}$/.test(hash) || (!derived && variants.includes(hash))) continue
        const hint: string = (derived ? 'alias256:' : 'sha256:') + hash
        if (!hints.includes(hint)) hints.push(hint)
      }
    }
    return hints.length ? hints : undefined
  }

  // A sparse work may have been published while it shared a citation.
  // Derive scoped addresses before redacting old summaries for a new peer.
  static sparseArtifactKeys(previous: string[], origin: string, aliases?: string[]): string[] {
    // Keep observed addresses ahead of speculative per-origin variants.
    const keys: Set<string> = new Set<string>(previous)
    const bindings: string[] = LibraryTransferService.originKeys(origin, aliases)
    const publicKeys: string[] = []
    for (const key of previous) {
      if (!key.startsWith('meta2:')) continue
      try {
        const fields: string[] = JSON.parse(key.substring(6)) as string[]
        if (!Array.isArray(fields) || (fields.length !== 6 && fields.length !== 12) ||
          fields[1] !== '0' || fields[2] !== '') continue
        publicKeys.push(key)
      } catch (_invalidHint) {
        // A stale local receipt must not abort an otherwise valid export.
      }
    }
    // Generate a full history for the active UUID before older aliases
    // can consume the export allowance.
    for (const binding of bindings) {
      for (const key of publicKeys) keys.add(LibraryTransferService.originAddress(key, binding))
    }
    return Array.from(keys)
  }

  static async artifactAliases(item: LiteratureItem): Promise<string[]> {
    const aliases: string[] = (await DBHelper.itemSyncAliases(item.id)).get(item.id) ?? []
    const base: string = LibraryTransferService.publicItemIdentity(item)
    return aliases.map((origin: string): string => LibraryTransferService.originAddress(base, origin))
  }

  // Keep the interoperable address for independent imports. Only a
  // collision with another complete citation requires separate artifacts.
  static async artifactIdentity(item: LiteratureItem): Promise<string> {
    const key: string = LibraryTransferService.publicItemIdentity(item)
    if (item.id && key.startsWith('doi:')) {
      const owner = await DBHelper.archiveHint('org.doi.' + item.id)
      if (owner && !DBHelper.validItemOrigin(owner)) throw new Error('Invalid DOI archive owner')
      return LibraryTransferService.originAddress(key, owner)
    }
    if (!item.id || !key.startsWith('meta2:') || !item.title?.trim()) return key
    const bound: string = await LibraryTransferService.boundArtifactAddress(item)
    if (bound && await DBHelper.hasArtifactScope(item.id)) return bound
    for (const peer of await DBHelper.citationPeers(item)) {
      if (peer.id === item.id || LibraryTransferService.publicItemIdentity(peer) !== key) continue
      const origin: string = await DBHelper.ensureItemSyncKey(item.id)
      if (!origin) throw new Error('Missing attachment owner')
      await DBHelper.rememberArtifactCollision(item.id, peer.id)
      return LibraryTransferService.originAddress(key, origin)
    }
    return key
  }

  private static artifactRevision(item: LiteratureItem): string {
    return Sha256Compat.hashSmallStringSync(LibraryTransferService.legacyMarker(item))
  }

  private static async hasContendingCitation(item: LiteratureItem, ownerId: number = item.id): Promise<boolean> {
    const base: string = LibraryTransferService.archiveLinkGroup(item, true)
    for (const peer of await DBHelper.citationPeers(item)) {
      if (peer.id !== ownerId && (!(item.dateAdded > 0) || peer.dateAdded === item.dateAdded) &&
        LibraryTransferService.archiveLinkGroup(peer, true) === base) return true
    }
    return false
  }

  private static async registerArtifact(item: LiteratureItem, digest: string, origin: string,
    record?: JsonlArchiveRecord): Promise<boolean> {
    const key: string = 'artifactFirst:' + digest
    let first: string = await DBHelper.archiveHint(key)
    // A UUID assigned after a citation was reused cannot identify an
    // anonymous package, even when both records have identical clocks.
    let receipt: string = ''
    if (!first) {
      receipt = await LibraryTransferService.hasContendingCitation(item) ?
        'blocked' : 'verified:' + LibraryTransferService.artifactRevision(item)
    } else if ((first === 'unverified' || first === 'contested' || /^[a-f0-9]{64}$/.test(first)) &&
      (await LibraryTransferService.hasContendingCitation(item) ||
        (first === 'contested' && await LibraryTransferService.hasRelayPeer(item, item.id)))) {
      receipt = first.length === 64 ? 'earlier:' + first : 'blocked'
    }
    if (await DBHelper.artifactAddressConflict(item.id, digest, origin, receipt)) return true
    if (receipt) first = await DBHelper.archiveHint(key)
    if (record && (first === 'contested' || first === 'blocked')) {
      record.artifactContested = true
      if (first === 'blocked') record.artifactDisputeConfirmed = true
      else {
        const evidence: string = await DBHelper.archiveHint('relayDispute:' + digest)
        record.artifactRelayDispute = evidence === 'reported:' + origin ? 'reported' :
          (evidence === 'relayed:' + origin ? 'relayed' : (evidence === 'undated:' + origin ? 'undated' : 'inferred'))
      }
    } else if (record && first.startsWith('earlier:')) {
      // Older readers reject the tie. New readers can still check an
      // earlier ZIP against the original inferred revision after an edit.
      record.artifactContested = true
      record.artifactFirstInferred = true
      record.artifactFirstRevision = first.substring(8)
    } else if (record && first.startsWith('verified:')) {
      record.artifactFirstRevision = first.substring(9)
      if (await DBHelper.archiveHint('artifactInitial:' + origin) === digest) record.artifactInitial = digest
    } else if (record && /^[a-f0-9]{64}$/.test(first)) {
      // Relays must retain pre-upgrade receipts without elevating one
      // to evidence for a same-clock ZIP.
      record.artifactFirstRevision = first
      record.artifactFirstInferred = true
    }
    return false
  }

  private static async sameArtifactOwner(target: LiteratureItem, expected: string, origin: string,
    source: LiteratureItem): Promise<boolean> {
    if (!target.id || !expected.startsWith('meta2:')) return true
    const base: string = LibraryTransferService.publicItemIdentity(target)
    const owner: number = origin ? await DBHelper.itemBySyncOrigin(origin) : 0
    if (owner && owner !== target.id) return false
    // A purged owner's UUID can outlive its row and its deletion clock
    // in the public ZIP. Only a committed archive binding can establish
    // an alias between two explicitly identified works.
    if (!owner && origin && await DBHelper.itemSyncOrigin(target.id)) return false
    if (expected !== base) {
      return owner === target.id && expected === await LibraryTransferService.boundArtifactAddress(target)
    }
    if (owner === target.id) return true
    // Conversation presence is local-only. Compare the archived work
    // before and after the first backup, including fields omitted from
    // the public citation key. A known UUID can still prove an edit.
    if (!origin) {
      if ((source.itemType ?? 'journalArticle') !== (target.itemType ?? 'journalArticle')) return false
      const sameCreation: boolean = source.dateAdded > 0 && source.dateAdded === target.dateAdded
      if (source.dateAdded > 0 && target.dateAdded > 0 && !sameCreation) return false
      const edited: boolean = LibraryTransferService.normalizeText(source.keywords ?? '') !==
        LibraryTransferService.normalizeText(target.keywords ?? '') ||
        LibraryTransferService.normalizeText(source.summary ?? '') !== LibraryTransferService.normalizeText(target.summary ?? '')
      const digest: string = await Sha256Compat.hashString(base)
      if (await DBHelper.artifactAddressConflict(target.id, digest)) return false
      const first: string = await DBHelper.archiveHint('artifactFirst:' + digest)
      if (first === 'blocked') return false
      if (first === 'contested') {
        // Only the original undated, unchanged package can repair the
        // legacy relay case. Never clear the dispute or authorize an edit.
        if (!(source.dateAdded === 0 || source.dateAdded === undefined) || edited ||
          !(source.dateModified > 0 && source.dateModified === target.dateModified &&
          target.dateAdded > target.dateModified) ||
          LibraryTransferService.publicItemIdentity(source) !== base || !await DBHelper.itemSyncOrigin(target.id)) return false
      }
      if (edited) {
        if (!sameCreation || !(source.dateModified > 0 && source.dateModified < target.dateModified) ||
          LibraryTransferService.publicItemIdentity(source) !== base) return false
      }
      // Only a receipt for the actual archived revision disambiguates
      // siblings with the same creation time. A UUID issued after the old
      // citation was reused cannot prove ownership retroactively.
      const revision: string = LibraryTransferService.artifactRevision(source)
      const earlier: boolean = sameCreation && source.dateModified > 0 && source.dateModified < target.dateModified &&
        (first === revision || first === 'earlier:' + revision)
      if (first.startsWith('earlier:') && !earlier) return false
      // Older databases stored a bare digest even for inferred revisions.
      // Preserve the old, strictly earlier match without extending it to ties.
      if (first !== 'verified:' + revision &&
        !earlier &&
        (await LibraryTransferService.hasContendingCitation(source.dateAdded > 0 ? target : source, target.id) ||
          ((first === 'contested' || (first.length === 64 && !source.dateAdded &&
            target.dateAdded > target.dateModified)) && await LibraryTransferService.hasRelayPeer(target, target.id)))) {
        // A lookup can discover the dispute before either row is
        // exported. Preserve it even if the other work is renamed.
        if (!first || first === 'unverified' || first === 'contested' || first === revision) {
          const binding: string = await DBHelper.ensureItemSyncKey(target.id)
          if (binding) await DBHelper.artifactAddressConflict(target.id, digest, binding,
            first === revision ? 'earlier:' + revision : 'blocked')
        }
        return false
      }
    }
    if (!origin && await DBHelper.itemSyncOrigin(target.id)) {
      if (LibraryTransferService.publicItemIdentity(source) !== base ||
        (await DBHelper.artifactCollisions(target.id)).has(target.id)) return false
      for (const payload of await DBHelper.queryRemoteDeletes()) {
        const marker: LibraryTombstoneEntry = JSON.parse(payload) as LibraryTombstoneEntry
        if (!marker.doi && LibraryTransferService.normalizeText(marker.title ?? '') === LibraryTransferService.normalizeText(target.title) &&
          (marker.year ?? 0) === (target.year ?? 0) && (marker.link ?? '').trim() === (target.link ?? '').trim() &&
          LibraryTransferService.normalizeText(marker.author ?? '') === LibraryTransferService.normalizeText(target.author ?? '') &&
          (marker.citation ?? '') === LibraryTransferService.citationSignature(target)) return false
      }
    }
    return await LibraryTransferService.artifactIdentity(target) === base
  }

  static legacyItemIdentity(item: LiteratureItem): string {
    return LibraryTransferService.itemIdentity(item)
  }

  static matchesItemMetadata(json: string, expectedItemKey: string): boolean {
    const record: JsonlArchiveRecord | null = LibraryTransferService.parseSingleItemRecord(json)
    if (!record?.item?.item) return false
    const base: string = LibraryTransferService.publicItemIdentity(record.item.item)
    if (base.startsWith('doi:') && record.origin) {
      return DBHelper.validItemOrigin(record.origin) &&
        LibraryTransferService.originAddress(base, record.origin) === expectedItemKey
    }
    return base === expectedItemKey ||
      (!!record.origin && LibraryTransferService.originAddress(base, record.origin) === expectedItemKey)
  }

  static async matchesPriorMetadata(json: string, expectedItemKey: string, target: LiteratureItem): Promise<boolean> {
    const record: JsonlArchiveRecord | null = LibraryTransferService.parseSingleItemRecord(json)
    if (expectedItemKey.startsWith('doi2:')) {
      return LibraryTransferService.matchesItemMetadata(json, expectedItemKey) &&
        await LibraryTransferService.artifactIdentity(target) === expectedItemKey
    }
    if (!record?.item?.item || !expectedItemKey.startsWith('meta2:')) return false
    if (!await LibraryTransferService.sameArtifactOwner(target, expectedItemKey, record.origin ?? '', record.item.item)) return false
    if (LibraryTransferService.publicItemIdentity(record.item.item) === LibraryTransferService.publicItemIdentity(target)) {
      return true
    }
    if (await LibraryTransferService.sameSparseOwner(record.item.item, target, record.origin)) return true
    return LibraryTransferService.matchesPriorCitation(record.item.item, expectedItemKey, target)
  }

  // Both entry points have already checked the target's current address
  // and ownership. A split address can refer to an older sparse summary.
  private static async sameSparseOwner(source: LiteratureItem, target: LiteratureItem,
    origin?: string): Promise<boolean> {
    return !!origin && !!target.id && !source.doi?.trim() && !target.doi?.trim() && !source.author?.trim() &&
      !source.year && !!source.title?.trim() &&
      LibraryTransferService.archiveLinkGroup(source, true) === LibraryTransferService.archiveLinkGroup(target, true) &&
      await DBHelper.itemBySyncOrigin(origin) === target.id
  }

  // A metadata descriptor and its ZIP must agree on the same unique
  // owner. Never copy a conflicting issue, DOI or sparse description.
  private static async matchesPriorCitation(source: LiteratureItem, expectedItemKey: string,
    target: LiteratureItem): Promise<boolean> {
    if (!target.id || source.doi?.trim() || !source.title?.trim() ||
      (!source.author?.trim() && !source.year) ||
      ((!source.author?.trim() || !(source.year > 0)) && !source.link?.trim())) return false
    const enriched: LiteratureItem = LibraryTransferService.normalizeImportedItem(source)
    if (!enriched.link.trim()) enriched.link = target.link
    if (!enriched.publication.trim()) enriched.publication = target.publication
    if (!enriched.volume.trim()) enriched.volume = target.volume
    if (!enriched.issue.trim()) enriched.issue = target.issue
    if (!enriched.pages.trim()) enriched.pages = target.pages
    if (!enriched.publisher.trim()) enriched.publisher = target.publisher
    if (!enriched.conference.trim()) enriched.conference = target.conference
    return LibraryTransferService.publicItemIdentity(enriched) === expectedItemKey &&
      await DBHelper.findLiteratureItemIdByIdentity(LibraryTransferService.normalizeImportedItem(source)) === target.id
  }

  // A pre-upgrade DOI ZIP could belong to either sibling. A single
  // primary with the exact digest of exactly one owner is the only safe
  // fallback. Never borrow an unassigned supplement or trust sourceId.
  private static async ownsLegacyDoiZip(target: LiteratureItem, record: LibraryArchiveItem,
    context: common.UIAbilityContext): Promise<boolean> {
    const file = record.attachments[0]
    if (record.attachments.length !== 1 || !file.attachment?.isPrimary ||
      !/^[a-f0-9]{64}$/.test(file.sha256 ?? '') || (record.activeDigest && record.activeDigest !== file.sha256)) return false
    const candidates = await DBHelper.getRestoreCandidates(target)
    let owner = 0
    for (const candidate of candidates) {
      if (await LibraryTransferService.cloudPrimary(candidate.id, context) !== file.sha256) continue
      if (owner) return false
      owner = candidate.id
    }
    return owner === target.id
  }

  private static async hasDoiSibling(item: LiteratureItem): Promise<boolean> {
    return (await DBHelper.getRestoreCandidates(item)).some((row: LiteratureItem): boolean => row.id !== item.id)
  }

  // A legacy address may resolve to an unrelated paper. Check the full
  // package before the importer can write any records, including deletions.
  private static async readItemPackage(root: string, expectedItemKey: string,
    result: LibraryTransferResult, target?: LiteratureItem, context?: common.UIAbilityContext): Promise<LibraryArchiveItem | null> {
    const items: Array<LibraryArchiveItem> = []
    let packageOrigin: string = ''
    let valid: boolean = true
    let header: boolean = false
    let count: number = -1
    await LibraryTransferService.readJsonlRecords(root + '/' + ARCHIVE_DATA_FILE,
      async (line: string, _lineNumber: number): Promise<void> => {
        const record: JsonlArchiveRecord = JSON.parse(line) as JsonlArchiveRecord
        if (record.recordType === 'header' && !header && items.length === 0) {
          header = record.kind === ARCHIVE_KIND && record.schemaVersion === ARCHIVE_SCHEMA_VERSION
          if (!header) valid = false
        } else if (record.recordType === 'item' && record.item?.item) {
          items.push(record.item)
          packageOrigin = record.origin ?? ''
        } else if (record.recordType === 'end' && count < 0 && items.length === 1 && record.itemCount === 1) {
          count = record.attachmentCount
        } else {
          valid = false
        }
      })
    if (!valid || items.length !== 1 || !header || count < 1 ||
      count !== items[0].attachments?.length) return null
    const source: LiteratureItem = items[0].item
    if (expectedItemKey.startsWith('doi:') && !packageOrigin && target) {
      // A targeted retry can run before the first catalog export, or with
      // an address captured before that export assigned separate identities.
      if (LibraryTransferService.publicItemIdentity(source) === expectedItemKey &&
        await LibraryTransferService.artifactIdentity(target) === expectedItemKey &&
        (!await LibraryTransferService.hasDoiSibling(target) ||
          (!!context && await LibraryTransferService.ownsLegacyDoiZip(target, items[0], context)))) return items[0]
      result.zipIdentityMismatch = true
      return null
    }
    if (expectedItemKey.startsWith('doi2:') || (expectedItemKey.startsWith('doi:') && packageOrigin)) {
      const base = LibraryTransferService.publicItemIdentity(source)
      if (target && base.startsWith('doi:') && base === LibraryTransferService.publicItemIdentity(target) &&
        await LibraryTransferService.artifactIdentity(target) === expectedItemKey &&
        (packageOrigin ? LibraryTransferService.originAddress(base, packageOrigin) === expectedItemKey :
          !!context && await LibraryTransferService.ownsLegacyDoiZip(target, items[0], context))) return items[0]
      result.zipIdentityMismatch = true
      return null
    }
    if (target && expectedItemKey.startsWith('meta2:')) {
      if (!await LibraryTransferService.sameArtifactOwner(target, expectedItemKey, packageOrigin, source)) {
        result.zipIdentityMismatch = true
        return null
      }
      if (LibraryTransferService.publicItemIdentity(source) === LibraryTransferService.publicItemIdentity(target)) return items[0]
    }
    if (LibraryTransferService.publicItemIdentity(source) === expectedItemKey) return items[0]
    if (target !== undefined) {
      result.zipIdentityMismatch = (!!source.author?.trim() && !!target.author?.trim() &&
        LibraryTransferService.normalizeText(source.author) !== LibraryTransferService.normalizeText(target.author)) ||
        (!!source.link?.trim() && !!target.link?.trim() && source.link.trim() !== target.link.trim())
    }
    // Older four-field ZIP addresses can contain a different issue. Only
    // fill omitted fields when the original uniquely identifies the target.
    if (target === undefined || !expectedItemKey.startsWith('meta2:')) return null
    if (await LibraryTransferService.sameSparseOwner(source, target, packageOrigin)) return items[0]
    const differentCitation: boolean = LibraryTransferService.citationSignature(source) !==
      LibraryTransferService.citationSignature(target)
    if (differentCitation) result.zipIdentityMismatch = true
    if (!source.author?.trim() && !source.year) result.zipIdentityMismatch = true
    if ((source.link?.trim() && !differentCitation) || source.doi?.trim() || !source.title?.trim()) return null
    if (!await LibraryTransferService.matchesPriorCitation(source, expectedItemKey, target)) {
      result.zipIdentityMismatch = true
      return null
    }
    result.zipIdentityMismatch = false
    return items[0]
  }

  // A local row may survive loss of its PDF. Restore the bytes under that
  // row before content-based deduplication, preserving the ID and primary
  // flag. Never guess from a filename alone or replace a reappearing file.
  private static async repairMissingZipFiles(record: LibraryArchiveItem, target: LiteratureItem,
    root: string, context: common.UIAbilityContext, repairs?: PdfRepair[], primaryOnly: boolean = false,
    nativeV1: boolean = false): Promise<number> {
    const rows: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(target.id)
    let repaired: number = 0
    for (let i: number = 0; i < rows.length; i++) {
      const row: Attachment = rows[i]
      if (primaryOnly && !row.isPrimary) continue
      const originalPath: string = StorageService.resolveAttachmentPath(row, context)
      if (originalPath) {
        const actual: number = await LibraryTransferService.checkedFileSize(originalPath)
        if (actual > 100 && (!(actual < row.fileSize) || StorageService.mayContainEditedPdf(originalPath))) continue
      }
      const pinned: string = row.promotionDigest ?? ''
      let candidates: Array<LibraryArchiveAttachment> = record.attachments.filter(
        (entry: LibraryArchiveAttachment): boolean => pinned && row.isPrimary ?
          entry.attachment?.isPrimary === true && (entry.sha256 ?? '').trim().toLowerCase() === pinned :
          entry.attachment?.id === row.id)
      if (candidates.length === 0 && row.isPrimary) {
        // Hex IDs are device-local. A verified package for this exact item
        // may repair a missing or empty primary under its local ID. Never
        // select by filename alone, or turn an ambiguous match into a second PDF.
        candidates = record.attachments.filter((entry: LibraryArchiveAttachment): boolean =>
          entry.attachment?.isPrimary === true)
        if (candidates.length !== 1 || rows.filter((a: Attachment): boolean => a.isPrimary).length !== 1 ||
          (!(nativeV1 && pinned) && row.fileSize > 100 && candidates[0].attachment.fileSize > 0 &&
          candidates[0].attachment.fileSize !== row.fileSize)) {
          throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
        }
      }
      if (candidates.length === 0) continue
      const entry: LibraryArchiveAttachment = candidates[0]
      // V1 may omit the digest. Only the existing local primary's trusted
      // pin may replace it, never a pin supplied by the imported record.
      const archived: string = (entry.sha256 ?? '').trim().toLowerCase()
      const expected: string = archived ||
        (nativeV1 && row.isPrimary && entry.attachment.isPrimary === true ? pinned : '')
      if (candidates.length !== 1 || !expected || !row.fileName ||
        (row.isPrimary && entry.attachment.isPrimary === false) ||
        LibraryTransferService.safeSegment(row.fileName, '') !== row.fileName ||
        !LibraryTransferService.isSafeRelativePath(entry.relativePath)) {
        throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
      }
      if (pinned && expected !== pinned) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
      if (!pinned && entry.attachment.fileName !== row.fileName) {
        // Existing imports predate digest pinning. Reproduce the precise
        // generated name only for the same attachment ID and archive path.
        const base: string = LibraryTransferService.safeSegment(entry.attachment.fileName ?? '', 'original.pdf')
        let renamed: boolean = false
        if (row.id === entry.attachment.id && row.isPrimary && entry.attachment.isPrimary === true) {
          for (let k: number = 0; k < rows.length; k++) {
            const path: string = entry.relativePath + (k === 0 ? '' : '#' + k.toString())
            if (row.fileName === LibraryTransferService.uniqueSourceFileName(base, path)) {
              renamed = true
              break
            }
          }
        }
        if (!renamed) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
      }
      const source: string = root + '/' + entry.relativePath
      // A placeholder's own size isn't the expected size. Verify the archived
      // bytes against the publisher's size when it is available.
      if (entry.attachment.fileSize > 0 && await LibraryTransferService.checkedFileSize(source) !== entry.attachment.fileSize) {
        throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
      }
      await LibraryTransferService.restoreVerifiedPdf(target, row, source, expected, originalPath, context, repairs)
      if (!archived) entry.sha256 = expected
      repaired++
    }
    return repaired
  }

  /** Shared by the ZIP and on-demand mirror paths. Publish verified bytes
   * only while the same local row still owns the missing/empty file. */
  static async restoreVerifiedPdf(target: LiteratureItem, row: Attachment, source: string,
    expected: string, originalPath: string, context: common.UIAbilityContext, repairs?: PdfRepair[]): Promise<void> {
    if (!/^[a-f0-9]{64}$/.test(expected) || !row.fileName || (row.promotionDigest && row.promotionDigest !== expected) ||
      LibraryTransferService.safeSegment(row.fileName, '') !== row.fileName) {
      throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
    }
    // Capture the damaged bytes before hashing a potentially large archive.
    // Recheck the displaced file after moving it, including same-size edits.
    const external: boolean = StorageService.isExternalStorage()
    const originalSize: number = originalPath ? await LibraryTransferService.checkedFileSize(originalPath) : 0
    if (originalSize > 100 && (!(originalSize < row.fileSize) || StorageService.mayContainEditedPdf(originalPath))) {
      throw new Error('PDF changed during repair')
    }
    const originalDigest: string = originalSize > 0 ? await StorageService.sha256File(originalPath, true) : ''
    const size: number = await LibraryTransferService.checkedFileSize(source)
    // The local editor may have resized the file since the last confirmed
    // backup. Only the exact pinned bytes may supersede that local length.
    if (size <= 100 || (row.fileSize > 100 && size !== row.fileSize && row.promotionDigest !== expected) ||
      await StorageService.sha256File(source, true) !== expected) {
      throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
    }
    // On-demand mirror repair has no later ZIP deduplication pass. Check
    // the local history before touching even an empty placeholder.
    if (row.isPrimary && !row.promotionDigest &&
      !await StorageService.verifyPdfRevision(row, source, size, expected, undefined, 'repair')) {
      throw new Error('Unconfirmed PDF revision')
    }
    // A damaged placeholder may already be in the published external folder.
    // Repair that exact path, not a second copy in the incoming folder.
    const dir: string = originalPath ? originalPath.substring(0, originalPath.lastIndexOf('/')) :
      StorageService.ensureHexDirForImport(row.id, context)
    if (!dir) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
    const temp: string = dir + '/.citeora-repair-' + Date.now().toString() + '-' + Math.random().toString(36).slice(2)
    if (await LibraryTransferService.fileExists(temp)) throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
    let installed: boolean = false
    let warned: boolean = false
    let movingTo: string = ''
    try {
      await fs.copyFile(source, temp)
      if (await StorageService.sha256File(temp) !== expected) {
        throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
      }
      const current: Attachment | null = await DBHelper.queryAttachmentById(row.id)
      const owner: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(target.id)
      if (!owner || LibraryTransferService.publicItemIdentity(owner) !== LibraryTransferService.publicItemIdentity(target) ||
        !current || current.itemId !== target.id || current.fileName !== row.fileName ||
        current.createdTime !== row.createdTime || current.promotionDigest !== row.promotionDigest ||
        current.isPrimary !== row.isPrimary || current.fileSize !== row.fileSize ||
        StorageService.isExternalStorage() !== external ||
        StorageService.resolveAttachmentPath(current, context) !== originalPath) {
        throw new Error(ServiceMsg.format('lt_bad_attachments', ['1']))
      }
      const repair: PdfRepair = {
        external: external,
        row: row, path: originalPath || dir + '/' + row.fileName, size: size, digest: expected, backup: '',
        originalSize: originalSize, originalDigest: originalDigest, recordedSize: row.fileSize
      }
      if (originalPath) {
        // Recheck the bytes we actually displaced. A concurrent repair
        // must never be overwritten or unlinked as an empty placeholder.
        const backup: string = temp + '.empty'
        if (await LibraryTransferService.checkedFileSize(originalPath) !== originalSize ||
          StorageService.resolveAttachmentPath(current, context, true) !== originalPath) {
          throw new Error('PDF changed during repair')
        }
        LibraryTransferService.checkRepairDirectory(originalPath, repair)
        movingTo = backup
        await fs.moveFile(originalPath, backup, 1)
        movingTo = ''
        try {
          if ((await fs.stat(backup)).size !== originalSize ||
            (originalSize > 0 && await StorageService.sha256File(backup) !== originalDigest)) {
            throw new Error('PDF changed during repair')
          }
          LibraryTransferService.checkRepairDirectory(originalPath, repair)
          await fs.moveFile(temp, originalPath, 1)
        } catch (repairError) {
          // A failed ownership check is not permission to move the old
          // placeholder back into a directory that now belongs to another item.
          try {
            LibraryTransferService.checkRepairDirectory(originalPath, repair)
          } catch (_changed) {
            warned = true
            throw new Error(await LibraryTransferService.repairWarning(context, [backup, temp]))
          }
          try {
            await fs.moveFile(backup, originalPath, 1)
          } catch (_restoreFailed) {
            // A concurrent file may already occupy the original path.
            // Retain both candidates and report their exact locations.
            warned = true
            throw new Error(await LibraryTransferService.repairWarning(context, [backup, temp]))
          }
          throw repairError as Error
        }
        repair.backup = backup
      } else {
        if (StorageService.isExternalStorage() !== external ||
          StorageService.ensureHexDirForImport(row.id, context) !== dir) {
          throw new Error('Attachment directory changed during repair')
        }
        movingTo = repair.path
        await fs.moveFile(temp, repair.path, 1)
        movingTo = ''
      }
      installed = true
      try {
        if (StorageService.isExternalStorage() !== external ||
          (external && StorageService.resolveAttachmentPath(current, context, true) !== repair.path)) {
          throw new Error('Attachment directory changed during repair')
        }
        if (row.fileSize !== size) await DBHelper.correctRepairedSize(row, row.fileSize, size)
      } catch (e) {
        await LibraryTransferService.finishRepairs([repair], false, context)
        throw e as Error
      }
      if (repairs !== undefined) repairs.push(repair)
      else await LibraryTransferService.finishRepairs([repair], true, context)
    } catch (error) {
      // When installing a missing file, an intact temporary source can
      // simply mean a competing writer won. Leave that destination alone
      // and use the normal verified cleanup for our copy. A displaced
      // original or a provider error after a completed move needs a notice.
      if (movingTo && (originalPath || !await LibraryTransferService.repairFileMayRemain(temp)) &&
        await LibraryTransferService.repairFileMayRemain(movingTo)) {
        warned = true
        const paths: string[] = [movingTo]
        if (await LibraryTransferService.repairFileMayRemain(temp)) paths.push(temp)
        throw new Error(await LibraryTransferService.repairWarning(context, paths))
      }
      throw error as Error
    } finally {
      if (!installed && !warned && await LibraryTransferService.repairFileMayRemain(temp)) {
        try {
          // The unpublished copy has an absolute, operation-specific path.
          // Validate its original directory, never resolve it in the new root.
          if (external && !StorageService.ownsAttachmentDirectory(dir, row)) throw new Error('Owner changed')
          StorageService.unlinkVerifiedRepair(temp, size, expected)
        } catch (_changed) {
          throw new Error(await LibraryTransferService.repairWarning(context, [temp]))
        }
      }
    }
  }

  // Keep displaced bytes until the entire ZIP, including external publication,
  // has succeeded. Do not roll back a later edit or a different file owner.
  private static checkRepairDirectory(path: string, repair: PdfRepair): void {
    if (StorageService.isExternalStorage() !== repair.external || (repair.external &&
      !StorageService.ownsAttachmentDirectory(path.substring(0, path.lastIndexOf('/')), repair.row))) {
      throw new Error('Attachment directory changed during rollback')
    }
  }

  private static async checkPlaceholder(path: string, repair: PdfRepair): Promise<void> {
    if (await LibraryTransferService.checkedFileSize(path) !== repair.originalSize ||
      (repair.originalSize > 0 && await StorageService.sha256File(path, true) !== repair.originalDigest)) {
      throw new Error('Concurrent PDF edit')
    }
    LibraryTransferService.checkRepairDirectory(path, repair)
  }

  private static async repairFileMayRemain(path: string): Promise<boolean> {
    try {
      // Some providers return false for access denial. Only ENOENT from
      // the metadata probe establishes absence after a failed cleanup.
      await fs.stat(path)
      return true
    } catch (e) {
      return (e as BusinessError).code !== 13900002
    }
  }

  private static async repairWarning(context: common.UIAbilityContext, paths: string[]): Promise<string> {
    const message: string = ServiceMsg.format('lt_repair_retained', [paths.join('\n')])
    try {
      // On-demand cloud repair has no import summary in which to show this.
      const current: window.Window = await window.getLastWindow(context)
      current.getUIContext().getPromptAction().showToast({ message: message, duration: 5000 })
    } catch (_background) {
      hilog.warn(DOMAIN, TAG, 'PDF recovery notice could not be displayed')
    }
    return '\n' + message
  }

  private static async finishRepairs(repairs: PdfRepair[], commit: boolean, context: common.UIAbilityContext,
    publications?: Map<string, string>): Promise<string> {
    let incomplete: boolean = false
    const retained: string[] = []
    for (let i: number = repairs.length - 1; i >= 0; i--) {
      const repair: PdfRepair = repairs[i]
      let held: string = repair.backup
      let incoming: string = ''
      try {
        if (!commit) {
          const current: Attachment | null = await DBHelper.queryAttachmentById(repair.row.id)
          if (current === null || current.itemId !== repair.row.itemId || current.fileName !== repair.row.fileName ||
            current.isPrimary !== repair.row.isPrimary || current.createdTime !== repair.row.createdTime ||
            current.promotionDigest !== repair.row.promotionDigest ||
            (current.fileSize !== repair.recordedSize && current.fileSize !== repair.size)) {
            throw new Error('Attachment changed during rollback')
          }
          // A newly resolved path may belong to a concurrent writer. Only
          // follow a move that this import actually made.
          const path: string = publications?.get(repair.path) ?? repair.path
          LibraryTransferService.checkRepairDirectory(path, repair)
          if (repair.backup) await LibraryTransferService.checkPlaceholder(repair.backup, repair)
          if (path !== repair.path && StorageService.resolveAttachmentPath(current, context, true) !== path) {
            throw new Error('Published attachment changed during rollback')
          }
          if (await StorageService.sha256File(path, true) !== repair.digest) throw new Error('Concurrent PDF edit')
          // A failed post-publication unlink can leave both the repaired
          // incoming file and its published copy. Compensation must not
          // resurrect the former when it rebuilds the external view.
          if (path !== repair.path && await LibraryTransferService.repairFileMayRemain(repair.path)) {
            incoming = repair.path
            if (await StorageService.sha256File(repair.path, true) !== repair.digest) throw new Error('Concurrent PDF edit')
            LibraryTransferService.checkRepairDirectory(repair.path, repair)
            const pending: string = repair.path + '.rollback-' + Math.random().toString(36).slice(2)
            held = pending
            await fs.moveFile(repair.path, pending, 1)
            try {
              if (await StorageService.sha256File(pending, true) !== repair.digest) throw new Error('Concurrent PDF edit')
              LibraryTransferService.checkRepairDirectory(repair.path, repair)
              StorageService.unlinkVerifiedRepair(pending, repair.size, repair.digest)
              incoming = ''
            } catch (e) {
              LibraryTransferService.checkRepairDirectory(repair.path, repair)
              await fs.moveFile(pending, repair.path, 1)
              throw e as Error
            }
          }
          // Publishing to external storage can remove the incoming directory.
          const displaced: string = path + '.rollback-' + Math.random().toString(36).slice(2)
          held = displaced
          LibraryTransferService.checkRepairDirectory(path, repair)
          await fs.moveFile(path, displaced, 1)
          let restoredFile: boolean = false
          try {
            if (await StorageService.sha256File(displaced) !== repair.digest) throw new Error('Concurrent PDF edit')
            // A directory can be reassigned without changing the PDF bytes.
            LibraryTransferService.checkRepairDirectory(path, repair)
            // Restore the placeholder before changing its recorded size. A
            // failed move can then be undone without a second database write.
            if (repair.backup) {
              await LibraryTransferService.checkPlaceholder(repair.backup, repair)
              LibraryTransferService.checkRepairDirectory(path, repair)
              await fs.moveFile(repair.backup, path, 1)
              restoredFile = true
              await LibraryTransferService.checkPlaceholder(path, repair)
            }
            // Keep the verified copy until both halves of compensation work.
            // A busy database can be retried using the same guarded update.
            if (repair.recordedSize !== repair.size && current.fileSize === repair.size) {
              try {
                await DBHelper.correctRepairedSize(repair.row, repair.size, repair.recordedSize)
              } catch (_retry) {
                await DBHelper.correctRepairedSize(repair.row, repair.size, repair.recordedSize)
              }
            }
          } catch (e) {
            if (restoredFile) {
              await LibraryTransferService.checkPlaceholder(path, repair)
              LibraryTransferService.checkRepairDirectory(repair.backup, repair)
              await fs.moveFile(path, repair.backup, 1)
            }
            LibraryTransferService.checkRepairDirectory(path, repair)
            await fs.moveFile(displaced, path, 1)
            throw e as Error
          }
          // A writer may have retained an open handle across the rename
          // and edited the held file during the database transaction.
          for (let attempt: number = 0; attempt < 2; attempt++) {
            LibraryTransferService.checkRepairDirectory(path, repair)
            try {
              StorageService.unlinkVerifiedRepair(displaced, repair.size, repair.digest)
              break
            } catch (busy) {
              if (!await LibraryTransferService.repairFileMayRemain(displaced)) break
              if (attempt > 0) throw busy as Error
            }
          }
        } else if (repair.backup) {
          LibraryTransferService.checkRepairDirectory(repair.backup, repair)
          StorageService.unlinkVerifiedRepair(repair.backup, repair.originalSize, repair.originalDigest)
        }
      } catch (e) {
        if (!commit) incomplete = true
        if (incoming && await LibraryTransferService.repairFileMayRemain(incoming)) retained.push(incoming)
        if (held && await LibraryTransferService.repairFileMayRemain(held)) retained.push(held)
        if (repair.backup && held !== repair.backup &&
          await LibraryTransferService.repairFileMayRemain(repair.backup)) retained.push(repair.backup)
        hilog.warn(DOMAIN, TAG, 'PDF repair cleanup failed: ' + (e as Error).message)
      }
    }
    const notice: string = retained.length ? await LibraryTransferService.repairWarning(context, retained) : ''
    if (incomplete) throw new Error(ServiceMsg.format('lt_import_undone_no_rollback') + notice)
    return notice
  }

  // Local handles can be remapped on another installation. Bind all names,
  // roles, sizes and bytes, while allowing such a local remap on replay.
  private static async preservedPdfProof(copy: PreservedPdfArchive): Promise<string> {
    if (!/^[a-f0-9]{64}$/.test(copy.digest) || !Array.isArray(copy.files) ||
      !copy.files.length || copy.files.length > MAX_IMPORT_ITEMS) throw new Error('Invalid preserved PDF list')
    const ids = new Set<string>()
    const names = new Set<string>()
    const parts: string[] = []
    let primary: string = ''
    for (const file of copy.files) {
      if (!file || typeof file.id !== 'string' || !/^[a-fA-F0-9]{8}$/.test(file.id) ||
        ids.has(file.id.toLowerCase()) || !file.fileName || typeof file.fileName !== 'string' ||
        file.fileName !== LibraryTransferService.safeSegment(file.fileName, '') ||
        file.fileName.includes('\u0000') || names.has(file.fileName.toLowerCase()) ||
        typeof file.isPrimary !== 'boolean' || (file.isPrimary && !!primary) ||
        !Number.isSafeInteger(file.fileSize) || file.fileSize <= 100 ||
        typeof file.sha256 !== 'string' || !/^[a-f0-9]{64}$/.test(file.sha256)) {
        throw new Error('Invalid preserved PDF entry')
      }
      if (file.isPrimary) primary = file.sha256
      ids.add(file.id.toLowerCase())
      names.add(file.fileName.toLowerCase())
      parts.push(JSON.stringify([file.fileName, String(file.fileSize), String(file.isPrimary), file.sha256]))
    }
    if (primary !== copy.digest) throw new Error('Invalid preserved PDF primary')
    return primary + ':' + await Sha256Compat.hashString(JSON.stringify(parts.sort()))
  }

  private static async preservedPdfManifest(files: Attachment[], context: common.UIAbilityContext,
    itemKey: string, digest: string): Promise<PreservedPdfArchive | null> {
    const primary = files.find((file: Attachment): boolean => file.isPrimary)
    if (!primary || primary.promotionDigest || !digest) return null
    const path = StorageService.resolveAttachmentPath(primary, context, true)
    // Ordinary files stop at the receipt lookup. A previously preserved file
    // that now passes strict validation must use the normal ZIP instead.
    if (!await StorageService.isPreservedLegacyPdfCopy?.(primary, path, primary.fileSize, digest) ||
      await StorageService.verifyPdfRevision(primary, path, primary.fileSize, digest,
        new Map<Attachment, string>(), 'backup')) return null
    const copy: PreservedPdfArchive = { kind: 'citeora-preserved-pdf-v1', itemKey: itemKey,
      digest: digest, files: [] }
    for (const row of files) {
      const source = StorageService.resolveAttachmentPath(row, context, true)
      if (row.itemId !== primary.itemId || !source || !await LibraryTransferService.fileExists(source) ||
        await LibraryTransferService.checkedFileSize(source) !== row.fileSize) return null
      copy.files.push({ id: row.id, fileName: row.fileName, fileSize: row.fileSize, isPrimary: row.isPrimary,
        sha256: row.isPrimary ? digest : await LibraryTransferService.archiveDigest(source) })
    }
    return copy
  }

  static async buildPreservedPdfArchiveJson(itemId: number, context: common.UIAbilityContext,
    itemKey: string, digests: Map<string, string>, proof?: string[]): Promise<string> {
    const item = await DBHelper.queryActiveLiteratureItemById(itemId)
    if (!item || !itemKey || await LibraryTransferService.artifactIdentity(item) !== itemKey) {
      throw new Error('Preserved PDF owner changed')
    }
    const files = await DBHelper.queryAttachmentsByItemId(itemId)
    const primary = files.find((file: Attachment): boolean => file.isPrimary)
    const digest = primary ? await LibraryTransferService.readerDigest(primary, context) : ''
    const copy = await LibraryTransferService.preservedPdfManifest(files, context, itemKey, digest)
    if (!copy) throw new Error('Unconfirmed PDF revision')
    const manifest = await LibraryTransferService.preservedPdfProof(copy)
    proof?.push(manifest)
    digests.clear()
    for (const file of copy.files) digests.set(file.id, file.sha256)
    return JSON.stringify(copy) + '\n'
  }

  private static isPendingPreservedPdf(data: PendingPreservedPdf): boolean {
    return !!data.digest && data.cloud === true && !!data.preservedPdfProof &&
      /^[a-f0-9]{64}:[a-f0-9]{64}$/.test(data.preservedPdfProof) &&
      data.preservedPdfProof.startsWith(data.digest + ':')
  }

  static async pendingPreservedPdfDigest(itemId: number, proof?: string[]): Promise<string> {
    // Older storage providers have no version queue. A read error from a
    // provider that does have one must stop the choice of download channel.
    if (!DBHelper.pendingPdfVersions) return ''
    const pending = (await DBHelper.pendingPdfVersions(itemId)).filter((data: PdfVersionData): boolean =>
      (!data.cloudTarget || data.cloudTarget === PreferencesUtil.cloudTargetPrefix?.()) &&
        LibraryTransferService.isPendingPreservedPdf(data as PendingPreservedPdf))
    if (pending.length !== 1 || (await DBHelper.queryAttachmentsByItemId(itemId)).length) return ''
    proof?.push((pending[0] as PendingPreservedPdf).preservedPdfProof ?? '')
    return pending[0].digest ?? ''
  }

  private static async preservedMembers(path: string): Promise<string[]> {
    try {
      const stat = await fs.lstat(path)
      if (stat.isDirectory() && !stat.isSymbolicLink()) return await fs.listFile(path)
    } catch (_unavailable) {
      throw new Error('Cannot read preserved PDF directory')
    }
    throw new Error('Invalid preserved PDF directory')
  }

  private static async preservedFileSize(path: string): Promise<number> {
    try {
      const stat = await fs.lstat(path)
      if (stat.isFile() && !stat.isSymbolicLink()) return stat.size
    } catch (_unavailable) {
      throw new Error('Cannot read preserved PDF member')
    }
    throw new Error('Invalid preserved PDF member')
  }

  private static async readPreservedPdfArchive(path: string, staging: string, context: common.UIAbilityContext,
    itemKey: string, digest: string,
    digests?: Map<string, string>, target?: LiteratureItem): Promise<LibraryTransferResult> {
    await LibraryTransferService.ensureDirectory(staging)
    try {
      await zlib.decompressFile(path, staging)
    } catch (_unavailable) {
      throw new Error('Cannot unpack preserved PDF archive')
    }
    let root = staging
    let names = await LibraryTransferService.preservedMembers(root)
    if (names.length === 1 && names[0] === 'unpacked') {
      root += '/unpacked'
      names = await LibraryTransferService.preservedMembers(root)
    }
    const meta = root + '/' + ARCHIVE_DATA_FILE
    if (!itemKey || names.length !== 2 || !names.includes('files') || !names.includes(ARCHIVE_DATA_FILE) ||
      await LibraryTransferService.preservedFileSize(meta) <= 0) throw new Error('Invalid preserved PDF package')
    const copy = JSON.parse(await LibraryTransferService.readMetadataText(meta, ARCHIVE_DATA_FILE,
      MAX_JSONL_LINE_CHARS)) as PreservedPdfArchive
    if (copy.kind !== 'citeora-preserved-pdf-v1' || copy.itemKey !== itemKey || copy.digest !== digest) {
      throw new Error('Preserved PDF identity mismatch')
    }
    const proof = await LibraryTransferService.preservedPdfProof(copy)
    const ids = new Set<string>(await LibraryTransferService.preservedMembers(root + '/files'))
    if (ids.size !== copy.files.length) throw new Error('Incomplete preserved PDF package')
    const record = new LibraryArchiveItem()
    record.preservedPdfProof = proof
    record.activeDigest = digest
    // Only the pending state committed by the main library may supply a
    // reader snapshot. Never deserialize metadata from the ZIP as an item.
    record.pdfVersions = [{ digest: digest, archive: false, marks: null, reading: null }]
    for (const file of copy.files) {
      if (!ids.has(file.id)) throw new Error('Invalid preserved PDF member')
      const folder = 'files/' + file.id
      const members = await LibraryTransferService.preservedMembers(root + '/' + folder)
      const entry = new LibraryArchiveAttachment()
      entry.relativePath = folder + '/' + file.fileName
      const source = root + '/' + entry.relativePath
      if (members.length !== 1 || members[0] !== file.fileName ||
        await LibraryTransferService.preservedFileSize(source) !== file.fileSize ||
        await LibraryTransferService.archiveDigest(source) !== file.sha256) {
        throw new Error('Preserved PDF byte verification failed')
      }
      entry.preservedLegacyPdf = file.isPrimary
      entry.sha256 = file.sha256
      entry.attachment.id = file.id
      entry.attachment.fileName = file.fileName
      entry.attachment.fileSize = file.fileSize
      entry.attachment.isPrimary = file.isPrimary
      record.attachments.push(entry)
    }
    if (target) {
      record.item = target
      return await LibraryTransferService.mergeZipAttachments(record, target, root, context, itemKey)
    }
    if (!digests || digests.size !== copy.files.length) throw new Error('Missing preserved PDF upload manifest')
    const expected: PreservedPdfArchive = { kind: copy.kind, itemKey: itemKey, digest: digest, files: [] }
    let owner: number = 0
    for (const id of digests.keys()) {
      const row = await DBHelper.queryAttachmentById(id)
      if (!row || (owner && owner !== row.itemId)) throw new Error('Preserved PDF owner changed')
      owner = row.itemId
      expected.files.push({ id: id, fileName: row.fileName, fileSize: row.fileSize, isPrimary: row.isPrimary,
        sha256: digests.get(id) ?? '' })
    }
    const current = await DBHelper.queryActiveLiteratureItemById(owner)
    if (!current || await LibraryTransferService.artifactIdentity(current) !== itemKey ||
      (await DBHelper.queryAttachmentsByItemId(owner)).length !== digests.size ||
      await LibraryTransferService.preservedPdfProof(expected) !== proof) {
      throw new Error('Preserved PDF package does not match the local files')
    }
    const result = new LibraryTransferResult()
    result.success = true
    return result
  }

  static async verifyPreservedPdfArchive(path: string, context: common.UIAbilityContext, itemKey: string,
    digest: string, digests: Map<string, string>): Promise<boolean> {
    const staging = context.cacheDir + '/citeora-preserved-' + util.generateRandomUUID(true)
    try {
      return (await LibraryTransferService.readPreservedPdfArchive(path, staging, context, itemKey, digest, digests)).success
    } catch (_failed) {
      return false
    } finally {
      await LibraryTransferService.removeCreatedTree(staging)
    }
  }

  static async importPreservedPdfArchive(path: string, context: common.UIAbilityContext, target: LiteratureItem,
    itemKey: string, digest: string): Promise<LibraryTransferResult> {
    const staging = context.cacheDir + '/citeora-preserved-' + util.generateRandomUUID(true)
    try {
      return await LibraryTransferService.readPreservedPdfArchive(path, staging, context, itemKey, digest, undefined, target)
    } catch (e) {
      const result = new LibraryTransferResult()
      result.message = (e as Error).message
      return result
    } finally {
      await LibraryTransferService.removeCreatedTree(staging)
    }
  }

  // Metadata, notes and annotations belong to the main archive. An older
  // attachment package can only supply missing PDF bytes for this exact row.
  private static async mergeZipAttachments(record: LibraryArchiveItem, target: LiteratureItem,
    root: string, context: common.UIAbilityContext, preservedKey: string = ''): Promise<LibraryTransferResult> {
    const state: ImportExecutionState = new ImportExecutionState()
    const key: string = LibraryTransferService.publicItemIdentity(target)
    try {
      await LibraryTransferService.prepareImport(context)
      const current: LiteratureItem | null = await DBHelper.queryActiveLiteratureItemById(target.id)
      if (!current || LibraryTransferService.publicItemIdentity(current) !== key) {
        throw new Error(ServiceMsg.format('lt_existing_item_missing', [String(target.id)]))
      }
      const digest = preservedKey ? record.activeDigest ?? '' : ''
      const pendingKey = 'pdfVersion:' + target.id + ':pending:' + digest
      const pending = preservedKey ? await DBHelper.archiveHint(pendingKey) : ''
      if (preservedKey) {
        const queued = pending ? JSON.parse(pending) as PendingPreservedPdf : null
        if (!queued || !LibraryTransferService.isPendingPreservedPdf(queued) || queued.digest !== digest ||
          queued.preservedPdfProof !== record.preservedPdfProof || current.filePath || current.hasPrimaryAttachment ||
          await LibraryTransferService.artifactIdentity(current) !== preservedKey ||
          await DBHelper.queryPdfAnnotationSnapshot(target.id) || await DBHelper.queryPdfReadingState(target.id)) {
          throw new Error('Preserved PDF target does not match the main library')
        }
      }
      const repaired: number = preservedKey ? 0 : await LibraryTransferService.repairMissingZipFiles(record, target, root, context,
        state.session.repairedAttachments)
      const outcome: AttachmentImportOutcome = await LibraryTransferService.importAttachments(
        record, target.id, root, context, state.importedAttachmentIds, state.session, '', false, !!preservedKey, digest,
        !preservedKey)
      if (outcome.failed > 0) throw new Error(ServiceMsg.format('lt_bad_attachments', [String(outcome.failed)]))
      if (preservedKey) {
        const live = await DBHelper.queryActiveLiteratureItemById(target.id)
        if (outcome.imported !== record.attachments.length || state.session.preservedCopies.size !== 1 ||
          !live || await LibraryTransferService.artifactIdentity(live) !== preservedKey ||
          await DBHelper.queryPdfAnnotationSnapshot(target.id) || await DBHelper.queryPdfReadingState(target.id)) {
          throw new Error('Preserved PDF target changed during import')
        }
        state.session.primaryDigests.set(target.id, digest)
      }
      state.result.attachments = outcome.imported + repaired
      state.result.matchedBackupPins = outcome.matchedBackupPins
      state.result.matchedBackupSizes = outcome.matchedBackupSizes
      state.result.pdfAttachmentReferences = state.importedAttachmentIds.size
      if (record.pdfVersions?.length) {
        const snapshot = await LibraryTransferService.captureMergedItemSnapshot(current, state.session)
        state.session.mergedSnapshots.push(snapshot)
        await LibraryTransferService.stagePdfVersions(record, target.id, state.session, context, true, snapshot, true)
        if (preservedKey && state.session.pdfBaselines.get(pendingKey) !== pending) {
          throw new Error('Preserved PDF reference changed during import')
        }
      }
      if (!state.session.archiveReplays.size && state.result.attachments === 0 && state.session.promotedAttachments.length === 0 &&
        state.session.matchedPrimaries.size === 0) {
        state.result.success = true
        return state.result
      }
      return await LibraryTransferService.finalizeImportExecution(state, context)
    } catch (e) {
      if (!await LibraryTransferService.rollbackImportSession(state.session, context, state.result)) {
        throw new Error(ServiceMsg.format('lt_import_undone_no_rollback'))
      }
      throw e as Error
    }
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
      const primary: LibraryArchiveAttachment | undefined = archiveItem.attachments.find(
        (entry: LibraryArchiveAttachment): boolean => entry.attachment.isPrimary === true)
      const entry: LibraryArchiveAttachment = primary ?? archiveItem.attachments[0]
      descriptor.isPrimary = entry.attachment.isPrimary
      descriptor.attachmentRelativePath = entry.relativePath
      descriptor.attachmentId = entry.attachment.id
      descriptor.attachmentSha256 = entry.sha256 ?? ''
    }
    return descriptor
  }

  /**
   * Build the complete JSONL payload (header + item + end lines) for a single
   * library item — exactly the format importLibraryFile accepts. Attachments
   * are described at their archive-relative paths so a caller can assemble a
   * one-item archive with downloaded PDFs before importing.
   */
  private static async cloudPrimaryDigest(path: string): Promise<string> {
    let scan: string = ''
    let before: fs.Stat
    try {
      before = fs.statSync(path)
      scan = await taskpool.execute(scanCloudPdf, path) as string
    } catch (_unavailable) {
      // Unsupported task pools still run the complete scanner locally.
      return StorageService.sha256File(path, true)
    }
    return StorageService.adoptCloudScan(path, before, scan)
  }

  static async buildSingleItemArchiveJson(itemId: number,
    context: common.UIAbilityContext, attachmentId: string = '',
    pins?: Map<Attachment, string>, digests?: Map<string, string>, sizes?: Map<Attachment, number>): Promise<string> {
    const item: LiteratureItem | null = await DBHelper.queryLiteratureItemById(itemId)
    if (item === null) {
      return ''
    }
    const record: LibraryArchiveItem = new LibraryArchiveItem()
    record.sourceId = item.id
    record.item = item.clone()
    record.item.filePath = ''
    record.collectionIds = await DBHelper.queryCollectionIdsByArticleId(item.id)
    record.tags = await DBHelper.queryTagsByArticleId(item.id)
    record.notes = await DBHelper.queryNotesByArticleId(item.id)
    const attachments: Array<Attachment> = await DBHelper.queryAttachmentsByItemId(item.id)
    await LibraryTransferService.exportAnnotations(record, item.id)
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
        let size: number = 0
        try {
          size = (await fs.stat(sourcePath)).size
        } catch (_unavailable) {
          throw new Error('Cannot verify PDF size for attachment ' + attachment.id)
        }
        if (size <= 100 || (size < attachment.fileSize && !StorageService.hasPdfEnvelope(sourcePath))) {
          throw new Error('Incomplete PDF')
        }
        const resized: boolean = size !== attachment.fileSize && attachment.fileSize > 0
        archiveAttachment.sha256 = attachment.isPrimary ?
          await LibraryTransferService.cloudPrimaryDigest(sourcePath) : await LibraryTransferService.archiveDigest(sourcePath)
        if (attachment.isPrimary && !await StorageService.verifyPdfRevision(
          attachment, sourcePath, size, archiveAttachment.sha256, pins, 'backup')) {
          throw new Error('Unconfirmed PDF revision')
        }
        if (digests) digests.set(attachment.id, archiveAttachment.sha256)
        if (resized && sizes) sizes.set(attachment, size)
        if (attachment.isPrimary && attachment.promotionDigest && attachment.promotionDigest !== archiveAttachment.sha256) {
          if (pins && !pins.has(attachment)) pins.set(attachment, archiveAttachment.sha256)
          archiveAttachment.attachment = attachment.clone()
          archiveAttachment.attachment.fileSize = size
          archiveAttachment.attachment.promotionDigest = archiveAttachment.sha256
        } else if (size !== attachment.fileSize && attachment.fileSize > 0) {
          archiveAttachment.attachment = attachment.clone()
          archiveAttachment.attachment.fileSize = size
        }
      }
      record.attachments.push(archiveAttachment)
    }
    if (record.attachments.some((a: LibraryArchiveAttachment): boolean => a.attachment.isPrimary && !!a.sha256)) {
      record.readingState = await DBHelper.queryPdfReadingState(item.id)
      await LibraryTransferService.exportVersions(record, item.id, attachments, context, true,
        attachments.find((file: Attachment): boolean => file.isPrimary)?.id ?? '')
    } else if (attachmentId && attachments.some((a: Attachment): boolean => a.isPrimary && a.id !== attachmentId)) {
      record.annotationsJson = '[]'
      record.annotationsModifiedTime = 0
    }
    const headerRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
    headerRecord.recordType = 'header'
    headerRecord.kind = ARCHIVE_KIND
    headerRecord.schemaVersion = ARCHIVE_SCHEMA_VERSION
    headerRecord.exportedAt = Date.now()
    const itemRecord: JsonlArchiveRecord = new JsonlArchiveRecord()
    itemRecord.recordType = 'item'
    itemRecord.item = record
    if (item.doi?.trim()) {
      await LibraryTransferService.exportDoiClock(itemRecord, item)
      if (!itemRecord.origin && await LibraryTransferService.hasDoiSibling(item)) {
        throw new Error('A shared DOI requires a catalog sync before uploading attachments')
      }
    } else if (item.title?.trim()) {
      const origin: string = await DBHelper.ensureItemSyncKey(item.id)
      if (origin) {
        itemRecord.origin = origin
        await LibraryTransferService.exportRestoreClocks(itemRecord, item, origin)
      }
      if (origin && (item.author?.trim() || item.year) && await LibraryTransferService.registerArtifact(item,
        await Sha256Compat.hashString(LibraryTransferService.publicItemIdentity(item)), origin)) {
        await DBHelper.rememberArtifactCollision(item.id, item.id)
      }
      if (origin && !item.author?.trim() && !item.year) {
        await DBHelper.rememberSparseStart(item.id, LibraryTransferService.publicItemIdentity(item))
      }
    }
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
    return value.trim().toLowerCase().replace(/^doi:\s*/, '').replace(/^https?:\/\/(dx\.)?doi\.org\/\s*/, '').trim()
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
    item.doi = (source.doi ?? '').trim()
    item.keywords = source.keywords ?? ''
    item.summary = source.summary ?? ''
    // Older bibliographic exporters also serialize these labels as numbers.
    item.volume = String(source.volume ?? '')
    item.issue = String(source.issue ?? '')
    item.pages = String(source.pages ?? '')
    item.publisher = source.publisher ?? ''
    item.conference = source.conference ?? ''
    item.place = String(source.place ?? '')
    item.edition = String(source.edition ?? '')
    item.accessDate = String(source.accessDate ?? '')
    if (typeof source.bibKey === 'string' && source.bibKey && LiteratureItem.validBibKey(source.bibKey)) {
      item.bibKey = source.bibKey
      item.bibKeyLocked = source.bibKeyLocked === true
    }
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
    return value.trim().replace(/\s+/g, ' ').normalize('NFC').toLowerCase().normalize('NFC')
  }

  private static compareCollectionOrder(a: Collection, b: Collection): number {
    return (a.sortOrder ?? 0) - (b.sortOrder ?? 0) || a.id - b.id
  }

  // Additional occurrences must sort after the siblings already matched.
  // Otherwise the next replay swaps their children and memberships.
  private static appendCollectionOrder(rows: Collection[], name: string, parentId: number, order: number): number {
    const normalized: string = LibraryTransferService.normalizeText(name)
    for (let i: number = rows.length - 1; i >= 0; i--) {
      if (rows[i].parentId === parentId && LibraryTransferService.normalizeText(rows[i].name) === normalized) {
        return Math.max(order, rows[i].sortOrder ?? 0)
      }
    }
    return order
  }

  private static findCollectionId(collections: Array<Collection>, name: string, parentId: number,
    used: Set<number>): number {
    const normalized: string = LibraryTransferService.normalizeText(name)
    for (let i: number = 0; i < collections.length; i++) {
      if (!used.has(collections[i].id) && collections[i].parentId === parentId &&
        LibraryTransferService.normalizeText(collections[i].name) === normalized) return collections[i].id
    }
    return 0
  }

  private static hasNote(notes: Array<Note>, content: string): boolean {
    // Text embedded in a summary or paragraph is not proof that a note
    // was previously imported. Only whole documents and recorded merges count.
    const normalized: string = content.trim().replace(/\r\n/g, '\n')
    return notes.some((row: Note): boolean => row.content.trim().replace(/\r\n/g, '\n') === normalized)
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
  private static async copyFileContents(source: string, destination: string,
    progress?: LibraryTransferProgress, step: number = 0): Promise<void> {
    let sourceFile: fs.File | null = null
    let destinationFile: fs.File | null = null
    let copyStage: string = 'open source'
    try {
      sourceFile = await fs.open(source, fs.OpenMode.READ_ONLY)
      let size: number = -1
      let copied: number = 0
      if (progress) {
        // A picker provider can grant a stream without exposing a file length.
        // Only probe the already opened descriptor, never reopen a picker URI.
        try {
          const length: number = (await fs.stat(sourceFile.fd)).size
          if (Number.isSafeInteger(length) && length > 0) size = length
        } catch (_unknown) {
        }
      }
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
        if (progress) {
          copied += writeCount
          if (copied > size) size = -1
          progress(step, undefined, undefined, undefined, undefined, copied, size)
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
        await LibraryTransferService.writeTextChunk(file.fd, content, null)
      } finally {
        await fs.close(file)
      }
    } catch (e) {
      const message: string = (e as Error).message
      hilog.error(DOMAIN, TAG, `writeText failed for ${path}: ${message}`)
      throw new Error(ServiceMsg.format('lt_write_file_failed', [message]))
    }
  }

  private static async writeTextChunk(fd: number, content: string, hasher: AsyncHasher | null): Promise<void> {
    try {
      const encoder: util.TextEncoder = new util.TextEncoder()
      const bytes: Uint8Array = encoder.encodeInto(content)
      if (hasher !== null) await hasher.update(bytes)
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

  private static normalizedHeader(line: string): string {
    return line.replace(/"exportedAt":\d+/, '"exportedAt":0')
  }

  private static async websiteDigest(site: Website): Promise<string> {
    return Sha256Compat.hashString(JSON.stringify(['website', site.url, site.name, site.iconUrl,
      String(site.sortOrder), site.isBuiltin ? '1' : '0']))
  }

  // Build stable keys from parent paths. The archive still carries the
  // original IDs. Walk iteratively so a deep hierarchy cannot overflow.
  private static async digestCollections(rows: Collection[], digests: string[]): Promise<Map<number, string>> {
    const byId: Map<number, Collection> = new Map<number, Collection>()
    const keys: Map<number, string> = new Map<number, string>()
    // Names alone cannot distinguish two "New Category" siblings. Their
    // occurrence in display order also distinguishes every descendant.
    const occurrences: Map<number, number> = new Map<number, number>()
    const counts: Map<string, number> = new Map<string, number>()
    const ordered: Collection[] = rows.slice().sort(LibraryTransferService.compareCollectionOrder)
    for (let i: number = 0; i < ordered.length; i++) {
      const current: Collection = ordered[i]
      byId.set(current.id, current)
      const key: string = JSON.stringify([String(current.parentId), LibraryTransferService.normalizeText(current.name ?? '')])
      const ordinal: number = counts.get(key) ?? 0
      occurrences.set(current.id, ordinal)
      counts.set(key, ordinal + 1)
    }
    for (let i: number = 0; i < rows.length; i++) {
      let id: number = rows[i].id
      const chain: Collection[] = []
      const seen: Set<number> = new Set<number>()
      while (id > 0 && !keys.has(id) && !seen.has(id)) {
        const next: Collection | undefined = byId.get(id)
        if (!next) break
        seen.add(id)
        chain.push(next)
        id = next.parentId
      }
      let parent: string = keys.get(id) ?? (id > 0 ? 'unresolved:' + id.toString() : '')
      for (let j: number = chain.length - 1; j >= 0; j--) {
        const row: Collection = chain[j]
        const parts: string[] = [parent, row.name]
        const occurrence: number = occurrences.get(row.id) ?? 0
        if (occurrence > 0) parts.push(String(occurrence))
        parent = await Sha256Compat.hashString(JSON.stringify(parts))
        keys.set(row.id, parent)
      }
      digests.push(await Sha256Compat.hashString(JSON.stringify(['collection',
        keys.get(rows[i].id) ?? '', String(rows[i].sortOrder)])))
    }
    return keys
  }

  // Keep the original creation dates and foreign keys in the archive for
  // restoration, but compare logical records independently of local row IDs.
  private static async logicalItemDigest(source: LibraryArchiveItem, collectionKeys: Map<number, string>,
    restoredRevision?: number): Promise<string> {
    const row: LibraryArchiveItem = JSON.parse(JSON.stringify(source)) as LibraryArchiveItem
    if (row.annotationsJson) {
      row.annotationsJson = PdfAnnotationSnapshot.annotationKey(
        LibraryTransferService.normalizedAnnotations(row.annotationsJson) ?? row.annotationsJson)
    }
    row.sourceId = 0
    row.item.id = 0
    row.item.dateAdded = 0
    // Two receivers can insert the same untimed revision at different
    // instants. Only ignore that exact clock, never a later authored edit.
    if ((row.item.doi?.trim() || row.item.title?.trim()) && restoredRevision !== undefined &&
      row.item.dateModified === restoredRevision) row.item.dateModified = 0
    if (row.readingState) {
      row.readingState.id = 0
      row.readingState.articleId = 0
    }
    if (row.pdfVersions?.length) {
      // Different devices can choose different primary files. The digest of
      // the synchronized content covers every version, not the local choice.
      row.activeDigest = undefined
      for (const data of row.pdfVersions) {
        data.cloud = undefined
        data.archive = false
        if (data.reading) {
          data.reading.id = 0
          data.reading.articleId = 0
        }
        if (data.marks) data.marks.annotationsJson = PdfAnnotationSnapshot.annotationKey(data.marks.annotationsJson)
      }
    }
    if (row.tags) {
      row.tags.forEach((tag: Tag): void => { tag.id = 0 })
      row.tags.sort((a: Tag, b: Tag): number => a.name === b.name ? 0 : (a.name < b.name ? -1 : 1))
    }
    let memberships: string = ''
    if (row.collectionIds && row.collectionIds.length > 0) {
      const paths: string[] = row.collectionIds.map((id: number): string =>
        collectionKeys.get(id) ?? 'unresolved:' + id.toString())
      memberships = '\n' + JSON.stringify(paths.sort())
      row.collectionIds = []
    }
    if (row.notes) {
      row.notes.forEach((note: Note): void => {
        note.id = 0
        note.articleId = 0
        note.dateAdded = 0
      })
      row.notes.sort((a: Note, b: Note): number => {
        if (a.dateModified !== b.dateModified) return a.dateModified - b.dateModified
        return a.content === b.content ? 0 : (a.content < b.content ? -1 : 1)
      })
    }
    return Sha256Compat.hashString(JSON.stringify(row) + memberships)
  }

  private static async finishContentHash(hasher: AsyncHasher, itemDigests: string[]): Promise<string> {
    // Keyset pagination orders by local creation time and ID. Sorting only
    // fixed-size digests keeps duplicates while avoiding an in-memory archive.
    if (itemDigests.length > 0) {
      const encoder: util.TextEncoder = new util.TextEncoder()
      await hasher.update(encoder.encodeInto(itemDigests.sort().join('\n') + '\n'))
    }
    return hasher.digestHex()
  }

  private static async writeJsonlRecord(fd: number, record: JsonlArchiveRecord,
    hasher: AsyncHasher | null): Promise<void> {
    const line: string = JSON.stringify(record)
    if (line.length > MAX_JSONL_LINE_CHARS) {
      throw new Error(ServiceMsg.format('lt_jsonl_record_too_large_no_resume'))
    }
    if (hasher !== null && record.recordType === 'header') {
      const encoder: util.TextEncoder = new util.TextEncoder()
      await hasher.update(encoder.encodeInto(LibraryTransferService.normalizedHeader(line) + '\n'))
      await LibraryTransferService.writeTextChunk(fd, line + '\n', null)
    } else {
      await LibraryTransferService.writeTextChunk(fd, line + '\n', hasher)
    }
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
